"""Recover disposable copies and compare with an independent stock first opener."""
from contextlib import closing
from pathlib import Path
import fcntl
import random
import select
import time
import sys
import sqlite3
import struct
import subprocess
from tempfile import TemporaryDirectory

from wal_append import CMD, STEP, Fixture, checksum, raw, state


def pair(path,base,log):
    path.write_bytes(base)
    path.with_suffix(".db-wal").write_bytes(log)


def oracle(base,log):
    with TemporaryDirectory() as tmp:
        path = Path(tmp)/"stock.db"
        pair(path,base,log)
        with closing(sqlite3.connect(path)) as db:
            rows = state(db)
            return rows,raw(path.with_suffix(".db-shm"))


class TestScan(Fixture):
    def scan(self,log,expected=None):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/"database.copy").write_bytes(self.base)
            (root/"wal.copy").write_bytes(log)
            p = subprocess.run([*CMD,"scan"],cwd=root,capture_output=True,timeout=10)
            self.assertEqual((root/"wal.copy").read_bytes(),log)
            self.assertEqual((root/"database.copy").read_bytes(),self.base)
            if expected is None:
                self.assertEqual((p.returncode,p.stdout,p.stderr),(3,b"",b""))
                return
            self.assertEqual((p.returncode,p.stderr),(0,b""))
            rows,index = oracle(self.base,log)
            self.assertEqual(rows,expected)
            self.assertEqual(len(index),32768)
            # With no complete frame, stock need not initialize lookup bytes.
            end = 136 if len(log)<32+STEP else 32768
            self.assertEqual(p.stdout[:end],index[:end])
            path = root/"recovered.db"
            path.write_bytes(p.stdout[32768:])
            with closing(sqlite3.connect(path)) as db:
                self.assertEqual(state(db),expected)

    def test_first_prefixes(self):
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.base = raw(self.path)
        p = subprocess.run([*CMD,"disposable",self.path.name,"4","-"],cwd=self.path.parent,
                           capture_output=True,timeout=5)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b"committed\n",b""))
        log = raw(self.wal)
        self.assertEqual(len(log),32+4*STEP)
        cuts = set(range(33)) | {len(log)}
        cuts.update(random.Random(16512).sample(range(33,len(log)),180))
        for size in sorted(cuts):
            with self.subTest(size=size):
                self.scan(log[:size],self.new if size==len(log) else self.old)

    def test_boundaries(self):
        for order in (0x82,0x83):
            prefix = checksum(self.prefix[:3]+bytes([order])+self.prefix[4:])
            suffix = self.encode(prefix)
            for i in range(4):
                for n in (0,1,16,23,24,1999,STEP-1,STEP):
                    cut = i*STEP+n
                    with self.subTest(order=order,cut=cut):
                        self.scan(prefix+suffix[:cut],self.new if cut==len(suffix) else self.old)

    def test_malformed(self):
        self.db.executescript("""BEGIN IMMEDIATE; UPDATE state_floor SET version=5;
            INSERT INTO worker_kv VALUES ('w','b','73',x'610062','binary',0,5); COMMIT;
            UPDATE state_floor SET version=6;""")
        log = raw(self.wal)
        self.scan(log,state(self.db))
        # A later complete transaction must not resurrect a broken chain.
        for pos in range(len(self.prefix),len(log),STEP):
            expected = self.new if pos==len(log)-STEP else self.old
            for byte in (0,4,8,15,16,23,24,STEP-1):
                bad = bytearray(log)
                bad[pos+byte] ^= 1
                self.scan(bad,expected)
            bad = bytearray(log)
            struct.pack_into(">I",bad,pos,0)
            self.scan(checksum(bad),expected)

    def test_regions(self):
        # Give stock SQLite three regions and long collision chains with
        # different page numbers at both region boundaries.
        self.db.execute("PRAGMA synchronous=NORMAL")
        count = (len(self.prefix)-32)//STEP
        for i in range(count+1,8181):
            if i in (4062,8158):
                self.db.execute("UPDATE state_floor SET version=version+1")
            elif i in (4063,8159):
                self.db.execute("UPDATE memory_outbox SET attempt_count=attempt_count+1")
            else:
                self.db.execute("UPDATE worker_kv SET value=?",(str(i).encode(),))
        self.assertEqual(self.wal.stat().st_size,32+8180*STEP)
        expected = raw(self.shm)
        self.assertEqual(len(expected),3*32768)
        for i in (1,2):
            self.assertEqual(struct.unpack_from("<I",expected,i*32768-16384-4)[0],2)
            self.assertEqual(struct.unpack_from("<I",expected,i*32768)[0],11)
        root = self.ref.root
        (root/"wal.copy").write_bytes(raw(self.wal))
        p = subprocess.run([*CMD,"layout"],cwd=root,capture_output=True,timeout=30)
        self.assertEqual((p.returncode,p.stderr),(0,b""))
        self.assertEqual(p.stdout,expected[136:])
        self.assertEqual(raw(self.shm),expected)
        state(self.db)

    def test_reject(self):
        self.scan(self.prefix[:32])
        self.scan(self.prefix[:31])
        for byte in (0,4,8,16,24):
            damaged = bytearray(self.prefix)
            damaged[byte] ^= 1
            self.scan(damaged)
        self.scan(self.prefix+bytes(32+12254*STEP-len(self.prefix)+1))


class Cold(Fixture):
    def cold(self,name,log=None,stale=None):
        self.path = self.ref.root/(name+".db")
        self.wal = self.path.with_suffix(".db-wal")
        self.shm = self.path.with_suffix(".db-shm")
        pair(self.path,self.base,self.prefix if log is None else log)
        if stale is not None:
            self.shm.write_bytes(stale)

    def start(self,stop="-",mode="recover",trace=None,inject=None,floor=4):
        cmd = [*CMD,mode,self.path.name]
        if mode == "disposable":
            cmd.append(str(floor))
        cmd.append(stop)
        if trace:
            fault = ["-e","inject="+inject] if inject else []
            cmd = ["strace","-qq","-yy","-o",trace,"-e","trace=fcntl,fsync,pwrite64,ftruncate,mmap",
                   *fault,*cmd]
        p = subprocess.Popen(cmd,cwd=self.path.parent,stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        def cleanup():
            if p.poll() is None:
                p.kill()
            p.communicate(timeout=5)
        self.addCleanup(cleanup)
        if stop!="-":
            self.assertTrue(select.select([p.stderr],[],[],10)[0],stop)
            self.assertEqual(p.stderr.readline(),b"pause\n",stop)
        return p

    def finish(self,p,code=0,output=b"recovered\n"):
        out,err = p.communicate(b"resume\n",timeout=10)
        self.assertEqual((p.returncode,out,err),(code,b"" if code else output,b""))

    def kill(self,p):
        p.kill()
        self.assertEqual(p.communicate(timeout=5),(b"",b""))
        self.assertEqual(p.returncode,-9)

    def owner(self, name, truncate=False):
        # Recover a new fixture using stock alone. Keep the original transaction
        # open in a separate process so no cleanup checkpoint runs after a kill.
        self.path = self.ref.root/(name+".db")
        self.wal = self.path.with_suffix(".db-wal")
        self.shm = self.path.with_suffix(".db-shm")
        self.path.write_bytes(self.base)
        self.wal.write_bytes(self.prefix)
        program = """
import sqlite3,sys
db = sqlite3.connect(sys.argv[1], isolation_level=None)
db.executescript('PRAGMA synchronous=FULL; PRAGMA wal_autocheckpoint=0;')
if sys.argv[2] == 'truncate':
    assert db.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone() == (0,0,0)
db.execute('BEGIN')
while True:
    floor = db.execute('SELECT version FROM state_floor').fetchone()[0]
    count = db.execute("SELECT count(*) FROM worker_kv WHERE key='73'").fetchone()[0]
    ok = db.execute('PRAGMA integrity_check').fetchone()[0]
    print(floor,count,ok,flush=True)
    if not sys.stdin.readline():
        break
"""
        p = subprocess.Popen([sys.executable,"-B","-c",program,self.path,"truncate" if truncate else "append"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        def cleanup():
            if p.poll() is None:
                p.kill()
            p.communicate(timeout=5)
        self.addCleanup(cleanup)
        self.check_old(p)
        return p

    def check_old(self,p):
        self.assertTrue(select.select([p.stdout],[],[],5)[0])
        self.assertEqual(p.stdout.readline(),b"4 0 ok\n")

    def restart(self,p,expected):
        p.stdin.write(b"read\n")
        p.stdin.flush()
        self.check_old(p)
        p.kill()
        self.assertEqual(p.communicate(timeout=5),(b"",b""))
        self.assertTrue(self.shm.exists())
        with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
            self.assertEqual(state(db),expected)
            db.execute("UPDATE state_floor SET version=8")
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**expected,"state_floor":[(1,1,8)]})

    def waiter(self):
        # The unix VFS retries the DMS protocol independently of busy_timeout.
        # A trace proves stock reached the exclusive OFD before we interrupt.
        trace = self.path.with_suffix(".trace")
        sql = "BEGIN IMMEDIATE; SELECT version FROM state_floor; PRAGMA integrity_check; ROLLBACK;"
        p = subprocess.Popen(["strace","-qq","-e","trace=fcntl","-o",trace,
                              "sqlite3","-bail",self.path,sql],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        self.addCleanup(p.communicate,timeout=15)
        limit = time.monotonic()+3
        while time.monotonic()<limit:
            if trace.exists() and "l_start=124, l_len=5, l_pid=-1" in trace.read_text():
                self.assertIsNone(p.poll())
                return p
            time.sleep(.005)
        self.fail("stock opener did not encounter the exclusive DMS lock")


class TestRebuild(Cold):
    def test_lease(self):
        self.cold("first")
        trace = self.ref.root/"lease.trace"
        p = self.start("ready0",trace=trace)
        self.assertEqual(raw(self.shm),oracle(self.base,self.prefix)[1])
        self.finish(self.start(),7)
        # No stock owner existed when the Goose writer attached.
        cmd = [*CMD,"disposable",self.path.name,"4","-"]
        put = subprocess.run(cmd,cwd=self.path.parent,capture_output=True,timeout=5)
        self.assertEqual((put.returncode,put.stdout,put.stderr),(0,b"committed\n",b""))
        with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
            self.assertEqual(state(db),self.new)
            self.finish(p)
            db.execute("BEGIN IMMEDIATE")
            self.finish(self.start(),7)
            db.execute("UPDATE state_floor SET version=6")
            db.commit()
            db.execute("BEGIN")
            latest = state(db)
            self.assertEqual(latest["state_floor"],[(1,1,6)])
            before = raw(self.shm)
            self.finish(self.start(),7)
            self.assertEqual(raw(self.shm),before)
            db.rollback()
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),latest)
        calls = trace.read_text()
        self.assertEqual([line for line in calls.splitlines() if line.startswith("pwrite64(") and "db-shm>" not in line],[])
        for offset,length in [(128,1),(120,3),(124,4)]:
            self.assertRegex(calls,rf"db-shm>.*F_WRLCK.*l_start={offset}, l_len={length}.*= 0")
        self.assertRegex(calls,r"db-shm>.*F_RDLCK.*l_start=128, l_len=1.*= 0")

    def test_reserved(self):
        # Poison the whole detached index. Only the OS lock bytes may
        # survive reconstruction, even in unused parts of the lookup.
        expected,index = oracle(self.base,self.prefix)
        stale = bytearray(b"\xa5"*len(index))
        stale[120:128] = bytes(range(1,9))
        self.cold("reserved",stale=stale)
        p = self.start("ready0")
        self.assertEqual(raw(self.shm),index[:120]+stale[120:128]+index[128:])
        self.assertEqual((raw(self.path),raw(self.wal)),(self.base,self.prefix))
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),expected)
            self.finish(p)
            db.execute("UPDATE state_floor SET version=9")
            db.commit()
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**expected,"state_floor":[(1,1,9)]})

    def test_tails(self):
        suffix = self.encode(self.prefix)
        stale = oracle(self.base,self.prefix+suffix)[1]
        bad = bytearray(suffix)
        bad[STEP+46] ^= 1
        for i,tail in enumerate((suffix[:24],suffix[:2*STEP],suffix[:-1],bad,suffix)):
            with self.subTest(i=i):
                log = self.prefix+tail
                self.cold(str(i),log,stale)
                inode = self.shm.stat().st_ino
                p = self.start("ready0")
                expected,index = oracle(self.base,log)
                self.assertEqual(raw(self.shm),index)
                self.assertEqual(self.shm.stat().st_ino,inode)
                self.assertEqual((raw(self.path),raw(self.wal)),(self.base,log))
                with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
                    self.assertEqual(state(db),expected)
                    db.execute("UPDATE state_floor SET version=9")
                    self.assertEqual(state(db)["state_floor"],[(1,1,9)])
                self.finish(p)
                with closing(sqlite3.connect(self.path)) as db:
                    self.assertEqual(state(db),{**expected,"state_floor":[(1,1,9)]})

    def test_ownership(self):
        self.cold("blocked",stale=bytes(32768))
        with self.shm.open("r+b") as f:
            for byte in (120,121,122,124,125,126,127,128):
                fcntl.lockf(f,fcntl.LOCK_SH,1,byte)
                self.finish(self.start(),7)
                fcntl.lockf(f,fcntl.LOCK_UN,1,byte)
        self.assertEqual(self.shm.read_bytes(),bytes(32768))
        self.cold("alias")
        self.shm.hardlink_to(self.wal)
        self.finish(self.start(),3)
        self.assertEqual(raw(self.wal),self.prefix)
        self.cold("short",stale=bytes(128))
        self.finish(self.start(),6)
        self.assertEqual(raw(self.shm),bytes(128))
        self.cold("damaged",log=self.prefix[:31],stale=bytes(32768))
        self.finish(self.start(),3)
        self.assertEqual(raw(self.shm),bytes(32768))

    def test_interrupt(self):
        log = self.prefix+self.encode(self.prefix)
        stale = oracle(self.base,self.prefix)[1]
        expected,index = oracle(self.base,log)
        for i,stop in enumerate(("exclusive0","invalid0","directory0","lookup0",
                                 "half48","copy48","half0","copy0")):
            with self.subTest(stop=stop):
                self.cold(stop,log,stale)
                p = self.start(stop)
                self.finish(self.start(),7)
                self.assertEqual((raw(self.path),raw(self.wal)),(self.base,log))
                if i%2 == 0:
                    waiter = self.waiter()
                self.kill(p)
                if i%2 == 0:
                    self.assertEqual(waiter.communicate(timeout=5),(b"5\nok\n",b""))
                    self.assertEqual(waiter.returncode,0)
                if i%2:
                    p = self.start("ready0")
                    self.assertEqual(raw(self.shm),index)
                with closing(sqlite3.connect(self.path)) as db:
                    self.assertEqual(state(db),expected)
                if i%2:
                    self.finish(p)

    def test_writer_crash(self):
        for stop in ("frame1","header3","frame3","synced0","entry3","half48","half0","copy0"):
            with self.subTest(stop=stop):
                self.cold(stop)
                owner = self.start("ready0")
                writer = self.start(stop,mode="disposable")
                self.kill(writer)
                self.finish(self.start(),7)
                self.kill(owner)
                log = raw(self.wal)
                expected,index = oracle(self.base,log)
                self.assertEqual(expected,self.old if stop in ("frame1","header3") else self.new)
                reopened = self.start("ready0")
                self.assertEqual(raw(self.shm),index)
                self.assertEqual(raw(self.wal),log)
                with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
                    self.assertEqual(state(db),expected)
                    db.execute("UPDATE state_floor SET version=10")
                    self.assertEqual(state(db),{**expected,"state_floor":[(1,1,10)]})
                self.finish(reopened)
