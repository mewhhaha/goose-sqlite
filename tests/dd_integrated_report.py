"""Fail closed on partial, out-of-order, unqualified or mismatched integrated runs."""
from collections import defaultdict
from math import ceil
from pathlib import Path
from statistics import median
import sys

from dd_integrated import DD,MANIFEST,CURRENT,ARMS,CASES,N,schedule

# The native host embeds the absolute path to dd-guest.so. The replay
# runner checks its own digest against its local build for this reason.
NATIVE="97bd9d17b44c2dd61b2faa5263cf1cf9e472e1667438677ff19cc5f3d5d4fa3c"
OWNERS={
    "release":["ebf67854e4c45652240375aa0649e8faf5ff86be1740840733e5028c76b18816",
               "06c628af1dcb5f0c769b6c02766fd523049129c7cd0fdd94acf9b3048c9808f2"],
    "fast":["3f9ad3d09bc79a3a19a96b8c44d7ddfda6a584f235071604e58d8cb9f6107024",
            "6b13343a16397bdf887b7ce917ae6aa0c180555bf3e639aaa69f40772d71c647"]}
LIB="317d80bf5d592f98a71e14d2330591d6a339f631f37c5977835af748a1f26715"
GUEST="6d5a8d2ea30ae78ed2d69533bcfc4ffa5240aeb07223dd22fb5b393b440a7a53"


def order():
    for phase,count in (("wall",24),("cpu",12)):
        for i,tags in schedule(count):
            for tag in tags:
                for case in CASES:
                    yield phase,str(i),tag,case


def parse(path,native=NATIVE):
    head,*rows,done=path.read_text().splitlines()
    profile=head.split()[2]
    assert head.split()==["DD",DD,profile,MANIFEST["sqlite"],CURRENT,LIB,GUEST,native,*OWNERS[profile]]
    assert done=="PASS "+profile
    for arm in ARMS:
        for case in ("first","reopen"):
            row=rows.pop(0).split()
            assert row[:3]==["sync",arm,case]
            fresh=case=="first"
            counts=[3,8] if fresh else [2,3]
            if arm!="native": counts[1]+=3 if fresh else 1
            assert list(map(int,row[3:]))==counts+[1,1]*(N-1)
    groups=defaultdict(lambda:defaultdict(list))
    for line,key in zip(rows,order(),strict=True):
        parts=line.split()
        assert tuple(parts[:4])==key
        phase,_,tag,case=key
        ready,other,first,*warm=map(int,parts[4:])
        assert min(ready,other,first,*warm)>0
        assert len(warm)==(N-1 if case in ("first","reopen") else 0)
        if phase=="wall":
            assert other>=ready+first
            groups[phase,case,"launch"][tag].append([other])
        else:
            assert other==1 if tag=="native" else other>1
        groups[phase,case,"ready"][tag].append([ready])
        groups[phase,case,"request"][tag].append([first])
        if warm: groups[phase,case,"later"][tag].append(warm)
    account=path.with_name(profile+"-account.dat")
    header,*totals,complete=account.read_text().splitlines()
    assert header==head and complete==done
    cases=((str(i),arm,case) for i,tags in schedule(12) for arm in tags for case in CASES)
    for line,(i,tag,case) in zip(totals,cases,strict=True):
        parts=line.split()
        assert parts[:4]==["account",i,tag,case]
        live,waited,count=map(int,parts[4:])
        assert live>0 and waited>=0
        assert count==1 if tag=="native" else count>1
        groups["account",case,"ready"][tag].append([live+waited])
        groups["account",case,"reaped"][tag].append([waited])
    return profile,groups


def pair(samples):
    rows=sorted(sum(samples,[]))
    return median(rows),rows[ceil(.95*len(rows))-1]


def better(a,b):
    assert len(a)==len(b)==24
    return all(pair(a[i:i+12])[0]<=.95*pair(b[i:i+12])[0] for i in (0,12)) and pair(a)[1]<=pair(b)[1]


def winner(g,a,b):
    return a if better(g[a],g[b]) else b if better(g[b],g[a]) else "open"


def report(profile,groups):
    met=True
    for (phase,case,metric),g in groups.items():
        cells=["/".join(f"{x/1e6:.3f}" for x in pair(g[arm])) for arm in ARMS]
        if phase=="wall":
            results=[winner(g,"manifest","native"),winner(g,"current","native"),winner(g,"current","manifest")]
            met &= results[:2]==["manifest","current"]
        else:
            results=[]
        print(" | ".join([profile,phase,case,metric,*cells,*results]))
    return met


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    args=sys.argv[1:]
    if args[:1]==["--local-native"]:
        from dd_integrated import digest
        pin=digest(Path(args[1]))
        args=args[2:]
    else: pin=NATIVE
    recordings=[parse(Path(p),pin) for p in args]
    assert sorted(profile for profile,_ in recordings)==["fast","release"]
    if not all([report(*item) for item in recordings]):
        print("OPEN · integrated runtime target")
        raise SystemExit(2)
