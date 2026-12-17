"""Matched zero-frame first lists on fresh and existing SQLite sidecars."""
from contextlib import closing, contextmanager
from hashlib import sha256
from itertools import permutations
from pathlib import Path
from statistics import median
import re
import sqlite3
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

from dd_boot_report import times
from dd_short_wal import STOCK

TAGS=("stock","before","candidate")
SETUPS=("fresh","existing")
PINS={
    "release":("61f587c6a6997aa353f0667bde418940f373598297f418e1acb0f87789e69688",
               "2cf54bc89353e14bf23a38fb4e6ee295791de2ab538e57637982c3e7827ca838"),
    "fast":("353649d9e922db874edefc865d5d7c70942f3782f090b2b9eb5a5b5bf86c3ad9",
               "f48dd0b00a0c5231c0ea6bf8c6185d6cae3241014c7030564c4477d5f9b33d28"),
}
# A lowercase w/s is an open. A capital W/S opens a missing file
# with O_CREAT. Missing probes end in "-". P, L, D are syncs.
GOOSE={
    "fresh":"db parent state P db w- db w- w- s- db j- W L D db s- db j- w s- S",
    "existing":"db parent state P db w db s w j-",
}
BUCKETS="probe wal_open shm_open wal_create shm_create parent_sync wal_sync state_sync".split()


def sequence(tag,setup):
    if tag=="stock":
        return ("db W S" if setup=="fresh" else "db w s").split()
    return GOOSE[setup].split()


@contextmanager
def existing(db,frames):
    assert frames==0
    wal=Path(str(db)+"-wal")
    shm=Path(str(db)+"-shm")
    with closing(sqlite3.connect(db,isolation_level=None)) as reader:
        assert reader.execute("PRAGMA journal_mode").fetchone()==("wal",)
        assert reader.execute("UPDATE state_floor SET version=34").rowcount==1
        assert reader.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
        reader.execute("BEGIN")
        def check():
            assert reader.execute("SELECT version FROM state_floor").fetchall()==[(34,)]
            assert wal.stat().st_size==0 and shm.stat().st_size==32768
        check()
        ids=[f.stat().st_ino for f in (db,wal,shm)]
        yield
        check()
        assert ids==[f.stat().st_ino for f in (db,wal,shm)]
        assert reader.execute("PRAGMA integrity_check").fetchall()==[("ok",)]


@contextmanager
def fresh(db,frames):
    from dd_matched import checkpointed
    with checkpointed(db,frames):
        assert not any(Path(str(db)+suffix).exists() for suffix in ("-wal","-shm"))
        yield


def schedule(repeat=False):
    block=list(permutations(TAGS))
    for phase,reps in (("wall",4),("cpu",2),("trace",1)):
        if repeat and phase!="wall":
            break
        for t,order in enumerate((block+block[::-1])*2):
            if t>=len(block)*reps:
                break
            if repeat:
                order=order[::-1]
            for setup in SETUPS[::1 if t%2==int(repeat) else -1]:
                for tag in order:
                    yield phase,t,setup,tag


def classify(line,tag,setup):
    duration=int(re.search(r" <(\d+)\.(\d{6})>$",line)[0].strip()[1:-1].replace(".",""))
    if line.startswith("fsync("):
        path=re.search(r"<(.+?)>\)\s+= 0 ",line)[1]
        file=Path(path).name
        if file in ("data","state"):
            return None,("P" if file=="data" else "D"),duration
        assert file.endswith("-wal")
        return file[:11],"L",duration
    assert line.startswith(("openat(","openat2(","open("))
    name=Path(line.split('"')[1]).name
    if not name or name=="state":
        assert "O_DIRECTORY" in line and "= -" not in line
        return None,"state" if name else "parent",duration
    base,suffix=re.fullmatch(r"(shard-[0-9]{2}\.db)(-wal|-shm|-journal)?",name).groups()
    if not suffix:
        assert "= -" not in line
        return base,"db",duration
    kind={"-wal":"w","-shm":"s","-journal":"j"}[suffix]
    if "= -" in line:
        assert "= -1 ENOENT" in line and "O_CREAT" not in line
        kind+="-"
    elif tag=="stock":
        # Stock opens both names with O_CREAT in either case. The
        # fixture checks whether the files already existed.
        assert "O_CREAT" in line
        if setup=="fresh":
            kind=kind.upper()
    elif "O_CREAT" in line:
        assert "O_EXCL" in line
        kind=kind.upper()
    return base,kind,duration


def durations(lines,tag,setup):
    ops=sequence(tag,setup)
    assert len(lines)==32*len(ops),(tag,setup,len(lines))
    seen=set()
    result=[]
    for i in range(32):
        block=[classify(line,tag,setup) for line in lines[i*len(ops):(i+1)*len(ops)]]
        names={name for name,_,_ in block if name}
        assert len(names)==1 and names.isdisjoint(seen)
        seen.update(names)
        assert [k for _,k,_ in block]==ops
        result.extend(dt for _,_,dt in block)
    assert seen=={f"shard-{i:02d}.db" for i in range(32)}
    return result


def trace(args,tag,setup):
    import dd_matched
    import read_cost as io
    popen=io.subprocess.Popen
    def traced(argv,*a,**kw):
        if argv[0]=="/usr/bin/strace":
            argv[argv.index("-s")+1]="128"
            argv[argv.index("-e")+1]="trace=open,openat,openat2,fsync,fdatasync"
            argv.insert(1,"-T")
        return popen(argv,*a,**kw)
    def counts(folder,before):
        lines=[line for p,end in io.offsets(folder).items()
               for line in p.read_bytes()[before.get(p,0):end].decode().splitlines()
               if not line.startswith("--- SIG")]
        return lines
    clock=dd_matched.SampleClock(io.time)
    with patch.object(io.subprocess,"Popen",traced),patch.object(io,"io_counts",counts),patch.object(io,"time",clock):
        status,warm,first=io.run(*args,True,4,False)
    assert status==200 and not warm and len(clock.ticks)==10
    return [clock.ticks[1]-clock.ticks[0],*durations(first,tag,setup)]


def measure(profile,executables,repeat=False):
    import dd_matched
    import dd_list_tasks
    import read_cost as io
    from dd_boot_cost import footprint
    pins=tuple(sha256(exe.read_bytes()).hexdigest() for exe in executables)
    assert pins==(STOCK,*PINS[profile]) and io.STOCK==STOCK and sqlite3.sqlite_version=="3.46.1"
    print("SIDE","repeat-"+profile if repeat else profile,*pins,flush=True)
    providers=dict(zip(TAGS,executables,strict=True))
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        files=io.prepare(root,providers["stock"],"list",100000)
        for phase,t,setup,tag in schedule(repeat):
            exe=providers[tag]
            args=(root,exe,tag=="stock","list",100000,files,0)
            with patch.object(io,"pinned",fresh if setup=="fresh" else existing):
                if phase=="wall":
                    _,_,values=dd_matched.measure(args,False)
                elif phase=="cpu":
                    memory={}
                    def record(pid,when):
                        memory[when]=footprint(pid)[2]
                    records=dd_list_tasks.profile(root,exe,tag,files,t,0,record)
                    assert all(row[-2:]==(0,0) for row in records)
                    values=[memory["first"],*(x for row in records for x in row[:3])]
                else:
                    values=trace(args,tag,setup)
                print("SIDE",phase,t,setup,tag,*values,flush=True)


def totals(values,tag,setup):
    ops=sequence(tag,setup)
    assert len(values)==32*len(ops) and min(values)>=0
    by_kind=dict.fromkeys(BUCKETS,0)
    for key,v in zip(ops*32,values,strict=True):
        bucket={"w-":"probe","s-":"probe","w":"wal_open","s":"shm_open",
                "W":"wal_create","S":"shm_create","P":"parent_sync",
                "L":"wal_sync","D":"state_sync"}.get(key)
        if bucket:
            by_kind[bucket]+=v
    return [*by_kind.values(),sum(by_kind[k] for k in BUCKETS if k.endswith("_sync"))]


def report(path,expected_profile=None):
    head,*rows=path.read_text().splitlines()
    magic,profile,*hashes=head.split()
    assert expected_profile is None or profile==expected_profile
    repeat=profile.startswith("repeat-")
    profile=profile.removeprefix("repeat-")
    assert magic=="SIDE" and hashes==[STOCK,*PINS[profile]]
    runs={}
    for expected,line in zip(schedule(repeat),rows,strict=True):
        token,phase,t,setup,tag,*raw=line.split()
        assert token=="SIDE" and (phase,int(t),setup,tag)==expected
        data=list(map(int,raw))
        if phase=="trace":
            elapsed,*values=data
            assert elapsed>0
            data=[elapsed/1000,*totals(values,tag,setup)]
        elif phase=="cpu":
            assert len(data)==97 and min(data)>=0 and data[0]>0
            assert min(data[1::3])>0
        else:
            assert len(data)==32 and min(data)>0
        runs.setdefault((phase,setup,tag),[]).append(data)
    print(profile,"first p50,p95 then warm p50,p95 in ms",
          "(reversed repeat)" if repeat else "then CPU and first group PSS MiB")
    for setup in SETUPS:
        for tag in TAGS:
            wall=runs["wall",setup,tag]
            if repeat:
                print(setup,tag,"|",times(wall))
                continue
            cpu=runs["cpu",setup,tag]
            print(setup,tag,"|",times(wall),"|",times([row[2::3] for row in cpu]),
                  "|",round(median(r[0] for r in cpu)/1024,2))
        before=runs["wall",setup,"before"]
        after=runs["wall",setup,"candidate"]
        for trial in (0,12):
            part=slice(trial,trial+12)
            delta=[a[0]-b[0] for a,b in zip(before[part],after[part],strict=True)]
            print("block",setup,trial//12+1,"wins",sum(x>0 for x in delta),
                  "paired ms",round(median(delta)/1e6,3))
    if repeat:
        return
    print("trace ms elapsed",*BUCKETS,"all_sync","all_create")
    for setup in SETUPS:
        for tag in TAGS:
            group=runs["trace",setup,tag]
            for label,vals in (("median",group),("slowest",[max(group)])):
                combined=[row[1+BUCKETS.index("wal_create")]+row[1+BUCKETS.index("shm_create")]
                          for row in vals]
                print("trace",setup,tag,label,*(f"{median(col)/1000:.3f}" for col in zip(*vals)),
                      f"{median(combined)/1000:.3f}")
    print("first diagnostics ms elapsed cpu delay")
    for setup in SETUPS:
        for tag in TAGS:
            cold=[row[1:4] for row in runs["cpu",setup,tag]]
            print(setup,tag,"slowest",*(round(x/1e6,3) for x in max(cold)))


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    repeat=sys.argv[1:2]==["--repeat"]
    if repeat:
        del sys.argv[1]
    if not repeat and sys.argv[1:]==["--archive"]:
        root=Path(__file__).resolve().parents[1]/"benchmarks/dd-reads"
        for prefix in ("","repeat-"):
            for profile in PINS:
                key=prefix+profile
                report(root/f"f729acc-sidecars-{key}.dat",key)
    elif not repeat and len(sys.argv)==2:
        report(Path(sys.argv[1]))
    elif len(sys.argv)==5:
        measure(sys.argv[1],list(map(Path,sys.argv[2:])),repeat)
    else:
        raise SystemExit("Supply --archive, saved SIDE rows or [--repeat] profile stock before candidate")
