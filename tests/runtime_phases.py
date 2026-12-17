"""Storage-only attribution in separate, clock-instrumented direct release builds."""
from contextlib import ExitStack
from hashlib import sha256
import os
from pathlib import Path
import shutil
import sqlite3
from statistics import median
import sys
from tempfile import TemporaryDirectory

from dd_sidecars import fresh
from dd_open_stages import EXTRA, OPS, STEPS
from dd_short_wal import STOCK

ARMS=("before","candidate")
INSTRUMENTED=("b948fea3571f2224bfe2b58ce33bdb6bd194187cc701efcee6d2f8e715118e52",
              "e7b0d627f6981a907e383a835b7e95c051af7b43471c44891a8ca49518dfafd1")
FIELDS="total slots attach prepare open_other prefix schema transfer revision_walk rows guards rest".split()


def schedule():
    for i in range(12):
        for frames in (0,1,33)[::1 if i%2==0 else -1]:
            for tag in ARMS[::1 if i%4 in (0,3) else -1]:
                yield i,frames,tag


def measure(stock,before,candidate):
    import read_cost as io
    from dd_list_phases import sample
    assert os.environ["DD_LIST_PHASES"]=="open"
    assert sqlite3.sqlite_version=="3.46.1" and sha256(stock.read_bytes()).hexdigest()==io.STOCK==STOCK
    exes=dict(zip(ARMS,(before,candidate),strict=True))
    pins=tuple(sha256(exe.read_bytes()).hexdigest() for exe in exes.values())
    assert pins==INSTRUMENTED
    print("PHASE",STOCK,*pins)
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        files=io.prepare(root,stock,"list",100000)
        for trial,n,tag in schedule():
            with TemporaryDirectory() as folder, ExitStack() as stack:
                data=Path(folder)/"data"
                shutil.copytree(root/"data",data)
                for file in files:
                    stack.enter_context((io.pinned if n else fresh)(data/"state"/file,n))
                first,*warm=sample(exes[tag],data,trial,False,len(EXTRA))
                assert len(warm)==31 and first[0]==0
                assert all(not any(x[-len(EXTRA):]) for x in warm)
                print("PHASE",trial,n,tag,*first[1:],flush=True)
    print("PHASE complete")


def report(path):
    header,*rows,done=path.read_text().splitlines()
    mark,stock,before,candidate=header.split()
    assert mark=="PHASE" and stock==STOCK and done=="PHASE complete"
    assert (before,candidate)==INSTRUMENTED
    data={}
    for line,key in zip(rows,schedule(),strict=True):
        mark,i,n,tag,*values=line.split()
        assert mark=="PHASE" and key==(int(i),int(n),tag)
        nums=list(map(int,values))
        assert len(nums)==len(FIELDS)+len(EXTRA) and min(nums)>=0
        base=nums[:len(FIELDS)]
        assert base[0]==sum(base[1:])
        timers=dict(zip(EXTRA,nums[len(FIELDS):],strict=True))
        # Per-shard counts ordered as dd_open_stages.OPS + STEPS.
        expected=((3,0,2,0,0,0,1,3,0,0,0,0,0,0),(4,0,6,6,0,0,0,0,26,0,0,0,0,0)) if int(n) else (
            (9,1,9,2,3,0,3,5,0,1,1,1,0,0),(6,1,14,12,3,8,0,1,97,1,1,1,1,0))
        for stage,counts in zip(("prep","attach"),expected,strict=True):
            for name,count in zip(OPS+STEPS,counts,strict=True):
                assert timers[f"{stage}_{name}_calls"]==32*count
                assert (timers[f"{stage}_{name}_ns"]>0)==bool(count)
        nested=[timers["prep_"+k+"_ns"]+timers["attach_"+k+"_ns"] for k in ("sync","create")]
        data.setdefault((n,tag),[]).append(base+nested)
    print("frames arm",*FIELDS,"nested_sync","nested_create")
    for key,samples in data.items():
        print(*key,*(f"{median(col)/1e6:.3f}" for col in zip(*samples)))


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    if len(sys.argv)==2:
        report(Path(sys.argv[1]))
    elif len(sys.argv)==4:
        measure(*map(Path,sys.argv[1:]))
    else:
        raise SystemExit("expected a recording or stock and two release executables")
