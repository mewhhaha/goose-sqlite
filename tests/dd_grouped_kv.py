"""DD SQL worker on routed stock shards larger than the image adapter."""
from contextlib import closing
from itertools import count, islice
from pathlib import Path
import random
import sqlite3
import struct
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_oracle import route
from dd_sql import CMD
from dd_storage import index, run, shard
from dd_write import apply, batch
from wal_append import STEP, checksum, raw


def routed(prefix, total):
    bucket = index("x")
    candidates = (f"{prefix}/{i:07d}" for i in count())
    return list(islice((k for k in candidates if route(b"w", b"b", k.encode()) == bucket), total))


ACCOUNTS = routed("tenant/accounts", 640)
INVOICES = routed("tenant/invoices/2026/paid", 256)


def invoices(n):
    return [(k, b"p"*64 if i%7 else b"", int(i%7 == 0), n-i-1)
            for i,k in enumerate(INVOICES[:n])]


def updates(n, stride=8):
    return [(ACCOUNTS[i*stride],bytes([i+1])*900,0,n-i-1) for i in range(n)]


def churn():
    # Exact effd641 schedule. Do not derive future requests from success.
    rng = random.Random(237509)
    choices = (INVOICES[:12],INVOICES[:48],ACCOUNTS[-32:],ACCOUNTS)
    for i in range(200):
        n = rng.randrange(2,20)
        keys = rng.choice(choices)
        ops = []
        for j in range(n):
            k = rng.choice(keys)
            tombstone = rng.randrange(4)==0
            size = rng.choice((0,10,64,550,1200,2800,4000))
            ops.append((k,b"" if tombstone else rng.randbytes(size),int(tombstone),n-1-j))
        yield i,choices.index(keys),ops


def dense():
    # worker, binding and encoding use six bytes total. Exercise the
    # exact 64 KiB aggregate payload limit over the 256 reserved slots.
    return [(INVOICES[i%8],bytes([i])*(250-len(INVOICES[i%8])),0,255-i)
            for i in range(256)]


def snapshot(db):
    return (db.execute("SELECT version FROM state_floor").fetchone()[0],
            db.execute("SELECT rowid,* FROM worker_kv ORDER BY rowid").fetchall())


def shape(db):
    return dict(db.execute("""SELECT name,count(*) FROM dbstat
        WHERE name IN ('worker_kv','sqlite_autoindex_worker_kv_1') GROUP BY name"""))


class TestGroupedKV(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        run(self.root,"init","x")
        self.path = shard(self.root,"x")
        self.wal = self.path.with_suffix(".db-wal")
        self.cmd = [*CMD,"disposable-write",self.path.name,"raw"]
        self.db = self.connect(self.path)
        self.db.execute("BEGIN")
        self.db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(900),'text',0,1)",
                            ((k,) for k in ACCOUNTS))
        self.db.execute("UPDATE state_floor SET version=1")
        self.db.commit()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertGreater(self.path.stat().st_size,128*4096)
        self.ref = self.connect(":memory:")
        self.db.backup(self.ref)

    def connect(self,path):
        db = sqlite3.connect(path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        db.execute("PRAGMA wal_autocheckpoint=0")
        return db

    def verify(self,db,expected):
        self.assertEqual(snapshot(db),expected)
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        pages = db.execute("PRAGMA page_count").fetchone()[0]
        free = db.execute("PRAGMA freelist_count").fetchone()[0]
        self.assertEqual(db.execute("SELECT count(*),count(distinct pageno) FROM dbstat").fetchone(),
                         (pages-free,pages-free))

    def write(self,hint,total,ops,reject=False):
        before = raw(self.wal)
        p = subprocess.run(self.cmd,cwd=self.path.parent,input=batch(hint,total,ops),
                           capture_output=True,env={},timeout=15)
        self.assertEqual((p.returncode,p.stderr),(7 if reject else 0,b""))
        log = raw(self.wal)
        if reject:
            self.assertEqual((p.stdout,log),(b"",before))
            self.verify(self.db,snapshot(self.ref))
            return 0
        self.assertEqual(p.stdout,apply(self.ref,hint,total,ops))
        self.assertTrue(log.startswith(before))
        frames = log[len(before) or 32:]
        self.assertEqual(len(frames)%STEP,0)
        entries = [struct.unpack_from(">II",frames,i) for i in range(0,len(frames),STEP)]
        self.assertTrue(3 <= len(entries) <= 64,entries)
        self.assertEqual(len({n for n,_ in entries}),len(entries))
        self.assertIn((2,0),entries)
        self.assertTrue(all(end == 0 for _,end in entries[:-1]))
        self.assertEqual(entries[-1],(1,self.db.execute("PRAGMA page_count").fetchone()[0]))
        self.verify(self.db,snapshot(self.ref))
        return len(entries)

    def restart(self):
        run(self.root,"checkpoint","x")
        self.assertEqual(self.wal.stat().st_size,0)
        self.db.close()
        self.db = self.connect(self.path)
        self.verify(self.db,snapshot(self.ref))
        self.assertEqual(int(run(self.root,"init","x").split()[-1]),snapshot(self.ref)[0])

    def test_split(self):
        old = snapshot(self.db)
        prior = shape(self.db)
        reader = self.connect(self.path)
        reader.execute("BEGIN")
        self.verify(reader,old)
        self.assertEqual(self.write(2,96,invoices(96)),12)
        self.verify(reader,old)
        with closing(sqlite3.connect(self.path)) as latest:
            self.verify(latest,snapshot(self.ref))
            self.assertTrue(all(shape(latest)[k] > n for k,n in prior.items()))
        reader.rollback()
        reader.close()
        self.restart()

    def test_mixed(self):
        # Include adjacent coalescing gaps and separated visits to a key.
        k,j = INVOICES[:2]
        self.write(8,7,[(k,b"before",0,5),(j,b"other",0,4),(k,b"",1,2),
                        (j,b"",1,1),(k,b"after",0,0)])
        self.assertEqual(self.db.execute("SELECT version,deleted FROM worker_kv WHERE key IN (?,?) ORDER BY key",
                                         (k,j)).fetchall(),[(15,0),(14,1)])
        rng = random.Random(80751)
        for i in range(24):
            n = rng.randrange(3,18)
            positions = sorted(rng.sample(range(1,n),n//2))+[n]
            ops = []
            for pos in positions:
                key = rng.choice(INVOICES[:21])
                delete = rng.randrange(5) == 0
                ops.append((key,b"" if delete else rng.randbytes(rng.randrange(1,250)),int(delete),n-pos))
            if i%3 == 0:
                self.assertEqual(apply(self.db,1,n,ops),apply(self.ref,1,n,ops))
            else:
                self.write(1,n,ops)
            if i in (10,23):
                self.restart()

    def test_space(self):
        # Insert first, then replace all payloads with DD tombstones.
        # Reuse the just-retired leaves both within and across commits.
        first = INVOICES[:4]
        def change(keys,value):
            return [(k,value,int(not value)) for k in keys]
        def commit(ops):
            n = len(ops)
            self.write(1,n,[(*op,n-i-1) for i,op in enumerate(ops)])
            return (self.db.execute("PRAGMA page_count").fetchone()[0],
                    self.db.execute("PRAGMA freelist_count").fetchone()[0])
        grow = change(first,b"g"*2900)
        drop = change(first,b"")
        extent,free = commit(grow+drop+grow)
        self.assertEqual(free,0)
        pages,free = commit(drop)
        self.assertEqual(pages,extent)
        self.assertGreater(free,0)
        self.restart()
        self.assertEqual(commit(grow),(extent,0))
        self.restart()

    def test_limits(self):
        # Distinct-page overflow and a late unsupported record must not
        # publish the floor or any of the earlier, individually valid rows.
        self.write(2,63,updates(63),True)
        k,j = INVOICES[:2]
        self.write(2,2,[(k,b"ok",0,1),(j,bytes(4061),0,0)],True)
        self.write(2,2,[(k,b"ok",0,1),(j,b"oops",0,1)],True)
        self.write(2,2,[(k,b"ok",0,1)],True)
        self.write(2,257,[(k,b"oops",0,0)],True)
        # 256 alternating mutations revisit a few pages without exhausting
        # the dirty budget. Check the independently assigned final versions.
        ops = dense()
        self.assertEqual(sum(len(k)+len(v)+6 for k,v,_,_ in ops),65536)
        k,v,d,r = ops[-1]
        self.write(2,256,[*ops[:-1],(k,v+b"!",d,r)],True)
        frames = self.write(2,256,ops)
        print("window group 256 operations, distinct WAL frames",frames,flush=True)
        self.restart()

    def test_churn(self):
        groups = [[],[],[],[]]
        for i,kind,ops in churn():
            if i%7 == 0:
                self.assertEqual(apply(self.db,2,len(ops),ops),apply(self.ref,2,len(ops),ops))
                self.verify(self.db,snapshot(self.ref))
            else:
                groups[kind].append(self.write(2,len(ops),ops))
            if i%20 == 19:
                self.restart()
        self.assertEqual([len(g) for g in groups],[40,49,47,35])
        for kind,g in enumerate(groups):
            g.sort()
            print("churn key pool",kind,"commits",len(g),"frames median/max",g[(len(g)-1)//2],g[-1],flush=True)

    def test_capacity(self):
        # The same 62 commands touch either 16 or 62 rowid leaves.
        self.assertEqual(self.write(2,62,updates(62,1)),18)
        self.restart()
        self.assertEqual(self.write(2,62,updates(62)),64)
        self.write(2,63,updates(63),True)
        self.restart()

    def test_cuts(self):
        self.cuts(invoices(96),12)

    def test_full_cuts(self):
        self.cuts(updates(62),64)

    def cuts(self,ops,frames):
        for db in (self.db,self.ref):
            db.execute("UPDATE state_floor SET version=2")
        old = snapshot(self.db)
        payload = batch(2,len(ops),ops)
        reply = apply(self.ref,2,len(ops),ops)
        new = snapshot(self.ref)
        base,prefix = raw(self.path),raw(self.wal)
        self.assertEqual(len(prefix),32+STEP)

        def attempt(folder,fault=None):
            dest = folder/self.path.relative_to(self.root)
            dest.parent.mkdir()
            dest.write_bytes(base)
            wal = dest.with_suffix(".db-wal")
            wal.write_bytes(prefix)
            (folder/"control.db").write_bytes((self.root/"control.db").read_bytes())
            trace = folder/"calls"
            flags = ["strace","-qq","-yy","-s","0","-o",trace,"-e","trace=fcntl,pwrite64,fsync"]
            cmd = list(self.cmd)
            if fault:
                flags.extend(["-e","inject="+fault])
                if "error=" in fault:
                    cmd[-1] = "raw-uncertain"
            with closing(sqlite3.connect(dest,isolation_level=None)) as pin:
                pin.execute("BEGIN")
                self.assertEqual(snapshot(pin),old)
                proc = subprocess.run([*flags,*cmd],input=payload,cwd=dest.parent,env={},
                                      capture_output=True,timeout=15)
                lines = trace.read_text().splitlines()
                expected = 0 if not fault else (7 if "error=" in fault else -9)
                self.assertEqual((proc.returncode,proc.stdout,proc.stderr),
                                 (expected,b"" if fault else reply,b""),fault)
                if expected == 7:
                    self.assertTrue(any("INJECTED" in line for line in lines))
                self.assertEqual(snapshot(pin),old)
                # Until both headers publish, other attached readers may
                # see the old revision even with a complete commit on disk.
                with closing(sqlite3.connect(dest,isolation_level=None,timeout=0)) as live:
                    self.verify(live,new if not fault or fault.startswith("fcntl") else old)
                    live.execute("BEGIN IMMEDIATE")
                    live.rollback()
                return lines,raw(dest),raw(wal)

        with TemporaryDirectory(dir=self.root) as tmp:
            lines,image,complete = attempt(Path(tmp))
        self.assertEqual(image,base)
        self.assertEqual(len(complete),len(prefix)+frames*STEP)
        self.assertTrue(complete.startswith(prefix))
        if frames == 64:
            impossible = bytearray(complete)
            struct.pack_into(">II",impossible,len(impossible)-STEP,3,0)
            malformed = bytearray(complete[:-STEP])
            malformed[-1] ^= 1
            for bad in (checksum(impossible),malformed):
                with TemporaryDirectory(dir=self.root) as tmp:
                    cold = Path(tmp)
                    dest = cold/self.path.relative_to(self.root)
                    dest.parent.mkdir()
                    (cold/"control.db").write_bytes((self.root/"control.db").read_bytes())
                    dest.write_bytes(base)
                    wal = dest.with_suffix(".db-wal")
                    wal.write_bytes(bad)
                    run(cold,"checkpoint","x",rc=4)
                    self.assertEqual((raw(dest),raw(wal)),(base,bad))
        writes = [s for s in lines if s.startswith("pwrite64(")]
        self.assertEqual(len(writes),2*frames)
        self.assertTrue(all(f"/{self.wal.name}>" in s for s in writes))
        self.assertEqual(sum(s.startswith("fsync(") for s in lines),1)
        locks = [s for s in lines if s.startswith("fcntl(")]
        unlock, = [i+1 for i,s in enumerate(locks) if "F_UNLCK" in s and "l_start=120," in s]
        cuts = [(f"pwrite64:signal=SIGKILL:when={i+1}",STEP*(i//2)+24*(i%2)) for i in range(2*frames)]
        cuts.extend([(f"pwrite64:error=ENOSPC:when={2*frames}",(frames-1)*STEP+24),
                     ("fsync:signal=SIGKILL:when=1",frames*STEP),
                     ("fsync:error=EIO:when=1",frames*STEP),
                     (f"fcntl:signal=SIGKILL:when={unlock}",frames*STEP),
                     (f"fcntl:error=EIO:when={unlock}",frames*STEP)])
        for fault,size in cuts:
            with self.subTest(fault=fault), TemporaryDirectory(dir=self.root) as tmp:
                folder = Path(tmp)
                _,image,log = attempt(folder,fault)
                self.assertEqual(image,base)
                self.assertEqual(log,complete[:len(prefix)+size])
                expected = new if size == frames*STEP else old
                # No resubmission. Independently cold-open both raw pairs.
                cold = folder/"fresh"
                (cold/"state").mkdir(parents=True)
                (cold/"control.db").write_bytes((self.root/"control.db").read_bytes())
                for goose in (False,True):
                    dest = cold/self.path.relative_to(self.root) if goose else folder/"stock.db"
                    dest.write_bytes(image)
                    dest.with_suffix(".db-wal").write_bytes(log)
                    if goose:
                        run(cold,"checkpoint","x")
                        self.assertEqual(dest.with_suffix(".db-wal").stat().st_size,0)
                    with closing(sqlite3.connect(dest)) as reopened:
                        self.verify(reopened,expected)
        print("group interruptions",len(cuts),"WAL prefix and single reservation verified",flush=True)

    def test_memory(self):
        import select
        for ops in (invoices(1),invoices(96),dense(),updates(62,1),updates(62)):
            n = len(ops)
            payload = batch(2,n,ops)
            with subprocess.Popen([*self.cmd[:-1],"raw-profile"],cwd=self.path.parent,env={},
                                  stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
                try:
                    p.stdin.write(str(len(payload)).encode()+b"\n"+payload)
                    p.stdin.flush()
                    self.assertTrue(select.select([p.stderr],[],[],8)[0])
                    self.assertEqual(p.stderr.readline(),b"ready\n")
                    status = Path(f"/proc/{p.pid}/status").read_text()
                    peak, = [int(s.split()[1]) for s in status.splitlines() if s.startswith("VmHWM:")]
                    expected = apply(self.ref,2,n,ops)
                    self.assertEqual(p.communicate(b"go\n",timeout=10),(expected,b""))
                    self.assertEqual(p.returncode,0)
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait()
            self.verify(self.db,snapshot(self.ref))
            frames = (self.wal.stat().st_size-32)//STEP
            self.assertTrue(3 <= frames <= 64)
            self.assertLess(peak,16*1024)
            print("window ops",n,"peak KiB",peak,"frames",frames,"dirty bytes",frames*4096,flush=True)
            self.restart()

    def test_competing(self):
        import time
        old = snapshot(self.db)
        reader = self.connect(self.path)
        reader.execute("BEGIN")
        self.verify(reader,old)
        self.db.execute("BEGIN IMMEDIATE")
        for db in (self.ref,self.db):
            db.execute("UPDATE state_floor SET version=70")
            db.execute("UPDATE worker_kv SET version=70,value=x'0102' WHERE rowid=1")
        ops = [(ACCOUNTS[0],b"",1,3),(INVOICES[0],b"test",0,0)]
        trace = self.root/"wait"
        with subprocess.Popen(["strace","-qq","-o",trace,"-e","trace=fcntl",*self.cmd],
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                              cwd=self.path.parent,env={}) as proc:
            try:
                proc.stdin.write(batch(2,4,ops))
                proc.stdin.close()
                proc.stdin = None
                deadline = time.monotonic()+4
                while time.monotonic() < deadline:
                    if trace.exists() and any("l_start=120," in line and "F_WRLCK" in line and
                                              "EAGAIN" in line for line in trace.read_text().splitlines()):
                        break
                    self.assertIsNone(proc.poll())
                    time.sleep(.005)
                else:
                    self.fail("did not observe WAL_WRITE contention")
                self.verify(reader,old)
                self.db.commit()
                self.assertEqual(proc.communicate(timeout=10),(apply(self.ref,2,4,ops),b""))
                self.assertEqual(proc.returncode,0)
            finally:
                self.db.rollback()
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
        self.verify(reader,old)
        reader.rollback()
        reader.close()
        self.verify(self.db,snapshot(self.ref))
        self.assertEqual(snapshot(self.db)[0],74)
        for db in (self.db,self.ref):
            db.execute("UPDATE worker_kv SET version=90 WHERE rowid=2")
        self.write(74,4,ops,True)
        self.write(90,4,ops)
        self.restart()
