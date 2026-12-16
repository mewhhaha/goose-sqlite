"""Differential synchronous DD traces against a separate direct-AOT candidate."""
from contextlib import closing
import sqlite3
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
        p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=5)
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
            p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=5)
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
