"""Independent stock observation of real suspended native Scriptw puts."""
from contextlib import closing
import os
from pathlib import Path
import re
import select
import signal
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory

import test_event as ev
from dd_oracle import STRACE


def snapshot(db):
    return db.execute("""SELECT state_floor.version,worker_kv.version,value
                         FROM state_floor,worker_kv WHERE worker='fixture' AND binding='KV'
                         AND key='hello' AND deleted=0""").fetchall()


def expect(p,line):
    if not select.select([p.stdout],[],[],15)[0]:
        raise TimeoutError(line)
    actual = p.stdout.readline()
    if actual!=line+b"\n":
        if p.poll() is None:
            os.killpg(p.pid,signal.SIGKILL)
        raise AssertionError((line,actual,p.communicate(timeout=5)))


def verify(elf,src,mode):
    storage = (src/"dd_storage.goose").read_text()
    with TemporaryDirectory() as raw:
        path = Path(raw)/"shard.db"
        with closing(sqlite3.connect(path,isolation_level=None)) as db:
            assert db.execute("PRAGMA journal_mode=WAL").fetchone()==("wal",)
            for table in ("state_floor","worker_kv","memory_state","memory_meta","memory_commands","memory_outbox"):
                create, = re.findall('"('+"CREATE TABLE IF NOT EXISTS "+table+' [^"]+)"',storage)
                db.execute(create)
            db.execute("INSERT INTO state_floor VALUES (1,100)")
            db.execute("INSERT INTO worker_kv VALUES ('fixture','KV','hello',?,'text',0,100)",(b"previous",))
            before = [(100,100,b"previous")]
            after = [(101,101,b"stored")]
            assert snapshot(db)==before
            trace = Path(raw)/"calls"
            prefix = [STRACE,"-qq","-o",trace,"-e","trace=fsync","-e","inject=fsync:error=EIO:when=1"] if mode=="sync" else []
            with ev.adopt_orphans(), subprocess.Popen([*prefix,elf,"--allow-files",".","--",mode],
                    cwd=raw,env={},start_new_session=True,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,bufsize=0) as child:
                try:
                    expect(child,b"retired")
                    expect(child,b"claimed")
                    db.execute("BEGIN")
                    assert snapshot(db)==before
                    child.stdin.write(b"commit\n")
                    if mode=="drain":
                        expect(child,b"staged")
                        assert snapshot(db)==before
                        with closing(sqlite3.connect(path,timeout=0)) as competitor:
                            try:
                                competitor.execute("BEGIN IMMEDIATE")
                            except sqlite3.OperationalError as error:
                                assert error.sqlite_errorcode==sqlite3.SQLITE_BUSY,error
                            else:
                                raise AssertionError("writer lost its lock")
                        assert child.communicate(input=b"cancel\n",timeout=10)==(b"drained\n",b"")
                        assert child.returncode==0
                    elif mode=="sync":
                        expect(child,b"uncertain")
                        assert child.communicate(timeout=10)==(b"",b"")
                        assert child.returncode==0 and "INJECTED" in trace.read_text()
                    else:
                        expect(child,b"committed")
                        if mode=="cut":
                            os.killpg(child.pid,signal.SIGKILL)
                            assert child.communicate(timeout=5)==(b"",b"")
                            assert child.returncode==-9
                        else:
                            assert child.communicate(input=b"deliver\n",timeout=10)==(b"acknowledged\n",b"")
                            assert child.returncode==0
                    assert snapshot(db)==before
                    db.execute("COMMIT")
                finally:
                    joined = ev.drain_group(child)
            assert joined==(1 if mode=="cut" else 0),joined
            assert snapshot(db)==(before if mode=="sync" else after)
            twin = Path(raw)/"reopen.db"
            for suffix in ("","-wal"):
                Path(str(twin)+suffix).write_bytes(Path(str(path)+suffix).read_bytes())
            with closing(sqlite3.connect(twin)) as cold:
                assert snapshot(cold)==after
                assert cold.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
            if mode=="sync":
                # A complete unpublished suffix is eligible for cold recovery.
                # Reconcile on the sibling before permitting any further write.
                print("PASS suspended DD native sync uncertainty",flush=True)
                return
            assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
        with closing(sqlite3.connect(path)) as reopened:
            assert snapshot(reopened)==after
            assert reopened.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
    print("PASS suspended DD native",mode,flush=True)


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=3:
        raise SystemExit("requires registered probe and staged DD")
    for case in ("handoff","cut","drain","sync"):
        verify(Path(sys.argv[1])/"probe.elf",Path(sys.argv[2]),case)
