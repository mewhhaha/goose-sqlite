"""DD's first shard open is a sequence of autocommit statements."""
from contextlib import closing
from hashlib import sha256
from pathlib import Path
import re
import sqlite3
import tarfile
from tempfile import TemporaryDirectory
import unittest

from dd_storage import SHARD, shard
from dd_oracle import ROOT


def queries():
    digest = "abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67"
    archive = ROOT/"toolchain"/digest
    assert __debug__ and sha256(archive.read_bytes()).hexdigest()==digest
    with tarfile.open(archive,"r:gz") as tar:
        base = "dd-ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/"
        source = tar.extractfile(base+"dd_storage.goose").read().decode()
        host = tar.extractfile(base+"sqlite/host.goose").read().decode()
    body, = re.findall(r'^fn ensure_state_shard\(.*?^}',source,re.S|re.M)
    assert "if !init_state_shard_schema(db)" in body and "BEGIN" not in body
    assert "sql_finish(stmt);" in host and "return db_run(db, sql, params, true, out);" in host
    selects = re.findall(r'if sql_query\(db, "(.*?)", p, res\)',body)
    assert len(selects)==4 and all(t in q for t,q in zip(
        ["state_floor","worker_kv","memory_state","memory_meta"],selects))
    return selects


READS = queries()


class TestStartup(unittest.TestCase):
    def setUp(self):
        self.assertEqual(sqlite3.sqlite_version,"3.46.1")
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.path = shard(self.root,"x")
        self.path.parent.mkdir()
        self.writer = self.connect()
        self.writer.execute("PRAGMA journal_mode=WAL")
        self.writer.executescript("".join(SHARD))
        self.writer.execute("BEGIN")
        self.writer.executemany("INSERT INTO worker_kv VALUES ('w','b',?,?,'raw',0,3)",
                                [(str(i),bytes(800)) for i in range(1100)])
        self.writer.execute("INSERT INTO memory_state VALUES ('w','b','e','k',x'61','v1',0,4)")
        self.writer.execute("INSERT INTO memory_meta VALUES ('w','b','e',5,0)")
        self.writer.execute("COMMIT")
        self.assertEqual(self.checkpoint(),(0,0,0))
        self.assertGreater(self.path.stat().st_size,128*4096)
        self.advance(33)

    def connect(self):
        db = sqlite3.connect(self.path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        db.execute("PRAGMA wal_autocheckpoint=0")
        return db

    def advance(self,n):
        for i in range(n):
            self.writer.execute("UPDATE state_floor SET version=version+1")

    def checkpoint(self):
        return self.writer.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()

    def commit(self):
        self.writer.executescript("""
            BEGIN IMMEDIATE;
            UPDATE state_floor SET version=83;
            UPDATE worker_kv SET version=79 WHERE key='0';
            UPDATE memory_state SET version=81;
            UPDATE memory_meta SET max_version=82;
            COMMIT;""")

    def test_stock(self):
        old = self.connect()
        old.execute("BEGIN")
        self.assertEqual(old.execute(READS[0]).fetchall(),[(33,)])
        reader = self.connect()
        for sql in SHARD:
            reader.execute(sql).fetchall()
        self.assertEqual(reader.total_changes,0)
        visible = [reader.execute(READS[0]).fetchone()[0]]
        self.writer.executescript("BEGIN; UPDATE worker_kv SET version=777; ROLLBACK;")
        self.assertEqual(reader.execute(READS[1]).fetchall(),[(3,)])
        self.commit()
        visible.extend(reader.execute(q).fetchone()[0] for q in READS[1:])
        self.assertEqual(visible,[33,79,81,82])
        self.assertEqual([old.execute(q).fetchone()[0] for q in READS],[33,3,4,5])
        self.assertEqual(self.checkpoint()[0],1)
        old.rollback()
        self.assertEqual(self.checkpoint(),(0,0,0))
        self.advance(1)
        self.assertEqual(reader.execute(READS[0]).fetchall(),[(84,)])
        self.assertEqual(self.checkpoint(),(0,0,0))
        self.assertEqual(reader.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
