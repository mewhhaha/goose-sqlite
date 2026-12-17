"""Alternate prior and current release DD workers on fresh stock copies."""
from dd_grouped_kv import TestGroupedKV, CMD, updates, dense, apply, batch, invoices, snapshot
from contextlib import closing
from hashlib import sha256
from math import ceil
from pathlib import Path
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import time
import sys

assert __debug__ and sqlite3.sqlite_version=="3.46.1"
prior,current = [Path(name).resolve() for name in sys.argv[1:]]
case=TestGroupedKV("test_split")
case.setUp()
try:
    base = case.path.read_bytes()
    print("bytes",len(base),"sha256",*[sha256(p.read_bytes()).hexdigest() for p in (prior,current)],flush=True)
    for name,ops in (("single-update",None),
                     ("single-insert",invoices(1)),("split",invoices(96)),
                     ("dense",dense()),("nearby",updates(62,1)),("dispersed",updates(62))):
        if name=="single-update":
            ops=[(case.db.execute("SELECT key FROM worker_kv WHERE rowid=321").fetchone()[0],b"a"*900,0,0)]
        n=len(ops)
        payload=batch(2,n,ops)
        with closing(sqlite3.connect(":memory:",isolation_level=None)) as ref:
            case.db.backup(ref)
            expected = apply(ref,2,n,ops)
            rows = snapshot(ref)
        bins=[prior,current] if n==1 else [current]
        times = {p:[] for p in bins}
        frames = set()
        for trial in range(31):
            for exe in (bins if trial%2==0 else bins[::-1]):
                with TemporaryDirectory() as tmp:
                    path=Path(tmp)/case.path.name
                    path.write_bytes(base)
                    with closing(sqlite3.connect(path)) as db:
                        assert db.execute("SELECT version FROM state_floor").fetchone()==(1,)
                        then=time.perf_counter_ns()
                        p=subprocess.run([exe,*CMD[1:],"disposable-write",path.name,"raw"],input=payload,
                            cwd=tmp,env={},capture_output=True,timeout=10)
                        delta=time.perf_counter_ns()-then
                        assert (p.returncode,p.stdout,p.stderr)==(0,expected,b""),p
                        times[exe].append(delta)
                        case.verify(db,rows)
                        frames.add((path.with_suffix(".db-wal").stat().st_size-32)//4120)
        assert len(frames)==1
        for exe in bins:
            seq=sorted(times[exe])
            print(name,"prior" if exe==prior else "current","frames",next(iter(frames)),
                  "p50/p95 ms",*[round(seq[ceil(len(seq)*k)-1]/1e6,3) for k in (.5,.95)],"ns",times[exe],flush=True)
finally:
    case.doCleanups()
