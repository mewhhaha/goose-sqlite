"""Sole-owner TRUNCATE is permitted only after independently verified backfill."""
from contextlib import closing
import fcntl
import select
import sqlite3
import struct
import subprocess
import sys

from wal_recover import Cold, oracle, pair, raw, state
from wal_append import checksum


class TestReset(Cold):
    def setUp(self):
        super().setUp()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(FULL)").fetchone()[0],0)
        self.base = raw(self.path)
        self.assertEqual(self.prefix,raw(self.wal))
        self.stale = raw(self.shm)

    def reset(self,name):
        self.cold(name,stale=self.stale)

    def restart(self,log):
        self.assertEqual(raw(self.path),self.base)
        self.assertEqual(raw(self.wal),log)
        rows,expected = oracle(self.base,log)
        self.assertEqual(rows,self.old)
        p = self.start("ready0")
        self.assertEqual(raw(self.shm),expected)
        self.assertEqual(subprocess.check_output(["sqlite3","-bail",self.path,
            "SELECT version FROM state_floor; PRAGMA integrity_check;"],timeout=5),b"4\nok\n")
        self.finish(p)
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),self.old)

    def test_stock(self):
        self.reset("candidate")
        before = [p.stat().st_ino for p in (self.path,self.wal,self.shm)]
        twin = self.ref.root/"twin.db"
        pair(twin,self.base,self.prefix)
        with closing(sqlite3.connect(twin,isolation_level=None)) as stock:
            self.assertEqual(state(stock),self.old)
            self.assertEqual(stock.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            expected = raw(twin.with_suffix(".db-shm"))
            self.assertEqual(raw(twin),self.base)
            self.assertEqual(raw(twin.with_suffix(".db-wal")),b"")
        trace = self.ref.root/"reset.trace"
        p = self.start("ready0",mode="reset",trace=trace)
        self.assertEqual(raw(self.wal),b"")
        self.assertEqual(raw(self.path),self.base)
        self.assertEqual([p.stat().st_ino for p in (self.path,self.wal,self.shm)],before)
        actual = raw(self.shm)
        # Second salt is random. Verify both header checksums separately.
        self.assertEqual(actual[:48],actual[48:96])
        self.assertEqual(actual[:36],expected[:36])
        self.assertEqual(actual[96:],expected[96:])
        a = b = 0
        for x,y in struct.iter_unpack("<II",actual[:40]):
            a = (a+b+x)&0xffffffff
            b = (b+a+y)&0xffffffff
        self.assertEqual(struct.unpack_from("<II",actual,40),(a,b))
        with closing(sqlite3.connect(self.path,isolation_level=None)) as reader, \
                closing(sqlite3.connect(self.path,isolation_level=None)) as writer:
            reader.execute("BEGIN")
            self.assertEqual(state(reader),self.old)
            writer.execute("UPDATE state_floor SET version=5")
            self.assertNotEqual(raw(self.wal)[16:24],self.prefix[16:24])
            self.assertEqual(state(reader),self.old)
            self.assertEqual(state(writer)["state_floor"],[(1,1,5)])
            self.finish(self.start(mode="passive"),output=b"0 1 0\n")
            reader.rollback()
            self.finish(self.start(mode="passive"),output=b"0 1 1\n")
        self.finish(p,output=b"reset\n")
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**self.old,"state_floor":[(1,1,5)]})
        calls = trace.read_text()
        self.assertNotIn("pwrite64",calls)
        for byte,length in ((120,3),(123,1),(124,4),(128,1)):
            self.assertRegex(calls,rf"db-shm>.*F_WRLCK.*l_start={byte}, l_len={length}.*= 0")
        io = [line for line in calls.splitlines() if line.startswith(("fsync(","ftruncate("))]
        self.assertEqual(len(io),4)
        for line,file in zip(io,("db-wal","db","db-wal","db-wal")):
            self.assertIn("."+file+">",line)
        self.assertEqual([l.split("(")[0] for l in io],["fsync","fsync","ftruncate","fsync"])
        self.assertIn(", 0)",io[2])

    def test_refuse(self):
        self.finish(self.start(mode="reset"),7)
        self.assertEqual(raw(self.wal),self.prefix)
        suffix = self.encode(self.prefix)
        for i,tail in enumerate((suffix,suffix[:-1],suffix[:4120],bytes(4120),b"!")):
            self.cold(str(i),self.prefix+tail,self.stale)
            self.finish(self.start(mode="reset"),3)
            self.assertEqual((raw(self.path),raw(self.wal),raw(self.shm)),
                             (self.base,self.prefix+tail,self.stale))
        self.reset("pinned")
        with self.shm.open("r+b") as f:
            for byte in range(120,129):
                fcntl.lockf(f,fcntl.LOCK_SH,1,byte)
                self.finish(self.start(mode="reset"),7)
                fcntl.lockf(f,fcntl.LOCK_UN,1,byte)
        self.assertEqual(raw(self.wal),self.prefix)

    def test_cuts(self):
        for point in ("verified0","logsync0","dbsync0","invalid0","directory0","lookup0",
                      "half48","copy48","half0","copy0","restart0","truncated0","durable0"):
            with self.subTest(point=point):
                self.reset(point)
                p = self.start(point,mode="reset")
                self.finish(self.start(),7)
                self.kill(p)
                self.restart(b"" if point in ("truncated0","durable0") else self.prefix)

    def test_failures(self):
        for i,(fault,code) in enumerate((("fsync:error=EIO:when=1",6),("fsync:error=EIO:when=2",6),
                                        ("ftruncate:error=EIO:when=1",5),("fsync:error=EIO:when=3",5))):
            with self.subTest(fault=fault):
                self.reset(str(i))
                trace = self.ref.root/"fault.trace"
                self.finish(self.start(mode="reset",trace=trace,inject=fault),code)
                self.assertIn("INJECTED",trace.read_text())
                self.restart(b"" if i==3 else self.prefix)

    def test_rollover(self):
        log = bytearray(self.prefix)
        log[16:20] = b"\xff"*4
        for i in range(32,len(log),4120):
            log[i+8:i+12] = log[16:20]
        self.cold("wrap",checksum(log),self.stale)
        p = self.start("ready0",mode="reset")
        self.assertEqual(raw(self.shm)[32:36],bytes(4))
        self.finish(p,output=b"reset\n")
        self.restart(b"")

    def test_passive_handoff(self):
        # Prevent the automatic stock last-close checkpoint. No stale SHM
        # counter can substitute for the fresh comparison on the next open.
        self.reset("handoff")
        script = """
import sys, sqlite3
db = sqlite3.connect(sys.argv[1],isolation_level=None)
db.executescript('PRAGMA synchronous=FULL; PRAGMA wal_autocheckpoint=0; UPDATE state_floor SET version=5;')
print('committed',flush=True)
sys.stdin.readline()
"""
        with subprocess.Popen([sys.executable,"-B","-c",script,self.path],stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE,stderr=subprocess.PIPE) as owner:
            try:
                self.assertTrue(select.select([owner.stdout],[],[],5)[0])
                self.assertEqual(owner.stdout.readline(),b"committed\n")
                self.finish(self.start(mode="reset"),7)
                end = (self.wal.stat().st_size-32)//4120
                self.finish(self.start(mode="passive"),output=f"0 {end} {end}\n".encode())
                self.finish(self.start(mode="reset"),7)
            finally:
                owner.kill()
                owner.wait(timeout=5)
        self.finish(self.start(mode="reset"),output=b"reset\n")
        self.assertEqual(raw(self.wal),b"")
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**self.old,"state_floor":[(1,1,5)]})
