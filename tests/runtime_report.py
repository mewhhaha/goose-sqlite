"""Validate order, pins, completion and observations before scoring a runtime trial."""
from collections import defaultdict
from pathlib import Path
from statistics import median
import sys

from dd_boot_report import quantiles
from runtime_target import PINS, STOCK, DDL, TAGS, ENDPOINTS, schedule


def expected():
    for i,order in schedule(24):
        for op in ("one","checkpoint"):
            for tag in order:
                yield "storage",op,0,i,tag
    for phase,count in (("wall",24),("diagnostic",6)):
        for i,order in schedule(count):
            for mode,frames in ENDPOINTS[::1 if i%2==0 else -1]:
                for tag in order:
                    yield phase,mode,frames,i,tag


def parse(path):
    header,*rows,done=path.read_text().splitlines()
    magic,profile,*pins=header.split()
    assert magic=="RUNTIME" and pins==[STOCK,*PINS[profile],DDL]
    assert done=="PASS "+profile
    runs=defaultdict(list)
    for line,key in zip(rows,expected(),strict=True):
        phase,mode,frames,i,tag,*fields=line.split()
        assert (phase,mode,int(frames),int(i),tag)==key
        v=list(map(int,fields))
        assert min(v)>=0
        if phase=="storage":
            assert len(v)==4 and min(v[:3])>0
            assert v[3]==0 if mode=="checkpoint" else v[3]>32 and (v[3]-32)%4120==0
        elif phase=="wall":
            assert len(v)==32 and min(v)>0
        else:
            assert len(v)==98 and min(v[:2])>0 and min(v[2::3])>0 and min(v[4::3])>0
        runs[phase,mode,int(frames),tag].append(v)
    return profile,runs


def wins(a,b):
    assert len(a)==len(b)==24
    return (all(median(sum(a[k:k+12],[])) <= .95*median(sum(b[k:k+12],[]))
                for k in (0,12)) and
            quantiles(sum(a,[]))[1]<=quantiles(sum(b,[]))[1])


def score(groups,reference,arm="candidate"):
    trial=groups[arm]
    if wins(trial,groups[reference]):return arm
    if wins(groups[reference],trial):return reference
    return "open"


def millis(values):
    return "/".join(f"{x/1e6:.3f}" for x in quantiles(sum(values,[])))


def summary(profile,runs):
    passed=True
    for mode,n in (*ENDPOINTS,("one",0),("checkpoint",0)):
        db=mode in ("one","checkpoint")
        for part in (["operation"] if db else ["first","warm"]):
            timings={}
            for tag in TAGS:
                rows=runs["storage" if db else "wall",mode,n,tag]
                timings[tag]=[r[1:] if part=="warm" else r[:1] for r in rows]
                if db:
                    cpu=[[r[1]] for r in rows]
                    high=max(r[2] for r in rows)
                    pss="-"
                else:
                    diagnostic=runs["diagnostic",mode,n,tag]
                    cpu=[r[6::3] if part=="warm" else [r[3]] for r in diagnostic]
                    high=max(r[1] for r in diagnostic)
                    pss=round(median(r[0] for r in diagnostic)/1024,2)
                print("COST",profile,mode,n,part,tag,millis(cpu),pss,round(high/1024,2))
            results=[score(timings,ref) for ref in ("stock","before")]
            print("TIME",profile,mode,n,part,*(millis(timings[t]) for t in TAGS),
                  score(timings,"stock","before"),*results)
            passed &= results[0]=="candidate" and results[1]!="before"
    return passed


def selftest():
    a=[[100]]*24
    b=[[94]]*24
    assert wins(b,a) and not wins(a,b)
    assert not wins(b[:12]+a[12:],a)
    assert not wins(b[:22]+[[200],[201]],a)
    assert not wins(a,a)
    assert len(list(expected()))==594


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    selftest()
    if len(sys.argv)!=3:raise SystemExit("supply fast and release data")
    profiles={}
    for f in sys.argv[1:]:
        profile,runs=parse(Path(f))
        assert profile not in profiles
        profiles[profile]=summary(profile,runs)
    assert set(profiles)==set(PINS)
    if not all(profiles.values()):
        print("OPEN: runtime target unmet")
        raise SystemExit(2)
    print("Runtime sample cleared stock criteria. Require separate compatibility gates.")
