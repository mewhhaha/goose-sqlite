"""Start a generation on an existing zero-length WAL and interrupt it."""
from contextlib import closing
import random
import resource
import signal
import sqlite3
import struct
import subprocess

import dd_oracle
from wal_append import CMD, STEP, checksum, raw, recover, state
from wal_recover import Cold, oracle
from wal_write import directory


class Empty(Cold):
    def setUp(self):
        super().setUp()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(raw(self.wal),b"")
        self.base = raw(self.path)

    def pin(self):
        reader = self.ref.connect(self.path)
        reader.execute("BEGIN")
        old = state(reader)
        self.assertEqual(old,state(self.db))
        return reader,old

    def visible(self,rows):
        self.assertEqual(state(self.db),rows)
        self.assertEqual(subprocess.check_output(["sqlite3","-bail",self.path,
            "SELECT version FROM state_floor; PRAGMA integrity_check;"],timeout=5),
            ("%d\nok\n"%rows["state_floor"][0][-1]).encode())

    def validate(self,before,log):
        self.assertEqual(struct.unpack_from(">IIII",log),(0x377f0682,3007000,4096,0))
        self.assertNotEqual(log[16:24],before[32:40])
        self.assertEqual(checksum(log),log)
        count = (len(log)-32)//STEP
        self.assertEqual(len(log),32+count*STEP)
        for i in range(count):
            self.assertEqual(struct.unpack_from(">I8s",log,36+i*STEP),
                             (12 if i+1==count else 0,log[16:24]))
        shm = raw(self.shm)
        self.assertEqual(shm[:48],shm[48:96])
        self.assertEqual(shm[32:40],log[16:24])
        self.assertEqual(shm[136:],directory(log))
        change, = struct.unpack_from("<I",before,8)
        self.assertEqual(struct.unpack_from("<I",shm,8)[0],(change+1)&0xffffffff)
        self.assertEqual(struct.unpack_from("<BBH4I",shm,12),
                         (1,0,4096,count,12,*struct.unpack_from(">II",log,len(log)-4104)))
        self.assertEqual([struct.unpack_from("<I",shm,i)[0] for i in (96,128)],[0,0])


class TestGeneration(Empty):
    def test_truncate(self):
        reader,old = self.pin()
        before = raw(self.shm)
        self.assertNotEqual(before[136:],bytes(32768-136))
        inode = self.wal.stat().st_ino
        trace = self.ref.root/"trace"
        p = self.start("entry3",mode="disposable",trace=trace)
        self.assertEqual(state(reader),old)
        self.assertEqual(state(self.db),old)
        self.assertEqual(raw(self.shm)[:96],before[:96])
        self.assertEqual(raw(self.shm)[136:],directory(raw(self.wal)))
        with self.assertRaises(sqlite3.OperationalError) as busy:
            self.db.execute("BEGIN IMMEDIATE")
        self.assertEqual(busy.exception.sqlite_errorcode,sqlite3.SQLITE_BUSY)
        self.finish(p,output=b"committed\n")
        self.assertEqual(self.wal.stat().st_ino,inode)
        log = raw(self.wal)
        self.validate(before,log)
        self.assertEqual(recover(self.base,log),self.new)
        self.visible(self.new)
        self.assertEqual(state(reader),old)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,4,0))
        self.assertEqual(raw(self.path),self.base)
        self.db.execute("UPDATE state_floor SET version=6")
        self.assertEqual(state(reader),old)
        reader.rollback()
        reader.close()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.db.close()
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**self.new,"state_floor":[(1,1,6)]})
        lines = trace.read_text().splitlines()
        calls = [l for l in lines if l.startswith(("pwrite64(","fsync("))]
        self.assertEqual(len(calls),12)
        self.assertRegex(calls[0],r"^pwrite64\(.*db-wal>.* 32, 0\) += 32")
        self.assertRegex(calls[1],r"^fsync\(.*db-wal>\) += 0")
        self.assertRegex(calls[2],r"^fsync\(.*state>\) += 0")
        self.assertRegex(calls[-1],r"^fsync\(.*db-wal>\) += 0")
        for i,line in enumerate(calls[3:-1]):
            size = (24,4096)[i%2]
            pos = 32+(i//2)*STEP+(i%2)*24
            self.assertRegex(line,rf"^pwrite64\(.*db-wal>.* {size}, {pos}\) += {size}")
        self.assertFalse(any(l.startswith("ftruncate") for l in lines))

    def test_conflict(self):
        reader,old = self.pin()
        before = raw(self.shm)
        self.db.execute("BEGIN IMMEDIATE")
        self.finish(self.start(mode="disposable"),7)
        self.db.rollback()
        self.assertEqual(raw(self.wal),b"")
        self.assertEqual(raw(self.shm),before)
        p = self.start("pinned0",mode="disposable")
        self.db.execute("UPDATE worker_kv SET value=x'fedc'")
        winner = raw(self.wal)
        self.finish(p,7)
        self.assertEqual(raw(self.wal),winner)
        self.assertEqual(state(reader),old)
        self.assertEqual(state(self.db)["worker_kv"][0][4],b"\xfe\xdc")
        reader.close()

    def test_cold(self):
        self.db.close()
        self.db = self.ref.connect(self.path)
        reader,old = self.pin()
        before = raw(self.shm)
        self.assertEqual(struct.unpack_from("<HII",before,14),(0,0,0))
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        self.validate(before,raw(self.wal))
        self.visible(self.new)
        self.assertEqual(state(reader),old)
        reader.close()

    def test_goose_reset(self):
        self.db.close()
        self.cold("owned")
        owner = self.start("ready0",mode="reset")
        self.assertEqual(raw(self.wal),b"")
        self.db = self.ref.connect(self.path)
        reader,old = self.pin()
        self.assertEqual(old,self.old)
        before = raw(self.shm)
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        self.validate(before,raw(self.wal))
        self.visible(self.new)
        self.assertEqual(state(reader),old)
        reader.close()
        self.finish(owner,output=b"reset\n")
        self.db.close()
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),self.new)

    def test_randomized(self):
        rng = random.Random(0xFEED32)
        twin = self.ref.root/"reference.db"
        twin.write_bytes(self.base)
        stock = self.ref.connect(twin)
        stock.executescript("PRAGMA synchronous=FULL; PRAGMA wal_autocheckpoint=0;")
        keys = [f"key-{i}" for i in range(700)
                if dd_oracle.route(b"w",b"b",f"key-{i}".encode())==self.ref.shard][:9]
        self.assertEqual(len(keys),9)
        salts = set()
        for i in range(40):
            floor = 4+i
            key = rng.choice(keys)
            payload = rng.randbytes(rng.randrange(0,125))
            for db in (stock,self.db):
                self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            reader,old = self.pin()
            before,base = raw(self.shm),raw(self.path)
            if rng.getrandbits(1):
                self.db.execute("BEGIN IMMEDIATE")
                self.finish(self.start(mode="disposable"),7)
                self.db.rollback()
            stock.execute("BEGIN IMMEDIATE")
            stock.execute("UPDATE state_floor SET version=version+1")
            stock.execute("""INSERT INTO worker_kv VALUES('w','b',?,?,'binary',0,?)
                ON CONFLICT(worker,binding,key) DO UPDATE SET value=excluded.value,version=excluded.version""",
                (key,payload,floor+1))
            stock.commit()
            p = subprocess.run([*CMD,"disposable-put",self.path.name,str(floor),key],
                               cwd=self.path.parent,input=payload,capture_output=True,timeout=5)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b"committed\n",b""))
            log = raw(self.wal)
            self.validate(before,log)
            self.assertNotIn(log[16:24],salts)
            salts.add(log[16:24])
            self.assertEqual(raw(self.path),base)
            expected = state(stock)
            self.assertEqual(state(self.db),expected)
            self.assertEqual(recover(base,log),expected)
            self.assertEqual(state(reader),old)
            reader.close()
        self.db.close()
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),state(stock))


class TestFirstCrash(Empty):
    def verify(self,owner,label,size):
        log = raw(self.wal)
        self.assertEqual(len(log),size)
        self.assertEqual(raw(self.path),self.base)
        expected = self.new if size==32+4*STEP else self.old
        rows,index = oracle(self.base,log)
        self.assertEqual(rows,expected)
        stale = raw(self.shm)
        if size and stale[:48]==stale[48:96] and not struct.unpack_from("<I",stale,16)[0]:
            # An empty published end cannot establish whether a durable
            # commit exists. Never overwrite a tail on a second attempt.
            self.finish(self.start(mode="disposable"),9)
            self.assertEqual(raw(self.wal),log)
        self.restart(owner,expected)
        self.cold("goose-"+label,log,stale)
        reopened = self.start("ready0")
        rebuilt = raw(self.shm)
        self.assertEqual(rebuilt[:136],index[:136])
        # The stock directory is unspecified with no complete first frame.
        if size>=32+STEP:
            self.assertEqual(rebuilt,index)
        self.assertEqual(raw(self.wal),log)
        with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
            self.assertEqual(state(db),expected)
            db.execute("UPDATE state_floor SET version=9")
            self.assertEqual(state(db),{**expected,"state_floor":[(1,1,9)]})
        self.finish(reopened)

    def test_kill(self):
        cuts = {"pinned0":0,"directory0":0,"locked0":0,"walheader0":32,"headersync0":32,"namesync0":32}
        for i in range(4):
            cuts[f"header{i}"] = 32+i*STEP+24
            cuts[f"frame{i}"] = 32+(i+1)*STEP
        for stop in ("synced0","entry0","entry1","entry2","entry3","half48","copy48",
                     "half0","copy0","unlocked0","released0","ack"):
            cuts[stop] = 32+4*STEP
        for stop,size in cuts.items():
            with self.subTest(stop=stop):
                owner = self.owner(stop,truncate=True)
                self.assertEqual(raw(self.wal),b"")
                if stop=="ack":
                    self.finish(self.start(mode="disposable"),output=b"committed\n")
                else:
                    self.kill(self.start(stop,mode="disposable"))
                if stop in ("copy0","unlocked0","released0","ack"):
                    with closing(sqlite3.connect(self.path)) as db:
                        self.assertEqual(state(db),self.new)
                elif stop not in ("half48","copy48","half0"):
                    with closing(sqlite3.connect(self.path)) as db:
                        self.assertEqual(state(db),self.old)
                self.verify(owner,stop,size)

    def test_faults(self):
        sizes = [0]
        for i in range(4):
            sizes.extend([32+i*STEP,32+i*STEP+24])
        cases = [(f"pwrite64:error=ENOSPC:when={n+1}",size) for n,size in enumerate(sizes)]
        cases.extend([("fsync:error=EIO:when=1",32),("fsync:error=EIO:when=2",32),
                      ("fsync:error=EIO:when=3",32+4*STEP),("fcntl:error=EIO:when=13",32+4*STEP)])
        for i,(fault,size) in enumerate(cases):
            with self.subTest(fault=fault):
                owner = self.owner(str(i),truncate=True)
                trace = self.ref.root/"fault.trace"
                self.finish(self.start(mode="disposable",trace=trace,inject=fault),5)
                self.assertIn("INJECTED",trace.read_text())
                self.verify(owner,str(i),size)

    def test_bad_header(self):
        for size in (1,16,25,31,32):
            with self.subTest(size=size):
                broken = bytearray(self.prefix[:size])
                broken[-1] ^= 1
                stale = bytes(32768)
                self.cold(f"broken-{size}",broken,stale)
                self.finish(self.start(),3)
                self.assertEqual(raw(self.path),self.base)
                self.assertEqual(raw(self.wal),broken)
                self.assertEqual(raw(self.shm),stale)

    def test_short(self):
        for limit in (1,16,25,31,33,55,56+1471,32+4*STEP-1):
            with self.subTest(limit=limit):
                owner = self.owner(str(limit),truncate=True)
                def constrain():
                    signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
                    resource.setrlimit(resource.RLIMIT_FSIZE,(limit,limit))
                p = subprocess.run([*CMD,"disposable",self.path.name,"4","-"],cwd=self.path.parent,
                                   preexec_fn=constrain,capture_output=True,timeout=5)
                self.assertEqual((p.returncode,p.stdout,p.stderr),(5,b"",b""))
                self.verify(owner,str(limit),limit)
