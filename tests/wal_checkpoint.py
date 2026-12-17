"""A quiescent, same-size WAL backfill compared with stock SQLite FULL."""
from contextlib import closing
import resource
import signal
import sqlite3
import struct
import subprocess

from wal_recover import Cold, pair, raw, state
from wal_append import CMD, STEP, recover


class TestCheckpoint(Cold):
    def setUp(self):
        super().setUp()
        self.small = self.base
        self.initial = self.prefix
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.db.execute("UPDATE worker_kv SET value=x'0102'")
        self.base = raw(self.path)
        prefix = raw(self.wal)
        self.prefix = prefix+self.encode(prefix)
        self.mx = (len(self.prefix)-32)//STEP
        self.assertEqual(self.mx,5)
        twin = self.ref.root/"twin.db"
        pair(twin,self.base,self.prefix)
        with closing(sqlite3.connect(twin,isolation_level=None)) as db:
            self.expected = state(db)
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(FULL)").fetchone(),(0,self.mx,self.mx))
            self.complete = raw(twin)
        self.assertNotEqual(self.base,self.complete)
        self.assertEqual(len(self.base),len(self.complete))

    def done(self,p):
        self.finish(p,output=b"checkpointed\n")

    def test_full(self):
        self.cold("full")
        inode = self.path.stat().st_ino
        trace = self.ref.root/"checkpoint.trace"
        self.done(self.start(mode="checkpoint",trace=trace))
        self.assertEqual(self.path.stat().st_ino,inode)
        self.assertEqual(raw(self.path),self.complete)
        self.assertEqual(raw(self.wal),self.prefix)
        shm = raw(self.shm)
        self.assertEqual([struct.unpack_from("<I",shm,i)[0] for i in (16,96,128)],[self.mx]*3)
        calls = trace.read_text()
        self.assertRegex(calls,r"db-shm>.*F_WRLCK.*l_start=120, l_len=2.*= 0")
        self.assertRegex(calls,r"db-shm>.*F_WRLCK.*l_start=123, l_len=5.*= 0")
        io = [l for l in calls.splitlines() if l.startswith(("fsync(","pwrite64(")) and "db-shm>" not in l]
        self.assertEqual(len(io),6)
        self.assertRegex(io[0],r"^fsync\(.*db-wal>\) += 0")
        self.assertRegex(io[-1],r"^fsync\(.*db>\) += 0")
        for line,page in zip(io[1:-1],[2,3,4,1]):
            self.assertRegex(line,rf"^pwrite64\(.*db>.*4096, {(page-1)*4096}\) += 4096")
        # A subsequent first opener may recover again before resetting the log.
        with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
            self.assertEqual(state(db),self.expected)
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            db.execute("UPDATE state_floor SET version=6")
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**self.expected,"state_floor":[(1,1,6)]})

    def test_reset(self):
        self.cold("reset")
        p = self.start("backfilled0",mode="checkpoint")
        self.assertEqual(raw(self.path),self.complete)
        with closing(sqlite3.connect(self.path,isolation_level=None)) as reader, \
                closing(sqlite3.connect(self.path,isolation_level=None)) as writer:
            reader.execute("BEGIN")
            self.assertEqual(state(reader),self.expected)
            writer.execute("UPDATE state_floor SET version=6")
            self.assertNotEqual(raw(self.wal)[16:24],self.prefix[16:24])
            self.assertEqual(state(reader),self.expected)
            self.assertEqual(state(writer)["state_floor"],[(1,1,6)])
            self.assertEqual(writer.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,1,0))
            reader.rollback()
            self.assertEqual(writer.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.done(p)
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db)["state_floor"],[(1,1,6)])

    def test_busy(self):
        for kind in ("reader","writer","stale"):
            with self.subTest(kind=kind):
                self.cold(kind)
                p = self.start("ready0",mode="checkpoint")
                with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
                    db.execute("BEGIN" if kind=="reader" else "BEGIN IMMEDIATE")
                    self.assertEqual(state(db),self.expected)
                    if kind=="stale":
                        db.execute("UPDATE state_floor SET version=6")
                        db.commit()
                    before = raw(self.wal)
                    self.finish(p,3 if kind=="stale" else 7)
                    self.assertEqual(raw(self.path),self.base)
                    self.assertEqual(raw(self.wal),before)
                    self.assertEqual(struct.unpack_from("<I",raw(self.shm),96)[0],0)
                    db.rollback()

    def test_reject(self):
        for name,base,log in [("growth",self.small,self.initial),("dirty",self.base,self.prefix+b"x")]:
            # The growth case uses the original stock generation, including
            # the pages that do not yet exist in its one-page base file.
            self.cold(name,log)
            self.path.write_bytes(base)
            self.finish(self.start(mode="checkpoint"),3)
            self.assertEqual((raw(self.path),raw(self.wal)),(base,log))

    def retry(self):
        self.assertEqual(raw(self.wal),self.prefix)
        self.assertEqual(recover(raw(self.path),self.prefix),self.expected)
        self.done(self.start(mode="checkpoint"))
        self.assertEqual(raw(self.path),self.complete)
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),self.expected)

    def test_cuts(self):
        for stop in ("attempt0","logsync0","page2","page3","page4","page1","dbsync0",
                     "complete0","backfilled0"):
            with self.subTest(stop=stop):
                self.cold(stop)
                p = self.start(stop,mode="checkpoint")
                self.kill(p)
                shm = raw(self.shm)
                self.assertEqual(struct.unpack_from("<I",shm,128)[0],self.mx)
                done = stop in ("complete0","backfilled0")
                self.assertEqual(struct.unpack_from("<I",shm,96)[0],self.mx if done else 0)
                if stop in ("attempt0","logsync0"):
                    self.assertEqual(raw(self.path),self.base)
                if done:
                    self.assertEqual(raw(self.path),self.complete)
                self.retry()

    def test_faults(self):
        faults = ["fsync:error=EIO:when=1","fsync:error=EIO:when=2",
                  *(f"pwrite64:error=ENOSPC:when={i}" for i in range(1,5))]
        for i,fault in enumerate(faults):
            with self.subTest(fault=fault):
                # Keep all injected page-write failures on the database.
                self.cold(str(i),stale=bytes(32768))
                trace = self.ref.root/"io.trace"
                self.finish(self.start(mode="checkpoint",trace=trace,inject=fault),6)
                self.assertIn("INJECTED",trace.read_text())
                self.assertEqual(struct.unpack_from("<I",raw(self.shm),96)[0],0)
                if i==0:
                    self.assertEqual(raw(self.path),self.base)
                self.retry()
        self.cold("short")
        limit = 3*4096-30
        def constrain():
            signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE,(limit,limit))
        self.shm.write_bytes(bytes(32768))
        p = subprocess.run([*CMD,"checkpoint",self.path.name,"-"],cwd=self.path.parent,
                           preexec_fn=constrain,capture_output=True,timeout=10)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(6,b"",b""))
        self.assertEqual(raw(self.path),self.base[:4096]+self.complete[4096:limit]+self.base[limit:])
        self.assertEqual(struct.unpack_from("<I",raw(self.shm),96)[0],0)
        self.retry()
