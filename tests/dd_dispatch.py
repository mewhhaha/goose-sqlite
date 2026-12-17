"""The registered owner and DD's four real SQL workers. Disposable fixtures only."""
from contextlib import ExitStack, closing
import os
from pathlib import Path
import re
import signal
import time
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory

from dd_lanes import expect, snapshot
import test_event as ev
import test_dd


def children(process):
    return list(map(int,test_dd.children(process)))


def owners(process,path):
    found = []
    for pid in children(process):
        for descriptor in Path(f"/proc/{pid}/fd").iterdir():
            try:
                if descriptor.readlink()==path:
                    found.append(pid)
                    break
            except FileNotFoundError:
                continue
    return found


def kill_worker(process,path,elf):
    pid, = owners(process,path)
    pids = children(process)
    fd = os.pidfd_open(pid)
    try:
        assert os.path.samefile(f"/proc/{pid}/exe",elf) and pid in children(process)
        signal.pidfd_send_signal(fd,signal.SIGKILL)
    finally:
        os.close(fd)
    # Leave stdin open. Only the real PID exit can break the idle wait.
    process.wait(timeout=4)
    assert not any(Path(f"/proc/{child}").exists() for child in pids)
    out,err = process.communicate(timeout=2)
    assert (process.returncode,out,err)==(1,b"",b"Host: host failure\n"),(process.returncode,out,err)


def fixture(stack,root,src):
    text = (src/"dd_storage.goose").read_text()
    paths = [root/f"shard-0{i}.db" for i in range(4)]
    for i,path in enumerate(paths):
        db = stack.enter_context(closing(sqlite3.connect(path,isolation_level=None,timeout=0)))
        assert db.execute("PRAGMA journal_mode=WAL").fetchone()==("wal",)
        for table in ("state_floor","worker_kv","memory_state","memory_meta","memory_commands","memory_outbox"):
            create, = re.findall('"('+"CREATE TABLE IF NOT EXISTS "+table+' [^"]+)"',text)
            db.execute(create)
        db.execute("INSERT INTO state_floor VALUES(1,?)",(100+i,))
        if i==0:
            primary = db
            db.execute("INSERT INTO worker_kv VALUES ('fixture','KV','hello',?,'text',0,100)",(b"previous",))
            db.execute("INSERT INTO memory_meta VALUES ('fixture','M','21',91,1)")
            db.execute("INSERT INTO memory_state VALUES ('fixture','M','21','item',?,'v1',0,91)",(b'"memory"',))
    return paths,primary


def restart(elf,root,reply):
    with ev.adopt_orphans(), subprocess.Popen([elf,"--allow-files",".","--","pool","restart"],cwd=root,
            env={},start_new_session=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as fresh:
        try:
            out,err = fresh.communicate(timeout=20)
            assert (fresh.returncode,out,err)==(0,reply,b""),(fresh.returncode,out,err)
        finally:
            reaped = ev.drain_group(fresh)
    assert reaped==0


def check(elf,src,root,mode):
    old = [(100,100,b"previous")]
    new = [(102,102,b"last")]
    schedule = "normal" if mode.startswith("lost") else mode
    expected = old if mode in ("rollback","lost") else new
    with ExitStack() as stack:
        paths,db = fixture(stack,root,src)
        path = paths[0]
        with ev.adopt_orphans(), subprocess.Popen([elf,"--allow-files",".","--","pool",schedule],cwd=root,
                env={},start_new_session=True,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,bufsize=0) as p:
            try:
                expect(p,b"parallel")
                assert len(children(p))==5
                workers = [owners(p,f) for f in paths]
                assert all(len(ids)==1 for ids in workers) and len({ids[0] for ids in workers})==4,workers
                db.execute("BEGIN")
                assert snapshot(db)==old
                p.stdin.write(b"go\n")
                expect(p,b"writing")
                # At least three idle health checks with a live worker.
                time.sleep(0.12)
                assert p.poll() is None and len(children(p))==5
                with closing(sqlite3.connect(path,timeout=0)) as other:
                    try:
                        other.execute("BEGIN IMMEDIATE")
                    except sqlite3.OperationalError as exc:
                        assert exc.sqlite_errorcode==sqlite3.SQLITE_BUSY
                    else:
                        raise AssertionError("expected a live writer")
                if mode=="lost":
                    kill_worker(p,path,elf)
                else:
                    p.stdin.write(b"go\n")
                    if mode!="rollback":
                        expect(p,b"published")
                        assert snapshot(db)==old
                        with closing(sqlite3.connect(path)) as fresh:
                            assert snapshot(fresh)==new
                    if mode=="lost-after":
                        kill_worker(p,path,elf)
                    else:
                        if mode!="rollback":
                            p.stdin.write(b"go\n")
                        expect(p,b"point")
                        assert snapshot(db)==old
                        out,err = p.communicate(input=b"go\n",timeout=10)
                        assert (p.returncode,out,err)==(0,b"joined\n",b""),(p.returncode,out,err)
            finally:
                joined = ev.drain_group(p)
        assert joined==0
        db.execute("COMMIT")
        assert snapshot(db)==expected
        assert db.execute("SELECT value,version FROM memory_state").fetchall()==[(b'"memory"',91)]
        cold = root/"cold.db"
        for suffix in ("","-wal"):
            Path(str(cold)+suffix).write_bytes(Path(str(path)+suffix).read_bytes())
        with closing(sqlite3.connect(cold)) as copy:
            assert snapshot(copy)==expected
            assert copy.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
        restart(elf,root,str(expected[0][0]).encode()+b"\n"+expected[0][2]+b"\n")
        assert snapshot(db)==expected
        if mode=="lost-after":
            # Matching bytes alone or a matching floor alone cannot
            # attribute an uncertain commit after another stock writer.
            for sql in ("UPDATE worker_kv SET value=X'4142'",
                        "UPDATE worker_kv SET value=X'6c617374',version=101",
                        "UPDATE worker_kv SET version=102, encoding='binary'",
                        "UPDATE worker_kv SET encoding='text'"):
                db.execute(sql)
                if "encoding='text'" in sql:
                    db.execute("UPDATE state_floor SET version=103")
                before = (snapshot(db),path.with_name(path.name+"-wal").read_bytes())
                restart(elf,root,b"diverged\n")
                assert before == (snapshot(db),path.with_name(path.name+"-wal").read_bytes())
            expected = [(103,102,b"last")]
        assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
    for i,path in enumerate(paths):
        with closing(sqlite3.connect(path)) as reopened:
            assert reopened.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
            if i==0:
                assert snapshot(reopened)==expected
            else:
                assert reopened.execute("SELECT version FROM state_floor").fetchall()==[(100+i,)]
    print("PASS four-worker DD",mode,flush=True)


if __name__=="__main__":
    if len(sys.argv)!=3 or not __debug__:
        raise SystemExit("requires registered probe and staged DD")
    for scenario in ("normal","rollback","cancel","lost","lost-after"):
        with TemporaryDirectory() as directory:
            check(Path(sys.argv[1])/"probe.elf",Path(sys.argv[2]),Path(directory),scenario)
