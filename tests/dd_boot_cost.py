"""Matched cold DD requests. CPU and memory run separately from primary wall samples."""
from hashlib import sha256
from dd_boot_report import orders
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory

import dd_list_tasks as tasks
import dd_matched as matched
import read_cost as io


def footprint(pid):
    total=[0,0,0]
    group=tasks.group(pid)
    for process in group:
        stats={}
        for line in Path("/proc",str(process),"smaps_rollup").read_text().splitlines()[1:]:
            key,value,unit=line.split()
            assert unit=="kB"
            stats[key[:-1]]=int(value)
        total[0]+=stats["Rss"]
        total[1]+=stats["Pss"]
        total[2]+=stats["Private_Clean"]+stats["Private_Dirty"]
    assert tasks.group(pid)==group and min(total)>0
    return [len(group),*total]


def compare(stock,baseline,candidate,identity=None,*,label="unit"):
    if not __debug__ or sqlite3.sqlite_version!="3.46.1":
        raise SystemExit("Require assertions and SQLite 3.46.1")
    cases=[("stock",stock),("baseline",baseline),(label,candidate)]
    if identity:
        cases.append(("identity",identity))
    tags=tuple(dict(cases))
    hashes=[sha256(exe.read_bytes()).hexdigest() for _,exe in cases]
    assert hashes[0]==io.STOCK and len(set(hashes))==len(cases)
    for (tag,_),digest in zip(cases,hashes):
        print("BOOT binary",tag,digest,flush=True)
    pinned=io.pinned
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        files=io.prepare(root,stock,"list",100000)
        # Balance first/middle/last positions. A new process, data copy
        # and reader set for every trial, including the two diagnostics.
        for phase in ("wall","cpu","io"):
            for frames in (33,1,0):
                io.pinned=pinned if frames else matched.checkpointed
                runs=orders(tags,frames,phase) if phase!="io" else [tags]
                for trial,order in enumerate(runs):
                    for tag in order:
                        exe=dict(cases)[tag]
                        args=(root,exe,tag=="stock","list",100000,files,frames)
                        if phase=="wall":
                            _,_,raw=matched.measure(args,False)
                            print("BOOT wall",frames,trial,tag,*raw,flush=True)
                        elif phase=="cpu":
                            def memory(pid,when):
                                print("BOOT memory",frames,trial,tag,when,*footprint(pid),flush=True)
                            rows=tasks.profile(root,exe,tag,files,trial,frames,memory)
                            for i,row in enumerate(rows):
                                assert row[-2:]==(0,0)
                                print("BOOT cpu",frames,trial,tag,i,*row,flush=True)
                        else:
                            status,warm,first=matched.trace_reads(*args,scoped=False)
                            assert status==200
                            print("BOOT io",frames,trial,tag,*first,*warm,flush=True)
                io.pinned=pinned


if __name__=="__main__":
    if sys.argv[1:2] in (["--open"],["--lookup"]):
        if len(sys.argv)!=5:
            raise SystemExit("Comparison requires stock, baseline and candidate")
        compare(*map(Path,sys.argv[2:]),label=sys.argv[1][2:])
    else:
        compare(*map(Path,sys.argv[1:]))
