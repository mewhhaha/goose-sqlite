"""Registered WAL worker vs DD's stock SQL group, including failed delivery."""
from contextlib import closing
from pathlib import Path
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

import dd_oracle as oracle
from dd_dispatch import expect, kill_worker, children
import test_event as ev
from wal_append import raw


def snapshot(db,start):
    assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
    rows = {t:db.execute(f"SELECT rowid,* FROM {t} ORDER BY rowid").fetchall() for t in oracle.TABLES}
    for i,effect in enumerate(rows["memory_outbox"]):
        if i>=2:
            assert type(effect[-1]) is int and start<=effect[-1]<=time.time_ns()//1_000_000
            rows["memory_outbox"][i] = effect[:-1]
    return rows


def exchange(elf,path,mode,db,before,after,start,cut=None):
    with ev.adopt_orphans(), subprocess.Popen([elf,"--allow-files",".","--","mutate",mode],
            cwd=path.parent,env={},start_new_session=True,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,bufsize=0) as p:
        try:
            db.execute("BEGIN")
            assert snapshot(db,start)==before
            for barrier in (["writing","published"] if mode=="replay-group" else
                            ["writing","frame","synced","published"]):
                expect(p,barrier.encode())
                assert len(children(p))==4
                assert snapshot(db,start)==before
                with closing(sqlite3.connect(path,timeout=0)) as other:
                    assert snapshot(other,start)==(after if barrier=="published" else before)
                    if barrier!="published":
                        try:
                            other.execute("BEGIN IMMEDIATE")
                        except sqlite3.OperationalError as exc:
                            assert exc.sqlite_errorcode==sqlite3.SQLITE_BUSY
                        else:
                            raise AssertionError("expected exclusive WAL writer")
                if cut=="abort":
                    assert barrier=="writing"
                    out,err = p.communicate(input=b"abort\n",timeout=10)
                    assert (p.returncode,out,err)==(0,b"rejected\n",b"")
                    break
                if cut==barrier:
                    kill_worker(p,path,elf)
                    break
                p.stdin.write(b"go\n")
            else:
                out,err = p.communicate(timeout=10)
                assert (p.returncode,err)==(0,b""),(p.returncode,out,err)
                assert len(out.splitlines())==1
                expected = oracle.REPLAY if mode=="replay-group" else oracle.GROUP
                if mode=="cancel":
                    expected = (7,3,oracle.replies(None,b'{"replay":"saved"}',b'{}'))
                assert oracle.group_result(out)==expected,out
        finally:
            reaped = ev.drain_group(p)
        assert reaped==0
        db.execute("COMMIT")


def inspect(elf,path,expected):
    wal = path.with_suffix(".db-wal")
    prior = (raw(path),raw(wal))
    p = subprocess.run([elf,"--allow-files",".","--","mutate","inspect"],cwd=path.parent,
                       capture_output=True,env={},timeout=5)
    assert (p.returncode,p.stdout,p.stderr)==(0,expected+b"\n",b""),(p,expected)
    assert prior==(raw(path),raw(wal))


def check(elf,mode,cut):
    ref = oracle.StockContract()
    try:
        ref.setUp()
        start = time.time_ns()//1_000_000
        assert ref.shard==12
        before = snapshot(ref.db,start)
        for conn in ref.handles.values():
            conn.close()
        ref.handles.clear()
        with TemporaryDirectory() as tmp:
            path = Path(tmp)/ref.path.name
            path.write_bytes(raw(ref.path))
            ref.run_consumer("group")
            assert ref.group==oracle.GROUP
            after = snapshot(ref.db,start)
            assert len(after["memory_outbox"])==6 and len(after["memory_commands"])==4
            wal = path.with_suffix(".db-wal")
            with closing(sqlite3.connect(path,isolation_level=None)) as db:
                assert db.execute("PRAGMA journal_mode").fetchone()==("wal",)
                # Ensure an active generation with the same logical state.
                db.executescript("BEGIN; UPDATE state_floor SET version=3; UPDATE state_floor SET version=4; COMMIT;")
                prior = raw(wal)
                exchange(elf,path,mode,db,before,after,start,cut)
                if cut in ("abort","writing"):
                    assert raw(wal)==prior
                live = after if cut in (None,"published") else before
                assert snapshot(db,start)==live
                visible = b"published" if live==after else b"prior"
                inspect(elf,path,b"unavailable" if cut in ("frame","synced") else visible)
                cold = path.with_name("cold.db")
                cold.write_bytes(raw(path))
                cold.with_suffix(".db-wal").write_bytes(raw(wal))
                # Independent first owners from identical bytes, no shared index.
                fresh = path.parent/"restart"/path.name
                fresh.parent.mkdir()
                fresh.write_bytes(raw(cold))
                fresh.with_suffix(".db-wal").write_bytes(raw(wal))
                inspect(elf,fresh,b"unavailable" if cut=="frame" else
                        b"prior" if cut in ("abort","writing") else b"published")
                with closing(sqlite3.connect(cold)) as recovered:
                    durable = before if cut in ("abort","writing","frame") else after
                    assert snapshot(recovered,start)==durable
                if live==after:
                    committed = raw(wal)
                    exchange(elf,path,"replay-group",db,after,after,start)
                    assert raw(wal)==committed and snapshot(db,start)==after
                    assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
            with closing(sqlite3.connect(path)) as reopened:
                assert snapshot(reopened,start)==live
    finally:
        ref.doCleanups()
    print("PASS Memory dispatcher",mode,cut or "complete",flush=True)


if __name__=="__main__":
    if len(sys.argv)!=2 or not __debug__:
        raise SystemExit("requires registered probe and assertions")
    for mode,cut in (("group",None),("cancel",None),("cancel","abort"),("cancel","writing"),("cancel","frame"),
                     ("cancel","synced"),("cancel","published")):
        check(Path(sys.argv[1]),mode,cut)
    import os
    if os.environ.get("DD_SOCKET_TEST") == "0":
        print("SKIP compiled Scriptw Memory HTTP callbacks without the codec owner")
    else:
        import dd_callbacks
        dd_callbacks.run(Path(sys.argv[1]),snapshot)
