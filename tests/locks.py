"""Independent Linux byte-lock contract, outside the Goose adapter.

The Python process owns only POSIX locks. Each SQLite probe is a different
process so closing a SQLite connection cannot drop this process's locks.
"""
import fcntl
from pathlib import Path
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

ROOT = Path(__file__).resolve().parents[1]
PENDING = 0x40000000
RESERVED = PENDING + 1
SHARED = PENDING + 2
N = 510
SQL = """
import sqlite3,sys
db = sqlite3.connect(sys.argv[1], timeout=0, isolation_level=None)
try:
    if len(sys.argv) == 4:
        db.execute("BEGIN")
    db.execute(sys.argv[2]).fetchall()
except sqlite3.OperationalError as e:
    print(e.sqlite_errorcode, flush=True)
else:
    print(0, flush=True)
    sys.stdin.read()
finally:
    db.close()
"""


class TestKernelOracle(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "rollback.db"
        self.path.write_bytes(subprocess.check_output([ROOT/"out/goose-sqlite", "create-shard"]))
        self.fd = self.path.open("r+b")
        self.addCleanup(self.fd.close)

    def lock(self, mode, offset, count=1):
        fcntl.lockf(self.fd, mode if mode == fcntl.LOCK_UN else mode | fcntl.LOCK_NB, count, offset)

    def probe(self, sql, rc):
        p = subprocess.run([sys.executable, "-c", SQL, self.path, sql], input=b"",
                           capture_output=True, check=True, timeout=5)
        self.assertEqual(p.stdout.strip(), str(rc).encode(), p.stderr)

    def test_writer_and_pending(self):
        read = "SELECT * FROM state_floor"
        self.lock(fcntl.LOCK_SH, PENDING)
        self.lock(fcntl.LOCK_SH, SHARED, N)
        self.lock(fcntl.LOCK_UN, PENDING)
        self.lock(fcntl.LOCK_EX, RESERVED)
        self.probe(read, 0)
        self.probe("BEGIN IMMEDIATE", sqlite3.SQLITE_BUSY)
        self.lock(fcntl.LOCK_EX, PENDING)
        self.probe(read, sqlite3.SQLITE_BUSY)
        self.lock(fcntl.LOCK_EX, SHARED, N)
        self.probe(read, sqlite3.SQLITE_BUSY)
        self.lock(fcntl.LOCK_UN, PENDING, N+2)
        self.probe("BEGIN IMMEDIATE", 0)

    def test_stock_reader_prevents_upgrade(self):
        # A real stock reader retains its shared lock until EOF on the pipe.
        with subprocess.Popen([sys.executable, "-c", SQL, self.path,
                               "SELECT * FROM state_floor", "hold"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as p:
            try:
                self.assertEqual(p.stdout.readline(), b"0\n")
                self.lock(fcntl.LOCK_EX, RESERVED)
                self.lock(fcntl.LOCK_EX, PENDING)
                with self.assertRaises(BlockingIOError):
                    self.lock(fcntl.LOCK_EX, SHARED, N)
            finally:
                p.stdin.close()
                p.wait(timeout=5)
        self.assertEqual(p.returncode, 0)
        self.lock(fcntl.LOCK_EX, SHARED, N)
