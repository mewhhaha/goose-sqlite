"""Physical I/O and stock SQLite oracles for bounded DD statements."""
from pathlib import Path
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_cache import READ
from dd_oracle import result
from dd_sql import CMD
from dd_storage import run, shard


class TestWindow(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        run(self.root,"init","x")
        self.cache = self.root/"cache.db"
        self.state = shard(self.root,"x")

    def seed(self,path,count,size):
        db = sqlite3.connect(path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        db.execute("PRAGMA wal_autocheckpoint=0")
        db.execute("BEGIN")
        if path==self.cache:
            db.executemany("INSERT INTO cache_entries VALUES('ns',?,201,'{}',zeroblob(?),'',NULL,42)",
                           [(f"k{i:06d}",size) for i in range(count)])
        else:
            db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(?),'raw',0,1)",
                           [(f"k{i:06d}",size) for i in range(count)])
            db.execute("INSERT INTO worker_kv VALUES('w','b','k',x'616263','raw',0,2)")
            db.execute("UPDATE state_floor SET version=2")
        db.commit()
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertGreater(path.stat().st_size,128*4096)
        return db

    def trace(self,path,*command,stdin=b""):
        trace = self.root/"trace"
        proc = subprocess.run(["strace","-qq","-yy","-e","trace=pread64,pwrite64","-o",trace,
                               *CMD,*command],cwd=path.parent,input=stdin,env={},capture_output=True,timeout=20)
        self.assertEqual((proc.returncode,proc.stderr),(0,b""))
        lines = trace.read_text().splitlines()
        base = [int(s.split(" = ")[-1]) for s in lines if s.startswith("pread64(") and f"<{path}>" in s]
        self.assertTrue(base)
        self.assertEqual(set(base),{4096})
        self.assertLessEqual(len(base),32)
        print("window",command[0],path.stat().st_size,"base bytes read",sum(base),flush=True)
        return proc.stdout

    def test_cache_read(self):
        for count in (256,4096):
            dest = self.root/str(count)
            dest.mkdir()
            run(dest,"init")
            self.cache = dest/"cache.db"
            db = self.seed(self.cache,count,5610)
            k = f"k{count-1:06d}"
            expected = result(db.execute(READ,("ns",k)).fetchall(),5)
            args = ("disposable-storage","cache","raw","ns",k)
            self.assertEqual(self.trace(self.cache,*args),expected)
            db.execute("UPDATE cache_entries SET body=randomblob(5610) WHERE cache_key=?",(k,))
            changed = result(db.execute(READ,("ns",k)).fetchall(),5)
            self.assertNotEqual(changed,expected)
            self.assertEqual(self.trace(self.cache,*args),changed)
            db.close()
            self.assertEqual(self.trace(self.cache,*args),changed)
            self.assertEqual(run(dest,"cache","get","ns","missing"),b"null")

    def test_kv_read(self):
        db = self.seed(self.state,2048,2400)
        self.assertEqual(self.trace(self.state,"disposable-observe",self.state.name,stdin=b"fetch\n"),b"3\nabc")
        db.execute("UPDATE worker_kv SET value=x'7879' WHERE key='k'")
        self.assertEqual(self.trace(self.state,"disposable-observe",self.state.name,stdin=b"fetch\n"),b"2\nxy")
        db.close()
        self.assertEqual(run(self.root,"init","x").split()[-1],b"2")

    def test_ceiling(self):
        # A sparse oversized file must fail before allocating its extent.
        db = self.seed(self.cache,256,5610)
        db.close()
        before = self.cache.read_bytes()
        with self.cache.open("r+b") as f:
            f.truncate(128*1024*1024+4096)
        run(self.root,"init",rc=3)
        self.assertEqual(self.cache.stat().st_size,128*1024*1024+4096)
        with self.cache.open("rb") as f:
            self.assertEqual(f.read(len(before)),before)
        self.assertFalse(self.cache.with_suffix(".db-wal").exists())
