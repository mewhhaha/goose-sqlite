"""DD versus SQLite's logical WAL end, including recycled physical extents."""
from contextlib import closing, contextmanager, ExitStack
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
        advance(db,96)
        self.assertEqual(checkpoint(db,"RESTART"),(0,96,96))
        advance(db,1)
        base,log = raw(path),raw(path.with_suffix(".db-wal"))
        self.assertEqual(len(log),32+96*STEP)
        # Detached destination exercises cold window recovery. Keep a
        # separate live copy for checkpoint with a stale physical suffix.
        copy = self.root/"cold"
        (copy/"state").mkdir(parents=True)
        target = shard(copy,"x")
        pair(target,base,log)
        self.assertEqual(run(copy,"init","x").split()[-1],b"99")
        self.assertEqual(run(copy,"put","x").split()[-1],b"100")
        run(copy,"checkpoint","x")
        with closing(sqlite3.connect(target)) as check:
            self.assertEqual(check.execute("SELECT version FROM state_floor").fetchone(),(100,))
            self.assertEqual(check.execute("PRAGMA integrity_check").fetchone(),("ok",))
        run(self.root,"checkpoint","x")
        self.assertEqual(raw(path.with_suffix(".db-wal")),b"")
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def test_append(self):
        # A live stock WAL reader at the latest revision does not prevent
        # FULL. It must prevent reuse. Append under a shared nonzero mark.
        self.assertEqual(checkpoint(self.db,"TRUNCATE"),(0,0,0))
        advance(self.db,14)
        floor = state(self.db)["state_floor"][0][2]
        with self.owner() as (goose,_), self.owner() as (second,_), ExitStack() as stack:
            stock = stack.enter_context(process(self.path))
            other = stack.enter_context(process(self.path))
            self.assertEqual(stock("pin"),floor)
            second("pin",floor)
            self.assertEqual(checkpoint(self.db,"FULL"),(0,14,14))
            before = raw(self.wal)
            goose("worker",floor+5)
            self.assertEqual(raw(self.wal)[:len(before)],before)
            self.assertGreater(len(raw(self.wal)),len(before))
            second("pinned",floor)
            self.assertEqual(stock("read"),floor)
            self.assertEqual(other("write"),floor+6)
            goose("floor",floor+6)
            second("unpin")
            self.assertEqual(stock("read"),floor)
            self.assertEqual(checkpoint(self.db,"RESTART")[0],1)
            stock("release")
            self.assertEqual(checkpoint(self.db,"FULL")[0],0)
            goose("worker",floor+11)
            self.assertNotEqual(raw(self.wal)[16:24],before[16:24])
            self.assertEqual(stock("read"),floor+11)
            second("floor",floor+11)
            self.assertEqual(state(self.db),recover(raw(self.path),raw(self.wal)))

    def test_cycles(self):
        import time
        self.assertEqual(checkpoint(self.db,"TRUNCATE"),(0,0,0))
        advance(self.db,32)
        floor = state(self.db)["state_floor"][0][2]
        twin = self.ref.root/"stock.db"
        pair(twin,raw(self.path),raw(self.wal))
        inode = self.wal.stat().st_ino
        samples = []
        with self.owner() as (goose,_), self.owner() as (second,_), process(self.path) as reader, \
             process(self.path) as writer, closing(sqlite3.connect(twin,isolation_level=None)) as stock:
            goose("floor",floor)
            second("floor",floor)
            for cycle in range(32):
                self.assertEqual(checkpoint(self.db,"RESTART" if cycle%2 else "FULL")[0],0)
                before = raw(self.wal)
                prior = struct.unpack_from(">II",before,12)
                self.assertEqual(reader("pin"),floor)
                second("pin",floor)
                goose("begin",int(cycle!=0))
                goose("stage",floor+5)
                goose("rollback")
                self.assertEqual(raw(self.wal),before)
                start = time.monotonic_ns()
                goose("worker",floor+5)
                samples.append(time.monotonic_ns()-start)
                apply(stock)
                floor += 5
                log = raw(self.wal)
                self.assertEqual(len(log),len(before))
                self.assertEqual(self.wal.stat().st_ino,inode)
                self.assertEqual(struct.unpack_from(">II",log,12),tuple((x+1)&0xffffffff for x in prior))
                self.assertNotEqual(log[20:24],before[20:24])
                self.assertEqual(raw(self.shm)[32:40],log[16:24])
                self.assertEqual(state(self.db),state(stock))
                self.assertEqual(recover(raw(self.path),log),state(stock))
                self.assertEqual(reader("read"),floor-5)
                second("pinned",floor-5)
                self.assertEqual(writer("write"),floor+1)
                advance(stock,1)
                floor += 1
                goose("floor",floor)
                self.assertEqual(reader("read"),floor-6)
                reader("release")
                second("unpin")
                second("floor",floor)
                self.assertEqual(reader("read"),floor)
                self.assertEqual(state(self.db),state(stock))
            goose("checkpoint")
            self.assertEqual(raw(self.wal),b"")
            self.assertEqual(state(self.db),state(stock))
        samples.sort()
        print("32 in-place DD commits plus 32 stock appends, WAL bytes",len(log),
              "commit+floor ns p50/p95",samples[15],samples[30],"final floor",floor,flush=True)


    def test_regions(self):
        # Force a second wal-index region on a large window. The physical
        # SHM can stay large while only the first region is active again.
        from dd_storage import run,shard
        from dd_window import TestWindow
        self.root = self.ref.root/"regions"
        self.root.mkdir()
        run(self.root,"init","x")
        self.cache = self.root/"cache.db"
        path = shard(self.root,"x")
        db = TestWindow.seed(self,path,256,2400)
        wal = path.with_suffix(".db-wal")
        shm = path.with_suffix(".db-shm")
        db.execute("PRAGMA synchronous=NORMAL")
        advance(db,4064)
        db.execute("PRAGMA synchronous=FULL")
        self.assertEqual(checkpoint(db,"RESTART"),(0,4064,4064))
        self.assertEqual(shm.stat().st_size,65536)
        before = wal.stat().st_size
        self.assertEqual(run(self.root,"put","x").split()[-1],b"4067")
        self.assertEqual(wal.stat().st_size,before)
        count = struct.unpack_from("<I",raw(shm),16)[0]
        self.assertTrue(1<=count<=12)
        expected = state(db)
        self.assertEqual(recover(raw(path),raw(wal)),expected)
        # Rebuild only the current region on a detached copy. A subsequent
        # DD append may remove obsolete capacity after prefix validation.
        cold = self.root/"cold"
        (cold/"state").mkdir(parents=True)
        target = shard(cold,"x")
        pair(target,raw(path),raw(wal))
        self.assertEqual(run(cold,"put","x").split()[-1],b"4068")
        with closing(sqlite3.connect(target)) as check:
            self.assertEqual(state(check)["state_floor"][0][2],4068)
        run(self.root,"checkpoint","x")
        self.assertEqual(raw(wal),b"")
        self.assertEqual(state(db),expected)

    def test_sync(self):
        self.assertEqual(checkpoint(self.db,"TRUNCATE"),(0,0,0))
        advance(self.db,20)
        initial = raw(self.path),raw(self.wal)
        prior = state(self.db)
        twin = self.ref.root/"stock.db"
        pair(twin,*initial)
        with closing(sqlite3.connect(twin,isolation_level=None)) as db:
            apply(db)
            complete = state(db)
        for n in range(1,5):
            with self.subTest(sync=n):
                path = self.ref.root/f"sync{n}.db"
                pair(path,*initial)
                trace = self.ref.root/f"sync{n}.log"
                with closing(sqlite3.connect(path,isolation_level=None)) as db:
                    self.assertEqual(state(db),prior)
                    self.assertEqual(checkpoint(db,"FULL"),(0,20,20))
                    p = subprocess.run(["strace","-qq","-o",trace,"-e","trace=fsync,ftruncate",
                        "-e",f"inject=fsync:error=EIO:when={n}",*CMD,"disposable-checkpoint",path.name],
                        cwd=path.parent,input=b"worker\n",capture_output=True,timeout=10)
                    self.assertNotEqual(p.returncode,0)
                    self.assertEqual(p.stdout,b"")
                    self.assertIn("INJECTED",trace.read_text())
                    self.assertNotIn("ftruncate(",trace.read_text())
                    self.assertEqual(state(db),prior)
                    self.assertEqual(recover(raw(path),raw(path.with_suffix(".db-wal"))),complete if n==4 else prior)

    def test_restart_cuts(self):
        from dd_storage import run,shard
        # Keep a real stock pager alive across the writer's death. A cold
        # copy with no index can see a complete commit before SHM publication.
        self.assertEqual(checkpoint(self.db,"TRUNCATE"),(0,0,0))
        advance(self.db,24)
        initial = raw(self.path),raw(self.wal)
        prior = state(self.db)
        twin = self.ref.root/"independent.db"
        pair(twin,*initial)
        with closing(sqlite3.connect(twin,isolation_level=None)) as oracle:
            apply(oracle)
            committed = state(oracle)
        points = ["half48","copy48","counters0","half0","copy0","directory0","restart0",
                  "walheader0","headersync0",*(f"{edge}{n}" for n in range(4)
                  for edge in ("payload","header")),"synced0","entry0","entry3",
                  "finalhalf48","finalcopy48","finalhalf0","finalcopy0"]
        for edge in points:
            with self.subTest(edge=edge):
                path = self.ref.root/(edge+".db")
                pair(path,*initial)
                with closing(sqlite3.connect(path,isolation_level=None,timeout=0)) as db:
                    self.assertEqual(state(db),prior)
                    self.assertEqual(checkpoint(db,"FULL"),(0,24,24))
                    with subprocess.Popen([*CMD,"disposable-cut",path.name,"recycle-"+edge],
                            cwd=path.parent,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
                        try:
                            self.ready(p)
                            if edge not in ("half48","copy48","counters0","half0","finalhalf48","finalcopy48","finalhalf0"):
                                with self.assertRaises(sqlite3.OperationalError) as busy:
                                    db.execute("BEGIN IMMEDIATE")
                                self.assertEqual(busy.exception.sqlite_errorcode,sqlite3.SQLITE_BUSY)
                        finally:
                            p.kill()
                            p.communicate(timeout=5)
                            self.assertEqual(p.returncode,-signal.SIGKILL)
                    log = raw(path.with_suffix(".db-wal"))
                    complete = points.index(edge)>=points.index("header3")
                    cold = committed if complete else prior
                    self.assertEqual(recover(raw(path),log),cold)
                    # Give a second untouched DB/WAL pair directly to DD
                    # before any stock connection can repair the index.
                    root = self.ref.root/edge
                    (root/"state").mkdir(parents=True)
                    target = shard(root,"x")
                    pair(target,raw(path),log)
                    self.assertEqual(int(run(root,"init","x").split()[-1]),cold["state_floor"][0][2])
                    run(root,"checkpoint","x")
                    with closing(sqlite3.connect(target)) as reopened:
                        self.assertEqual(state(reopened),cold)
                    # A surviving pager has the old state until a valid
                    # new publication or recovery after a split header.
                    live = state(db)
                    self.assertEqual(live,committed if edge.startswith("final") else prior)
                    advance(db,1)
                    self.assertEqual(state(db)["state_floor"][0][2],live["state_floor"][0][2]+1)
                with closing(sqlite3.connect(path)) as reopened:
                    self.assertEqual(state(reopened)["state_floor"][0][2],live["state_floor"][0][2]+1)



@contextmanager
def process(path):
    """Independent stock pager, transaction state and process lock table."""
    import select
    import sys
    code = """
import sqlite3,sys
assert sqlite3.sqlite_version=='3.46.1'
db=sqlite3.connect(sys.argv[1],isolation_level=None,timeout=1)
db.execute('PRAGMA wal_autocheckpoint=0')
for line in sys.stdin:
    cmd=line.strip()
    if cmd=='pin': db.execute('BEGIN')
    elif cmd=='release': db.rollback()
    elif cmd=='write': db.execute('UPDATE state_floor SET version=version+1')
    else: assert cmd=='read'
    print(db.execute('SELECT version FROM state_floor').fetchone()[0])
db.close()
"""
    with subprocess.Popen([sys.executable,"-uB","-c",code,path],stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE,stderr=subprocess.PIPE) as child:
        def command(op):
            child.stdin.write(op.encode()+b"\n")
            child.stdin.flush()
            if not select.select([child.stdout],[],[],5)[0]:
                raise AssertionError(("stock timed out",op))
            return int(child.stdout.readline())
        try:
            yield command
            assert child.communicate(timeout=5)==(b"",b"") and child.returncode==0
        finally:
            if child.poll() is None:
                child.kill()
