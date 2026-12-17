"""Stock-packed boundary trees exercised by the direct DD executor."""
from contextlib import closing
from pathlib import Path
import random
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_cache import payload
from dd_sql import CMD
from dd_storage import run, shard
from dd_write import apply, batch


def key(i,width):
    return f"k{i:06d}"+"s"*width


def height(db,name):
    return db.execute("""SELECT max(length(path)-length(replace(path,'/','')))
                       FROM dbstat WHERE name=?""",(name,)).fetchone()[0]


class TestTree(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        run(self.root,"init","x")

    def seed(self,count,width,kv=False):
        self.path = shard(self.root,"x") if kv else self.root/"cache.db"
        self.wal = self.path.with_suffix(".db-wal")
        self.table = "worker_kv" if kv else "cache_entries"
        self.index = f"sqlite_autoindex_{self.table}_1"
        db = sqlite3.connect(self.path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        db.execute("PRAGMA wal_autocheckpoint=0")
        sql = ("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(2400),'text',0,1)" if kv else
               "INSERT INTO cache_entries VALUES('ns',?,201,'{}',zeroblob(2400),'',NULL,42)")
        db.execute("BEGIN")
        db.executemany(sql,((key(i,width),) for i in range(count)))
        if kv:
            db.execute("UPDATE state_floor SET version=1")
        db.commit()
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertGreater(self.path.stat().st_size,128*4096)
        self.assertEqual(db.execute("PRAGMA freelist_count").fetchone(),(0,))
        self.roots = db.execute("SELECT name,rootpage FROM sqlite_schema ORDER BY rowid").fetchall()
        self.assertEqual(self.wal.stat().st_size,0)
        return db

    def verify(self,db):
        self.assertEqual(db.execute("SELECT name,rootpage FROM sqlite_schema ORDER BY rowid").fetchall(),self.roots)
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        total, = db.execute("PRAGMA page_count").fetchone()
        free, = db.execute("PRAGMA freelist_count").fetchone()
        live,unique = db.execute("SELECT count(*),count(distinct pageno) FROM dbstat").fetchone()
        self.assertEqual((live,unique),(total-free,total-free))
        return (height(db,self.table),height(db,self.index),total,free)

    def cache(self,count,width,depth,frames):
        db = self.seed(count,width)
        k = key(count,width)
        old = self.verify(db)
        put = ("cache","put","ns",k,payload(b"x"*2400))
        db.execute("BEGIN")
        self.assertEqual(db.execute("SELECT count(*) FROM cache_entries").fetchone(),(count,))
        self.assertEqual(run(self.root,*put),b"1\n")
        self.assertEqual(self.wal.stat().st_size,32+frames*4120)
        self.assertEqual(self.verify(db),old)
        with closing(sqlite3.connect(self.path)) as new:
            grown = self.verify(new)
            self.assertEqual(grown[:2],depth)
            self.assertEqual(new.execute("SELECT rowid,body FROM cache_entries WHERE cache_key=?",(k,)).fetchall(),
                             [(count+1,b"x"*2400)])
        db.rollback()
        run(self.root,"checkpoint")
        self.assertEqual(self.path.stat().st_size,grown[2]*4096)
        db.close()
        with closing(sqlite3.connect(self.path,isolation_level=None)) as reopened:
            self.assertEqual(self.verify(reopened),grown)
            self.assertEqual(run(self.root,"cache","delete","ns",k),b"1\n")
            shrunk = self.verify(reopened)
            self.assertEqual(shrunk,(*old[:2],grown[2],grown[2]-old[2]))
            self.assertGreater(shrunk[3],0)
            run(self.root,"checkpoint")
        with closing(sqlite3.connect(self.path,isolation_level=None)) as fresh:
            self.assertEqual(self.verify(fresh),shrunk)
            self.assertEqual(run(self.root,*put),b"1\n")
            self.assertEqual(self.verify(fresh),grown)
            fresh.execute("UPDATE cache_entries SET status=205 WHERE cache_key=?",(k,))
            self.assertEqual(run(self.root,"cache","delete","ns",k),b"1\n")
            self.assertEqual(self.verify(fresh),shrunk)
        print("tree cache",old,grown,shrunk,"dirty",frames,flush=True)

    def test_rowid(self):
        self.cache(527,0,(3,2),6)

    def test_index(self):
        self.cache(124,960,(2,4),10)

    def test_limit(self):
        self.cache(624,960,(3,5),12)

    def kv(self,count,ok):
        db = self.seed(count,960,True)
        old = self.verify(db)
        ref = sqlite3.connect(":memory:",isolation_level=None)
        self.addCleanup(ref.close)
        db.backup(ref)
        ops = [(key(count,960),b"m"*2400,0,0)]
        p = subprocess.run([*CMD,"disposable-write",self.path.name,"raw"],cwd=self.path.parent,env={},
                           input=batch(1,1,ops),capture_output=True,timeout=10)
        self.assertEqual((p.returncode,p.stderr),(0 if ok else 7,b""))
        if ok:
            self.assertEqual(p.stdout,apply(ref,1,1,ops))
            self.assertEqual(self.wal.stat().st_size,32+11*4120)
            self.assertEqual(self.verify(db)[1],old[1]+1)
        else:
            self.assertEqual(self.wal.stat().st_size,0)
            self.assertEqual(self.verify(db),old)
        for query in ("SELECT rowid,* FROM worker_kv ORDER BY rowid","SELECT * FROM state_floor"):
            self.assertEqual(db.execute(query).fetchall(),ref.execute(query).fetchall())
        run(self.root,"checkpoint","x")
        db.close()
        with closing(sqlite3.connect(self.path)) as reopened:
            self.verify(reopened)
            self.assertEqual(reopened.execute("SELECT version FROM state_floor").fetchone(),(2 if ok else 1,))

    def test_kv(self):
        self.kv(124,True)

    def test_over(self):
        # The KV floor adds a thirteenth distinct page to the same cascade.
        self.kv(624,False)

    def test_promoted(self):
        db = self.seed(155,960)
        order = list(range(155))
        random.Random(917).shuffle(order)
        expected = {key(i,960) for i in order}
        for i in order:
            k = key(i,960)
            self.assertEqual(run(self.root,"cache","delete","ns",k),b"1\n",i)
            expected.remove(k)
            self.verify(db)
            self.assertEqual({r[0] for r in db.execute("SELECT cache_key FROM cache_entries")},expected)
            if len(expected)%40==0:
                run(self.root,"checkpoint")
        self.assertEqual(self.verify(db)[:2],(1,1))
        for i in range(24):
            self.assertEqual(run(self.root,"cache","put","ns",key(i,960),payload(b"a"*2400)),b"1\n")
        self.assertEqual(self.verify(db)[2],self.path.stat().st_size//4096)
