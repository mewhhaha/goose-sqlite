"""TRUNCATE via DD's memory64 owner on disposable, bounded state shards."""
from contextlib import closing
import sqlite3
import subprocess
import time
from dd_sql import CMD

from dd_observer import Observed
from dd_write import apply
from wal_recover import pair
from wal_append import raw, state


class TestCheckpoint(Observed):
    def setUp(self):
        super().setUp()
        self.initial = self.base, self.prefix
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.db.executescript("""
            BEGIN IMMEDIATE;
            UPDATE state_floor SET version=6;
            UPDATE worker_kv SET value=x'6600' WHERE key='k';
            COMMIT;
        """)
        self.base,self.prefix = raw(self.path),raw(self.wal)
        self.old = state(self.db)
        self.twin = self.ref.root/"twin.db"
        pair(self.twin,self.base,self.prefix)
        self.oracle = sqlite3.connect(self.twin,isolation_level=None,timeout=0)
        self.addCleanup(self.oracle.close)
        self.assertEqual(state(self.oracle),self.old)
        self.copy("candidate")

    def copy(self,name):
        self.path = self.ref.root/(name+".db")
        self.wal = self.path.with_suffix(".db-wal")
        self.shm = self.path.with_suffix(".db-shm")
        pair(self.path,self.base,self.prefix)

    def owner(self,*prefix):
        return self.actor(*prefix,mode="disposable-checkpoint")

    def reopen(self,expected):
        output = subprocess.check_output(["sqlite3","-bail",self.path,
            "SELECT version FROM state_floor; PRAGMA integrity_check;"],timeout=5)
        self.assertEqual(output,f"{expected['state_floor'][0][2]}\nok\n".encode())
        with closing(sqlite3.connect(self.path,isolation_level=None)) as stock:
            self.assertEqual(state(stock),expected)

    def test_truncate(self):
        before = self.path.stat().st_ino,self.wal.stat().st_ino
        with self.owner() as (s,p):
            s("sample",2)
            s("checkpoint")
            self.assertEqual(self.oracle.execute("PRAGMA main.wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            self.assertEqual(raw(self.path),raw(self.twin))
            self.assertEqual(raw(self.wal),b"")
            self.assertEqual((self.path.stat().st_ino,self.wal.stat().st_ino),before)
            s("sample",3)
            s("checkpoint")
            s("sample",3)
            s("floor",6)
            self.assertEqual(len(self.live_files(p)),6)
            self.reopen(self.old)
            s("worker",12)
            apply(self.oracle)
            s("sample",4)
            s("checkpoint")
            s("sample",5)
            s("floor",12)
            self.assertEqual(raw(self.wal),b"")
            expected = state(self.oracle)
            self.reopen(expected)
            with closing(sqlite3.connect(self.path,isolation_level=None)) as writer:
                writer.execute("UPDATE state_floor SET version=13")
                s("floor",13)
                s("sample",6)
                expected = state(writer)
            s("checkpoint")
        self.reopen(expected)

    def test_busy(self):
        with self.owner() as (s,_):
            s("sample",2)
            for start,stop in [("pin","unpin"),("begin","rollback"),("queue","cancel"),
                               ("m-pin","m-unpin"),("m-wait","m-cancel")]:
                s(start,{"pin":6,"m-pin":1}.get(start,0))
                s("checkpoint",-2)
                s(stop)
            with closing(sqlite3.connect(self.path,isolation_level=None)) as reader, \
                    closing(sqlite3.connect(self.twin,isolation_level=None)) as other:
                for db in (reader,other):
                    db.execute("BEGIN")
                    self.assertEqual(state(db),self.old)
                self.assertEqual(self.oracle.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0],1)
                start = time.monotonic()
                s("checkpoint",-2)
                self.assertGreater(time.monotonic()-start,0.42)
                s("sample",2)
                self.assertEqual(state(reader),self.old)
                self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
                reader.rollback()
                # Even idle second owners exclude this bounded reset.
                s("checkpoint",-2)
            s("checkpoint")
            s("sample",3)
        self.reopen(self.old)

    def test_refusal(self):
        with self.actor() as (s,_):
            s("checkpoint",-1)
        with self.owner() as (s,_):
            s("close")
            s("checkpoint",-1)
            s("reopen")
            self.path.with_suffix(".db-journal").write_bytes(b"unknown")
            s("checkpoint",-1)
        self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
        for i,(base,log) in enumerate([self.initial,(self.base,self.prefix+b"tail")]):
            self.copy("refused"+str(i))
            pair(self.path,base,log)
            with self.owner() as (s,_):
                s("checkpoint",-1)
                s("floor",4 if i == 0 else 6)
            self.assertEqual((raw(self.path),raw(self.wal)),(base,log))

    def test_dd(self):
        with self.owner() as (s,_):
            s("sample",2)
            s("checkpoint-all",-1)
            # The original storage_checkpoint_json still checkpoints its
            # shard and refuses success for missing control and cache.
            self.assertEqual(raw(self.wal),b"")
            s("sample",3)
        self.reopen(self.old)

    def test_faults(self):
        for i,fault in enumerate(["pwrite64:error=EIO:when=1","ftruncate:error=EIO:when=1",
                                  *(f"fsync:error=EIO:when={n}" for n in range(1,6))]):
            self.copy(f"error{i}")
            self.shm.write_bytes(bytes(32768))
            trace = self.ref.root/f"fault{i}.log"
            with self.subTest(fault=fault), self.owner("strace","-qq","-o",trace,
                    "-e","trace=pwrite64,fsync,ftruncate","-e","inject="+fault) as (s,_):
                s("sample",2)
                s("checkpoint",-1)
                s("direct",-1)
                s("checkpoint",-1)
            self.assertIn("INJECTED",trace.read_text())
            self.reopen(self.old)

    def test_interrupt(self):
        for i,op in enumerate(["pwrite64:signal=SIGKILL:when=2","ftruncate:signal=SIGKILL:when=1",
                               "fsync:signal=SIGKILL:when=2","fsync:signal=SIGKILL:when=5"]):
            self.copy(f"interrupt{i}")
            self.shm.write_bytes(bytes(32768))
            trace = self.ref.root/f"kill{i}.log"
            p = subprocess.run(["strace","-qq","-o",trace,"-e","trace=fsync,pwrite64,ftruncate",
                                "-e","inject="+op,*CMD,"disposable-checkpoint",self.path.name],
                               cwd=self.path.parent,input=b"sample\ncheckpoint\n",capture_output=True,timeout=8)
            self.assertEqual((p.returncode,p.stdout),(-9,b"2\n"))
            self.assertIn("SIGKILL",trace.read_text())
            self.reopen(self.old)
