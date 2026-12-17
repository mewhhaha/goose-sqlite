"""Only stock SQLite recovers the matching base and WAL. Never copy SHM."""
from contextlib import closing
from pathlib import Path
import sqlite3
import struct
import subprocess
from tempfile import TemporaryDirectory
import unittest

import dd_oracle

CMD = [dd_oracle.ROOT / "out/wal-write", "--allow-files", ".", "--"]
STEP = 4120


def raw(path):
    # Closing a second descriptor in the owning process drops POSIX locks.
    return subprocess.check_output(["cat", path], timeout=5)


def state(db):
    rows = {t: db.execute(f"SELECT rowid,* FROM {t} ORDER BY rowid").fetchall()
            for t in ["sqlite_schema", *dd_oracle.TABLES]}
    indexed = db.execute("""SELECT rowid,* FROM worker_kv INDEXED BY sqlite_autoindex_worker_kv_1
                            WHERE worker='w' AND binding='b' AND key='73'""").fetchall()
    if indexed != [r for r in rows["worker_kv"] if r[1:4] == ("w","b","73")]:
        raise AssertionError("PK lookup disagrees with table")
    if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
        raise AssertionError("stock integrity failure")
    return rows


def recover(base, log, mutate=False):
    with TemporaryDirectory() as tmp:
        path = Path(tmp)/"shard.db"
        path.write_bytes(base)
        path.with_suffix(".db-wal").write_bytes(log)
        with closing(sqlite3.connect(path, isolation_level=None)) as db:
            if mutate:
                db.executescript("""BEGIN IMMEDIATE;
                    UPDATE state_floor SET version=5;
                    INSERT INTO worker_kv VALUES ('w','b','73',x'610062','binary',0,5);
                    COMMIT;""")
            return state(db)


def checksum(log):
    """Independent Python checksum for the full generation, including header."""
    buf = bytearray(log)
    order = ">" if buf[3] & 1 else "<"
    a = b = 0
    for pos in range(32-STEP, len(buf), STEP):
        if pos < 0:
            data, dst = buf[:24], 24
        else:
            data, dst = buf[pos:pos+8]+buf[pos+24:pos+STEP], pos+16
        for x,y in struct.iter_unpack(order+"II", data):
            a = (a+x+b) & 0xffffffff
            b = (b+y+a) & 0xffffffff
        struct.pack_into(">II", buf, dst, a, b)
    return bytes(buf)


class Fixture(unittest.TestCase):
    def setUp(self):
        self.ref = dd_oracle.StockContract()
        self.addCleanup(self.ref.doCleanups)
        self.ref.setUp()
        self.path = self.ref.path
        self.wal = self.path.with_suffix(".db-wal")
        self.shm = self.path.with_suffix(".db-shm")
        self.db = self.ref.db
        self.db.executescript("PRAGMA busy_timeout=0; PRAGMA wal_autocheckpoint=0; PRAGMA synchronous=FULL;")
        self.assertEqual(dd_oracle.route(b"w",b"b",b"73"), self.ref.shard)
        self.old = state(self.db)
        self.base, self.prefix = raw(self.path), raw(self.wal)
        self.assertEqual(recover(self.base, self.prefix), self.old)
        self.new = recover(self.base, self.prefix, True)

    def encode(self, prefix, refuse=False, args=("encode",)):
        root = self.ref.root
        base, log = root/"database.copy", root/"wal.copy"
        base.write_bytes(self.base)
        log.write_bytes(prefix)
        p = subprocess.run([*CMD, *args], cwd=root, capture_output=True, timeout=10)
        self.assertEqual((p.returncode,p.stderr), (3 if refuse else 0,b""))
        self.assertEqual((base.read_bytes(),log.read_bytes()), (self.base,prefix))
        self.assertEqual(len(p.stdout), 0 if refuse else 4*STEP)
        return p.stdout


class TestAppend(Fixture):
    def test_recovery(self):
        for order in (0x82,0x83):
            prefix = checksum(self.prefix[:3]+bytes([order])+self.prefix[4:])
            self.assertEqual(recover(self.base,prefix), self.old)
            suffix = self.encode(prefix)
            self.assertEqual(checksum(prefix+suffix),prefix+suffix)
            for i, page in enumerate((2,3,4,1)):
                offset = i*STEP
                self.assertEqual(struct.unpack_from(">II8s",suffix,offset),
                                 (page,12 if i==3 else 0,prefix[16:24]))
                for n in (1,16,23,24,2048,STEP-1,STEP):
                    cut = offset+n
                    with self.subTest(order=order,cut=cut):
                        self.assertEqual(recover(self.base,prefix+suffix[:cut]),
                                         self.new if cut==len(suffix) else self.old)
                for byte in (8,16,24,STEP-1):
                    bad = bytearray(suffix)
                    bad[offset+byte] ^= 1
                    self.assertEqual(recover(self.base,prefix+bad),self.old)

    def test_refuse(self):
        suffix = self.encode(self.prefix)
        for tail in (b"!",suffix[:STEP],suffix[:-1],suffix,bytes(STEP)):
            self.encode(self.prefix+tail,True)
        damaged = bytearray(self.prefix)
        damaged[-1] ^= 1
        self.encode(damaged,True)

    def test_positions(self):
        for a,b in [(0,1),(1,1),(3,2),(1,257),(-1,4)]:
            self.encode(self.prefix,True,("positions",str(a),str(b)))
        for a,b in [(1,2),(2,5),(128,256)]:
            suffix = self.encode(self.prefix,False,("positions",str(a),str(b)))
            with TemporaryDirectory() as tmp:
                path = Path(tmp)/"stock.db"
                path.write_bytes(self.base)
                path.with_suffix(".db-wal").write_bytes(self.prefix)
                with closing(sqlite3.connect(path)) as stock:
                    stock.execute("UPDATE state_floor SET version=MAX(version,7)+?",(b,))
                    stock.execute("INSERT INTO worker_kv VALUES ('w','b','73',x'610062','binary',0,?)",(7+a,))
                    stock.execute("UPDATE worker_kv SET value=x'',encoding='json',deleted=1,version=? "
                                  "WHERE worker='w' AND binding='b' AND key='k'",(7+b,))
                    stock.commit()
                    self.assertEqual(recover(self.base,self.prefix+suffix),state(stock))
