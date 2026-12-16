"""Differential synchronous DD traces against a separate direct-AOT candidate."""
from contextlib import closing
import sqlite3
import re
import select
import time
import subprocess
import unittest

import dd_oracle as oracle


class CandidateContract(unittest.TestCase):
    # Share the independent reference transport without inheriting its tests.
    setUp = oracle.StockContract.setUp
    connect = oracle.StockContract.connect
    run_consumer = oracle.StockContract.run_consumer

    def close_stock(self):
        for db in self.handles.values():
            db.close()
        self.handles.clear()

    def snapshot(self):
        self.fixture = self.root / "candidate"
        path = self.fixture / f"fixture/state/shard-{self.shard:02d}.db"
        path.parent.mkdir(parents=True)
        with closing(sqlite3.connect(path, isolation_level=None)) as dest:
            self.db.backup(dest)
            self.assertEqual(dest.execute("PRAGMA journal_mode=DELETE").fetchone(), ("delete",))
            self.assertEqual(self.contents(dest), self.contents(self.db))
        self.assertEqual(self.db.execute("PRAGMA journal_mode").fetchone(), ("wal",))
        return path

    def contents(self, db):
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
        return {name: db.execute(f"SELECT rowid,* FROM {name} ORDER BY rowid").fetchall()
                for name in ["sqlite_schema", *oracle.TABLES]}

    def candidate(self, path, key):
        cmd = [oracle.ROOT / "out/kv-candidate", "--allow-files", ".", "--", "disposable", key]
        p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=12)
        self.assertEqual(p.returncode, 0, (p.stderr, p.stdout))
        self.assertEqual(p.stdout, f"DONE {self.shard}\n".encode())
        self.assertEqual(list(path.parent.iterdir()), [path])

    def test_routed_group(self):
        path = self.snapshot()
        key = next(str(n) for n in range(1000)
                   if oracle.route(b"w", b"b", str(n).encode()) == self.shard)
        self.close_stock()
        self.run_consumer("kv", key)
        expected = self.contents(self.db)
        self.assertEqual(expected["state_floor"], [(1, 1, 9)])
        self.assertEqual(expected["worker_kv"], [
            (1,"w","b","k",b"latest","text",0,8), (2,"w","b",key,b"\xff\x00","raw",0,9)])
        self.close_stock()
        inode = path.stat().st_ino
        self.candidate(path, key)
        self.assertEqual(path.stat().st_ino, inode)
        with closing(sqlite3.connect(path)) as actual:
            self.assertEqual(self.contents(actual), expected)
        # Revert to the stock DD build on the exact candidate file. Verify both
        # KV entries and command replay before DD advances the persisted floor.
        self.root = self.fixture
        self.path = path
        self.run_consumer("reopen", key)
        reopened = self.contents(self.db)
        self.assertEqual(reopened["state_floor"], [(1, 1, 10)])
        self.assertEqual(reopened["worker_kv"][0], (1,"w","b","k",b"after restart","text",0,10))
        for table in ["sqlite_schema", *oracle.TABLES[2:]]:
            self.assertEqual(reopened[table], expected[table])

    def test_all_shards(self):
        keys = []
        for idx in range(32):
            parts = (b"a", b"bc") if idx % 2 else (b"ab", b"c")
            keys.append(next(f"δ{n}" for n in range(2000)
                             if oracle.route(*parts, f"δ{n}".encode()) == idx))
        self.close_stock()
        candidate = self.root / "candidate"
        candidate.mkdir()
        self.root = self.root / "reference"
        self.root.mkdir()
        self.path = self.root / f"fixture/state/shard-{self.shard:02d}.db"
        self.run_consumer("routes", *keys)
        expected = [self.contents(self.handles[3+i]) for i in range(32)]
        self.close_stock()

        empty = subprocess.check_output([oracle.CLI, "create-shard"], timeout=5)
        files = [candidate / f"shard-{i:02d}.db" for i in range(32)]
        for path in files:
            path.write_bytes(empty)
        cmd = [oracle.ROOT / "out/kv-candidate", "--allow-files", ".", "--", "routes", *keys]
        p = subprocess.run(cmd, cwd=candidate, capture_output=True, timeout=15)
        self.assertEqual(p.returncode, 0, (p.stderr, p.stdout))
        self.assertEqual(sorted(candidate.iterdir()), files)
        for i, path in enumerate(files):
            with closing(sqlite3.connect(path)) as actual:
                self.assertEqual(self.contents(actual), expected[i])
                self.assertEqual(actual.execute("SELECT key,value,version FROM worker_kv").fetchall(),
                                 [(keys[i], keys[i].encode(), 1)])

    def test_reader_isolation(self):
        path = self.snapshot()
        cmd = [oracle.ROOT / "out/kv-candidate", "--allow-files", ".", "--", "read"]

        def read(code, value):
            p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=12)
            self.assertEqual(p.returncode, code, p.stderr)
            self.assertEqual(p.stdout, value)

        with closing(sqlite3.connect(path, isolation_level=None)) as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("UPDATE worker_kv SET value=?", (b"changed",))
            read(0, b"latest")
            db.commit()
            read(0, b"changed")
            db.execute("BEGIN EXCLUSIVE")
            read(7, b"")
            db.rollback()
            read(0, b"changed")

    def test_busy_schedule(self):
        path = self.snapshot()
        before = path.read_bytes()
        trace = ["strace", "-qq", "-e", "trace=clock_nanosleep,nanosleep,fcntl"]
        cmd = [oracle.ROOT / "out/kv-candidate", "--allow-files", ".", "--", "put"]

        def delays(p):
            return [int(n) for n in re.findall(rb"tv_sec=0, tv_nsec=(\d+)", p.stderr)]

        with closing(sqlite3.connect(path, isolation_level=None)) as db:
            db.execute("BEGIN IMMEDIATE")
            stock = subprocess.run([*trace, "sqlite3", "-cmd", ".timeout 500", path, "BEGIN IMMEDIATE"],
                                   capture_output=True, timeout=10)
            self.assertIn(b"database is locked", stock.stderr)
            schedule = delays(stock)
            self.assertEqual(sum(schedule), 500_000_000)
            expected = []
            for n in range(8):
                if n:
                    expected.append(n * 5_000_000)
                expected.extend(schedule)
            candidate = subprocess.run([*trace, *cmd], cwd=path.parent, capture_output=True, timeout=12)
            self.assertEqual(candidate.returncode, 7, candidate.stderr)
            self.assertEqual(delays(candidate), expected)
            self.assertEqual(path.read_bytes(), before)
            self.assertFalse(path.with_suffix(".db-journal").exists())
            db.rollback()
        # No busy sleeps on a real I/O failure.
        failure = subprocess.run([*trace, "-e", "inject=fcntl:error=EIO:when=1", *cmd],
                                 cwd=path.parent, capture_output=True, timeout=5)
        self.assertIn(b"(INJECTED)", failure.stderr)
        self.assertEqual(failure.returncode, 7)
        self.assertEqual(delays(failure), [])
        self.assertEqual(path.read_bytes(), before)

    def test_reserve_and_upgrade(self):
        path = self.snapshot()
        trace = self.root / "wait.trace"
        cmd = ["strace", "-qq", "-o", trace, "-e", "trace=nanosleep",
               oracle.ROOT / "out/kv-candidate", "--allow-files", ".", "--", "hold"]

        def wait_for_sleep():
            until = time.monotonic() + 3
            while time.monotonic() < until:
                if trace.exists() and "nanosleep(" in trace.read_text():
                    return
                time.sleep(.005)
            self.fail("candidate did not wait for lock release")

        with closing(sqlite3.connect(path, isolation_level=None, timeout=0)) as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("UPDATE state_floor SET version=20")
            with subprocess.Popen(cmd, cwd=path.parent, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
                try:
                    wait_for_sleep()
                    # A subsequent poll may briefly hold SHARED between sleeps.
                    db.execute("PRAGMA busy_timeout=500")
                    db.commit()
                    db.execute("PRAGMA busy_timeout=0")
                    self.assertTrue(select.select([p.stdout], [], [], 3)[0])
                    self.assertEqual(p.stdout.readline(), b"reserved\n")
                    with self.assertRaisesRegex(sqlite3.OperationalError, "locked"):
                        db.execute("BEGIN IMMEDIATE")
                    db.execute("BEGIN")
                    self.assertEqual(db.execute("SELECT value FROM worker_kv").fetchone(), (b"latest",))
                    size = trace.stat().st_size
                    p.stdin.write(b"go\n")
                    p.stdin.flush()
                    until = time.monotonic() + 3
                    while time.monotonic() < until and trace.stat().st_size == size:
                        time.sleep(.005)
                    self.assertGreater(trace.stat().st_size, size)
                    self.assertFalse(path.with_suffix(".db-journal").exists())
                    db.rollback()
                    self.assertEqual(p.wait(timeout=5), 0)
                finally:
                    if p.poll() is None:
                        p.stdin.close()
                        db.rollback()
                        p.wait(timeout=10)
            self.assertEqual(db.execute("SELECT value,version FROM worker_kv").fetchone(), (b"winner",21))
            self.assertEqual(db.execute("SELECT version FROM state_floor").fetchone(), (21,))
            self.contents(db)
