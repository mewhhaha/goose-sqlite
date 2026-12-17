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
    def actor(self,*prefix,mode="disposable-observe"):
        cmd = [*prefix,*dd_sql.CMD,mode,self.path.name]
        with subprocess.Popen(cmd,cwd=self.path.parent,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as p:
            def step(command,expected=0):
                p.stdin.write(command.encode()+b"\n")
                p.stdin.flush()
                self.assertTrue(select.select([p.stdout],[],[],10)[0],command)
                line = p.stdout.readline()
                if not line:
                    self.fail((command,p.communicate(timeout=5)))
                if isinstance(expected,bytes):
                    self.assertEqual(int(line),len(expected),command)
                    self.assertEqual(p.stdout.read(len(expected)),expected,command)
                else:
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
            one("sibling",v)
            two("grant",v)
            one("queue")
            one("direct",-1)
            one("sibling",v)
            two("sample",v)
            one("worker",12)
            one("sample",-1)
            one("sibling",self.version())
            two("token",self.version())
            one("finish")
            one("sample",self.version())
            one("underflow")
            one("sibling",self.version())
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


class TestLane(Observed):
    def value(self,key="k"):
        row = self.stock.execute("SELECT value FROM worker_kv WHERE worker=? AND binding=? AND key=? AND deleted=0",
                                 ("w","b",key)).fetchone()
        return -1 if row is None else row[0]

    def test_stock(self):
        with self.actor() as (step,_):
            step("hit",-1)
            step("fetch",self.value())
            step("hit",self.value())
            step("wrong-binding",-1)
            step("hit73",-1)
            self.db.executescript("BEGIN IMMEDIATE; UPDATE worker_kv SET value=x'FFFF';")
            step("hit",self.value())
            self.db.rollback()
            step("hit",self.value())
            self.db.execute("UPDATE worker_kv SET value=?",(b"new\x00blob\n\xff",))
            step("hit",-1)
            step("fetch",self.value())
            step("hit",self.value())
            self.db.execute("UPDATE worker_kv SET value=x''")
            step("hit",-1)
            step("fetch",b"")
            step("hit",b"")
            step("floor",4)
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            step("hit",-1)
            step("fetch",b"")
            step("close")
            step("reopen")
            step("hit",-1)
            step("fetch",b"")
            step("hit",b"")
        state(self.db)

    def test_local(self):
        with self.actor() as (step,_):
            step("fetch",self.value())
            step("queue")
            step("hit",-1)
            step("stale",4)
            step("hit",-1)
            step("cancel")
            step("hit",self.value())
            step("queue")
            step("worker",12)
            step("hit",-1)
            step("finish")
            step("hit",-1)
            step("fetch",self.value())
            step("hit",-1)
            step("fetch73",self.value("73"))
            step("hit73",b"last\0")
            self.db.execute("UPDATE worker_kv SET value=x'1234' WHERE key='73'")
            step("hit73",-1)
            step("fetch73",self.value("73"))
            step("hit73",self.value("73"))
        state(self.db)

    def test_capture(self):
        with self.actor() as (step,_):
            step("capture")
            self.db.execute("UPDATE worker_kv SET value=x'007f'")
            step("fetch-late",self.value())
            step("hit",-1)
            step("fetch",self.value())
            step("hit",self.value())
            with self.hold(123,5):
                step("hit",-1)
            step("hit",self.value())
            step("queue")
            step("capture")
            step("cancel")
            self.db.execute("UPDATE worker_kv SET value=x'0111'")
            step("fetch-late",self.value())
            step("hit",-1)
            step("fetch",self.value())
            step("hit",self.value())

    def test_payload(self):
        with self.actor() as (step,_):
            step("fetch",self.value())
            self.db.execute("UPDATE worker_kv SET value=?",(bytes(range(256))*15,))
            step("hit",-1)
            step("fetch",self.value())
            step("hit",self.value())
            self.db.execute("UPDATE worker_kv SET deleted=1")
            step("hit",-1)
            step("fetch",self.value())
            step("hit",-1)
            # Read overflow storage, then refuse an oversized stock value.
            self.db.execute("UPDATE worker_kv SET value=zeroblob(4097), deleted=0")
            self.assertEqual(len(self.value()),4097)
            step("fetch",self.value())
            self.db.execute("UPDATE worker_kv SET value=zeroblob(12289)")
            self.assertEqual(len(self.value()),12289)
            step("reject-read",-3)
            step("hit",-1)
        state(self.db)

    def test_failed_release(self):
        trace = self.ref.root/"observe.log"
        prefix = ["strace","-qq","-o",trace,"-e","trace=fcntl"]
        with self.actor(*prefix) as (step,_):
            step("sample",self.version())
        # Find the observer's reader-mark unlock, excluding the owner's
        # initial WAL pragma. Do not depend on a fixed descriptor number.
        unlocks = [i for i,line in enumerate(trace.read_text().splitlines(),1)
                   if "F_UNLCK" in line and any(f"l_start={s}," in line for s in range(124,128))]
        self.assertEqual(len(unlocks),2)
        with self.actor(*prefix,"-e",f"inject=fcntl:error=EIO:when={unlocks[-1]}") as (step,_):
            step("sample",-1)
            step("direct",-1)
            step("sample",-1)
            step("floor",4)
            step("close")
            step("reopen")
            step("sample",self.version())
        self.assertIn("INJECTED",trace.read_text().splitlines()[unlocks[-1]-1])
        self.assertEqual(state(self.db),self.old)


class TestMemory(Observed):
    def setUp(self):
        super().setUp()
        self.db.executescript("""
            BEGIN IMMEDIATE;
            INSERT OR REPLACE INTO memory_meta VALUES('w','b','k',3,1);
            INSERT OR REPLACE INTO memory_state VALUES('w','b','k','x',x'610062','bin',0,3);
            COMMIT;
        """)

    def update(self):
        self.db.executescript("""
            BEGIN IMMEDIATE;
            UPDATE memory_meta SET max_version=4;
            UPDATE memory_state SET value=x'63',version=4;
            COMMIT;
        """)

    def point(self):
        return self.stock.execute("""
            SELECT COALESCE((SELECT max_version FROM memory_meta WHERE worker=?1 AND binding=?2 AND entity_key=?3),0),
            (SELECT value FROM memory_state WHERE worker=?1 AND binding=?2 AND entity_key=?3 AND item_key=?4 AND deleted=0)
        """,('w','b','k','x')).fetchone()

    def warm(self,step,hit=0):
        v,data = self.point()
        step("m-request",hit)
        if not hit:
            step("m-query",v)
        step("m-revision",v)
        step("m-read",-1)
        step("m-release")
        step("m-wrong",-1)
        step("m-read",data or b"")
        step("m-held",1)

    def test_point(self):
        old = state(self.db)
        with self.actor() as (s,p):
            self.warm(s)
            s("m-trap")
            s("m-drain")
            self.warm(s,1)
            s("m-trap")
            s("queue")
            s("m-read",-1)
            s("m-held")
            s("cancel")
            with self.hold(123,5):
                s("m-read",-1)
            s("m-held")
            s("m-read",self.point()[1])
            s("m-trap")
        self.assertEqual(state(self.db),old)
        self.db.execute("UPDATE memory_state SET deleted=1")
        with self.actor() as (s,_):
            self.warm(s)
            s("m-trap")
            self.db.execute("DELETE FROM memory_meta")
            s("m-read",-1)
            self.warm(s)
            s("m-trap")

    def test_notify(self):
        with self.actor() as (s,p):
            self.warm(s)
            s("m-wait")
            s("m-second")
            s("m-next",-1)
            s("m-drain")
            s("m-trap")
            s("m-drain",1)
            s("m-drain")
            s("m-pin")
            s("m-next",4)
            s("m-cancel")
            s("m-next",5)
            s("m-cancel2")
            s("m-read",self.point()[1])
            s("m-wait")
            s("m-cancel")
            s("m-abort")
            s("m-drain")
            s("m-next",-1)

    def test_transfer(self):
        with self.actor() as (s,_):
            self.warm(s)
            s("m-wait")
            s("m-invalid")
            s("m-transfer")
            s("m-held")
            s("m-drain")
            s("m-next",3)
            s("m-revision",self.point()[0])
            s("m-get",b'{"items":[{"k":"x","v":"a\\u0000b"}]}')
            s("m-next",-1)
            s("m-pin")
            s("m-release")
            s("m-next",4)
            s("m-cancel")
            s("m-pin",1)
            s("m-unpin")
        state(self.db)

    def test_revision(self):
        with self.actor() as (s,_):
            self.warm(s)
            s("m-transfer")
            s("m-wait")
            self.update()
            s("m-get",-3)
            s("m-next",4)
            s("m-cancel")
            s("m-read",-1)
            s("m-held")
            self.warm(s)
            s("m-transfer")
            s("m-fail")
            s("m-pin",1)
            s("m-unpin")
        state(self.db)

    def test_race(self):
        with self.actor() as (s,_):
            s("m-request")
            self.update()
            s("m-query",self.point()[0])
            s("m-release")
            s("m-read",-1)
            self.warm(s)
            s("m-trap")
            s("m-read",self.point()[1])
            s("m-wait")
            s("close")
            s("reopen")
            s("m-pin",1)
            s("m-trap")
            s("m-cancel")
            s("m-held",1)
            s("m-unpin")
            s("m-read",-1)
            s("m-drain")
        state(self.db)

    def test_counter(self):
        rng = random.Random(4731)
        with self.actor() as (s,_):
            pending = set()
            held = False
            for _ in range(100):
                action = rng.randrange(4)
                if action == 0:
                    success = not held and not pending
                    s("m-pin",int(success))
                    held |= success
                elif action == 1 and held:
                    s("m-unpin",int(bool(pending)))
                    held = False
                elif action >= 2:
                    if action in pending:
                        s("m-cancel" if action == 2 else "m-cancel2")
                        pending.remove(action)
                    else:
                        s("m-wait" if action == 2 else "m-second")
                        pending.add(action)
                s("m-held",int(held))
            s("close")
            s("reopen")
            s("m-underflow")
            s("m-pin")
            s("m-held",1)
            s("close")
            s("reopen")
            s("m-unpin")
            s("m-pin")
