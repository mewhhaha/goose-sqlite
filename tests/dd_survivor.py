"""Live last-writer loss. A stock TRUNCATE on a separate live file is the oracle."""
from contextlib import closing, contextmanager
import signal
import sqlite3
import subprocess

from dd_observer import Observed
from dd_reuse import checkpoint, process
from dd_sql import CMD
from dd_write import apply
from wal_append import raw, recover, state
from wal_recover import pair


class TestSurvivor(Observed):
    def setUp(self):
        super().setUp()
        self.assertEqual(checkpoint(self.db,"TRUNCATE"),(0,0,0))
        apply(self.db)
        self.old=state(self.db)
        self.assertEqual(self.old["state_floor"][0][2],12)
        self.seed=raw(self.path),raw(self.wal)
        twin=self.ref.root/"expected.db"
        pair(twin,*self.seed)
        with closing(sqlite3.connect(twin,isolation_level=None)) as db:
            apply(db)
            self.new=state(db)
            self.assertEqual(self.new["state_floor"][0][2],17)

    def kill(self,edge,writer=True):
        arg=("recycle-" if writer else "")+edge
        with subprocess.Popen([*CMD,"disposable-cut",self.path.name,arg],
                              cwd=self.path.parent,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as p:
            try:
                self.ready(p)
            finally:
                p.kill()
                self.assertEqual(p.communicate(timeout=5),(b"",b""))
                self.assertEqual(p.returncode,-signal.SIGKILL)

    @contextmanager
    def live(self,label,mode):
        self.path=self.ref.root/(label+".db")
        self.wal=self.path.with_suffix(".db-wal")
        self.shm=self.path.with_suffix(".db-shm")
        pair(self.path,*self.seed)
        with closing(sqlite3.connect(self.path,isolation_level=None,timeout=0)) as db:
            self.assertEqual(state(db),self.old)
            if mode!="append":
                self.assertEqual(checkpoint(db,mode)[0],0)
            yield db

    def owner(self,*args):
        return self.actor(*args,mode="disposable-checkpoint")

    def stock_live(self,mode,edge):
        # Keep an independent live DMS owner from before the interrupted
        # write through the first stock read and checkpoint. Never copy SHM.
        with self.live("oracle-"+mode+edge,mode) as db:
            self.kill(edge)
            result=state(db)
            self.assertEqual(checkpoint(db,"TRUNCATE"),(0,0,0))
            self.assertEqual(state(db),result)
            return result,raw(self.path)

    def compare(self,mode,edge,complete,visible):
        expected,base=self.stock_live(mode,edge)
        self.assertEqual(expected,self.new if visible else self.old)
        with self.live("dd-"+mode+edge,mode) as db, self.owner() as (step,_):
            step("floor",12)
            self.kill(edge)
            files=raw(self.path),raw(self.wal)
            self.assertEqual(recover(*files),self.new if complete else self.old)
            step("floor",17 if visible else 12)
            if not visible:
                step("evidence",-1)
            self.assertEqual(state(db),expected)
            step("checkpoint")
            self.assertEqual((raw(self.path),raw(self.wal)),(base,b""))
            step("evidence",17 if visible else 12)
            self.assertEqual(state(db),expected)
            floor=17 if visible else 12
            db.execute("UPDATE state_floor SET version=version+1")
            step("floor",floor+1)
            step("worker",floor+6)
            step("checkpoint")
            final=state(db)
        with closing(sqlite3.connect(self.path)) as opened:
            self.assertEqual(state(opened),final)
            self.assertEqual(final["state_floor"][0][2],floor+6)

    def test_append(self):
        for mode in ("append","TRUNCATE","FULL"):
            for edge in ("header0","frame0","header2","frame2","synced0","entry0","entry2","finalcopy0"):
                with self.subTest(mode=mode,edge=edge):
                    # Header-first at EOF, payload-first on reused sectors.
                    complete=edge not in ("header0","frame0","header2")
                    if edge=="header2" and mode=="FULL" and len(self.seed[1])>=32+3*4120:
                        complete=True
                    self.compare(mode,edge,complete,edge=="finalcopy0")

    def test_zero(self):
        for mode,edges in (("TRUNCATE",("walheader0","headersync0")),
                           ("FULL",("copy0","directory0","restart0","walheader0","headersync0","payload0"))):
            for edge in edges:
                with self.subTest(mode=mode,edge=edge):
                    self.compare(mode,edge,False,False)

    def test_busy(self):
        for mode in ("append","FULL"):
            with self.subTest(mode=mode), self.live("busy"+mode,mode) as db, self.owner() as (step,_), \
                    self.owner() as (other,_), process(self.path) as reader:
                self.assertEqual(reader("pin"),12)
                other("pin",12)
                self.kill("synced0")
                prior=raw(self.path),raw(self.wal)
                self.assertEqual(recover(*prior),self.new)
                step("evidence",-1)
                step("checkpoint",-2)
                self.assertEqual(reader("read"),12)
                reader("release")
                other("pinned",12)
                step("checkpoint",-2)
                self.assertEqual((raw(self.path),raw(self.wal)),prior)
                other("unpin")
                step("checkpoint")
                self.assertEqual(state(db),self.old)
                step("worker",17)
                self.assertEqual(reader("read"),17)
                self.assertEqual(state(db),self.new)

    def test_repeat(self):
        for edge in ("resolved0","shortened0","settled0"):
            with self.subTest(edge=edge), self.live("redo"+edge,"append") as db, self.owner() as (step,_):
                self.kill("entry2")
                self.kill(edge,False)
                self.assertEqual(state(db),self.old)
                self.assertEqual(recover(raw(self.path),raw(self.wal)),self.new if edge=="resolved0" else self.old)
                step("checkpoint")
                self.assertEqual(raw(self.wal),b"")
                self.assertEqual(state(db),self.old)
                step("evidence",12)

    def test_damage(self):
        for i in (-1,40,len(self.seed[1])+12):
            with self.subTest(offset=i), self.live("damage"+str(i),"append"), self.owner() as (step,_):
                self.kill("synced0")
                log=bytearray(raw(self.wal))
                log[i]^=1
                self.wal.write_bytes(log)
                step("checkpoint",-1)
                self.assertEqual(raw(self.wal),log)
                log[i]^=1
                self.wal.write_bytes(log)
                step("checkpoint")

    def test_io(self):
        for i,fault in enumerate(("fsync:error=EIO:when=1","fsync:error=EIO:when=2",
                                  "ftruncate:error=EIO:when=1","fsync:error=EIO:when=3")):
            with self.subTest(fault=fault), self.live("io"+str(i),"append") as db:
                self.kill("synced0")
                trace=self.ref.root/"trace"
                with self.owner("strace","-qq","-o",trace,"-e","trace=fsync,ftruncate",
                                "-e","inject="+fault) as (step,_):
                    step("checkpoint",-1)
                    step("checkpoint",-1)
                self.assertIn("INJECTED",trace.read_text())
                self.assertEqual(state(db),self.old)
                self.assertEqual(recover(raw(self.path),raw(self.wal)),self.old if i==3 else self.new)
                with self.owner() as (step,_):
                    step("checkpoint")
                    step("evidence",12)
                self.assertEqual(state(db),self.old)
