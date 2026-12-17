"""Compare DD's original memo sampling path with a persistent stock observer."""
from contextlib import contextmanager
from pathlib import Path
import random
import select
import sqlite3
import subprocess

import dd_sql
from wal_append import Fixture, raw, state


class Observed(Fixture):
    ready = dd_sql.TestOwner.ready
    hold = dd_sql.TestOwner.hold

    def setUp(self):
        super().setUp()
        self.stock = self.connect_observer()

    def connect_observer(self):
        db = sqlite3.connect(self.path.as_uri()+"?mode=ro",uri=True,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        return db

    def version(self):
        return self.stock.execute("PRAGMA data_version").fetchone()[0]

    @contextmanager
    def actor(self,*prefix):
        cmd = [*prefix,*dd_sql.CMD,"disposable-observe",self.path.name]
        with subprocess.Popen(cmd,cwd=self.path.parent,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as p:
            def step(command,expected=0):
                p.stdin.write(command.encode()+b"\n")
                p.stdin.flush()
                self.assertTrue(select.select([p.stdout],[],[],10)[0],command)
                line = p.stdout.readline()
                if not line:
                    self.fail((command,p.communicate(timeout=5)))
                self.assertEqual(int(line),expected,command)

            try:
                yield step,p
                self.assertEqual(p.communicate(timeout=10),(b"",b""))
                self.assertEqual(p.returncode,0)
            finally:
                if p.poll() is None:
                    p.kill()

    def live_files(self,p):
        files = [f.readlink() for f in Path(f"/proc/{p.pid}/fd").iterdir()]
        return sorted(f for f in files if f in [self.path,self.shm,self.wal])


class TestObserver(Observed):
    def test_persistent(self):
        with self.actor() as (step,p):
            step("direct",-1)
            single = sorted([self.path,self.shm,self.wal])
            self.assertEqual(self.live_files(p),single)
            initial = self.version()
            step("grant",initial)
            for _ in range(100):
                step("sample",initial)
                step("token",initial)
            self.assertEqual(self.live_files(p),sorted(single*2))
            self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
            step("close")
            step("token",-1)
            step("sample",-1)
            self.assertFalse(self.live_files(p))
            self.assertNotIn(str(self.shm),Path(f"/proc/{p.pid}/maps").read_text())
            step("reopen")
            self.stock = self.connect_observer()
            step("sample",self.version())
            step("token",-1)
            step("close")
            self.assertFalse(self.live_files(p))

    def test_external(self):
        with self.actor() as (step,_):
            first = self.version()
            step("grant",first)
            self.db.executescript("BEGIN IMMEDIATE; UPDATE worker_kv SET value=x'61'")
            step("token",self.version())
            self.db.rollback()
            step("sample",self.version())
            self.db.executescript("UPDATE worker_kv SET value=x'620063'; UPDATE worker_kv SET value=x'64';")
            self.assertEqual(self.version(),first+1)
            step("token",self.version())
            step("floor",4)
            for kind in ["PASSIVE","RESTART","TRUNCATE","TRUNCATE"]:
                self.assertEqual(self.db.execute(f"PRAGMA wal_checkpoint({kind})").fetchone()[0],0)
                step("sample",self.version())
            self.db.execute("UPDATE state_floor SET version=55")
            step("direct",self.version())
            step("floor",55)
            state(self.db)

    def test_local(self):
        with self.actor() as (step,_):
            initial = self.version()
            step("grant",initial)
            step("queue")
            step("delete")
            step("sample",-1)
            step("begin")
            step("stage",12)
            step("token",-1)
            self.assertEqual(self.version(),initial)
            self.assertEqual(state(self.db),self.old)
            step("commit")
            step("direct",-1)
            step("finish")
            step("finish")  # DD has already cleared this job's registration.
            step("sample",-1)
            step("release")
            self.assertEqual(self.version(),initial+1)
            step("token",self.version())
            step("floor",12)
            self.assertEqual(state(self.db)["state_floor"],[(1,1,12)])

    def test_cancel(self):
        with self.actor() as (step,_):
            initial = self.version()
            step("grant",initial)
            step("queue")
            step("begin")
            step("stage",12)
            step("rollback")
            step("sample",-1)
            step("cancel")
            step("sample",self.version())
            step("queue")
            step("stale",4)
            step("token",-1)
            step("cancel")
            self.assertEqual(self.version(),initial)
            step("token",initial)
            step("queue")
            step("begin")
            step("stage",12)
            step("close")
            step("reopen")
            step("delete")
            step("cancel")  # a late completion still names the retired ID
            step("token",-1)
            step("sample",-1)
            step("release")
            step("sample",self.version())
            self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
            self.assertEqual(state(self.db),self.old)

    def test_isolation(self):
        with self.actor() as (one,_), self.actor() as (two,_):
            v = self.version()
            one("grant",v)
            two("grant",v)
            one("queue")
            one("direct",-1)
            two("sample",v)
            one("worker",12)
            one("sample",-1)
            two("token",self.version())
            one("finish")
            one("sample",self.version())
            one("underflow")
            one("token",-1)
            one("sample",-1)
            two("sample",self.version())

    def test_pinned(self):
        with self.actor() as (step,_):
            step("sample",self.version())
            step("pin",4)
            self.db.execute("UPDATE state_floor SET version=88")
            step("sample",self.version())
            step("pinned",4)
            _,end,backfill = self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone()
            self.assertLess(backfill,end)
            step("unpin")
            step("floor",88)
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            step("sample",self.version())

    def test_busy(self):
        with self.actor() as (step,_):
            step("grant",self.version())
            self.db.execute("UPDATE state_floor SET version=99")
            with self.hold(123,5):
                step("token",-1)
                step("sample",-1)
            step("sample",self.version())
            step("token",self.version())

    def test_schedule(self):
        rng = random.Random(38401)
        with self.actor() as (step,_):
            step("grant",self.version())
            pending = False
            for _ in range(80):
                action = rng.randrange(6)
                if action == 0:
                    step("cancel" if pending else "queue")
                    pending = not pending
                elif action == 1:
                    self.db.execute("UPDATE state_floor SET version=version+1")
                elif action == 2:
                    self.db.executescript("BEGIN IMMEDIATE; UPDATE state_floor SET version=2; ROLLBACK")
                elif action == 3:
                    self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
                elif action == 4:
                    value = self.db.execute(dd_sql.FLOOR).fetchone()[0]
                    step("worker",max(value,7)+5)
                step("sample",-1 if pending else self.version())
            if pending:
                step("cancel")
            step("token",self.version())
            state(self.db)
