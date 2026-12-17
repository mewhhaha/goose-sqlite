"""Grow an existing DD shard using the same direct-AOT pager as rollback mode."""
from contextlib import closing
import random
import resource
import signal
import sqlite3
import struct
import subprocess

import dd_oracle
from wal_append import CMD, STEP, raw, state, recover, checksum
from wal_live import PinChecks
from wal_passive import PASSIVE, progress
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


SPLIT = """BEGIN IMMEDIATE; UPDATE state_floor SET version=5;
    INSERT INTO worker_kv VALUES('w','b','73',x'610062','binary',0,5); COMMIT;"""


class TestResize(Growth):
    def prepare(self,index=True,stock=False):
        self.seed(index)
        if stock:
            self.db.executescript(SPLIT)
        else:
            self.finish(self.start(mode="disposable"),output=b"committed\n")
            self.validate(raw(self.wal))
        self.shape(self.db)
        self.prefix = raw(self.wal)
        self.count = (len(self.prefix)-32)//STEP
        self.assertEqual(raw(self.path),self.base)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(FULL)").fetchone(),(0,self.count,self.count))
        self.expected = raw(self.path)
        self.assertEqual(len(self.expected),self.final*PAGE)
        self.assertEqual(raw(self.wal),self.prefix)
        self.db.close()

    def check(self):
        self.assertEqual(raw(self.path),self.expected)
        self.assertEqual(raw(self.wal),self.prefix)
        shm = raw(self.shm)
        self.assertEqual([struct.unpack_from("<I",shm,i)[0] for i in (16,20,96,128)],
                         [self.count,self.final,self.count,self.count])
        self.reopen()

    def full(self,index,stock):
        self.prepare(index,stock)
        self.cold("candidate")
        inode = self.path.stat().st_ino
        trace = self.ref.root/"checkpoint.trace"
        self.finish(self.start(mode="checkpoint",trace=trace),output=b"checkpointed\n")
        self.assertEqual(inode,self.path.stat().st_ino)
        io = [l for l in trace.read_text().splitlines()
              if l.startswith(("fsync(","pwrite64(","ftruncate(")) and "db-shm>" not in l]
        self.assertRegex(io[0],r"^fsync\(.*db-wal>\) += 0")
        for i in (1,2):
            self.assertRegex(io[-3-i],rf"^pwrite64\(.*db>.*4096, {(self.final-i)*PAGE}\) += 4096")
        self.assertRegex(io[-3],r"^pwrite64\(.*db>.*4096, 0\) += 4096")
        self.assertRegex(io[-2],rf"^ftruncate\(.*db>, {self.final*PAGE}\) += 0")
        self.assertRegex(io[-1],r"^fsync\(.*db>\) += 0")
        self.check()

    def test_stock_table(self):
        self.full(False,True)

    def test_stock_index(self):
        self.full(True,True)

    def test_goose_table(self):
        self.full(False,False)

    def test_goose_index(self):
        self.full(True,False)

    def retry(self,done=False):
        self.assertEqual(raw(self.wal),self.prefix)
        self.assertEqual(struct.unpack_from("<I",raw(self.shm),96),(self.count if done else 0,))
        # Stock restarts directly on a sibling, including the stale SHM.
        # Goose retries the original partial file without stock intervention.
        twin = self.ref.root/"interrupted.db"
        pair(twin,raw(self.path),self.prefix)
        twin.with_suffix(".db-shm").write_bytes(raw(self.shm))
        with closing(sqlite3.connect(twin)) as db:
            self.shape(db)
            self.assertEqual(db.execute(TRUNCATE).fetchone(),(0,0,0))
        self.assertEqual(raw(twin),self.expected)
        self.finish(self.start(mode="checkpoint"),output=b"checkpointed\n")
        self.check()

    def test_kill(self):
        self.prepare()
        for stop in ("attempt0","logsync0","page2","page4","page14","page15","page16",
                     "page1","sizing0","sized0","dbsync0","complete0","backfilled0"):
            with self.subTest(stop=stop):
                self.cold(stop)
                self.kill(self.start(stop,mode="checkpoint"))
                pages = 14 if stop in ("attempt0","logsync0","page2","page4","page14") else 15 if stop=="page15" else 16
                self.assertEqual(self.path.stat().st_size,pages*PAGE)
                self.retry(stop in ("complete0","backfilled0"))

    def test_faults(self):
        self.prepare()
        cases = ["fsync:error=EIO:when=1","ftruncate:error=EIO:when=1","fsync:error=EIO:when=2"]
        cases.extend(f"pwrite64:error=ENOSPC:when={n}" for n in range(1,self.count+1))
        for i,fault in enumerate(cases):
            with self.subTest(fault=fault):
                self.cold(str(i),stale=bytes(32768))
                trace = self.ref.root/"io.trace"
                self.finish(self.start(mode="checkpoint",trace=trace,inject=fault),6)
                self.assertRegex(trace.read_text(),r"db(?:-wal)?>.*INJECTED")
                if i==0:
                    self.assertEqual(raw(self.path),self.base)
                self.retry()

    def test_short(self):
        self.prepare()
        for limit in (14*PAGE+1,14*PAGE+2199,16*PAGE-1):
            with self.subTest(limit=limit):
                self.cold(str(limit),stale=bytes(32768))
                def constrain():
                    signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
                    resource.setrlimit(resource.RLIMIT_FSIZE,(limit,limit))
                p = subprocess.run([*CMD,"checkpoint",self.path.name,"-"],cwd=self.path.parent,
                                   preexec_fn=constrain,capture_output=True,timeout=5)
                self.assertEqual((p.returncode,p.stdout,p.stderr),(6,b"",b""))
                self.assertEqual(raw(self.path),self.base[:PAGE]+self.expected[PAGE:limit])
                self.retry()

    def test_missing(self):
        self.prepare()
        # Recompute the WAL checksum so only the coverage check can
        # distinguish a missing new page from a legitimate duplicate.
        pos = next(p for p in range(32,len(self.prefix),STEP)
                   if struct.unpack_from(">I",self.prefix,p)==(15,))
        bad = bytearray(self.prefix)
        struct.pack_into(">I",bad,pos,16)
        self.cold("missing",checksum(bad),bytes(32768))
        partial = self.base+b"partial"
        self.path.write_bytes(partial)
        self.finish(self.start(mode="checkpoint"),3)
        self.assertEqual(raw(self.path),partial)
        self.assertEqual(raw(self.shm),bytes(32768))


class TestGrowthPassive(Growth):
    def status(self,end,safe):
        self.finish(self.start(mode="passive"),output=f"0 {end} {safe}\n".encode())
        self.assertEqual(progress(self.path)[:2],(end,safe))

    def test_pinned(self):
        self.seed()
        # Start both owners from cold copies. A reused stock writer may
        # legitimately use a different page-one change counter.
        self.db.close()
        self.cold("candidate")
        self.cmd[-1] = self.path.name
        self.db = self.ref.connect(self.path)
        twin = self.ref.root/"independent.db"
        pair(twin,self.base,self.prefix)
        stock = self.ref.connect(twin)
        for db in (self.db,stock):
            db.executescript("PRAGMA synchronous=FULL; PRAGMA wal_autocheckpoint=0;")
            self.assertEqual(state(db),self.old)
        def pin_pair(expected):
            pair = [self.ref.connect(path) for path in (self.path,twin)]
            for db in pair:
                db.execute("BEGIN")
                self.assertEqual(state(db),expected)
            return pair

        def compare(safe,physical):
            self.assertEqual(stock.execute(PASSIVE).fetchone(),(0,8,safe))
            self.status(8,safe)
            self.assertEqual(self.path.stat().st_size,physical*PAGE)
            self.assertEqual(raw(self.path),raw(twin))
            self.assertEqual(progress(self.path),progress(twin))
            self.assertEqual(state(self.db),state(stock))

        older = pin_pair(self.old)
        first = self.pin()
        for db in (self.db,stock):
            db.executescript(SPLIT)
            self.shape(db)
        newer = pin_pair(self.new)
        second = self.pin()
        # A later version of page 14 prevents copying that page at mark
        # 7. This leaves the physical base at 13 while page one names 14.
        for db in (self.db,stock):
            db.execute("UPDATE worker_kv SET value=x'010203' WHERE key='73'")
        self.assertEqual(struct.unpack_from(">I",raw(self.wal),32+7*STEP),(14,))
        compare(1,12)
        for db in older:
            self.assertEqual(state(db),self.old)
            db.close()
        self.status(8,1)
        self.read(first,self.old,"older.db")
        compare(7,13)
        for db in newer:
            self.assertEqual(state(db),self.new)
            db.close()
        self.read(second,self.new,"newer.db")
        compare(8,14)
        expected = state(stock)
        for db in (self.db,stock):
            self.assertEqual(db.execute(TRUNCATE).fetchone(),(0,0,0))
            db.close()
        for path in (self.path,twin):
            with closing(sqlite3.connect(path)) as db:
                self.assertEqual(state(db),expected)

    def test_zero(self):
        self.seed(True,True)
        reader = self.ref.connect(self.path)
        reader.execute("BEGIN")
        self.assertEqual(state(reader),self.old)
        pinned = self.pin()
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        self.status(8,0)
        self.assertEqual(state(reader),self.old)
        reader.close()
        self.status(8,0)
        self.assertEqual(raw(self.path),self.base)
        self.read(pinned,self.old,"before-index.db")
        self.status(8,8)
        self.assertEqual(self.path.stat().st_size,16*PAGE)
        self.db.close()
        self.reopen()

    def test_race(self):
        self.seed()
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        log = raw(self.wal)
        twin = self.ref.root/"capture.db"
        pair(twin,self.base,log)
        with closing(sqlite3.connect(twin,isolation_level=None)) as db:
            self.assertEqual(db.execute(PASSIVE).fetchone(),(0,7,7))
            captured = raw(twin)
        self.db.execute("BEGIN IMMEDIATE")
        self.db.execute("UPDATE state_floor SET version=6")
        trace = self.ref.root/"race.trace"
        p = self.start("logsync0",mode="passive",trace=trace)
        self.db.commit()
        self.finish(p,output=b"0 7 7\n")
        self.assertNotIn("ftruncate(",trace.read_text())
        self.assertEqual(raw(self.path),captured)
        self.assertEqual(progress(self.path)[:2],(8,7))
        self.status(8,8)
        self.db.close()
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**self.new,"state_floor":[(1,1,6)]})

    def test_partial(self):
        self.seed()
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        reader = self.ref.connect(self.path)
        reader.execute("BEGIN")
        self.shape(reader)
        pinned = self.pin()
        size = 12*PAGE+701
        def constrain():
            signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE,(size,size))
        p = subprocess.run([*CMD,"passive",self.path.name,"-"],cwd=self.path.parent,
                           preexec_fn=constrain,capture_output=True,timeout=5)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(6,b"",b""))
        self.assertEqual(self.path.stat().st_size,size)
        self.assertEqual(progress(self.path)[:2],(7,0))
        self.assertEqual(progress(self.path)[-1],7)
        self.read(pinned,self.new,"partial.db")
        self.shape(reader)
        self.shape(self.db)
        self.status(7,7)
        self.shape(reader)
        reader.close()
        self.db.close()
        self.reopen()


class TestGrowthSequence(Growth):
    def put(self,key,payload,floor):
        p = subprocess.run([*CMD,"disposable-put",self.path.name,str(floor),key],
                           cwd=self.path.parent,input=payload,capture_output=True,timeout=5)
        return p.returncode,p.stdout,p.stderr

    def test_limit(self):
        self.assertEqual(self.db.execute(TRUNCATE).fetchone(),(0,0,0))
        self.cmd = [CMD[0].with_name("wal-read"),*CMD[1:],"disposable",self.path.name]
        twin = self.ref.root/"series.db"
        twin.write_bytes(raw(self.path))
        stock = self.ref.connect(twin)
        keys = [f"x{i}" for i in range(16000)]
        keys = [k for k in keys if dd_oracle.route(b"w",b"b",k.encode())==self.ref.shard]
        rng = random.Random(216)
        sizes = {12}
        for i,key in enumerate(keys[:380]):
            payload = rng.randbytes(rng.randrange(350,485) if i<220 else 2500)
            if i%16==0:
                before = raw(self.path)
                prior = state(self.db)
                pinned = self.pin()
                self.db.execute("BEGIN IMMEDIATE")
                self.assertEqual(self.put(key,payload,4+i),(7,b"",b""))
                self.db.rollback()
                self.assertEqual(raw(self.wal),b"")
            log = raw(self.wal)
            result = self.put(key,payload,4+i)
            if result[0]==3:
                self.assertEqual(result,(3,b"",b""))
                self.assertEqual(raw(self.wal),log)
                self.assertEqual(max(sizes),128)
                self.assertGreaterEqual(i,200)
            else:
                self.assertEqual(result,(0,b"committed\n",b""))
                stock.execute("BEGIN IMMEDIATE")
                stock.execute("UPDATE state_floor SET version=version+1")
                stock.execute("INSERT INTO worker_kv VALUES('w','b',?,?,'binary',0,?)",(key,payload,i+5))
                stock.commit()
            self.assertEqual(state(self.db),state(stock))
            pages = self.db.execute("PRAGMA page_count").fetchone()[0]
            self.assertLessEqual(pages,128)
            sizes.add(pages)
            if i%16==15 or result[0]==3:
                end = (self.wal.stat().st_size-32)//STEP
                self.finish(self.start(mode="passive"),output=f"0 {end} 0\n".encode())
                self.assertEqual(raw(self.path),before)
                self.read(pinned,prior,"series-old.db")
                self.finish(self.start(mode="passive"),output=f"0 {end} {end}\n".encode())
                self.assertEqual(self.path.stat().st_size,pages*PAGE)
                self.assertEqual(self.db.execute(TRUNCATE).fetchone(),(0,0,0))
            if result[0]==3:
                break
        else:
            self.fail("growth never reached the shard limit")
        # Two root splits allocate pairs of children. The index
        # split coincides with a new table leaf, moving 66 to 69.
        self.assertEqual(set(range(12,129))-sizes,{13,67,68})
        self.assertEqual(i,309)
        self.db.close()
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),state(stock))
