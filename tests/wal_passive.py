"""Compare the same live WAL schedule on two stock-initialized DD shards."""
from contextlib import closing
import random
import resource
import signal
import sqlite3
import struct
import subprocess

from wal_recover import Cold, raw, state
from wal_append import CMD, STEP, recover

PASSIVE = "PRAGMA wal_checkpoint(PASSIVE)"


def progress(path):
    shm = raw(path.with_suffix(".db-shm"))
    # mxFrame, nBackfill, read marks 0..4 and nBackfillAttempted
    return tuple(struct.unpack_from("<I",shm,n)[0] for n in (16,96,100,104,108,112,116,128))


class PassivePair(Cold):
    def setUp(self):
        super().setUp()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.base = raw(self.path)
        self.twin = self.ref.root/"control.db"
        self.twin.write_bytes(self.base)
        self.paths = (self.path,self.twin)
        self.stock = self.ref.connect(self.twin)
        self.owners = self.db,self.stock
        for db in self.owners:
            db.executescript("PRAGMA busy_timeout=0; PRAGMA wal_autocheckpoint=0; PRAGMA synchronous=FULL;")
            self.assertEqual(state(db),self.old)

    def sql(self,script):
        for db in self.owners:
            db.executescript(script)

    def pin(self):
        pair = [self.ref.connect(p) for p in self.paths]
        snapshots = []
        for db in pair:
            db.execute("BEGIN")
            snapshots.append(state(db))
        self.assertEqual(*snapshots)
        return pair,snapshots[0]

    def check_pin(self,pin,release=False):
        readers,expected = pin
        for db in readers:
            self.assertEqual(state(db),expected)
            if release:
                db.rollback()
                db.close()

    def same(self):
        self.assertEqual(progress(self.path),progress(self.twin))
        self.assertEqual(raw(self.path),raw(self.twin))
        self.assertEqual(state(self.db),state(self.stock))

    def run_passive(self,end=None,trace=None):
        before = raw(self.wal)
        expected = self.stock.execute(PASSIVE).fetchone()
        if end is not None:
            self.assertEqual(expected,end)
        p = self.start(mode="passive",trace=trace)
        self.finish(p,output=("%d %d %d\n"%expected).encode())
        self.assertEqual(raw(self.wal),before)
        self.same()
        return expected

    def reopen(self):
        expected = state(self.stock)
        for db in self.owners:
            db.close()
        for path in self.paths:
            self.assertEqual(subprocess.check_output(["sqlite3","-bail",path,
                "SELECT version FROM state_floor; PRAGMA integrity_check;"],timeout=5),
                ("%d\nok\n"%expected["state_floor"][0][-1]).encode())
            with closing(sqlite3.connect(path)) as db:
                self.assertEqual(state(db),expected)

    def revisions(self):
        self.sql("""BEGIN IMMEDIATE;
            UPDATE state_floor SET version=5;
            UPDATE worker_kv SET value=x'001122',version=5;
            COMMIT;""")
        r1 = self.pin()
        self.sql("""BEGIN IMMEDIATE;
            UPDATE state_floor SET version=6;
            UPDATE memory_state SET value=x'3300',version=6;
            COMMIT;""")
        r2 = self.pin()
        self.sql("""BEGIN IMMEDIATE;
            UPDATE state_floor SET version=7;
            UPDATE memory_outbox SET attempt_count=1;
            COMMIT;""")
        r3 = self.pin()
        self.sql("UPDATE state_floor SET version=8")
        return [r1,r2,r3]


    def interrupted(self,stop=None,fault=None,short=False):
        self.sql("""BEGIN IMMEDIATE; UPDATE worker_kv SET value=x'0001';
            UPDATE memory_state SET value=x'fa01'; COMMIT;""")
        pinned = self.pin()
        self.sql("UPDATE state_floor SET version=5")
        before = raw(self.wal)
        latest = state(self.stock)
        if stop:
            p = self.start(stop,mode="passive")
            self.kill(p)
        elif fault:
            trace = self.ref.root/"failed.trace"
            self.finish(self.start(mode="passive",trace=trace,inject=fault),6)
            self.assertIn("INJECTED",trace.read_text())
        elif short:
            limit = 5*4096-17
            def constrain():
                signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
                resource.setrlimit(resource.RLIMIT_FSIZE,(limit,limit))
            p = subprocess.run([*CMD,"passive",self.path.name,"-"],cwd=self.path.parent,
                               preexec_fn=constrain,capture_output=True,timeout=10)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(6,b"",b""))
        self.assertEqual(raw(self.wal),before)
        counters = progress(self.path)
        self.assertEqual(counters[:2],(3,2 if stop=="complete0" else 0))
        self.assertEqual(counters[-1],0 if stop=="captured0" else 2)
        partial = raw(self.path)
        if stop=="page3" or fault=="pwrite64:error=ENOSPC:when=2":
            self.assertNotEqual(partial[8192:12288],self.base[8192:12288])
            self.assertEqual(partial[16384:20480],self.base[16384:20480])
        if short:
            self.assertEqual(partial[limit:],self.base[limit:])
            self.assertNotEqual(partial[16384:limit],self.base[16384:limit])
        self.assertEqual(recover(partial,before),latest)
        self.check_pin(pinned)
        self.assertEqual(state(self.db),latest)
        self.run_passive((0,3,2))
        self.check_pin(pinned,release=True)
        self.run_passive((0,3,3))
        self.reopen()


class TestPassive(PassivePair):
    def test_pins(self):
        readers = self.revisions()
        trace = self.ref.root/"passive.trace"
        self.run_passive((0,7,2),trace=trace)
        calls = trace.read_text()
        self.assertRegex(calls,r"db-shm>.*F_WRLCK.*l_start=121, l_len=1.*= 0")
        self.assertRegex(calls,r"db-shm>.*F_WRLCK.*l_start=123, l_len=1.*= 0")
        self.assertNotIn("l_start=120,",calls)
        self.assertEqual(calls.count("pwrite64("),1)
        # Page 2 has a newer frame beyond the safe limit, so even its
        # oldest committed version must remain absent from the base.
        partial = raw(self.path)
        self.assertEqual(partial[4096:8192],self.base[4096:8192])
        self.assertNotEqual(partial[8192:12288],self.base[8192:12288])
        self.run_passive((0,7,2))
        for i,end in enumerate((4,6,7)):
            self.check_pin(readers[i],release=True)
            self.run_passive((0,7,end))
            for pin in readers[i+1:]:
                self.check_pin(pin)
        self.run_passive((0,7,7))
        self.reopen()

    def test_zero(self):
        old = self.pin()
        self.sql("UPDATE state_floor SET version=5")
        self.run_passive((0,1,0))
        self.assertEqual(raw(self.path),self.base)
        self.check_pin(old,release=True)
        self.run_passive((0,1,1))
        self.reopen()

    def test_competing(self):
        self.sql("UPDATE state_floor SET version=5")
        held = self.start("captured0",mode="passive")
        self.assertEqual(self.db.execute(PASSIVE).fetchone(),(1,-1,-1))
        self.finish(self.start(mode="passive"),output=b"1 -1 -1\n")
        self.assertEqual(raw(self.path),self.base)
        self.finish(held,output=b"0 1 1\n")
        self.assertEqual(self.stock.execute(PASSIVE).fetchone(),(0,1,1))
        self.same()
        self.reopen()

    def test_writer(self):
        self.sql("UPDATE state_floor SET version=5")
        writers = [self.ref.connect(path) for path in self.paths]
        for db in writers:
            db.executescript("""PRAGMA wal_autocheckpoint=0; PRAGMA cache_size=1; PRAGMA cache_spill=1;
                BEGIN IMMEDIATE; UPDATE worker_kv SET value=x'ffff';
                UPDATE memory_state SET value=x'1122'; UPDATE memory_outbox SET attempt_count=2;
                UPDATE state_floor SET version=6;""")
        self.assertGreater(self.wal.stat().st_size,32+STEP)
        self.run_passive((0,1,1))
        for db in writers:
            db.commit()
            db.close()
        self.run_passive()
        self.reopen()

    def test_racing_commit(self):
        self.sql("UPDATE state_floor SET version=5")
        writers = [self.ref.connect(path) for path in self.paths]
        for db in writers:
            db.executescript("PRAGMA wal_autocheckpoint=0; BEGIN IMMEDIATE; UPDATE state_floor SET version=6;")
        p = self.start("logsync0",mode="passive")
        self.assertEqual(self.stock.execute(PASSIVE).fetchone(),(0,1,1))
        for db in writers:
            db.commit()
            db.close()
        self.finish(p,output=b"0 1 1\n")
        self.same()
        self.assertEqual(progress(self.path)[:2],(2,1))
        self.run_passive((0,2,2))
        self.reopen()

    def test_cuts(self):
        for point in ("captured0","attempt0","logsync0","page3","page5","dbsync0","complete0"):
            with self.subTest(point=point):
                case = PassivePair()
                try:
                    case.setUp()
                    case.interrupted(stop=point)
                finally:
                    case.doCleanups()

    def test_errors(self):
        for fault in ("fsync:error=EIO:when=1","fsync:error=EIO:when=2",
                      "pwrite64:error=ENOSPC:when=1","pwrite64:error=ENOSPC:when=2",None):
            with self.subTest(fault=fault):
                case = PassivePair()
                try:
                    case.setUp()
                    case.interrupted(fault=fault,short=fault is None)
                finally:
                    case.doCleanups()

    def test_randomized(self):
        rng = random.Random(4161)
        pins = []
        high_water = 0
        for i in range(120):
            with self.subTest(commit=i):
                if pins and rng.randrange(3)==0:
                    self.check_pin(pins.pop(rng.randrange(len(pins))),release=True)
                changes = [f"UPDATE state_floor SET version={i+5}"]
                if rng.getrandbits(1):
                    changes.append("UPDATE memory_outbox SET attempt_count=attempt_count+1")
                if rng.getrandbits(1):
                    changes.append(f"UPDATE worker_kv SET value=x'{rng.randbytes(23).hex()}'")
                if rng.getrandbits(1):
                    changes.append(f"UPDATE memory_state SET value=x'{rng.randbytes(11).hex()}'")
                self.sql("BEGIN IMMEDIATE; "+"; ".join(changes)+"; COMMIT;")
                if len(pins)<4 and rng.getrandbits(1):
                    pins.append(self.pin())
                high_water = max(high_water,len(pins))
                self.run_passive()
                for pin in pins:
                    self.check_pin(pin)
        self.assertEqual(high_water,4)
        for pin in pins:
            self.check_pin(pin,release=True)
        status,end,copied = self.run_passive()
        self.assertEqual((status,copied),(0,end))
        self.reopen()
