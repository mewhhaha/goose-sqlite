"""Stock WAL-index growth with real commits, native mappings and independent reopen."""
from contextlib import closing
import sqlite3
import struct

from wal_append import STEP, raw, state
from wal_recover import Cold, oracle, pair

REGION = 32768
LIMIT = 12254


def fill(db,start,end):
    # Vary page numbers and build long hash chains in each region.
    db.execute("PRAGMA synchronous=NORMAL")
    for n in range(start+1,end+1):
        if n%31==0:
            db.execute("UPDATE memory_outbox SET attempt_count=attempt_count+1")
        else:
            db.execute("UPDATE worker_kv SET value=?",(str(n).encode(),))
    db.execute("PRAGMA synchronous=FULL")


class Regions(Cold):
    def seed(self,count):
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.base = raw(self.path)
        fill(self.db,0,count)
        self.old = state(self.db)
        self.prefix = raw(self.wal)
        self.assertEqual(len(self.prefix),32+STEP*count)


class TestRegionRecovery(Regions):
    def test_rebuild(self):
        self.seed(8160)
        expected,index = oracle(self.base,self.prefix)
        self.assertEqual(len(index),3*REGION)
        self.assertEqual(expected,self.old)
        for stop in ("grow9","grow16","grow17","grow24","mapped3","lookup0","extended0","half0"):
            with self.subTest(stop=stop):
                self.cold(stop,stale=bytes(REGION))
                inode = self.shm.stat().st_ino
                self.kill(self.start(stop))
                if stop.startswith("grow"):
                    self.assertEqual(self.shm.stat().st_size,int(stop[4:])*4096)
                owner = self.start("ready0")
                self.assertEqual(raw(self.shm),index)
                self.assertEqual(self.shm.stat().st_ino,inode)
                self.assertEqual(raw(self.wal),self.prefix)
                with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
                    self.assertEqual(state(db),expected)
                    db.execute("UPDATE state_floor SET version=6")
                    self.assertEqual(state(db),{**expected,"state_floor":[(1,1,6)]})
                self.finish(owner)

    def test_space(self):
        self.seed(4063)
        expected,index = oracle(self.base,self.prefix)
        for when in (1,4,8):
            self.cold(str(when),stale=bytes(REGION))
            trace = self.ref.root/"space.trace"
            self.finish(self.start(trace=trace,inject=f"pwrite64:error=ENOSPC:when={when}"),6)
            self.assertRegex(trace.read_text(),r"db-shm>.*ENOSPC.*INJECTED")
            self.assertEqual(raw(self.shm),bytes(REGION+4096*(when-1)))
            self.assertEqual(raw(self.path),self.base)
            self.assertEqual(raw(self.wal),self.prefix)
            self.finish(self.start())
            self.assertEqual(raw(self.shm),index)
            with closing(sqlite3.connect(self.path)) as db:
                self.assertEqual(state(db),expected)

    def test_backfill(self):
        self.seed(8160)
        twin = self.ref.root/"control.db"
        pair(twin,self.base,self.prefix)
        with closing(sqlite3.connect(twin)) as db:
            self.assertEqual(state(db),self.old)
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(FULL)").fetchone(),(0,8160,8160))
            expected = raw(twin)
        self.cold("candidate")
        self.finish(self.start(mode="checkpoint"),output=b"checkpointed\n")
        self.assertEqual(raw(self.path),expected)
        self.assertEqual(raw(self.wal),self.prefix)
        self.assertEqual(struct.unpack_from("<I",raw(self.shm),96),(8160,))
        self.finish(self.start(mode="reset"),output=b"reset\n")
        self.assertEqual(self.shm.stat().st_size,3*REGION)
        self.assertEqual(raw(self.wal),b"")
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),self.old)
