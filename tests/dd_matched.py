"""Matched L80 HTTP requests and independent syscall counts on disposable data."""
from contextlib import closing, contextmanager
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


@contextmanager
def checkpointed(db,frames):
    # Publish exactly the same final floor as L80. Close SQLite before
    # launch. No reader or writer is kept alive to retain the WAL.
    assert frames==0
    wal = Path(str(db)+"-wal")
    with closing(sqlite3.connect(db,isolation_level=None)) as writer:
        assert writer.execute("PRAGMA journal_mode").fetchone()==("wal",)
        assert writer.execute("UPDATE state_floor SET version=34").rowcount==1
        assert writer.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
    assert not wal.exists() or wal.stat().st_size==0
    yield
    assert not wal.exists() or wal.stat().st_size==0
    with closing(sqlite3.connect(db)) as reader:
        assert reader.execute("SELECT version FROM state_floor").fetchall()==[(34,)]
        assert reader.execute("PRAGMA integrity_check").fetchall()==[("ok",)]


class SampleClock:
    """Retain the exact monotonic timestamps consumed by L80."""
    def __init__(self,clock):
        self.clock = clock
        self.ticks = []

    def __getattr__(self,name):
        return getattr(self.clock,name)

    def perf_counter_ns(self):
        now = self.clock.perf_counter_ns()
        self.ticks.append(now)
        return now


def measure(args,scoped):
    sample = SampleClock(io.time)
    io.time = sample
    try:
        status,latency,cold = io.run(*args,None,31,scoped)
    finally:
        io.time = sample.clock
    assert status==200 and len(sample.ticks)==64
    raw = [end-start for start,end in zip(sample.ticks[::2],sample.ticks[1::2])]
    assert all(v>0 for v in raw)
    assert cold==round(raw[0]/1e6,3)
    assert latency==[round(sorted(raw[1:])[i]/1e6,3) for i in (15,29)]
    return cold,latency,raw


def compare(stock,baseline,candidate):
    if not __debug__ or sqlite3.sqlite_version!="3.46.1":
        raise SystemExit("Assertions and pinned stock SQLite 3.46.1 required")
    assert sha256(stock.read_bytes()).hexdigest()==io.STOCK
    for tag,exe in (("stock",stock),("baseline",baseline),("candidate",candidate)):
        print("Matched binary",tag,sha256(exe.read_bytes()).hexdigest(),flush=True)
    pinned = io.pinned
    for mode,size in (("list",100000),("default",1000),("point",1000)):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = io.prepare(root,stock,mode,size)
            for frames in ((33,1,0) if mode=="list" else (1,33)):
                io.pinned = pinned if frames else checkpointed
                group = [("stock",stock,False)]
                for scoped in ((False,True) if mode=="list" and frames else (False,)):
                    group.extend([("baseline",baseline,scoped),("candidate",candidate,scoped)])
                # Repeat in reverse order to expose shared-machine variance.
                repeats = 2 if mode=="list" and frames==33 else 1
                for trial,order in enumerate((group,group[::-1])*repeats):
                    for tag,exe,scoped in order:
                        args = (root,exe,tag=="stock",mode,size,files,frames)
                        cold,latency,raw = measure(args,scoped)
                        print("SAMPLES_NS",trial,mode,frames,tag,"scope" if scoped else "ordinary",
                              *raw,flush=True)
                        print("MATCH",trial,mode,frames,tag,"scope" if scoped else "ordinary",
                              cold,*latency,flush=True)
                for tag,exe,scoped in group:
                    args = (root,exe,tag=="stock",mode,size,files,frames)
                    status,counts,initial = trace_reads(*args,scoped=scoped)
                    assert status==200
                    if tag!="stock":
                        statements = 42 if mode=="list" else 1
                        scans = 32 if scoped else statements
                        expected = scans if frames==33 else 0
                        assert counts[1]==4*4096*dict(list=224,default=61,point=7)[mode],counts
                        assert counts[4:]==[4*expected,4*expected*131072],counts
                        assert counts[3]+counts[5]==4*(32*statements+scans*4120*frames if frames else 0),counts
                    print("IO",mode,frames,tag,"scope" if scoped else "ordinary",
                          "per request",*[v/4 for v in counts],"first",*initial,flush=True)
                io.pinned = pinned


if __name__=="__main__":
    compare(*map(Path,sys.argv[1:]))
