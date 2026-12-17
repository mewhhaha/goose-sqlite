"""DD SQL worker on routed stock shards larger than the image adapter."""
from contextlib import closing
from itertools import count, islice
from pathlib import Path
import random
import sqlite3
import struct
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_oracle import route
from dd_sql import CMD
from dd_storage import index, run, shard
from dd_write import apply, batch
from wal_append import STEP, raw


def routed(prefix, total):
    bucket = index("x")
    candidates = (f"{prefix}/{i:07d}" for i in count())
    return list(islice((k for k in candidates if route(b"w", b"b", k.encode()) == bucket), total))


ACCOUNTS = routed("tenant/accounts", 640)
INVOICES = routed("tenant/invoices/2026/paid", 256)


def invoices(n):
    return [(k, b"p"*64 if i%7 else b"", int(i%7 == 0), n-i-1)
            for i,k in enumerate(INVOICES[:n])]


def snapshot(db):
    return (db.execute("SELECT version FROM state_floor").fetchone()[0],
            db.execute("SELECT rowid,* FROM worker_kv ORDER BY rowid").fetchall())


def shape(db):
    return dict(db.execute("""SELECT name,count(*) FROM dbstat
        WHERE name IN ('worker_kv','sqlite_autoindex_worker_kv_1') GROUP BY name"""))


class TestGroupedKV(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        run(self.root,"init","x")
        self.path = shard(self.root,"x")
        self.wal = self.path.with_suffix(".db-wal")
        self.cmd = [*CMD,"disposable-write",self.path.name,"raw"]
        self.db = self.connect(self.path)
        self.db.execute("BEGIN")
        self.db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(900),'text',0,1)",
                            ((k,) for k in ACCOUNTS))
        self.db.execute("UPDATE state_floor SET version=1")
        self.db.commit()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertGreater(self.path.stat().st_size,128*4096)
        self.ref = self.connect(":memory:")
        self.db.backup(self.ref)

    def connect(self,path):
        db = sqlite3.connect(path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        db.execute("PRAGMA wal_autocheckpoint=0")
        return db

    def verify(self,db,expected):
        self.assertEqual(snapshot(db),expected)
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        pages = db.execute("PRAGMA page_count").fetchone()[0]
        free = db.execute("PRAGMA freelist_count").fetchone()[0]
        self.assertEqual(db.execute("SELECT count(*),count(distinct pageno) FROM dbstat").fetchone(),
                         (pages-free,pages-free))

    def write(self,hint,total,ops,reject=False):
        before = raw(self.wal)
        p = subprocess.run(self.cmd,cwd=self.path.parent,input=batch(hint,total,ops),
                           capture_output=True,env={},timeout=15)
        self.assertEqual((p.returncode,p.stderr),(7 if reject else 0,b""))
        log = raw(self.wal)
        if reject:
            self.assertEqual((p.stdout,log),(b"",before))
            self.verify(self.db,snapshot(self.ref))
            return 0
        self.assertEqual(p.stdout,apply(self.ref,hint,total,ops))
        self.assertTrue(log.startswith(before))
        frames = log[len(before) or 32:]
        self.assertEqual(len(frames)%STEP,0)
        entries = [struct.unpack_from(">II",frames,i) for i in range(0,len(frames),STEP)]
        self.assertTrue(3 <= len(entries) <= 12,entries)
        self.assertEqual(len({n for n,_ in entries}),len(entries))
        self.assertIn((2,0),entries)
        self.assertTrue(all(end == 0 for _,end in entries[:-1]))
        self.assertEqual(entries[-1],(1,self.db.execute("PRAGMA page_count").fetchone()[0]))
        self.verify(self.db,snapshot(self.ref))
        return len(entries)

    def restart(self):
        run(self.root,"checkpoint","x")
        self.assertEqual(self.wal.stat().st_size,0)
        self.db.close()
        self.db = self.connect(self.path)
        self.verify(self.db,snapshot(self.ref))
        self.assertEqual(int(run(self.root,"init","x").split()[-1]),snapshot(self.ref)[0])

    def test_split(self):
        old = snapshot(self.db)
        prior = shape(self.db)
        reader = self.connect(self.path)
        reader.execute("BEGIN")
        self.verify(reader,old)
        self.assertEqual(self.write(2,96,invoices(96)),12)
        self.verify(reader,old)
        with closing(sqlite3.connect(self.path)) as latest:
            self.verify(latest,snapshot(self.ref))
            self.assertTrue(all(shape(latest)[k] > n for k,n in prior.items()))
        reader.rollback()
        reader.close()
        self.restart()

    def test_mixed(self):
        # Include adjacent coalescing gaps and separated visits to a key.
        k,j = INVOICES[:2]
        self.write(8,7,[(k,b"before",0,5),(j,b"other",0,4),(k,b"",1,2),
                        (j,b"",1,1),(k,b"after",0,0)])
        self.assertEqual(self.db.execute("SELECT version,deleted FROM worker_kv WHERE key IN (?,?) ORDER BY key",
                                         (k,j)).fetchall(),[(15,0),(14,1)])
        rng = random.Random(80751)
        for i in range(24):
            n = rng.randrange(3,18)
            positions = sorted(rng.sample(range(1,n),n//2))+[n]
            ops = []
            for pos in positions:
                key = rng.choice(INVOICES[:21])
                delete = rng.randrange(5) == 0
                ops.append((key,b"" if delete else rng.randbytes(rng.randrange(1,250)),int(delete),n-pos))
            if i%3 == 0:
                self.assertEqual(apply(self.db,1,n,ops),apply(self.ref,1,n,ops))
            else:
                self.write(1,n,ops)
            if i in (10,23):
                self.restart()

    def test_space(self):
        # Insert first, then replace all payloads with DD tombstones.
        # Reuse the just-retired leaves both within and across commits.
        first = INVOICES[:4]
        def change(keys,value):
            return [(k,value,int(not value)) for k in keys]
        def commit(ops):
            n = len(ops)
            self.write(1,n,[(*op,n-i-1) for i,op in enumerate(ops)])
            return (self.db.execute("PRAGMA page_count").fetchone()[0],
                    self.db.execute("PRAGMA freelist_count").fetchone()[0])
        grow = change(first,b"g"*2900)
        drop = change(first,b"")
        extent,free = commit(grow+drop+grow)
        self.assertEqual(free,0)
        pages,free = commit(drop)
        self.assertEqual(pages,extent)
        self.assertGreater(free,0)
        self.restart()
        self.assertEqual(commit(grow),(extent,0))
        self.restart()

    def test_limits(self):
        # Distinct-page overflow and a late unsupported record must not
        # publish the floor or any of the earlier, individually valid rows.
        self.write(2,128,invoices(128),True)
        k,j = INVOICES[:2]
        self.write(2,2,[(k,b"ok",0,1),(j,bytes(4061),0,0)],True)
        self.write(2,2,[(k,b"ok",0,1),(j,b"oops",0,1)],True)
        self.write(2,2,[(k,b"ok",0,1)],True)
        self.write(2,257,[(k,b"oops",0,0)],True)
        # 256 alternating mutations revisit a few pages without exhausting
        # the dirty budget. Check the independently assigned final versions.
        ops = [(INVOICES[i%8],bytes([i])*48,0,255-i) for i in range(256)]
        frames = self.write(2,256,ops)
        print("window group 256 operations, distinct WAL frames",frames,flush=True)
        self.restart()
