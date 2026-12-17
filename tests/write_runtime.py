"""Separate isolated, repeated and grouped DD KV commits on identical stock seeds."""
from contextlib import closing, ExitStack
from hashlib import sha256
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import perf_counter_ns

from runtime_target import DDL, TAGS, cpu, peak, schedule, step, stock, storage_seed
from write_probe import FIELDS, KEYS

# Each arm has the ordinary worker, the adjacent-key extension and timers.
PINS = {
    "fast": (
        "c3bfac433383ce859c4d8296a5230c53bb153f71edd16cb199f5ddcccd7e023a",
        "19e2a3f08ba4eff1a9667e6c882b7e74775c02f5097db2e3db278664886155f7",
        "be5bbb2c609d27bde52cbd417587b38673bc3e7706528782a33f3ef9a9be6d4a",
        "1416e3271629278ed14baca085b877658eff4a5032d7817d489cf2019446add4",
        "270a20cb0e68286a774901a6a4d0f1c6a209f1b5e65486e3425168c356b9683a",
        "43af8b34800e907dee4c84525011d659fa3c61b8c813895a5177c2cec6c031b5"),
    "release": (
        "11509f0f252287d90b4576451e0f4eed2ca668656bdb42957d3d651bf7e2773c",
        "b572fe86313816c28506d0fecbfac7f0c5d73264df4e23db0564a504664bbfa2",
        "d3fe3c9ae987e3807633c7f556b4b4c2a6a64cf5d78ad22c48cf10526b3a359c",
        "ba7c6ff89f06a7de960ccdddf1b60fdd3b64624fc7c2693232eb1bb2a89777c3",
        "42d79b39e76cd45d970caea769defe83660a3a6df5a238227556ed66ccd9899b",
        "7e9d632c759397f67a3665cfcb4e5f65b9b02a02208fdb20c4e5a7d51332aba8"),
}
CASES = (("one","fresh"),("one","repeat"),("one","pinned"),
         ("nearby","fresh"),("nearby","pinned"))
FLOOR = "SELECT version FROM state_floor"


def frames(path):
    size = path.with_suffix(".db-wal").stat().st_size
    if not size: return 0
    assert size>32 and (size-32)%4120==0
    return (size-32)//4120


def sync_times(trace,folder,old,tag,i):
    # No strace overhead in the latency or internal phase recordings.
    result=[]
    for line in trace.read().splitlines():
        m=re.fullmatch(r"f(?:data)?sync\(\d+<(.+)>\)\s+= 0\s+<(\d+\.\d+)>",line)
        assert m,line
        result.append((Path(m[1]),round(float(m[2])*1e9)))
    wal=folder/"shard-12.db-wal"
    # The stock unix VFS syncs this directory on the first WAL sync
    # by the worker, including when stock already pinned 33 frames.
    targets=[wal]
    if (tag=="stock" and i==0) or (tag!="stock" and old==0): targets.append(folder)
    if old==0: targets.append(wal)
    assert [p for p,_ in result]==targets,(tag,i,old,result)
    return [v for _,v in result]


def run(seed,phase,op,mode,workers):
    keys=("k",) if op=="one" else KEYS
    start=34 if mode=="pinned" else 1
    handles={}
    count=24
    with TemporaryDirectory() as tmp, ExitStack() as stack:
        for tag in TAGS:
            if tag=="stock" and phase=="probe": continue
            folder=Path(tmp)/tag
            folder.mkdir()
            path=folder/"shard-12.db"
            shutil.copyfile(seed,path)
            def connection():
                return stack.enter_context(closing(sqlite3.connect(path,isolation_level=None)))
            db=connection()
            assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
            pin=None
            if mode=="pinned":
                pin=connection()
                for i in range(33):
                    db.execute("UPDATE state_floor SET version=version+1")
                    if i==0:
                        pin.execute("BEGIN")
                        assert pin.execute(FLOOR).fetchall()==[(2,)]
                assert frames(path)==33
            trace=None
            if tag=="stock":
                cmd=[sys.executable,"-Bu",__file__,"stock",path.name]
            else:
                worker=workers[tag][2 if phase=="probe" else int(op=="nearby")]
                cmd=[worker,"--allow-files",".","--","disposable-checkpoint",path.name]
            if phase=="sync":
                dest=folder/"trace"
                dest.touch()
                trace=stack.enter_context(dest.open())
                cmd=["strace","-qq","-yy","-T","-o",dest,"-e","trace=fsync,fdatasync",*cmd]
            p=stack.enter_context(subprocess.Popen(cmd,cwd=folder,stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE,stderr=subprocess.PIPE))
            stack.callback(lambda child=p: child.kill() if child.poll() is None else None)
            step(p,"floor",start)
            handles[tag]=p,path,db,pin,trace
        for i,order in schedule(count):
            floor=start+(i+1)*len(keys)
            commands=(op,"checkpoint") if mode=="fresh" else (op,)
            for command in commands:
                for tag in order:
                    if tag not in handles: continue
                    p,path,db,pin,trace=handles[tag]
                    old=frames(path)
                    if trace: trace.read()
                    before=cpu(p.pid)
                    t=perf_counter_ns()
                    checkpoint=command=="checkpoint"
                    step(p,command,0 if checkpoint else floor)
                    wall=perf_counter_ns()-t
                    used=cpu(p.pid)-before
                    after=frames(path)
                    assert after==0 if checkpoint else after>old
                    assert db.execute(FLOOR).fetchall()==[(floor,)]
                    for j,key in enumerate(keys):
                        assert db.execute("SELECT * FROM worker_kv WHERE key=?",(key,)).fetchall()==[
                            ("w","b",key,b"single","text",0,floor-len(keys)+1+j)]
                    if pin: assert pin.execute(FLOOR).fetchall()==[(2,)]
                    if phase=="wall":
                        fields=[wall,used,peak(p.pid)]
                    elif checkpoint: continue
                    elif trace: fields=sync_times(trace,path.parent,old,tag,i)
                    else:
                        fields=list(map(int,p.stderr.readline().split()))
                        assert len(fields)==len(FIELDS) and min(fields)>=0
                        assert fields[-1]==(3 if old==0 else 1)
                    print(phase,op,mode,i,command,tag,old,after,*fields,flush=True)
        expected=None
        for p,path,db,pin,_ in handles.values():
            assert p.communicate(timeout=10)==(b"",b"") and p.returncode==0
            if pin: pin.close()
            assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
            assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
            db.close()
            with closing(sqlite3.connect(path)) as reopened:
                assert reopened.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
                assert reopened.execute(FLOOR).fetchall()==[(floor,)]
                rows=reopened.execute("SELECT rowid,* FROM worker_kv ORDER BY rowid").fetchall()
                assert len(rows)==5201
                if expected is None: expected=rows
                assert rows==expected


def main(profile,root,ddl):
    assert sqlite3.sqlite_version=="3.46.1"
    workers={tag:[root/tag/(profile+"-"+suffix) for suffix in ("plain","nearby","timed")]
             for tag in TAGS[1:]}
    pins=tuple(sha256(p.read_bytes()).hexdigest() for group in workers.values() for p in group)
    assert pins==PINS[profile],pins
    with TemporaryDirectory() as tmp:
        seed=Path(tmp)/"seed.db"
        storage_seed(seed,ddl)
        print("WRITES",profile,DDL,*pins,flush=True)
        for phase in ("wall","probe","sync"):
            for op,mode in CASES:
                run(seed,phase,op,mode,workers)
        print("PASS",profile,flush=True)


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    if sys.argv[1]=="stock": stock(sys.argv[2],KEYS)
    else: main(sys.argv[1],Path(sys.argv[2]).resolve(),Path(sys.argv[3]))
