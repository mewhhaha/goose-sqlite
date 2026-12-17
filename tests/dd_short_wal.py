"""Independent WAL-length retest of the same ordinary DD late-list requests."""
from hashlib import sha256
from pathlib import Path
import sqlite3
from statistics import median
import sys
from tempfile import TemporaryDirectory

from dd_boot_report import OPEN, LOOKUP, MAPPED, CATALOG, quantiles, times

STOCK="38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179"


def verified_pair(profile,control,candidate):
    return ((control,candidate) in (LOOKUP[profile],MAPPED[profile],CATALOG[profile]) or
            (control==OPEN[profile][0] and candidate in OPEN[profile][1:]))


def schedule(retained):
    # Balance provider and WAL order in every four paired blocks.
    for t in range(20):
        for f in ((33,) if retained else (1,0) if t%2==0 else (0,1)):
            for tag in (("open","baseline") if t%4 in (0,3) else ("baseline","open")):
                yield f,t,tag


def measure(stock,baseline,candidate,retained):
    import dd_matched
    import read_cost as io
    pins=[sha256(p.read_bytes()).hexdigest() for p in (stock,baseline,candidate)]
    assert pins[0]==io.STOCK==STOCK and any(verified_pair(p,*pins[1:]) for p in OPEN)
    assert sqlite3.sqlite_version=="3.46.1"
    if retained:
        assert tuple(pins[1:]) in CATALOG.values()
    print("RETAINED" if retained else "SHORT",*pins,flush=True)
    executables={"baseline":baseline,"open":candidate}
    pinned=io.pinned
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        files=io.prepare(root,stock,"list",100000)
        try:
            for frames,trial,tag in schedule(retained):
                io.pinned=pinned if frames else dd_matched.checkpointed
                args=(root,executables[tag],False,"list",100000,files,frames)
                _,_,raw=dd_matched.measure(args,False)
                print("RETAINED" if retained else "SHORT",frames,trial,tag,*raw,flush=True)
        finally:
            io.pinned=pinned


def report(path):
    head,*rows=path.read_text().splitlines()
    profile=path.stem.split("-")[-1]
    marker,stock,control,candidate=head.split()
    retained=marker=="RETAINED"
    assert marker in ("SHORT","RETAINED") and stock==STOCK and verified_pair(profile,control,candidate)
    if retained:
        assert (control,candidate)==CATALOG[profile]
    samples={}
    for (f,t,tag),line in zip(schedule(retained),rows,strict=True):
        marker,frames,trial,provider,*wall=line.split()
        assert (marker,int(frames),int(trial),provider)==("RETAINED" if retained else "SHORT",f,t,tag)
        values=list(map(int,wall))
        assert len(values)==32 and min(values)>0
        samples.setdefault((f,tag),[]).append(values)
    for f in ((33,) if retained else (1,0)):
        before,after=(samples[f,k] for k in ("baseline","open"))
        for tag,data in (("baseline",before),("open",after)):
            print(profile,f,tag,times(data))
        def measures(row):
            return [row[0],*quantiles(row[1:])]
        for j,label in enumerate(("first","warm median","warm p95")):
            saved=[measures(a)[j]-measures(b)[j] for a,b in zip(before,after,strict=True)]
            print(label,"paired wins",sum(x>0 for x in saved),"of 20, median saving ms",round(median(saved)/1e6,3))


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("Require assertions")
    if len(sys.argv)==5 and sys.argv[1]=="--retained":
        measure(*map(Path,sys.argv[2:]),True)
    elif len(sys.argv)==4:
        measure(*map(Path,sys.argv[1:]),False)
    elif len(sys.argv)==2:
        report(Path(sys.argv[1]))
    else:
        raise SystemExit("Supply stock DD, baseline and candidate or one saved SHORT log")
