"""TRUNCATE via DD's memory64 owner on disposable, bounded state shards."""
from contextlib import closing
import sqlite3
import subprocess
import time
from dd_sql import CMD

from dd_observer import Observed
from dd_write import apply
from wal_recover import pair
from wal_append import raw, state


class TestCheckpoint(Observed):
    def setUp(self):
        super().setUp()
        self.initial = self.base, self.prefix
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.db.executescript("""
            BEGIN IMMEDIATE;
            UPDATE state_floor SET version=6;
            UPDATE worker_kv SET value=x'6600' WHERE key='k';
            COMMIT;
        """)
        self.base,self.prefix = raw(self.path),raw(self.wal)
        self.old = state(self.db)
        self.twin = self.ref.root/"twin.db"
        pair(self.twin,self.base,self.prefix)
        self.oracle = sqlite3.connect(self.twin,isolation_level=None,timeout=0)
        self.addCleanup(self.oracle.close)
        self.assertEqual(state(self.oracle),self.old)
        self.copy("candidate")

    def copy(self,name):
        self.path = self.ref.root/(name+".db")
        self.wal = self.path.with_suffix(".db-wal")
        self.shm = self.path.with_suffix(".db-shm")
        pair(self.path,self.base,self.prefix)

    def owner(self,*prefix):
        return self.actor(*prefix,mode="disposable-checkpoint")

    def reopen(self,expected):
        output = subprocess.check_output(["sqlite3","-bail",self.path,
            "SELECT version FROM state_floor; PRAGMA integrity_check;"],timeout=5)
        self.assertEqual(output,f"{expected['state_floor'][0][2]}\nok\n".encode())
        with closing(sqlite3.connect(self.path,isolation_level=None)) as stock:
            self.assertEqual(state(stock),expected)

    def test_truncate(self):
        before = self.path.stat().st_ino,self.wal.stat().st_ino
        with self.owner() as (s,p):
            s("sample",2)
            s("checkpoint")
            self.assertEqual(self.oracle.execute("PRAGMA main.wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            self.assertEqual(raw(self.path),raw(self.twin))
            self.assertEqual(raw(self.wal),b"")
            self.assertEqual((self.path.stat().st_ino,self.wal.stat().st_ino),before)
            s("sample",3)
            s("checkpoint")
            s("sample",3)
            s("floor",6)
            self.assertEqual(len(self.live_files(p)),6)
            self.reopen(self.old)
            s("worker",12)
            apply(self.oracle)
            s("sample",4)
            s("checkpoint")
            s("sample",5)
            s("floor",12)
            self.assertEqual(raw(self.wal),b"")
            expected = state(self.oracle)
            self.reopen(expected)
            with closing(sqlite3.connect(self.path,isolation_level=None)) as writer:
                writer.execute("UPDATE state_floor SET version=13")
                s("floor",13)
                s("sample",6)
                expected = state(writer)
            s("checkpoint")
        self.reopen(expected)

    def test_busy(self):
        with self.owner() as (s,_):
            s("sample",2)
            for start,stop in [("pin","unpin"),("begin","rollback"),("queue","cancel"),
                               ("m-pin","m-unpin"),("m-wait","m-cancel")]:
                s(start,{"pin":6,"m-pin":1}.get(start,0))
                s("checkpoint",-2)
                s(stop)
            with closing(sqlite3.connect(self.path,isolation_level=None)) as reader, \
                    closing(sqlite3.connect(self.twin,isolation_level=None)) as other:
                for db in (reader,other):
                    db.execute("BEGIN")
                    self.assertEqual(state(db),self.old)
                self.assertEqual(self.oracle.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0],1)
                start = time.monotonic()
                s("checkpoint",-2)
                self.assertGreater(time.monotonic()-start,0.42)
                s("sample",2)
                self.assertEqual(state(reader),self.old)
                self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
                reader.rollback()
                s("checkpoint")
                self.assertEqual(raw(self.wal),b"")
                self.assertEqual(state(reader),self.old)
            s("checkpoint")
            s("sample",3)
        self.reopen(self.old)

    def test_refusal(self):
        with self.actor() as (s,_):
            s("checkpoint",-1)
        with self.owner() as (s,_):
            s("close")
            s("checkpoint",-1)
            s("reopen")
            self.path.with_suffix(".db-journal").write_bytes(b"unknown")
            s("checkpoint",-1)
        self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
        for i,(base,log) in enumerate([self.initial,(self.base,self.prefix+b"tail")]):
            self.copy("refused"+str(i))
            pair(self.path,base,log)
            with self.owner() as (s,_):
                s("checkpoint",-1)
                s("floor",4 if i == 0 else 6)
            self.assertEqual((raw(self.path),raw(self.wal)),(base,log))

    def test_dd(self):
        with self.owner() as (s,_):
            s("sample",2)
            s("checkpoint-all",-1)
            # The original storage_checkpoint_json still checkpoints its
            # shard and refuses success for missing control and cache.
            self.assertEqual(raw(self.wal),b"")
            s("sample",3)
        self.reopen(self.old)

    def test_faults(self):
        for i,fault in enumerate(["pwrite64:error=EIO:when=1","ftruncate:error=EIO:when=1",
                                  *(f"fsync:error=EIO:when={n}" for n in range(1,6))]):
            self.copy(f"error{i}")
            self.shm.write_bytes(bytes(32768))
            trace = self.ref.root/f"fault{i}.log"
            with self.subTest(fault=fault), self.owner("strace","-qq","-o",trace,
                    "-e","trace=pwrite64,fsync,ftruncate","-e","inject="+fault) as (s,_):
                s("sample",2)
                s("checkpoint",-1)
                s("direct",-1)
                s("checkpoint",-1)
            self.assertIn("INJECTED",trace.read_text())
            self.reopen(self.old)

    def test_interrupt(self):
        for i,op in enumerate(["pwrite64:signal=SIGKILL:when=2","ftruncate:signal=SIGKILL:when=1",
                               "fsync:signal=SIGKILL:when=2","fsync:signal=SIGKILL:when=5"]):
            self.copy(f"interrupt{i}")
            self.shm.write_bytes(bytes(32768))
            trace = self.ref.root/f"kill{i}.log"
            p = subprocess.run(["strace","-qq","-o",trace,"-e","trace=fsync,pwrite64,ftruncate",
                                "-e","inject="+op,*CMD,"disposable-checkpoint",self.path.name],
                               cwd=self.path.parent,input=b"sample\ncheckpoint\n",capture_output=True,timeout=8)
            self.assertEqual((p.returncode,p.stdout),(-9,b"2\n"))
            self.assertIn("SIGKILL",trace.read_text())
            self.reopen(self.old)

    def test_live_cuts(self):
        # Keep a stock pager alive through the crash. No deletion of SHM,
        # copying of files or cold-open recovery before it attempts a read.
        for stop in ("page2","complete0","verified0","half48","copy48","counters0",
                     "half0","copy0","restart0","truncated0","durable0"):
            self.copy(stop)
            with self.subTest(stop=stop), closing(sqlite3.connect(self.path,isolation_level=None,timeout=0)) as stock:
                self.assertEqual(state(stock),self.old)
                with subprocess.Popen([*CMD,"disposable-cut",self.path.name,stop],
                        cwd=self.path.parent,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
                    try:
                        self.ready(p)
                        # Probe from a separate process. Closing an SHM
                        # descriptor in this process would drop stock locks.
                        verify = "import fcntl,sys; f=open(sys.argv[1],'r+b')\ntry: fcntl.lockf(f,fcntl.LOCK_EX|fcntl.LOCK_NB,1,120)\nexcept BlockingIOError: sys.exit(0)\nsys.exit(1)"
                        subprocess.run(["/usr/bin/python3","-c",verify,self.shm],check=True,timeout=3)
                    finally:
                        if p.poll() is None:
                            p.kill()
                        self.assertEqual(p.communicate(timeout=5),(b"",b""))
                        self.assertEqual(p.returncode,-9)
                self.assertEqual(state(stock),self.old)
                stock.execute("UPDATE state_floor SET version=7")
                expected = state(stock)
                self.assertEqual(stock.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
                self.reopen(expected)

    def test_mixed(self):
        warm = self.ref.connect(self.path)
        self.assertEqual(state(warm),self.old)
        with self.owner() as (goose,_), self.owner() as (second,_), \
                closing(sqlite3.connect(self.path,isolation_level=None,timeout=0)) as db:
            goose("floor",6)
            second("pin",6)
            self.assertEqual(state(db),self.old)
            db.execute("UPDATE state_floor SET version=7")
            self.oracle.execute("UPDATE state_floor SET version=7")
            goose("checkpoint",-2)
            second("pinned",6)
            second("unpin")
            db.execute("BEGIN IMMEDIATE")
            goose("checkpoint",-2)
            db.rollback()
            goose("checkpoint")
            self.assertEqual(raw(self.wal),b"")
            self.assertEqual(state(db),state(self.oracle))
            second("worker",12)
            apply(self.oracle)
            self.assertEqual(state(db),state(self.oracle))
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(FULL)").fetchone()[0],0)
            # A database-only snapshot survives reset, a Goose publication
            # and the change of salts on the next stock writer.
            db.execute("BEGIN")
            pinned = state(db)
            second("pin",12)
            goose("worker",17)
            apply(self.oracle)
            self.assertEqual(state(db),pinned)
            second("pinned",12)
            goose("checkpoint",-2)
            second("unpin")
            db.rollback()
            self.assertEqual(state(db),state(self.oracle))
            goose("checkpoint")
            db.execute("UPDATE state_floor SET version=18")
            goose("floor",18)
            second("floor",18)
            next_state = state(db)
        self.reopen(next_state)

    def test_attach_busy(self):
        # Reproduce a first opener holding the SQLite dead-man switch.
        # Require a second exclusive attempt before releasing it. Keep
        # the blocked owner from opening a detached index prematurely.
        self.shm.touch()
        trace = self.ref.root/"attach.log"
        with closing(sqlite3.connect(self.path,isolation_level=None,timeout=2)) as stock:
            from contextlib import ExitStack
            with ExitStack() as held:
                held.enter_context(self.hold(128,1))
                with self.owner("strace","-qq","-e","trace=fcntl","-o",trace) as (goose,p):
                    deadline = time.monotonic()+4
                    while True:
                        lines = trace.read_text().splitlines() if trace.exists() else []
                        conflicts = [line for line in lines if "l_start=128," in line
                                     and "F_WRLCK" in line and "EAGAIN" in line]
                        if len(conflicts)>=2:
                            break
                        self.assertIsNone(p.poll(),lines[-5:])
                        self.assertLess(time.monotonic(),deadline,lines[-5:])
                        time.sleep(.002)
                    self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
                    held.close()
                    self.assertEqual(state(stock),self.old)
                    goose("floor",6)
                    stock.execute("UPDATE state_floor SET version=7")
                    goose("floor",7)
                    goose("checkpoint")
                    expected = state(stock)
        self.reopen(expected)

    def test_attach_timeout(self):
        self.shm.touch()
        with self.hold(128,1):
            start = time.monotonic()
            p = subprocess.run([*CMD,"disposable-checkpoint",self.path.name],cwd=self.path.parent,
                               input=b"floor\n",capture_output=True,timeout=5)
            self.assertGreaterEqual(time.monotonic()-start,.45)
            self.assertEqual((p.returncode,p.stdout),(1,b""))
            self.assertIn(b"open observer shard",p.stderr)
            self.assertEqual((raw(self.path),raw(self.wal),raw(self.shm)),(self.base,self.prefix,b""))
        with self.owner() as (goose,_):
            goose("floor",6)
        self.reopen(self.old)

    def test_first_open(self):
        # Independent stock first access races the actual DD owner from
        # separate cold copies. Neither side may change persistent data.
        for i in range(48):
            self.copy(f"cold{i}")
            with self.owner() as (goose,_), closing(sqlite3.connect(self.path,timeout=2)) as stock:
                time.sleep((i%16)*.00005)
                self.assertEqual(state(stock),self.old)
                goose("floor",6)
                self.assertEqual(stock.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
        self.reopen(self.old)

    def test_reset_sequence(self):
        import random
        rng = random.Random(8801)
        with self.owner() as (goose,_), closing(sqlite3.connect(self.path,isolation_level=None,timeout=0)) as db:
            self.assertEqual(state(db),self.old)
            # The first seeded action is stock TRUNCATE with no busy wait.
            # Finish the concurrent open and its PRAGMA read pins first.
            goose("floor",self.old["state_floor"][0][2])
            for _ in range(30):
                action = rng.randrange(5)
                if action == 0:
                    goose("checkpoint")
                    self.assertEqual(self.oracle.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
                    self.assertEqual(raw(self.wal),b"")
                elif action in (1,2):
                    kind = "TRUNCATE" if action == 1 else "FULL"
                    for conn in (db,self.oracle):
                        self.assertEqual(conn.execute(f"PRAGMA wal_checkpoint({kind})").fetchone()[0],0)
                elif action == 3:
                    for conn in (db,self.oracle):
                        conn.execute("UPDATE state_floor SET version=version+1")
                else:
                    apply(self.oracle)
                    goose("worker",state(self.oracle)["state_floor"][0][2])
                expected = state(self.oracle)
                self.assertEqual(state(db),expected)
                goose("floor",expected["state_floor"][0][2])
        self.reopen(expected)

    def test_waiting_writer(self):
        from concurrent.futures import ThreadPoolExecutor
        from threading import Event
        # Start the real stock writer during a stopped reset. Release it
        # while SQLite is still retrying its read locks.
        for point in ("page2","copy48","restart0"):
            self.copy("wait"+point)
            with closing(sqlite3.connect(self.path,isolation_level=None,timeout=1,
                                         check_same_thread=False)) as db, ThreadPoolExecutor(1) as pool:
                self.assertEqual(state(db),self.old)
                begun = Event()
                db.set_trace_callback(lambda sql: begun.set())
                with subprocess.Popen([*CMD,"disposable-cut",self.path.name,point],cwd=self.path.parent,
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                    try:
                        self.ready(p)
                        task = pool.submit(db.execute,"UPDATE state_floor SET version=8")
                        self.assertTrue(begun.wait(2))
                    finally:
                        p.kill()
                        p.communicate(timeout=5)
                try:
                    task.result(timeout=5)
                except sqlite3.OperationalError as exc:
                    self.assertEqual(exc.sqlite_errorcode & 255,sqlite3.SQLITE_BUSY)
                    db.execute("UPDATE state_floor SET version=8")
                self.assertEqual(state(db),{**self.old,"state_floor":[(1,1,8)]})
