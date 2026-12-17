"""Three-arm runtime matrix on disposable replay data. No consumer edits."""
from contextlib import closing, ExitStack
from hashlib import sha256
from itertools import permutations
from pathlib import Path
import select
import shutil
import sqlite3
import subprocess
import sys
import time
from tempfile import TemporaryDirectory
from time import perf_counter_ns
from unittest.mock import patch

from dd_short_wal import STOCK
from dd_sidecars import fresh, TAGS

ENDPOINTS=(("list",0),("list",1),("list",33),("point",1),("default",33))
PINS={
    "fast":("353649d9e922db874edefc865d5d7c70942f3782f090b2b9eb5a5b5bf86c3ad9",
            "a8f4969be5473cb5b44ce859650217caaf5433f3982abbbcb5e9092fcc6fa88c",
            "c3bfac433383ce859c4d8296a5230c53bb153f71edd16cb199f5ddcccd7e023a",
            "5feff37db6f16d81ef9bc015c515d10d449f3610e7059a5429d3c79044ac8845"),
    "release":("61f587c6a6997aa353f0667bde418940f373598297f418e1acb0f87789e69688",
               "24c75501c5e6e956226060b4c41d3dfc19eca9648575a74f21f51052332400f0",
               "11509f0f252287d90b4576451e0f4eed2ca668656bdb42957d3d651bf7e2773c",
               "7cfb5b7d9a1f3f7b03a51a7bfe3af3753572e8d2af1b96f2092b5d829c74cb51"),
}
DDL="f50450150edfb2234c949915edc8574c67a216f4aec940ddb251550dcff77163"


def schedule(count):
    block=list(permutations(TAGS))
    orders=block+block[::-1]
    for i in range(count):
        order=orders[i%12]
        yield i,order if i<12 else order[::-1]


def http(exes):
    import dd_matched
    import dd_list_tasks
    from dd_boot_cost import footprint
    import read_cost as io
    assert io.STOCK==STOCK
    with ExitStack() as stack:
        seeds={}
        for mode,frames in ENDPOINTS:
            if mode not in seeds:
                root=Path(stack.enter_context(TemporaryDirectory()))
                size=100000 if mode=="list" else 1000
                seeds[mode]=(root,size,io.prepare(root,exes["stock"],mode,size))
        for phase,count in (("wall",24),("diagnostic",6)):
            for i,order in schedule(count):
                for mode,frames in ENDPOINTS[::1 if i%2==0 else -1]:
                    root,size,files=seeds[mode]
                    with patch.object(io,"pinned",io.pinned if frames else fresh):
                        for tag in order:
                            exe=exes[tag]
                            if phase=="wall":
                                args=(root,exe,tag=="stock",mode,size,files,frames)
                                _,_,values=dd_matched.measure(args,False)
                            else:
                                mem=[]
                                def record(pid,when):
                                    if when=="first":
                                        mem.append(footprint(pid)[2])
                                    if when=="last":
                                        mem.append(peak(pid))
                                rows=dd_list_tasks.profile(root,exe,tag,files,i,frames,record,mode,size,cpu)
                                assert len(mem)==2 and all(r[1]>=0 and r[2]>0 for r in rows)
                                values=[*mem,*(v for row in rows for v in row[:3])]
                            print(phase,mode,frames,i,tag,*values,flush=True)


def peak(pid):
    return int(next(line.split()[1] for line in Path(f"/proc/{pid}/status").read_text().splitlines()
                    if line.startswith("VmHWM:")))


def stock(path,nearby=()):
    from dd_write import RESERVE,UPSERT,FLOOR
    with closing(sqlite3.connect(path,isolation_level=None)) as db:
        assert db.execute("PRAGMA journal_mode=WAL").fetchone()==("wal",)
        db.execute("PRAGMA synchronous=FULL")
        db.execute("PRAGMA foreign_keys=ON")
        assert db.execute("PRAGMA synchronous").fetchone()==(2,)
        assert db.execute("PRAGMA foreign_keys").fetchone()==(1,)
        for line in sys.stdin:
            if line=="one\n":
                db.execute("BEGIN IMMEDIATE")
                assert db.execute(RESERVE,(1,1)).rowcount==1
                assert db.execute(UPSERT,("w","b","k",b"single","text",0,0)).rowcount==1
                reserved=db.execute(FLOOR).fetchone()
                db.commit()
                assert reserved==db.execute(FLOOR).fetchone()
                result=reserved[0]
            elif line=="nearby\n" and nearby:
                db.execute("BEGIN IMMEDIATE")
                assert db.execute(RESERVE,(1,len(nearby))).rowcount==1
                for i,key in enumerate(nearby):
                    args=("w","b",key,b"single","text",0,len(nearby)-1-i)
                    assert db.execute(UPSERT,args).rowcount==1
                reserved=db.execute(FLOOR).fetchone()
                db.commit()
                assert reserved==db.execute(FLOOR).fetchone()
                result=reserved[0]
            elif line=="checkpoint\n":
                assert db.execute("PRAGMA main.wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
                result=0
            else:
                assert line=="floor\n"
                result=db.execute(FLOOR).fetchone()[0]
            print(result,flush=True)


def step(p,cmd,want):
    p.stdin.write(cmd.encode()+b"\n")
    p.stdin.flush()
    assert select.select([p.stdout],[],[],10)[0]
    response=p.stdout.readline()
    assert response==str(want).encode()+b"\n",(cmd,want,response)


def cpu(pid):
    # Linux MAKE_PROCESS_CPUCLOCK(pid, CPUCLOCK_SCHED), in nanoseconds.
    return time.clock_gettime_ns((~pid << 3) | 2)


def storage_seed(seed,ddl):
    assert sha256(ddl.read_bytes()).hexdigest()==DDL
    with closing(sqlite3.connect(seed,isolation_level=None)) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.executescript(ddl.read_text())
        db.execute("BEGIN")
        db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(151),'text',0,1)",
                       [(f"k{i:06d}",) for i in range(5200)])
        db.execute("INSERT INTO worker_kv VALUES('w','b','k',x'616263','text',0,1)")
        db.execute("UPDATE state_floor SET version=1")
        db.commit()
    assert seed.stat().st_size>128*4096


def storage(workers,ddl):
    with TemporaryDirectory() as tmp, ExitStack() as stack:
        root=Path(tmp)
        seed=root/"seed.db"
        storage_seed(seed,ddl)
        paths,procs,readers={},{},{}
        for tag in TAGS:
            folder=root/tag
            folder.mkdir()
            path=paths[tag]=folder/"shard-12.db"
            shutil.copyfile(seed,path)
            db=readers[tag]=stack.enter_context(closing(sqlite3.connect(path,isolation_level=None)))
            assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
            cmd=([sys.executable,"-Bu",__file__,"oracle",path.name] if tag=="stock" else
                 [workers[tag],"--allow-files",".","--","disposable-checkpoint",path.name])
            p=procs[tag]=stack.enter_context(subprocess.Popen(cmd,cwd=folder,stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE,stderr=subprocess.PIPE))
            stack.callback(lambda child=p: child.kill() if child.poll() is None else None)
            step(p,"floor",1)
        for i,order in schedule(24):
            for op in ("one","checkpoint"):
                for tag in order:
                    p=procs[tag]
                    before=cpu(p.pid)
                    start=perf_counter_ns()
                    step(p,op,i+2 if op=="one" else 0)
                    elapsed=perf_counter_ns()-start
                    consumed=cpu(p.pid)-before
                    wal=paths[tag].with_suffix(".db-wal").stat().st_size
                    assert wal==0 if op=="checkpoint" else wal>32
                    db=readers[tag]
                    assert db.execute("SELECT version FROM state_floor").fetchall()==[(i+2,)]
                    assert db.execute("SELECT * FROM worker_kv WHERE key='k'").fetchall()==[
                        ("w","b","k",b"single","text",0,i+2)]
                    print("storage",op,0,i,tag,elapsed,consumed,peak(p.pid),wal,flush=True)
        expected=None
        for tag in TAGS:
            p=procs[tag]
            assert p.communicate(timeout=10)==(b"",b"") and p.returncode==0
            readers[tag].close()
            with closing(sqlite3.connect(paths[tag])) as db:
                assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
                rows=db.execute("SELECT rowid,* FROM worker_kv ORDER BY rowid").fetchall()
                assert len(rows)==5201 and db.execute("SELECT version FROM state_floor").fetchall()==[(25,)]
                if expected is None: expected=rows
                assert rows==expected


def measure(profile,files):
    assert sqlite3.sqlite_version=="3.46.1"
    pins=tuple(sha256(p.read_bytes()).hexdigest() for p in files)
    assert pins==(STOCK,*PINS[profile],DDL)
    print("RUNTIME",profile,*pins,flush=True)
    storage(dict(zip(TAGS[1:],files[3:5],strict=True)),files[-1])
    http(dict(zip(TAGS,files[:3],strict=True)))
    print("PASS",profile,flush=True)


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    if sys.argv[1]=="oracle":
        assert sqlite3.sqlite_version=="3.46.1"
        stock(sys.argv[2])
    else:
        measure(sys.argv[1],[Path(f).resolve() for f in sys.argv[2:]])
