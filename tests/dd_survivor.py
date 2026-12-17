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

    def test_split(self):
        for mode in ("append","TRUNCATE","FULL"):
            edges=["finalhalf48","finalcopy48","finalhalf0"]
            if mode=="FULL":
                edges+=["half48","copy48","counters0","half0"]
            for edge in edges:
                with self.subTest(mode=mode,edge=edge):
                    expected,base=self.stock_live(mode,edge)
                    self.assertEqual(expected,self.new if edge.startswith("final") else self.old)
                    for attach in (True,False):
                        with self.live("split"+str(attach)+mode+edge,mode) as db, self.owner() as (step,_):
                            step("floor",12)
                            self.kill(edge)
                            before=raw(self.shm)
                            self.assertNotEqual(before[:48],before[48:96])
                            files=raw(self.path),raw(self.wal)
                            self.assertEqual(recover(*files),expected)
                            # No stock read until after DD repairs both copies.
                            step("evidence",-1)
                            if attach:
                                with self.owner() as (other,_):
                                    other("floor",expected["state_floor"][0][2])
                                    after=raw(self.shm)
                                    self.assertEqual(after[:48],after[48:96])
                                    self.assertEqual((raw(self.path),raw(self.wal)),files)
                                    self.assertEqual(state(db),expected)
                            step("checkpoint")
                            self.assertEqual((raw(self.path),raw(self.wal)),(base,b""))
                            self.assertEqual(state(db),expected)
                            step("evidence",expected["state_floor"][0][2])

    def test_locked(self):
        with self.live("blocked","append") as db, self.owner() as (step,_), process(self.path) as reader:
            self.assertEqual(reader("pin"),12)
            self.kill("finalhalf48")
            files=raw(self.path),raw(self.wal),raw(self.shm)
            step("checkpoint",-2)
            self.assertEqual((raw(self.path),raw(self.wal),raw(self.shm)),files)
            self.assertEqual(reader("read"),12)
            reader("release")
            step("checkpoint")
            self.assertEqual(reader("read"),17)
            self.assertEqual(state(db),self.new)

    def test_split_damage(self):
        for i in (0,1,2):
            with self.subTest(i=i), self.live("torn"+str(i),"append") as db, self.owner() as (step,_):
                self.kill("finalcopy48")
                path,offset=[(self.wal,-1),(self.shm,136),(self.shm,40)][i]
                original=raw(path)
                data=bytearray(original)
                data[offset]^=1
                if i==2:
                    data[offset+48]^=1
                # Change the disposable WAL/SHM from a helper process so
                # closing a second fd cannot release SQLite's process locks.
                def write(blob):
                    subprocess.run(["dd","of="+str(path),"conv=notrunc","status=none"],
                                   input=blob,check=True,timeout=5)
                write(data)
                files=raw(self.path),raw(self.wal),raw(self.shm)
                step("checkpoint",-1)
                self.assertEqual((raw(self.path),raw(self.wal),raw(self.shm)),files)
                write(original)
                step("checkpoint")
                self.assertEqual(state(db),self.new)

    def test_repair_exit(self):
        for first,second in (("finalhalf48","repair0"),("finalhalf48","half48"),
                             ("finalcopy48","half0"),("finalhalf0","half0")):
            label=first+second
            with self.subTest(label=label), self.live(label,"append") as db, self.owner() as (step,_):
                step("floor",12)
                with subprocess.Popen([*CMD,"disposable-cut",self.path.name,"watch-"+second],
                        cwd=self.path.parent,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
                    try:
                        self.ready(p)
                        self.kill(first)
                        before=raw(self.path),raw(self.wal)
                        p.stdin.write(b"go\n")
                        p.stdin.flush()
                        self.ready(p)
                    finally:
                        p.kill()
                        p.communicate(timeout=5)
                        self.assertEqual(p.returncode,-signal.SIGKILL)
                self.assertEqual((raw(self.path),raw(self.wal)),before)
                step("checkpoint")
                self.assertEqual(state(db),self.new)
                step("evidence",17)

    def test_stock_writer(self):
        import sys
        from pathlib import Path
        # Determine the sync immediately following the last page write
        # on this filesystem. Directory sync behavior varies by VFS.
        code="""
import sqlite3,sys
from dd_write import apply
assert sqlite3.sqlite_version=="3.46.1"
db=sqlite3.connect(sys.argv[1],isolation_level=None)
db.execute("PRAGMA wal_autocheckpoint=0")
db.execute("PRAGMA synchronous=FULL")
apply(db)
db.close()
"""
        def producer(n=0):
            log=self.ref.root/"stock-writer.log"
            args=["strace","-qq","-o",log,"-e","trace=fdatasync,pwrite64"]
            if n:
                args+=["-e",f"inject=fdatasync:signal=SIGKILL:when={n}"]
            p=subprocess.run([*args,sys.executable,"-B","-c",code,self.path],timeout=10,
                             cwd=Path(__file__).resolve().parent,capture_output=True)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(-9 if n else 0,b"",b""))
            lines=log.read_text().splitlines()
            end=max(i for i,line in enumerate(lines) if line.startswith("pwrite64("))
            self.assertTrue(lines[end].endswith(" = 4096"),lines[end])
            self.assertTrue(lines[end+1].startswith("fdatasync("))
            if n:
                self.assertIn("SIGKILL",lines[-1])
            return 1+sum(line.startswith("fdatasync(") for line in lines[:end])
        for mode in ("append","FULL","TRUNCATE"):
            with self.subTest(mode=mode):
                with self.live("calibrate"+mode,mode) as db:
                    n=producer()
                    self.assertEqual(state(db),self.new)
                with self.live("stock"+mode,mode) as stock:
                    self.assertEqual(producer(n),n)
                    self.assertEqual(state(stock),self.old)
                    self.assertEqual(checkpoint(stock,"TRUNCATE"),(0,0,0))
                    expected=raw(self.path)
                with self.live("candidate"+mode,mode) as db, self.owner() as (step,_):
                    step("floor",12)
                    self.assertEqual(producer(n),n)
                    self.assertEqual(recover(raw(self.path),raw(self.wal)),self.new)
                    step("evidence",-1)
                    step("floor",12)
                    step("checkpoint")
                    self.assertEqual((raw(self.path),raw(self.wal)),(expected,b""))
                    step("evidence",12)
                    self.assertEqual(state(db),self.old)
                    step("worker",17)
                    self.assertEqual(state(db),self.new)
                with closing(sqlite3.connect(self.path)) as reopened:
                    self.assertEqual(state(reopened),self.new)

    def test_capacity(self):
        from pathlib import Path
        from time import monotonic_ns
        from dd_reuse import advance
        def peak(p):
            lines=Path(f"/proc/{p.pid}/status").read_text().splitlines()
            return int(next(line.split()[1] for line in lines if line.startswith("VmHWM:")))
        for n in (128,129,4063,12254):
            with self.subTest(frames=n), self.live("size"+str(n),"TRUNCATE") as db, self.owner() as (step,p):
                step("floor",12)
                db.execute("PRAGMA wal_autocheckpoint=0")
                db.execute("PRAGMA synchronous=NORMAL")
                advance(db,n)
                db.execute("PRAGMA synchronous=FULL")
                self.assertEqual(self.wal.stat().st_size,32+4120*n)
                self.assertEqual(self.path.stat().st_size,12*4096)
                floor=12+n
                start=monotonic_ns()
                step("floor",floor)
                sample=monotonic_ns()
                read_peak=peak(p)
                if n==12254:
                    self.cold_limit(db,floor)
                begin=monotonic_ns()
                step("checkpoint")
                duration=monotonic_ns()-begin
                high=peak(p)
                print("compact 12 pages frames",n,"floor/checkpoint ns",sample-start,duration,
                      "peak KiB",read_peak,high,flush=True)
                self.assertLess(high,16*1024)
                self.assertEqual(raw(self.wal),b"")
                self.assertEqual(state(db)["state_floor"][0][2],floor)

    def cold_limit(self,db,floor):
        from pathlib import Path
        # With no SHM, stream every checksum into a new three-region
        # directory. A FULL then permits a DD restart at the frame cap.
        expected=state(db)
        old=self.path
        try:
            self.path=self.ref.root/"cold-cap.db"
            pair(self.path,raw(old),raw(self.wal))
            with self.owner() as (step,p):
                step("floor",floor)
                with closing(sqlite3.connect(self.path,isolation_level=None,timeout=0)) as stock:
                    self.assertEqual(state(stock),expected)
                    self.assertEqual(checkpoint(stock,"FULL"),(0,12254,12254))
                    step("worker",floor+5)
                    self.assertEqual(self.path.with_suffix(".db-wal").stat().st_size,32+12254*4120)
                    self.assertEqual(state(stock)["state_floor"][0][2],floor+5)
                    step("checkpoint")
                    self.assertEqual(self.path.with_suffix(".db-wal").stat().st_size,0)
                lines=Path(f"/proc/{p.pid}/status").read_text().splitlines()
                high=int(next(line.split()[1] for line in lines if line.startswith("VmHWM:")))
                print("cold recovery, DD recycle, stock and DD checkpoints peak KiB",high,flush=True)
                self.assertLess(high,16*1024)
            with closing(sqlite3.connect(self.path)) as reopened:
                self.assertEqual(state(reopened)["state_floor"][0][2],floor+5)
        finally:
            self.path=old

    def test_long_exit(self):
        from dd_reuse import advance
        from dd_storage import run,shard
        with self.live("prefix","TRUNCATE") as db:
            db.execute("PRAGMA wal_autocheckpoint=0")
            db.execute("PRAGMA synchronous=NORMAL")
            advance(db,4063)
            db.execute("PRAGMA synchronous=FULL")
            expected=state(db)
            self.kill("frame0")
            log=raw(self.wal)
            self.assertEqual(len(log),32+4064*4120)
            for damage in (False,True):
                root=self.ref.root/("corrupt" if damage else "clean")
                (root/"state").mkdir(parents=True)
                dest=shard(root,"x")
                payload=log[:-1]+bytes([log[-1]^1]) if damage else log
                pair(dest,raw(self.path),payload)
                if damage:
                    run(root,"init","x",rc=4)
                    self.assertEqual(raw(dest.with_suffix(".db-wal")),payload)
                else:
                    self.assertEqual(run(root,"init","x").split()[-1],b"4075")
                    self.assertEqual(raw(dest.with_suffix(".db-wal")),log[:-4120])
                    run(root,"checkpoint","x")
                    with closing(sqlite3.connect(dest)) as db2:
                        self.assertEqual(state(db2),expected)

    def test_invalid_base(self):
        # A stock-created, checkpointed shard with a damaged PK root.
        # Header and floor validation alone must never authorize trimming.
        for edge in ("synced0","finalcopy48"):
            with self.subTest(edge=edge):
                self.invalid_root(edge)

    def invalid_root(self,edge):
        with self.live("invalid"+edge,"FULL") as db, self.owner() as (step,_):
            step("floor",12)
            self.kill(edge)
            before=raw(self.path),raw(self.wal),raw(self.shm)
            offset=3*4096
            def change(value):
                subprocess.run(["dd","of="+str(self.path),"bs=1","seek="+str(offset),
                                "conv=notrunc","status=none"],input=value,check=True,timeout=5)
            self.assertEqual(before[0][offset],10)
            try:
                change(b"\x00")
                invalid=raw(self.path)
                step("checkpoint",-1)
                self.assertEqual(raw(self.wal),before[1])
                self.assertEqual(raw(self.path),invalid)
                self.assertEqual(raw(self.shm),before[2])
            finally:
                change(before[0][offset:offset+1])
            step("checkpoint")
            self.assertEqual(state(db),self.old if edge=="synced0" else self.new)
