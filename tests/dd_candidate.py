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
