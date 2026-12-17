"""Compare two release DD workers on identical ordinary and retained WALs."""
from contextlib import closing, ExitStack
from hashlib import sha256
import json
from math import ceil
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

from dd_grouped_kv import CMD, INVOICES, routed, batch, run, shard, STEP
from dd_scatter import TestScatter


def compare(base,keys,workers,retained,samples,record=None):
    case = TestScatter("test_populated")
    mode = "retained" if retained else "ordinary"
    with TemporaryDirectory() as tmp, ExitStack() as stack:
        files,conns,pins = [],[],[]
        for tag in ("previous","current","stock"):
            path = Path(tmp)/tag/base.name
            path.parent.mkdir()
            shutil.copyfile(base,path)
            files.append(path)
            db = stack.enter_context(closing(sqlite3.connect(path,isolation_level=None)))
            conns.append(db)
            if retained:
                pin = stack.enter_context(closing(sqlite3.connect(path)))
                pin.execute("BEGIN")
                assert pin.execute("SELECT version FROM state_floor").fetchone()==(1,)
                pins.append(pin)
            # Generate identical visible records. Only the location of
            # the 1,400 updated leaves differs at the first timed call.
            db.execute("BEGIN IMMEDIATE")
            db.execute("UPDATE worker_kv SET version=2 WHERE rowid<=1400")
            db.execute("UPDATE state_floor SET version=2")
            db.commit()
            if not retained:
                assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
        initial = [p.with_suffix(".db-wal").stat().st_size for p in files]
        assert len(set(initial))==1 and initial[0]==(32+1401*STEP if retained else 0)
        orders = ((0,1,2),(1,2,0),(2,0,1),(1,0,2),(0,2,1),(2,1,0))
        for op in ("update","insert"):
            times,counts,extents = [[],[],[]],[[],[],[]],[[],[],[]]
            for i in range(samples):
                key = keys[1000*i] if op=="update" else INVOICES[i]
                value = bytes([i+1])*(3072 if op=="update" else 64)
                data = batch(1,1,[(key,value,0,0)])
                answers = []
                for idx in orders[i%len(orders)]:
                    path,db = files[idx],conns[idx]
                    wal = path.with_suffix(".db-wal")
                    before = wal.stat().st_size
                    start = time.perf_counter_ns()
                    if idx==2:
                        reply = case.stock_batch(path,db,data,1)
                    else:
                        p = subprocess.run([workers[idx],*CMD[1:],"disposable-write",path.name,"raw"],
                                           input=data,cwd=path.parent,capture_output=True,env={},timeout=30)
                        if idx==0 and record is not None:
                            assert p.returncode==0,p
                            record(op,p.stderr)
                        else:
                            assert (p.returncode,p.stderr)==(0,b""),p
                        reply = p.stdout
                    times[idx].append(time.perf_counter_ns()-start)
                    frames,rem = divmod(wal.stat().st_size-(before or 32),STEP)
                    assert not rem and frames>=1
                    counts[idx].append(frames)
                    extents[idx].append(before)
                    row = db.execute("SELECT rowid,* FROM worker_kv WHERE worker='w' AND binding='b' AND key=?",
                                     (key,)).fetchone()
                    answers.append((reply,row,db.execute("SELECT version FROM state_floor").fetchone()))
                assert len(set(answers))==1
            assert counts[0]==counts[1] and extents[0]==extents[1]
            labels = ("previous","current","stock-transport") if record is None else ()
            for idx,name in enumerate(labels):
                seq = sorted(times[idx])
                print(json.dumps(dict(mode=mode,op=op,worker=name,frames=sum(counts[idx]),
                      first_wal_bytes=extents[idx][0],last_wal_bytes=extents[idx][-1],
                      p50_ms=seq[ceil(.50*samples)-1]/1e6,p95_ms=seq[ceil(.95*samples)-1]/1e6,
                      ns=times[idx])),flush=True)
            for pin in pins:
                assert pin.execute("SELECT version FROM state_floor").fetchone()==(1,)
            for db in conns[:2]:
                case.compare(db,conns[2])
        for pin in pins:
            pin.rollback()
        for db in conns:
            assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
            db.close()
        with closing(sqlite3.connect(files[2])) as ref:
            for path in files[:2]:
                with closing(sqlite3.connect(path)) as db:
                    case.compare(db,ref)


def make_base(root):
    run(root,"init","x")
    base = shard(root,"x")
    keys = routed("tenant/accounts",34000)
    with closing(sqlite3.connect(base)) as db, db:
        db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(3072),'text',0,1)",
                       ((k,) for k in keys))
        db.execute("UPDATE state_floor SET version=1")
    assert base.stat().st_size==141012992
    return base,keys


def main():
    assert __debug__ and sqlite3.sqlite_version=="3.46.1"
    workers = [Path(p).resolve() for p in sys.argv[1:3]]
    assert len(workers)==2 and len(sys.argv) in (3,4)
    samples = 31 if len(sys.argv)==3 else int(sys.argv[3])
    assert 1<=samples<=34
    print("release SHA256",*[sha256(p.read_bytes()).hexdigest() for p in workers],flush=True)
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        base,keys = make_base(root)
        for retained in (False,True):
            compare(base,keys,workers,retained,samples)
        print("PASS typed results, pinned readers, checkpoint, stock reopen and integrity")


if __name__=="__main__":
    main()
