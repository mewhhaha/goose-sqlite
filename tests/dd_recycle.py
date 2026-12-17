"""Kill DD inside WAL reuse, then cold-open independent SQL and Goose copies."""
from contextlib import closing
from pathlib import Path
import shutil
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_cache import payload
from dd_oracle import route
from dd_sql import CMD
from dd_storage import run, index, shard
from dd_write import batch
from freelist import audit
from wal_append import STEP, raw
from wal_recover import pair


class TestRecycle(unittest.TestCase):
    def seed(self,cache,index_mode=None):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.seed_dir = root/"seed"
        self.seed_dir.mkdir()
        self.trace = root/"trace"
        self.cache = cache
        self.body = bytes(range(256))*48
        self.keys = [] if cache else [next(str(i) for i in range(1024)
            if index(str(i)) == route(b"w",b"b",b"k"))]
        run(self.seed_dir,"init",*self.keys)
        self.relative = Path("cache.db") if cache else shard(Path(),self.keys[0])
        path = self.seed_dir/self.relative
        self.checkpoint = [*CMD,"disposable-storage","checkpoint",*self.keys]
        self.index_mode = index_mode
        if index_mode:
            return self.seed_index(path)
        self.frames = 5 if cache else 6
        self.query = ("SELECT rowid,body FROM cache_entries" if cache else
                      "SELECT rowid,value,version FROM worker_kv")
        self.pages = 6 if cache else 15
        with closing(sqlite3.connect(path,isolation_level=None)) as db:
            db.execute("PRAGMA wal_autocheckpoint=0")
            if cache:
                db.execute("INSERT INTO cache_entries VALUES('ns','k',200,'{}',zeroblob(12288),'',NULL,1)")
                db.execute("UPDATE cache_entries SET body=x'01'")
            else:
                db.execute("INSERT INTO worker_kv VALUES('w','b','k',zeroblob(12288),'raw',0,1)")
                db.execute("UPDATE worker_kv SET value=x'01'")
                db.execute("UPDATE state_floor SET version=1")
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            db.execute("UPDATE cache_entries SET body=x'02'" if cache else "UPDATE worker_kv SET value=x'02'")
            self.old = db.execute(self.query).fetchall()
            self.before = (self.pages,set(range(self.pages-2,self.pages+1)))
            self.after = (self.pages,set())
            self.assertEqual(audit(self,db),self.before)
            self.base,self.prefix = raw(path),raw(path.with_suffix(".db-wal"))
        self.new = [(1,self.body)] if cache else [(1,self.body,2)]
        pair(path,self.base,self.prefix)
        self.write = ([*CMD,"disposable-storage","cache","put","ns","k",payload(self.body)]
                      if cache else [*CMD,"disposable-write",path.name,"raw"])
        self.data = b"" if cache else batch(0,1,[("k",self.body,0,0)])

    def execute(self,name,checkpoint=False,fault=None):
        root = self.seed_dir.parent/name
        shutil.copytree(self.seed_dir,root)
        path = root/self.relative
        if checkpoint:
            pair(path,self.base,self.complete)
        inject = ["-e","inject="+fault] if fault else []
        cmd = self.checkpoint if checkpoint else self.write
        p = subprocess.run(["strace","-qq","-o",self.trace,"-e","trace=pwrite64,fsync,ftruncate",
                            *inject,*cmd],input=b"" if checkpoint else self.data,capture_output=True,
                           cwd=root if checkpoint else path.parent,timeout=15)
        lines = self.trace.read_text().splitlines()
        if fault:
            killed = "SIGKILL" in fault
            self.assertIn("SIGKILL" if killed else "INJECTED","".join(lines))
            if killed:
                self.assertEqual(p.returncode,-9)
            elif checkpoint:
                self.assertEqual(p.returncode,6)
            elif self.cache:
                self.assertEqual((p.returncode,p.stdout),(0,b"0\n"))
            else:
                self.assertEqual(p.returncode,7)
        else:
            self.assertEqual((p.returncode,p.stderr),(0,b""))
        return root,path,lines

    def compare(self,root,path,visible):
        cold = root/"twin.db"
        wal = path.with_suffix(".db-wal")
        pair(cold,raw(path),raw(wal))
        expected = self.new if visible else self.old
        with closing(sqlite3.connect(cold)) as db:
            self.assertEqual(db.execute(self.query).fetchall(),expected)
            inventory = audit(self,db)
        self.assertEqual(inventory,self.after if visible else self.before)
        # Real storage_init owns the cold reconstruction. It must permit
        # the very next checkpoint and a stock write on that same inode.
        inode = path.stat().st_ino
        run(root,"checkpoint",*self.keys)
        self.assertEqual(raw(wal),b"")
        self.assertEqual(path.stat().st_ino,inode)
        with closing(sqlite3.connect(path,isolation_level=None)) as db:
            self.assertEqual(db.execute(self.query).fetchall(),expected)
            self.assertEqual(audit(self,db),inventory)
            if self.index_mode:
                self.assertEqual(raw(path)[8192],2 if len(expected)>=5 else 10)
                if self.index_mode=="promote":
                    count = db.execute("""SELECT count(*) FROM dbstat WHERE
                        name='sqlite_autoindex_cache_entries_1' AND pagetype='internal'""").fetchone()
                    self.assertEqual(count,(3 if visible else 1,))
                db.execute("UPDATE cache_entries SET body=x'aa' WHERE rowid=1")
                audit(self,db)
                return
            if not self.cache:
                self.assertEqual(db.execute("SELECT version FROM state_floor").fetchone(),(1+visible,))
            db.execute("UPDATE cache_entries SET body=zeroblob(12288)" if self.cache else
                       "UPDATE worker_kv SET value=zeroblob(12288)")
            self.assertEqual(audit(self,db),(self.pages,set()))

    def schedule(self):
        root,path,lines = self.execute("commit")
        self.complete = raw(path.with_suffix(".db-wal"))
        self.assertEqual(self.complete[:len(self.prefix)],self.prefix)
        frames = self.frames
        self.assertEqual(len(self.complete),len(self.prefix)+frames*STEP)
        sizes = [int(line.split(" = ")[-1]) for line in lines if line.startswith("pwrite64(")]
        pre = len(sizes)-2*frames
        self.assertEqual(sizes,[1]*pre+[24,4096]*frames)
        sync = sum(s.startswith("fsync(") for s in lines)
        self.assertTrue(lines[-1].startswith("fsync("))
        self.compare(root,path,True)
        cuts = [(f"pwrite64:signal=SIGKILL:when={pre+i}",False) for i in range(1,2*frames+1)]
        cuts += [(f"pwrite64:error=ENOSPC:when={len(sizes)}",False),
                 (f"fsync:signal=SIGKILL:when={sync}",True),(f"fsync:error=EIO:when={sync}",True)]
        for i,(fault,visible) in enumerate(cuts):
            with self.subTest(fault=fault):
                root,path,_ = self.execute(f"wal{i}",fault=fault)
                self.compare(root,path,visible)

        root,path,lines = self.execute("checkpoint",True)
        self.assertEqual(raw(path.with_suffix(".db-wal")),b"")
        sizes = [int(line.split(" = ")[-1]) for line in lines if line.startswith("pwrite64(")]
        # The prefix may dirty a child retired by the final transaction.
        dirty = {self.complete[i:i+4] for i in range(32,len(self.complete),STEP)}
        self.assertEqual(sizes.count(4096),len(dirty))
        syncs = sum(s.startswith("fsync(") for s in lines)
        self.assertGreaterEqual(syncs,3)
        cuts = [f"pwrite64:signal=SIGKILL:when={i}" for i,size in enumerate(sizes,1) if size==4096]
        cuts += [f"fsync:signal=SIGKILL:when={i}" for i in range(1,syncs+1)]
        cuts += ["ftruncate:signal=SIGKILL:when=1","fsync:error=EIO:when=2"]
        for i,fault in enumerate(cuts):
            with self.subTest(checkpoint=fault):
                root,path,_ = self.execute(f"db{i}",True,fault)
                self.compare(root,path,True)

    def test_index(self):
        # Four long keys fit both roots. A fifth splits both, then removal
        # returns all four children. Exercise append, collapse and reuse.
        for mode in ("split","merge","refill","promote"):
            with self.subTest(mode=mode):
                self.seed(True,index_mode=mode)
                self.schedule()

    def seed_index(self,path):
        promote = self.index_mode=="promote"
        total = 25 if promote else 5
        keys = [f"{i:02d}"+"q"*840 for i in range(total)]
        merge = self.index_mode=="merge"
        self.query = "SELECT rowid,cache_key,body FROM cache_entries ORDER BY rowid"
        with closing(sqlite3.connect(path,isolation_level=None)) as db:
            count = 23 if promote else 5 if merge else 4
            db.executemany("INSERT INTO cache_entries VALUES('ns',?,200,'{}',x'01','',NULL,1)",
                           [(k,) for k in keys[:count]])
            if promote:
                self.assertEqual(run(self.seed_dir,"cache","put","ns",keys[23],payload(b"four")),b"1\n")
                self.assertEqual(db.execute("""SELECT count(*) FROM dbstat WHERE
                    name='sqlite_autoindex_cache_entries_1' AND pagetype='internal'""").fetchone(),(1,))
            if self.index_mode=="refill":
                db.execute("UPDATE cache_entries SET body=zeroblob(12288) WHERE rowid=1")
                db.execute("UPDATE cache_entries SET body=x'01' WHERE rowid=1")
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            db.execute("UPDATE cache_entries SET body=x'02' WHERE rowid=1")
            self.old = db.execute(self.query).fetchall()
            self.before = audit(self,db)
            self.base,self.prefix = raw(path),raw(path.with_suffix(".db-wal"))
            self.assertEqual(self.base[8192],2 if merge or promote else 10)
        pair(path,self.base,self.prefix)
        self.new = self.old[:-1] if merge else [*self.old,(total,keys[-1],b"new")]
        self.after = (18 if promote else 7,set(range(4,8)) if merge else set())
        self.frames = 18 if promote else 4 if merge else 7
        if self.index_mode=="refill":
            self.assertEqual(self.before,(6,{4,5,6}))
        self.write = [*CMD,"disposable-storage","cache","delete" if merge else "put","ns",keys[-1]]
        if not merge:
            self.write.append(payload(b"new"))
        self.data = b""

    def test_cache(self):
        self.seed(True)
        self.schedule()

    def test_shard(self):
        self.seed(False)
        self.schedule()

    def test_reject(self):
        for cache in (True,False):
            self.seed(cache)
            _,path,_ = self.execute("baseline")
            data = raw(path.with_suffix(".db-wal"))
            at = len(self.prefix)
            for label,offset in (("checksum",16),("body",81),("salt",8),
                                 ("partial-salt",STEP+8),("partial-size",STEP+7),
                                 ("duplicate",STEP+3)):
                with self.subTest(cache=cache,damage=label):
                    root = self.seed_dir.parent/label
                    shutil.copytree(self.seed_dir,root)
                    path = root/self.relative
                    damaged = bytearray(data[:at+STEP+24])
                    if label=="duplicate":
                        damaged[at+STEP:at+STEP+4] = damaged[at:at+4]
                    else:
                        damaged[at+offset] ^= 1
                    pair(path,self.base,damaged)
                    run(root,"init",*self.keys,rc=3 if cache else 4)
                    self.assertEqual(raw(path),self.base)
                    self.assertEqual(raw(path.with_suffix(".db-wal")),damaged)
