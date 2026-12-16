"""Recover disposable copies and compare with an independent stock first opener."""
from contextlib import closing
from pathlib import Path
import sqlite3
import struct
import subprocess
from tempfile import TemporaryDirectory

from wal_append import CMD, STEP, Fixture, checksum, raw, state


def pair(path,base,log):
    path.write_bytes(base)
    path.with_suffix(".db-wal").write_bytes(log)


def oracle(base,log):
    with TemporaryDirectory() as tmp:
        path = Path(tmp)/"stock.db"
        pair(path,base,log)
        with closing(sqlite3.connect(path)) as db:
            rows = state(db)
            return rows,raw(path.with_suffix(".db-shm"))


class TestScan(Fixture):
    def scan(self,log,expected=None):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"database.copy").write_bytes(self.base)
            (root/"wal.copy").write_bytes(log)
            p = subprocess.run([*CMD,"scan"],cwd=root,capture_output=True,timeout=10)
            self.assertEqual((root/"wal.copy").read_bytes(),log)
            self.assertEqual((root/"database.copy").read_bytes(),self.base)
            if expected is None:
                self.assertEqual((p.returncode,p.stdout,p.stderr),(3,b"",b""))
                return
            self.assertEqual((p.returncode,p.stderr),(0,b""))
            rows,index = oracle(self.base,log)
            self.assertEqual(rows,expected)
            self.assertEqual(len(index),32768)
            self.assertEqual(p.stdout[:32768],index)
            path = root/"recovered.db"
            path.write_bytes(p.stdout[32768:])
            with closing(sqlite3.connect(path)) as db:
                self.assertEqual(state(db),expected)

    def test_boundaries(self):
        for order in (0x82,0x83):
            prefix = checksum(self.prefix[:3]+bytes([order])+self.prefix[4:])
            suffix = self.encode(prefix)
            for i in range(4):
                for n in (0,1,16,23,24,1999,STEP-1,STEP):
                    cut = i*STEP+n
                    with self.subTest(order=order,cut=cut):
                        self.scan(prefix+suffix[:cut],self.new if cut==len(suffix) else self.old)

    def test_malformed(self):
        self.db.executescript("""BEGIN IMMEDIATE; UPDATE state_floor SET version=5;
            INSERT INTO worker_kv VALUES ('w','b','73',x'610062','binary',0,5); COMMIT;
            UPDATE state_floor SET version=6;""")
        log = raw(self.wal)
        self.scan(log,state(self.db))
        # A later complete transaction must not resurrect a broken chain.
        for pos in range(len(self.prefix),len(log),STEP):
            expected = self.new if pos==len(log)-STEP else self.old
            for byte in (0,4,8,15,16,23,24,STEP-1):
                bad = bytearray(log)
                bad[pos+byte] ^= 1
                self.scan(bad,expected)
            bad = bytearray(log)
            struct.pack_into(">I",bad,pos,0)
            self.scan(checksum(bad),expected)

    def test_reject(self):
        self.scan(self.prefix[:32])
        self.scan(self.prefix[:31])
        for byte in (0,4,8,16,24):
            damaged = bytearray(self.prefix)
            damaged[byte] ^= 1
            self.scan(damaged)
        self.scan(self.prefix+bytes(32+4062*STEP-len(self.prefix)+1))
