"""Matched L80 HTTP requests and independent syscall counts on disposable data."""
from hashlib import sha256
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory

import read_cost as io


def trace_reads(*args,scoped):
    # Keep Linux's four pread counters. Track successful read-only WAL
    # mappings separately. These are logical ranges, not device traffic.
    old = io.io_counts
    def transfers(trace,before):
        result = old(trace,before)
        lengths = []
        for log,end in io.offsets(trace).items():
            for line in log.read_bytes()[before.get(log,0):end].splitlines():
                if (line.startswith(b"mmap(") and b"/state/shard-" in line and b".db-wal>" in line
                        and b" = -" not in line):
                    assert b"PROT_READ, MAP_SHARED," in line and b", 0x1000)" in line,line
                    lengths.append(int(line.split(b", ")[1]))
        return [*result,len(lengths),sum(lengths)]
    io.io_counts = transfers
    try:
        return io.run(*args,True,4,scoped)
    finally:
        io.io_counts = old


def compare(stock,baseline,candidate):
    if not __debug__ or sqlite3.sqlite_version!="3.46.1":
        raise SystemExit("Assertions and pinned stock SQLite 3.46.1 required")
    assert sha256(stock.read_bytes()).hexdigest()==io.STOCK
    for tag,exe in (("stock",stock),("baseline",baseline),("candidate",candidate)):
        print("Matched binary",tag,sha256(exe.read_bytes()).hexdigest(),flush=True)
    for mode,size in (("list",100000),("default",1000),("point",1000)):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = io.prepare(root,stock,mode,size)
            for frames in (1,33):
                group = [("stock",stock,False)]
                for scoped in ((False,True) if mode=="list" else (False,)):
                    group.extend([("baseline",baseline,scoped),("candidate",candidate,scoped)])
                # Repeat in reverse order to expose shared-machine variance.
                for trial,order in enumerate((group,group[::-1])):
                    for tag,exe,scoped in order:
                        args = (root,exe,tag=="stock",mode,size,files,frames)
                        status,latency,cold = io.run(*args,None,31,scoped)
                        assert status==200
                        print("MATCH",trial,mode,frames,tag,"scope" if scoped else "ordinary",
                              cold,*latency,flush=True)
                for tag,exe,scoped in group:
                    args = (root,exe,tag=="stock",mode,size,files,frames)
                    status,counts,initial = trace_reads(*args,scoped=scoped)
                    assert status==200
                    if tag!="stock":
                        statements = 42 if mode=="list" else 1
                        scans = 32 if scoped else statements
                        expected = scans if frames==33 and tag=="candidate" else 0
                        assert counts[1]==4*4096*dict(list=224,default=61,point=7)[mode],counts
                        assert counts[4:]==[4*expected,4*expected*131072],counts
                        assert counts[3]+counts[5]==4*(32*statements+scans*4120*frames),counts
                    print("IO",mode,frames,tag,"scope" if scoped else "ordinary",
                          "per request",*[v/4 for v in counts],"first",*initial,flush=True)


if __name__=="__main__":
    compare(*map(Path,sys.argv[1:]))
