"""Run the statically bound, memory64 DD SQL consumer on disposable stock shards."""
from contextlib import closing, contextmanager
from pathlib import Path
import select
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

import dd_oracle
from wal_append import Fixture, raw, state
from wal_recover import pair

ELF = dd_oracle.ROOT/"out/dd-sql"
CMD = [ELF,"--allow-files",".","--"]
FLOOR = "SELECT version FROM state_floor WHERE singleton = 1"


class TestOwner(Fixture):
    def run_guest(self, mode, expected, name=None, status=0):
        p = subprocess.run([*CMD,mode,name or self.path.name],cwd=self.path.parent,
                           capture_output=True,timeout=10)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(status,expected,b""))

    def ready(self,p):
        self.assertTrue(select.select([p.stderr],[],[],10)[0],"guest timed out")
        self.assertEqual(p.stderr.readline(),b"ready\n")

    @contextmanager
    def paused(self,mode):
        with subprocess.Popen([*CMD,mode,self.path.name],cwd=self.path.parent,
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                self.ready(p)
                yield p
            finally:
                if p.poll() is None:
                    p.kill()

    def resume(self,p,expected):
        self.assertEqual(p.communicate(b"go\n",timeout=10),(expected,b""))
        self.assertEqual(p.returncode,0)

    def test_link(self):
        # Validate both artifacts again on the actual executable's build path.
        sys.path.insert(0,str(dd_oracle.ROOT/"scripts"))
        try:
            import dd_link
            expected = {k:dd_link.CATALOG_TYPES[k] for k in dd_link.FLOOR}
            self.assertEqual(len(expected),14)
            raw_module = ELF.with_suffix(".unlinked.wasm")
            dd_link.check(raw_module,expected)
            with self.assertRaises(ValueError):
                dd_link.check(raw_module,dict(expected,sql_open=(b"\x7e",b"\x7e")))
            dd_link.check(ELF.with_suffix(".wasm"),{})
        finally:
            sys.path.pop(0)
        headers = subprocess.check_output(["readelf","-ld",ELF])
        self.assertNotIn(b"INTERP",headers)
        self.assertNotIn(b"NEEDED",headers)
        self.run_guest("read",b"4\n")

    def test_frames(self):
        self.db.execute("PRAGMA foreign_keys=ON")
        for v in [0,1,127,128,2**32+7,2**63-1]:
            with self.subTest(version=v):
                self.db.execute("UPDATE state_floor SET version=?",(v,))
                before = raw(self.path),raw(self.wal)
                expected = b"".join(dd_oracle.result(self.db.execute(sql).fetchall(),1)
                    for sql in ["PRAGMA journal_mode=WAL","PRAGMA synchronous","PRAGMA foreign_keys",FLOOR])
                self.run_guest("frames",expected)
                self.run_guest("read",f"{v}\n".encode())
                self.run_guest("errors",str(v).encode())
                self.assertEqual((raw(self.path),raw(self.wal)),before)
        state(self.db)

    def test_cold(self):
        with TemporaryDirectory(dir=self.path.parent) as tmp:
            path = Path(tmp)/"cold.db"
            pair(path,self.base,self.prefix)
            p = subprocess.run([*CMD,"read",path.name],cwd=tmp,capture_output=True,timeout=10)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b"4\n",b""))
            self.assertEqual((raw(path),raw(str(path)+"-wal")),(self.base,self.prefix))
            with closing(sqlite3.connect(path)) as stock:
                self.assertEqual(state(stock),self.old)

    def closed(self,mode):
        with self.paused(mode) as p:
            # Check before process exit, which would otherwise release leaks.
            handles = [f.readlink() for f in Path(f"/proc/{p.pid}/fd").iterdir()]
            self.assertFalse([f for f in handles if self.path.parent in f.parents],handles)
            self.assertNotIn(str(self.shm),Path(f"/proc/{p.pid}/maps").read_text())
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            self.resume(p,b"")
        self.assertEqual(state(self.db),self.old)

    def test_owners(self):
        self.closed("owners")

    def test_capacity(self):
        self.closed("capacity")

    def test_pin(self):
        with self.paused("pin") as p:
            self.db.execute("UPDATE state_floor SET version=31")
            rc,end,backfill = self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone()
            self.assertEqual(rc,0)
            self.assertLess(backfill,end)
            self.assertEqual(self.db.execute(FLOOR).fetchone(),(31,))
            self.resume(p,b"4\n31\n")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.run_guest("read",b"31\n")
        state(self.db)

    def test_busy(self):
        # Use a separate process. Closing another SHM descriptor here would
        # drop stock SQLite's process-wide POSIX locks.
        lock = """import sys,fcntl
with open(sys.argv[1],"r+b") as f:
    fcntl.lockf(f,fcntl.LOCK_EX|fcntl.LOCK_NB,5,123)
    print("ready",file=sys.stderr,flush=True)
    sys.stdin.readline()
"""
        with self.paused("retry") as p:
            with subprocess.Popen([sys.executable,"-c",lock,self.shm],stdin=subprocess.PIPE,
                                  stderr=subprocess.PIPE) as locker:
                try:
                    self.ready(locker)
                    start = time.monotonic()
                    p.stdin.write(b"go\n")
                    p.stdin.flush()
                    self.ready(p)
                    self.assertGreaterEqual(time.monotonic()-start,4.1)
                finally:
                    locker.communicate(b"go\n",timeout=5)
            self.resume(p,b"-2\n4\n")
        self.assertEqual(state(self.db),self.old)

    def test_reject(self):
        for name in ["absent.db","../"+self.path.name,str(self.path),"a"*248]:
            self.run_guest("read",b"",name,3)
        self.assertFalse((self.path.parent/"absent.db").exists())
        with closing(sqlite3.connect(self.path.parent/"wrong.db")) as stock:
            stock.executescript("PRAGMA journal_mode=WAL; CREATE TABLE state_floor(singleton,version);"
                                "INSERT INTO state_floor VALUES(1,40);")
            self.run_guest("read",b"","wrong.db",3)
            self.assertEqual(stock.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.db.execute("UPDATE state_floor SET version=-1")
        self.run_guest("read",b"-1\n")
        self.db.execute("UPDATE state_floor SET version=4")
        self.assertEqual(state(self.db),self.old)

    def test_bindings(self):
        sql = "SELECT max_version FROM memory_meta WHERE worker = ? AND binding = ? AND entity_key = ?"
        self.db.executemany("INSERT INTO memory_meta VALUES('w','b',?,?,1)",
                            [("a\0b",101),("",102),("-123",103)])
        expected = bytearray()
        for entity in ["a\0b","absent","","a\0b",None,-123,b"a\0b",None]:
            row = self.db.execute(sql,("w","b",entity)).fetchone()
            expected.extend(f"{row[0] if row else 0}\n".encode())
        before = state(self.db)
        self.run_guest("meta",bytes(expected))
        self.assertEqual(state(self.db),before)
