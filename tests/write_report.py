"""Validate and score complete matched DD KV recordings. Stock losses stay visible."""
from collections import defaultdict
from pathlib import Path
from statistics import median
import sys

from dd_boot_report import quantiles
from runtime_report import score
from write_runtime import CASES, DDL, FIELDS, PINS, TAGS, schedule


def order():
    for phase in ("wall","probe","sync"):
        for op,mode in CASES:
            for i,tags in schedule(24):
                commands=(op,"checkpoint") if mode=="fresh" and phase=="wall" else (op,)
                for cmd in commands:
                    for tag in tags:
                        if tag!="stock" or phase!="probe":
                            yield phase,op,mode,str(i),cmd,tag


def parse(path):
    header,*rows,end=path.read_text().splitlines()
    name,profile,ddl,*pins=header.split()
    assert name=="WRITES" and tuple(pins)==PINS[profile] and ddl==DDL and end=="PASS "+profile
    data=defaultdict(list)
    for line,key in zip(rows,order(),strict=True):
        parts=line.split()
        assert tuple(parts[:6])==key
        phase,op,mode,index,cmd,tag=key
        i=int(index)
        start=33 if mode=="pinned" else 0
        count=2 if tag=="stock" else 3 if op=="one" else 4
        extra=int(op=="nearby" and tag!="stock")
        old,new,*values=map(int,parts[6:])
        prior=start if mode=="fresh" else start+i*count+extra*int(i>0)
        last=prior+count+extra*int(i==0)
        assert (old,new)==((last,0) if cmd=="checkpoint" else (prior,last))
        assert min(values)>=0
        if phase=="wall":
            assert len(values)==3 and min(values)>0
        elif phase=="sync":
            directory=int(i==0 if tag=="stock" else not old)
            assert len(values)==1+directory+int(old==0)
        else:
            assert len(values)==len(FIELDS)
            clear,lookup,scan,prefix,checksum,scans,sync,syncs=values
            assert (clear>0)==(old==0) and (lookup>0)==(old>0)
            assert syncs==(3 if old==0 else 1) and scans==(3 if old==0 else 2)
            assert scan>0 and sync>0 and prefix>=checksum>0
        data[phase,op,mode,cmd,tag].append(values)
    return profile,data


def pair(xs):
    return "/".join(f"{x/1e6:.3f}" for x in quantiles(xs))


def report(path):
    profile,data=parse(path)
    print(profile,"wall p50/p95 ms, CPU p50/p95 ms, max worker KiB, traced sync p50/p95 ms")
    passed=True
    for op,mode in CASES:
        for cmd in ([op,"checkpoint"] if mode=="fresh" else [op]):
            groups={}
            for tag in TAGS:
                wall,cpu,peak=zip(*data["wall",op,mode,cmd,tag])
                groups[tag]=[[x] for x in wall]
                sync="-" if cmd=="checkpoint" else pair(list(map(sum,data["sync",op,mode,cmd,tag])))
                print(op,mode,cmd,tag,pair(wall),pair(cpu),max(peak),sync)
            print("vs before:",score(groups,"before"),"vs stock:",score(groups,"stock"))
            passed &= score(groups,"stock")=="candidate"
        for tag in TAGS[1:]:
            rows=data["probe",op,mode,op,tag]
            print("phase medians µs",tag,*(key+"="+str(round(median(col)/1000,1))
                 for key,col in zip(FIELDS,zip(*rows),strict=True) if key not in ("scans","syncs")))
    return profile,passed


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    results=[report(Path(p)) for p in sys.argv[1:]]
    assert sorted(p for p,_ in results)==["fast","release"]
    if not all(ok for _,ok in results):
        print("OPEN · stock storage target")
        raise SystemExit(2)
