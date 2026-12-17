"""Grow an existing DD shard using the same direct-AOT pager as rollback mode."""
from contextlib import closing
import sqlite3
import struct
import subprocess

import dd_oracle
from wal_append import CMD, STEP, raw, state, recover, checksum
from wal_live import PinChecks
from wal_recover import Cold, oracle, pair

PAGE = 4096
INDEX = "sqlite_autoindex_worker_kv_1"
TRUNCATE = "PRAGMA wal_checkpoint(TRUNCATE)"


class Growth(Cold,PinChecks):
    def seed(self,index=False,fresh=False):
        self.cmd = [CMD[0].with_name("wal-read"),*CMD[1:],"disposable",self.path.name]
        self.tree = INDEX if index else "worker_kv"
        self.original = 14 if index else 12
        self.final = self.original+2
        if index:
            # Nine independently routed 441-byte keys leave three bytes
            # on the stock PK root. Preserve the exact DD schema and rows.
            keys = [str(i).zfill(441) for i in range(2048)]
            keys = [k for k in keys if dd_oracle.route(b"w",b"b",k.encode())==self.ref.shard][:9]
            self.assertEqual(len(keys),9)
            self.db.execute("DELETE FROM worker_kv")
            self.db.executemany("INSERT INTO worker_kv VALUES('w','b',?,x'','raw',0,3)",[(k,) for k in keys])
        else:
            self.db.execute("UPDATE worker_kv SET value=zeroblob(4044)")
        self.assertEqual(self.db.execute(TRUNCATE).fetchone(),(0,0,0))
        self.assertEqual(self.db.execute("SELECT pagetype,unused FROM dbstat WHERE name=?",(self.tree,)).fetchall(),
                         [("leaf",3 if index else 22)])
        self.base = raw(self.path)
        self.assertEqual(len(self.base),self.original*PAGE)
        if not fresh:
            self.db.execute("UPDATE memory_outbox SET attempt_count=attempt_count+1")
        self.old = state(self.db)
        self.prefix = raw(self.wal)
        self.new = recover(self.base,self.prefix,True)

    def shape(self,db):
        self.assertEqual(state(db),self.new)
        self.assertEqual(db.execute("PRAGMA page_count").fetchone(),(self.final,))
        rows = db.execute("SELECT pageno,pagetype FROM dbstat WHERE name=? ORDER BY pageno",(self.tree,)).fetchall()
        self.assertEqual(rows,[(4 if self.tree==INDEX else 3,"internal"),
                               (self.original+1,"leaf"),(self.final,"leaf")])
        ordered = db.execute(f"SELECT rowid,* FROM worker_kv INDEXED BY {INDEX} ORDER BY worker,binding,key").fetchall()
        self.assertEqual(ordered,sorted(self.new["worker_kv"],key=lambda row:row[1:4]))

    def validate(self,log):
        self.assertEqual(checksum(log),log)
        self.assertEqual(log[:len(self.prefix)],self.prefix)
        start = len(self.prefix) or 32
        frames = [struct.unpack_from(">II",log,p) for p in range(start,len(log),STEP)]
        self.assertEqual([n for n,_ in frames],[2,3,4,*range(13,self.final+1),1])
        self.assertEqual([size for _,size in frames],[0]*(len(frames)-1)+[self.final])
        self.assertEqual(struct.unpack_from(">I",log,len(log)-PAGE+28),(self.final,))
        self.assertEqual(recover(self.base,log),self.new)

    def reopen(self):
        self.assertEqual(subprocess.check_output(["sqlite3","-bail",self.path,
            "PRAGMA page_count; SELECT version FROM state_floor; PRAGMA integrity_check;"],timeout=5),
            f"{self.final}\n5\nok\n".encode())
        with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
            self.shape(db)
            db.execute("UPDATE state_floor SET version=6")
            self.assertEqual(db.execute(TRUNCATE).fetchone(),(0,0,0))
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**self.new,"state_floor":[(1,1,6)]})


class TestGrowthWrite(Growth):
    def publish(self,index,fresh=False):
        self.seed(index,fresh)
        with closing(self.ref.connect(self.path)) as reader:
            reader.execute("BEGIN")
            self.assertEqual(state(reader),self.old)
            goose = self.pin(allocate=True)
            before = raw(self.shm)
            # The synchronized commit and directory are present, but
            # neither copy of the new header has been made visible yet.
            p = self.start("entry7" if index else "entry5",mode="disposable")
            log = raw(self.wal)
            self.validate(log)
            self.assertEqual(raw(self.shm)[:96],before[:96])
            self.assertEqual(state(self.db),self.old)
            self.assertEqual(self.db.execute("PRAGMA page_count").fetchone(),(self.original,))
            self.assertEqual(raw(self.path),self.base)
            self.finish(p,output=b"committed\n")
            shm = raw(self.shm)
            self.assertEqual(shm[:48],shm[48:96])
            count = (len(log)-32)//STEP
            self.assertEqual(struct.unpack_from("<II",shm,16),(count,self.final))
            self.shape(self.db)
            self.read(self.pin(allocate=True),self.new,"grown.db")
            prior = 0 if fresh else 1
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,count,prior))
            self.assertEqual(self.path.stat().st_size,self.original*PAGE)
            self.assertEqual(reader.execute("PRAGMA page_count").fetchone(),(self.original,))
            self.assertEqual(state(reader),self.old)
            self.read(goose,self.old,"prior.db")
        self.assertEqual(self.db.execute(TRUNCATE).fetchone(),(0,0,0))
        self.db.close()
        self.assertEqual(self.path.stat().st_size,self.final*PAGE)
        self.reopen()

    def test_table(self):
        self.publish(False)

    def test_index(self):
        self.publish(True)

    def test_first(self):
        self.publish(False,True)

    def test_interrupt(self):
        self.seed(True)
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        log = raw(self.wal)
        self.validate(log)
        sizes = {}
        for i in range(8):
            sizes[f"header{i}"] = i*STEP+24
            sizes[f"frame{i}"] = (i+1)*STEP
        sizes.update(dict.fromkeys(("synced0","entry5","entry6","entry7","half48","copy48",
                                    "half0","copy0","released0","sync_error"),8*STEP))
        for point,size in sizes.items():
            with self.subTest(point=point):
                owner = self.owner(point)
                if point=="sync_error":
                    trace = self.ref.root/"sync.trace"
                    self.finish(self.start(mode="disposable",trace=trace,inject="fsync:error=EIO:when=1"),5)
                    self.assertRegex(trace.read_text(),r"db-wal>.*EIO.*INJECTED")
                else:
                    self.kill(self.start(point,mode="disposable"))
                actual = raw(self.wal)
                self.assertEqual(actual,log[:len(self.prefix)+size])
                self.assertEqual(raw(self.path),self.base)
                stale = raw(self.shm)
                expected = self.new if size==8*STEP else self.old
                self.restart(owner,expected)
                self.cold("recover-"+point,actual,stale)
                p = self.start("ready0")
                with closing(sqlite3.connect(self.path)) as db:
                    self.assertEqual(state(db),expected)
                    self.assertEqual(db.execute("PRAGMA page_count").fetchone(),
                                     (self.final if size==8*STEP else self.original,))
                self.finish(p)
