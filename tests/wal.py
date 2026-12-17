"""Read matched immutable WAL copies from independent stock SQLite producers."""
from contextlib import closing
from pathlib import Path
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import unittest

import dd_oracle

EXE = dd_oracle.ROOT / "out/wal-example"


def view(test, base, wal, fail=None):
    with TemporaryDirectory() as directory:
        db, log = (Path(directory) / name for name in ("database.copy", "wal.copy"))
        db.write_bytes(base)
        log.write_bytes(wal)
        p = subprocess.run([EXE, "--allow-files", ".", "--"], cwd=directory,
                           capture_output=True, timeout=8)
        test.assertEqual((db.read_bytes(), log.read_bytes()), (base, wal))
        if fail:
            test.assertNotEqual(p.returncode, 0)
            test.assertIn(fail, p.stderr)
            test.assertFalse(p.stdout)
            return
        test.assertEqual(p.returncode, 0, p.stderr)
        frames, commit, tail = map(int, p.stderr.split())
        test.assertEqual(p.stdout[18:20], b"\x02\x02")
        return p.stdout, frames, commit, tail


def stock_view(test, base, wal, sql):
    with TemporaryDirectory() as directory:
        path = Path(directory) / "stock.db"
        path.write_bytes(base)
        if wal:
            path.with_suffix(".db-wal").write_bytes(wal)
        with closing(sqlite3.connect(path)) as db:
            test.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            return db.execute(sql).fetchall()


class TestWal(unittest.TestCase):
    def fixture(self, width=4096):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "test.db"
        self.log = self.path.with_suffix(".db-wal")
        db = sqlite3.connect(self.path, isolation_level=None)
        self.addCleanup(db.close)
        db.execute(f"PRAGMA page_size={width}")
        self.assertEqual(db.execute("PRAGMA journal_mode=WAL").fetchone(), ("wal",))
        db.executescript("""
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE t (v BLOB);
            INSERT INTO t VALUES (x'1122');
            UPDATE t SET v=x'3344';
        """)
        return db

    def test_prefixes(self):
        for width in (512,4096,65536):
            db = self.fixture(width)
            base, log = self.path.read_bytes(), self.log.read_bytes()
            step = width+24
            sql = "SELECT rowid,* FROM t"
            for end in (len(log), len(log)-1, len(log)-step, len(log)-step-1):
                with self.subTest(width=width, end=end):
                    snapshot, frames, commit, tail = view(self, base, log[:end])
                    self.assertEqual(frames, (end-32)//step)
                    self.assertEqual(commit, frames)
                    self.assertEqual(tail, (end-32)%step)
                    self.assertEqual(stock_view(self, snapshot, None, sql),
                                     stock_view(self, base, log[:end], sql))
            db.close()

    def test_reuse(self):
        db = self.fixture()
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(RESTART)").fetchone()[0], 0)
        old = self.log.read_bytes()
        db.execute("UPDATE t SET v=x'ff'")
        base, log = self.path.read_bytes(), self.log.read_bytes()
        self.assertNotEqual(log[16:24], old[16:24])
        self.assertEqual(len(log), len(old))
        snapshot, frames, commit, tail = view(self, base, log)
        self.assertEqual((frames,commit,tail), (1,1,len(log)-32-4120))
        self.assertEqual(stock_view(self, snapshot, None, "SELECT * FROM t"), [(b"\xff",)])
        self.assertEqual(stock_view(self, base, log[:32], "SELECT * FROM t"), [(b"3D",)])
        self.assertEqual(view(self, base, log[:32]), (base,0,0,0))

    def test_damage(self):
        self.fixture()
        base, log = self.path.read_bytes(), self.log.read_bytes()
        for offset, message in [(0,b"unsupported WAL"), (4,b"unsupported WAL"),
                                (16,b"header checksum"), (24,b"header checksum"),
                                (32,b"frame checksum"), (48,b"frame checksum"),
                                (len(log)-1,b"frame checksum")]:
            bad = bytearray(log)
            bad[offset] ^= 1
            view(self, base, bad, message)
        view(self, base, log[:31], b"invalid WAL length")
        view(self, base[:-1], log, b"geometry")
        view(self, base[:18]+b"\x01\x01"+base[20:], log, b"expected immutable")

    def test_opposite_endian(self):
        # Exercise both orders with a long checksum chain containing
        # high words, frequent carries and different bytes in each lane.
        from wal_append import checksum
        db = self.fixture()
        payload = (bytes(range(256))+b"\xff"*255+b"\x80")*2048
        db.execute("UPDATE t SET v=?",(payload,))
        base, native = self.path.read_bytes(), self.log.read_bytes()
        self.assertEqual(checksum(native),native)
        self.assertGreater(len(native),256*4120)
        sql = "SELECT * FROM t"
        for order in (0x82,0x83):
            with self.subTest(order=order):
                log = checksum(native[:3]+bytes([order])+native[4:])
                self.assertEqual(stock_view(self,base,log,sql),[(payload,)])
                snapshot,frames,commit,tail = view(self,base,log)
                self.assertEqual((frames,commit,tail),((len(log)-32)//4120,frames,0))
                self.assertEqual(stock_view(self,snapshot,None,sql),[(payload,)])
                short = log[:-1]
                prior = view(self,base,short)[0]
                self.assertEqual(stock_view(self,base,short,sql),[(b"3D",)])
                self.assertEqual(stock_view(self,prior,None,sql),[(b"3D",)])
                bad = bytearray(log)
                bad[-1] ^= 0x80
                view(self,base,bad,b"frame checksum")

    def test_dd_spill(self):
        reference = dd_oracle.StockContract()
        self.addCleanup(reference.doCleanups)
        reference.setUp()
        path = reference.path
        db = reference.db
        log = path.with_suffix(".db-wal")
        base, committed = path.read_bytes(), log.read_bytes()
        self.assertLess(len(base), 12*4096)
        writer = reference.connect(path)
        writer.executescript("""
            PRAGMA cache_size=1;
            PRAGMA cache_spill=1;
            BEGIN IMMEDIATE;
            UPDATE worker_kv SET value=x'00';
            UPDATE memory_state SET value=x'11';
            UPDATE memory_meta SET max_version=99;
            UPDATE memory_commands SET result_blob=x'22';
        """)
        # Sole writer is idle between statements. There is no live copy protocol.
        frozen = log.read_bytes()
        self.assertGreater(len(frozen), len(committed))
        snapshot, frames, commit, tail = view(self, base, frozen)
        self.assertGreater(frames, commit)
        self.assertEqual(32+commit*4120, len(committed))
        self.assertEqual(tail, 0)
        self.assertEqual(len(snapshot), 12*4096)
        self.assertEqual(snapshot, view(self, base, committed)[0])
        restored = reference.root / "view.db"
        restored.write_bytes(snapshot)
        with closing(sqlite3.connect(restored)) as actual:
            self.assertEqual(actual.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            for table in ["sqlite_schema", *dd_oracle.TABLES]:
                sql = f"SELECT rowid,* FROM {table} ORDER BY rowid"
                self.assertEqual(actual.execute(sql).fetchall(), db.execute(sql).fetchall())
        self.assertEqual((path.read_bytes(), log.read_bytes()), (base, frozen))
        writer.rollback()
