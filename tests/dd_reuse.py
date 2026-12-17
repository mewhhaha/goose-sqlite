"""DD versus SQLite's logical WAL end, including recycled physical extents."""
from contextlib import closing
import signal
import sqlite3
import struct
import subprocess

from dd_observer import Observed
from dd_sql import CMD
from dd_write import apply
from wal_append import STEP, raw, recover, state
from wal_recover import pair


def checkpoint(db,kind):
    return db.execute(f"PRAGMA wal_checkpoint({kind})").fetchone()


def advance(db,n):
    for _ in range(n):
        db.execute("UPDATE state_floor SET version=version+1")


class TestRestart(Observed):
    def setup_tail(self):
        self.assertEqual(checkpoint(self.db,"TRUNCATE"),(0,0,0))
        advance(self.db,36)
        for count in (18,1):
            self.assertEqual(checkpoint(self.db,"RESTART")[0],0)
            advance(self.db,count)
        self.base,self.prefix = raw(self.path),raw(self.wal)
        self.old = state(self.db)
        self.floor = self.old["state_floor"][0][2]
        self.assertEqual(len(self.prefix),32+36*STEP)
        self.assertEqual(struct.unpack_from("<I",raw(self.shm),16),(1,))
        self.assertEqual(len({self.prefix[40+i*STEP:48+i*STEP] for i in range(36)}),3)
        self.assertEqual(recover(self.base,self.prefix),self.old)
        twin = self.ref.root/"independent.db"
        pair(twin,self.base,self.prefix)
        with closing(sqlite3.connect(twin,isolation_level=None)) as db:
            self.reply = apply(db)
            self.new = state(db)

    def owner(self):
        return self.actor(mode="disposable-checkpoint")

    def test_tail(self):
        self.setup_tail()
        with self.owner() as (goose,_), closing(self.ref.connect(self.path)) as old:
            old.execute("BEGIN")
            self.assertEqual(state(old),self.old)
            goose("floor",self.floor)
            goose("begin")
            goose("stage",self.floor+5)
            goose("rollback")
            self.assertEqual(raw(self.wal),self.prefix)
            goose("worker",self.floor+5)
            self.assertEqual(state(old),self.old)
            self.assertEqual(state(self.db),self.new)
            self.assertEqual(recover(raw(self.path),raw(self.wal)),self.new)
            old.rollback()
            goose("checkpoint")
            self.assertEqual(raw(self.wal),b"")
            self.assertEqual(state(self.db),self.new)

    def test_reset(self):
        self.setup_tail()
        with self.owner() as (goose,_):
            goose("checkpoint")
            self.assertEqual(raw(self.wal),b"")
            goose("floor",self.floor)
            self.assertEqual(state(self.db),self.old)
            advance(self.db,1)
            goose("floor",self.floor+1)

    def test_refuse(self):
        self.setup_tail()
        def edit(offset,data):
            return self.prefix[:offset]+data+self.prefix[offset+len(data):]
        for log in (self.prefix[:-1],self.prefix+b"!",edit(40+STEP,self.prefix[16:24]),
                    edit(40+2*STEP,self.prefix[16:24]),edit(32+STEP,b"\0"*4),
                    edit(40+STEP,self.prefix[16:20]+bytes(4))):
            with self.subTest(length=len(log)):
                self.wal.write_bytes(log)
                with self.owner() as (goose,_):
                    goose("begin",-1)
                    goose("checkpoint",-1)
                self.assertEqual((raw(self.path),raw(self.wal)),(self.base,log))
                self.wal.write_bytes(self.prefix)

    def test_cuts(self):
        self.setup_tail()
        for i,fault in enumerate(("ftruncate:error=EIO:when=1","fsync:error=EIO:when=1",
                                  "fsync:signal=SIGKILL:when=1","pwrite64:signal=SIGKILL:when=1",
                                  "pwrite64:signal=SIGKILL:when=4","fsync:signal=SIGKILL:when=2")):
            path = self.ref.root/f"cut{i}.db"
            pair(path,self.base,self.prefix)
            trace = self.ref.root/f"cut{i}.log"
            with self.subTest(fault=fault):
                p = subprocess.run(["strace","-qq","-o",trace,"-e","trace=fsync,pwrite64,ftruncate",
                    "-e","inject="+fault,*CMD,"disposable-write",path.name,"normal"],
                    cwd=path.parent,capture_output=True,timeout=10)
                kill = "SIGKILL" in fault
                self.assertEqual((p.returncode,p.stdout),(-signal.SIGKILL if kill else 7,b""))
                self.assertIn("SIGKILL" if kill else "INJECTED",trace.read_text())
                expected = self.new if i==5 else self.old
                self.assertEqual(recover(raw(path),raw(path.with_suffix(".db-wal"))),expected)
                with closing(sqlite3.connect(path)) as db:
                    self.assertEqual(state(db),expected)

    def test_window(self):
        from dd_storage import run,shard
        from dd_window import TestWindow
        self.root = self.ref.root/"window"
        self.root.mkdir()
        run(self.root,"init","x")
        self.cache = self.root/"cache.db"
        path = shard(self.root,"x")
        db = TestWindow.seed(self,path,256,2400)
        advance(db,48)
        self.assertEqual(checkpoint(db,"RESTART"),(0,48,48))
        advance(db,1)
        base,log = raw(path),raw(path.with_suffix(".db-wal"))
        self.assertEqual(len(log),32+48*STEP)
        # Detached destination exercises cold window recovery. Keep a
        # separate live copy for checkpoint with a stale physical suffix.
        copy = self.root/"cold"
        (copy/"state").mkdir(parents=True)
        target = shard(copy,"x")
        pair(target,base,log)
        self.assertEqual(run(copy,"init","x").split()[-1],b"51")
        self.assertEqual(run(copy,"put","x").split()[-1],b"52")
        run(copy,"checkpoint","x")
        with closing(sqlite3.connect(target)) as check:
            self.assertEqual(check.execute("SELECT version FROM state_floor").fetchone(),(52,))
            self.assertEqual(check.execute("PRAGMA integrity_check").fetchone(),("ok",))
        run(self.root,"checkpoint","x")
        self.assertEqual(raw(path.with_suffix(".db-wal")),b"")
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))
