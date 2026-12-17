"""DD worker KV transaction against an independently executed stock WAL shard."""
from contextlib import closing, contextmanager
from pathlib import Path
import random
from freelist import audit
import select
import sqlite3
import struct
import subprocess
import time

from dd_oracle import result
from dd_sql import CMD, FLOOR
from wal_append import Fixture, STEP, raw, recover, state
from wal_recover import Cold, pair

RESERVE = "UPDATE state_floor SET version = MAX(version, ?) + ? WHERE singleton = 1"
UPSERT = ("INSERT INTO worker_kv (worker, binding, key, value, encoding, deleted, version) "
          "VALUES (?, ?, ?, ?, ?, ?, (SELECT version FROM state_floor WHERE singleton = 1) - ?) "
          "ON CONFLICT(worker, binding, key) DO UPDATE SET value = excluded.value, "
          "encoding = excluded.encoding, deleted = excluded.deleted, version = excluded.version "
          "WHERE excluded.version > worker_kv.version")
EXAMPLE = [("73",b"a\0b",0,3),("k",b"",1,2),("73",b"last\0",0,0)]


def field(data):
    return struct.pack("<I",len(data))+data


def statement(sql,values=()):
    params = bytearray(struct.pack("<I",len(values)))
    for v in values:
        if isinstance(v,int):
            params.extend(struct.pack("<Bq",1,v))
        elif v is None:
            params.append(0)
        else:
            params.append(4 if isinstance(v,bytes) else 3)
            params.extend(field(v if isinstance(v,bytes) else v.encode()))
    return field(sql.encode())+field(params)


def arguments(op):
    key,value,deleted,remaining = op
    return "w","b",key,value,"json" if deleted else "text",deleted,remaining


def batch(hint,count,ops):
    return (statement(RESERVE,(hint,count))+
            b"".join(statement(UPSERT,arguments(op)) for op in ops)+statement(FLOOR))


def apply(db,hint=7,count=5,ops=EXAMPLE):
    db.execute("BEGIN IMMEDIATE")
    try:
        if db.execute(RESERVE,(hint,count)).rowcount != 1:
            raise AssertionError("stock reservation")
        for op in ops:
            if db.execute(UPSERT,arguments(op)).rowcount != 1:
                db.rollback()
                return b""
        reply = field(result(db.execute(FLOOR).fetchall(),1))
        db.commit()
        return reply
    except BaseException:
        db.rollback()
        raise


class Bound(Fixture):
    def setUp(self):
        super().setUp()
        oracle = self.ref.root/"independent.db"
        pair(oracle,self.base,self.prefix)
        self.stock = self.ref.connect(oracle)
        self.assertEqual(state(self.stock),self.old)

    def cmd(self,mode):
        return [*CMD,"disposable-write",self.path.name,mode]

    def run_write(self,expected,mode="normal",data=b"",rc=0):
        p = subprocess.run(self.cmd(mode),cwd=self.path.parent,input=data,
                           capture_output=True,timeout=12)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(rc,expected,b""))

    def compare(self):
        expected = state(self.stock)
        self.assertEqual(state(self.db),expected)
        self.assertEqual(recover(raw(self.path),raw(self.wal)),expected)
        with closing(sqlite3.connect(self.path)) as reopened:
            self.assertEqual(state(reopened),expected)

    @contextmanager
    def paused(self,mode):
        cmd = self.cmd(mode) if mode != "pin" else [*CMD,"pin",self.path.name]
        with subprocess.Popen(cmd,cwd=self.path.parent,stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                self.assertTrue(select.select([p.stderr],[],[],10)[0])
                self.assertEqual(p.stderr.readline(),b"ready\n")
                yield p
            finally:
                if p.poll() is None:
                    p.kill()

    def finish(self,p,expected,code=0):
        self.assertEqual(p.communicate(b"go\n",timeout=10),(expected,b""))
        self.assertEqual(p.returncode,code)


class TestBound(Bound):
    def test_commands(self):
        def check(expect):
            before = raw(self.wal)
            self.run_write(expect+b"\n","commands")
            self.assertEqual(raw(self.wal),before)
        check(b"prior")
        self.db.execute("BEGIN IMMEDIATE")
        try:
            check(b"unavailable")
        finally:
            self.db.rollback()
        for conn in self.ref.handles.values():
            conn.close()
        self.ref.handles.clear()
        self.ref.run_consumer("group")
        self.db = self.ref.db
        check(b"published")
        self.db.execute("BEGIN IMMEDIATE")
        try:
            check(b"unavailable")
        finally:
            self.db.rollback()
        # The stock DD batch changes unrelated data. The original command
        # positions are still required even after its reservation.
        self.assertTrue(apply(self.db))
        check(b"retained")
        for sql in ("UPDATE memory_commands SET revision=7 WHERE idempotency_key='g2'",
                    "UPDATE memory_commands SET revision=6,result_blob=x'00' WHERE idempotency_key='g2'",
                    "DELETE FROM memory_commands WHERE idempotency_key='g2'"):
            self.db.execute(sql)
            check(b"diverged")
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_reconcile(self):
        for expected in (b"diverged", b"prior", b"published", b"diverged"):
            before = raw(self.wal)
            self.run_write(expected+b"\n","evidence")
            self.assertEqual(raw(self.wal),before)
            self.compare()
            apply(self.db)
            apply(self.stock)

    def test_grouped(self):
        before = raw(self.wal)
        self.run_write(b"","grouped")
        self.assertEqual(raw(self.wal),before)
        self.compare()

    def test_inbox(self):
        before = raw(self.wal)
        self.run_write(b"","inbox")
        self.assertEqual(raw(self.wal),before)
        self.compare()

    def test_worker(self):
        self.run_write(apply(self.stock))
        self.compare()
        self.assertEqual(self.db.execute("SELECT key,version,deleted FROM worker_kv ORDER BY key").fetchall(),
                         [("73",12,0),("k",10,1)])
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.run_write(apply(self.stock))
        self.compare()
        self.db.close()
        with closing(sqlite3.connect(self.path)) as legacy:
            self.assertEqual(state(legacy),state(self.stock))
            legacy.execute("UPDATE state_floor SET version=99")
            legacy.commit()
            self.assertEqual(legacy.execute("PRAGMA integrity_check").fetchone(),("ok",))
            self.assertEqual(subprocess.check_output([*CMD,"read",self.path.name],
                             cwd=self.path.parent,timeout=5),b"99\n")

    def test_mixed(self):
        reader = self.ref.connect(self.path)
        reader.execute("BEGIN")
        self.assertEqual(state(reader),self.old)
        with self.paused("pin") as goose, self.paused("hold") as writer:
            self.assertEqual(raw(self.wal),self.prefix)
            self.assertEqual(state(self.db),self.old)
            with self.assertRaises(sqlite3.OperationalError) as err:
                self.db.execute("BEGIN IMMEDIATE")
            self.assertEqual(err.exception.sqlite_errorcode,sqlite3.SQLITE_BUSY)
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone()[0],1)
            self.finish(writer,apply(self.stock))
            self.assertEqual(state(reader),self.old)
            self.compare()
            self.finish(goose,b"4\n12\n")
        reader.rollback()
        self.assertEqual(state(reader),state(self.stock))

    def test_handoff(self):
        self.db.execute("BEGIN IMMEDIATE")
        self.db.execute("UPDATE state_floor SET version=100")
        trace = self.ref.root/"handoff.log"
        cmd = ["strace","-qq","-e","trace=fcntl","-o",trace,*self.cmd("normal")]
        with subprocess.Popen(cmd,cwd=self.path.parent,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                deadline = time.monotonic()+3
                while not trace.exists() or not any("l_start=120," in line and "EAGAIN" in line
                                                   for line in trace.read_text().splitlines()):
                    self.assertIsNone(p.poll())
                    self.assertLess(time.monotonic(),deadline)
                    time.sleep(.005)
                self.assertEqual(raw(self.wal),self.prefix)
                self.db.commit()
                self.stock.execute("UPDATE state_floor SET version=100")
                self.assertEqual(p.communicate(timeout=10),(apply(self.stock),b""))
                self.assertEqual(p.returncode,0)
            finally:
                if p.poll() is None:
                    p.kill()
        self.compare()

    def test_abort(self):
        self.run_write(b"","stale",rc=7)
        # Independently reproduce the benchmark's zero-change second upsert.
        self.stock.execute("BEGIN IMMEDIATE")
        self.stock.execute(RESERVE,(7,2))
        args = ("worker","STORE","key",b"uncommitted","text",0,1)
        self.assertEqual([self.stock.execute(UPSERT,args).rowcount for _ in range(2)],[1,0])
        self.stock.rollback()
        for mode in ["rollback","cancel"]:
            with self.paused(mode) as p:
                self.assertEqual(state(self.db),self.old)
                self.finish(p,b"",7)
            self.assertEqual(raw(self.wal),self.prefix)
            self.db.execute("BEGIN IMMEDIATE")
            self.db.rollback()
            self.compare()
        self.run_write(apply(self.stock))
        self.compare()

    def test_invalid(self):
        for data in [batch(7,5,EXAMPLE)[:-1],batch(7,5,EXAMPLE[:-1]),
                     batch(7,2,[("k",b"x",0,1),("k",b"y",0,1)]),
                     batch(2**63-1,1,[("k",b"z",0,0)]),
                     batch(1,257,EXAMPLE),batch(0,1,[("k",b"x"*12289,0,0)]),
                     batch(0,2,[("k",b"ok",0,1),("73",None,0,0)]),
                     batch(1,1,[("73",b"x",2,0)]),batch(1,1,[("73",b"x",0,-1)])]:
            self.run_write(b"","raw",data,7)
            self.assertEqual(raw(self.wal),self.prefix)
            self.compare()

    def test_random(self):
        rng = random.Random(938748)
        for i in range(20):
            count = rng.randrange(2,13)
            n = rng.randrange(1,count+1)
            positions = sorted(rng.sample(range(1,count),n-1))+[count]
            hint = rng.randrange(0,200)
            ops = []
            for pos in positions:
                key = rng.choice(["k","73","é","nul\0key","z"])
                deleted = int(rng.random()<.25)
                value = b"" if deleted else rng.randbytes(rng.randrange(52))
                ops.append((key,value,deleted,count-pos))
            with self.subTest(i=i):
                expected = apply(self.stock,hint,count,ops)
                if i%4 == 3:
                    self.assertEqual(apply(self.db,hint,count,ops),expected)
                else:
                    self.run_write(expected,"raw",batch(hint,count,ops))
                self.compare()

    def test_growth(self):
        ops = [(f"key{i:03d}",bytes([i])*230,0,31-i) for i in range(32)]
        self.run_write(apply(self.stock,0,32,ops),"raw",batch(0,32,ops))
        self.compare()
        self.assertGreater(self.db.execute("PRAGMA page_count").fetchone()[0],12)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.compare()

    def test_reuse(self):
        def change(ops,stock=False):
            expected = apply(self.stock,0,len(ops),ops)
            if stock:
                self.assertEqual(apply(self.db,0,len(ops),ops),expected)
            else:
                self.run_write(expected,"raw",batch(0,len(ops),ops))
            self.compare()
            return audit(self,self.db)

        body = bytes(range(256))*48
        self.assertEqual(change([("k",body,0,0)],True),(15,set()))
        ref = self.ref.connect(self.path)
        ref.execute("BEGIN")
        old = state(ref)
        with self.paused("pin") as reader:
            self.assertEqual(change([("k",b"",1,0)]),(15,{13,14,15}))
            self.assertEqual(change([("k",body[::-1],0,0)]),(15,set()))
            self.assertEqual(state(ref),old)
            ref.rollback()
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0],1)
            self.finish(reader,b"5\n7\n")
        # Stock releases pages that the next transaction can reclaim.
        self.assertEqual(change([("k",b"",1,0)],True),(15,{13,14,15}))
        self.assertEqual(change([("k",body,0,0)]),(15,set()))
        # Allocate only the final value of the repeated key. No temporary
        # chain may leak, including after an aborted reservation.
        ops = [("k",body,0,2),("k",b"",1,1),("k",body[:5610],0,0)]
        log = raw(self.wal)
        self.run_write(b"","raw",batch(0,3,ops[:-1]),7)
        self.assertEqual(raw(self.wal),log)
        n,free = change(ops)
        self.assertEqual((n,len(free)),(15,2))
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.path.stat().st_size,15*4096)
        self.assertEqual(change([("k",body,0,0)]),(15,set()))
        self.assertEqual(change([("k",b"",1,0)]),(15,{13,14,15}))

    def test_extent(self):
        # 37 three-page values plus five table leaves fill the shard.
        body = bytes(range(256))*48
        for i in range(37):
            key = "k" if i==0 else str(i)
            ops = [(key,body,0,0)]
            self.run_write(apply(self.stock,0,1,ops),"raw",batch(0,1,ops))
        self.assertEqual(audit(self,self.db),(128,set()))
        self.compare()
        before = raw(self.path),raw(self.wal)
        attempt = [("n",body[::-1],0,0)]
        self.run_write(b"","raw",batch(0,1,attempt),7)
        self.assertEqual((raw(self.path),raw(self.wal)),before)
        self.compare()
        # Delete and replace in one transaction, reusing the old pages.
        replace = [("k",b"",1,1),*attempt]
        self.run_write(apply(self.stock,0,2,replace),"raw",batch(0,2,replace))
        self.assertEqual(audit(self,self.db),(128,set()))
        self.compare()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.path.stat().st_size,128*4096)

    def test_bounds(self):
        # Seven key/encoding bytes plus 249 value bytes per operation.
        ops = [("k",bytes([i])*249,0,255-i) for i in range(256)]
        beyond = ops[:-1]+[("k",b"x"*250,0,0)]
        self.run_write(b"","raw",batch(1,256,beyond),7)
        self.assertEqual(raw(self.wal),self.prefix)
        self.run_write(apply(self.stock,1,256,ops),"raw",batch(1,256,ops))
        self.compare()

    def test_cold_write(self):
        self.path = self.ref.root/"cold.db"
        self.wal = self.path.with_suffix(".db-wal")
        pair(self.path,self.base,self.prefix)
        self.run_write(apply(self.stock))
        self.assertEqual(recover(raw(self.path),raw(self.wal)),state(self.stock))
        with closing(sqlite3.connect(self.path)) as stock:
            self.assertEqual(state(stock),state(self.stock))

    def test_writer_busy(self):
        with self.paused("cancel") as writer:
            start = time.monotonic()
            self.run_write(b"",rc=7)
            self.assertGreaterEqual(time.monotonic()-start,4.1)
            self.assertEqual(raw(self.wal),self.prefix)
            self.finish(writer,b"",7)
        self.run_write(apply(self.stock))
        self.compare()


class TestInterruption(Cold):
    """Observe the stock owner's old snapshot and cold-reopen the same inode."""
    def setUp(self):
        super().setUp()
        path = self.ref.root/"comparison.db"
        pair(path,self.base,self.prefix)
        with closing(sqlite3.connect(path,isolation_level=None)) as oracle:
            self.expected = apply(oracle)
            self.committed = state(oracle)
        self.trace = self.ref.root/"writer.log"

    def command(self,mode,inject=None):
        fault = ["-e","inject="+inject] if inject else []
        return ["strace","-qq","-o",self.trace,"-e","trace=fcntl,pwrite64,fsync",*fault,
                *CMD,"disposable-write",self.path.name,mode]

    def baseline(self):
        stock = self.owner("baseline")
        p = subprocess.run(self.command("normal"),cwd=self.path.parent,capture_output=True,timeout=10)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(0,self.expected,b""))
        log = raw(self.wal)
        self.assertEqual(len(log),len(self.prefix)+4*STEP)
        self.assertEqual(log[:len(self.prefix)],self.prefix)
        lines = self.trace.read_text().splitlines()
        writes = [i for i,line in enumerate(lines) if line.startswith("pwrite64(")]
        sync, = [i for i,line in enumerate(lines) if line.startswith("fsync(")]
        lock, = [i for i,line in enumerate(lines) if "l_start=120," in line and "F_WRLCK" in line]
        unlock, = [i for i,line in enumerate(lines) if "l_start=120," in line and "F_UNLCK" in line]
        self.assertEqual(len(writes),8)
        self.assertTrue(lock < writes[0] < writes[-1] < sync < unlock)
        self.restart(stock,self.committed)
        # strace injection ordinals count occurrences of the selected syscall.
        return log, sum(line.startswith("fcntl(") for line in lines[:unlock+1])

    def verify_cut(self,stock,log,size,published):
        actual = raw(self.wal)
        self.assertEqual(actual,log[:len(self.prefix)+size])
        self.assertEqual(raw(self.path),self.base)
        expected = self.committed if size == 4*STEP else self.old
        self.assertEqual(recover(self.base,actual),expected)
        with closing(sqlite3.connect(self.path)) as live:
            self.assertEqual(state(live),self.committed if published else self.old)
        self.restart(stock,expected)

    def test_kill(self):
        log,unlock = self.baseline()
        # SIGKILL is delivered on syscall entry, before the selected write.
        cuts = [("pwrite64",i+1,(i//2)*STEP+24*(i%2),False) for i in range(8)]
        cuts += [("fsync",1,4*STEP,False),("fcntl",unlock,4*STEP,True)]
        for i,(op,n,size,published) in enumerate(cuts):
            with self.subTest(op=op,n=n):
                stock = self.owner(f"kill{i}")
                cmd = self.command("normal",f"{op}:signal=SIGKILL:when={n}")
                p = subprocess.run(cmd,cwd=self.path.parent,capture_output=True,timeout=10)
                self.assertEqual((p.returncode,p.stdout,p.stderr),(-9,b"",b""))
                self.verify_cut(stock,log,size,published)

    def test_fault(self):
        log,unlock = self.baseline()
        cuts = [(f"pwrite64:error=ENOSPC:when={i+1}",(i//2)*STEP+24*(i%2),False) for i in range(8)]
        cuts += [("pwrite64:retval=0:when=8",3*STEP+24,False),
                 ("fsync:error=EIO:when=1",4*STEP,False),
                 (f"fcntl:error=EIO:when={unlock}",4*STEP,True)]
        for i,(fault,size,published) in enumerate(cuts):
            with self.subTest(fault=fault):
                stock = self.owner(f"fault{i}")
                with subprocess.Popen(self.command("uncertain",fault),cwd=self.path.parent,
                                      stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
                    try:
                        self.assertTrue(select.select([p.stderr],[],[],10)[0])
                        self.assertEqual(p.stderr.readline(),b"ready\n")
                        self.assertIn("INJECTED",self.trace.read_text())
                        # The failed owner is still running. Another process
                        # must be able to acquire WRITE before it exits.
                        with closing(sqlite3.connect(self.path,timeout=0)) as sibling:
                            sibling.execute("BEGIN IMMEDIATE")
                            sibling.rollback()
                        self.assertEqual(p.communicate(b"go\n",timeout=10),(b"",b""))
                        self.assertEqual(p.returncode,7)
                    finally:
                        if p.poll() is None:
                            p.kill()
                self.verify_cut(stock,log,size,published)
