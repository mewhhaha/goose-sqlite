"""Run the statically bound, memory64 DD SQL consumer on disposable stock shards."""
from contextlib import closing, contextmanager
from pathlib import Path
import os
import signal
import select
import sqlite3
import subprocess
import struct
import sys
from tempfile import TemporaryDirectory
import time

import dd_oracle
from wal_append import Fixture, raw, state
from wal_recover import pair

ELF = dd_oracle.ROOT/"out/dd-sql"
CMD = [ELF,"--allow-files",".","--"]
FLOOR = "SELECT version FROM state_floor WHERE singleton = 1"


class TestOwner(Fixture):
    def run_guest(self, mode, expected, name=None, status=0):
        p = subprocess.run([*CMD,mode,name or self.path.name],cwd=self.path.parent,
                           capture_output=True,timeout=10)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(status,expected,b""))

    def ready(self,p):
        self.assertTrue(select.select([p.stderr],[],[],10)[0],"guest timed out")
        self.assertEqual(p.stderr.readline(),b"ready\n")

    @contextmanager
    def paused(self,mode,prefix=()):
        with subprocess.Popen([*prefix,*CMD,mode,self.path.name],cwd=self.path.parent,start_new_session=True,
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                self.ready(p)
                yield p
            finally:
                if p.poll() is None:
                    p.kill()

    def resume(self,p,expected):
        self.assertEqual(p.communicate(b"go\n",timeout=10),(expected,b""))
        self.assertEqual(p.returncode,0)

    def test_link(self):
        # Validate both artifacts again on the actual executable's build path.
        sys.path.insert(0,str(dd_oracle.ROOT/"scripts"))
        try:
            import dd_link
            expected = {k:dd_link.CATALOG_TYPES[k] for k in dd_link.BOUND}
            self.assertEqual(set(dd_link.CATALOG_TYPES),set(expected))
            raw_module = ELF.with_suffix(".unlinked.wasm")
            dd_link.check(raw_module,expected)
            with self.assertRaises(ValueError):
                dd_link.check(raw_module,dict(expected,sql_open=(b"\x7e",b"\x7e")))
            dd_link.check(ELF.with_suffix(".wasm"),{})
        finally:
            sys.path.pop(0)
        headers = subprocess.check_output(["readelf","-ld",ELF])
        self.assertNotIn(b"INTERP",headers)
        self.assertNotIn(b"NEEDED",headers)
        self.run_guest("read",b"4\n")

    def test_relocate(self):
        from io import BytesIO
        sys.path.insert(0,str(dd_oracle.ROOT/"scripts"))
        try:
            import dd_link
            from dd_relocate import relocated
            # Import 1 moves behind 2 and 3. Constants and v128
            # immediates containing a call opcode must be untouched.
            fixed = b"\0\x41\x10\x1a\xfd\x0c"+b"\x10\x01"*8+b"\x1a"
            body = fixed+b"\x10\x01\x10\x02\x10\x04\x0b"
            sections = {6:b"\0",7:b"\0",10:b"\1"+dd_link.blob(body)}

            def move():
                return relocated(lambda n: BytesIO(sections[n]),[],[0,2,3,1])

            self.assertEqual(move(),(1,dd_link.blob(fixed+b"\x10\x03\x10\x01\x10\x04\x0b")))
            for bad in (b"\0\xd2\x01\x0b",b"\0\x10\x81\0\x0b",b"\0\x0b\xff"):
                sections[10] = b"\1"+dd_link.blob(bad)
                with self.assertRaises(ValueError):
                    move()
            sections[10] = b"\1"+dd_link.blob(body)
            sections[7] = b"\1\1f\0\1"
            with self.assertRaises(ValueError):
                move()
        finally:
            sys.path.pop(0)

    def test_memory_open(self):
        page = "SELECT NULL AS item_key,COALESCE((SELECT max_version FROM memory_meta WHERE worker=?1 AND binding=?2 AND entity_key=?3),0) UNION ALL SELECT item_key,CASE WHEN length(value)<=4096 THEN value END FROM memory_state WHERE worker=?1 AND binding=?2 AND entity_key=?3 AND deleted=0 ORDER BY item_key LIMIT 6"
        command = "SELECT result_blob FROM memory_commands WHERE worker = ? AND binding = ? AND entity_key = ? AND idempotency_key = ?"
        def verify():
            expected = bytearray()
            for entity in ("k","missing"):
                for sql,values,width in ((page,("w","b",entity),2),(command,("w","b",entity,"id"),1)):
                    frame = dd_oracle.result(self.db.execute(sql,values).fetchall(),width)
                    expected.extend(struct.pack("<I",len(frame))+frame)
            before = raw(self.wal)
            self.run_guest("memory-open",bytes(expected))
            self.assertEqual(before,raw(self.wal))
        verify()
        self.db.execute("UPDATE memory_commands SET result_blob=x'0061ff'")
        for key in ("é","z","e","b","a","a\0b","", "A"):
            self.db.execute("INSERT INTO memory_state VALUES('w','b','k',?,?,'v1',0,4)",
                            (key,key.encode()+b"\0"))
        self.db.execute("UPDATE memory_state SET deleted=1 WHERE item_key='a'")
        self.db.execute("INSERT INTO memory_state VALUES('w','other','k','',x'77','v1',0,4)")
        verify()
        self.db.execute("DELETE FROM memory_state")
        self.db.execute("UPDATE memory_commands SET result_blob=x''")
        verify()
        state(self.db)

    def test_frames(self):
        self.db.execute("PRAGMA foreign_keys=ON")
        for v in [0,1,127,128,2**32+7,2**63-1]:
            with self.subTest(version=v):
                self.db.execute("UPDATE state_floor SET version=?",(v,))
                before = raw(self.path),raw(self.wal)
                expected = b"".join(dd_oracle.result(self.db.execute(sql).fetchall(),1)
                    for sql in ["PRAGMA journal_mode=WAL","PRAGMA synchronous","PRAGMA foreign_keys",FLOOR])
                self.run_guest("frames",expected)
                self.run_guest("read",f"{v}\n".encode())
                self.run_guest("errors",str(v).encode())
                self.assertEqual((raw(self.path),raw(self.wal)),before)
        state(self.db)

    def test_cold(self):
        with TemporaryDirectory(dir=self.path.parent) as tmp:
            path = Path(tmp)/"cold.db"
            pair(path,self.base,self.prefix)
            p = subprocess.run([*CMD,"read",path.name],cwd=tmp,capture_output=True,timeout=10)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b"4\n",b""))
            self.assertEqual((raw(path),raw(str(path)+"-wal")),(self.base,self.prefix))
            with closing(sqlite3.connect(path)) as stock:
                self.assertEqual(state(stock),self.old)

    def closed(self,mode):
        with self.paused(mode) as p:
            # Check before process exit, which would otherwise release leaks.
            handles = [f.readlink() for f in Path(f"/proc/{p.pid}/fd").iterdir()]
            self.assertFalse([f for f in handles if self.path.parent in f.parents],handles)
            self.assertNotIn(str(self.shm),Path(f"/proc/{p.pid}/maps").read_text())
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            self.resume(p,b"")
        self.assertEqual(state(self.db),self.old)

    def test_owners(self):
        self.closed("owners")

    def test_capacity(self):
        self.closed("capacity")

    def test_pin(self):
        with self.paused("pin") as p:
            self.db.execute("UPDATE state_floor SET version=31")
            rc,end,backfill = self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone()
            self.assertEqual(rc,0)
            self.assertLess(backfill,end)
            self.assertEqual(self.db.execute(FLOOR).fetchone(),(31,))
            self.resume(p,b"4\n31\n")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.run_guest("read",b"31\n")
        state(self.db)

    @contextmanager
    def hold(self,start,length):
        # Closing another SHM descriptor here would drop stock's POSIX locks.
        lock = """import sys,fcntl
with open(sys.argv[1],"r+b") as f:
    fcntl.lockf(f,fcntl.LOCK_EX|fcntl.LOCK_NB,int(sys.argv[3]),int(sys.argv[2]))
    print("ready",file=sys.stderr,flush=True)
    sys.stdin.readline()
"""
        with subprocess.Popen([sys.executable,"-c",lock,self.shm,str(start),str(length)],
                              stdin=subprocess.PIPE,stderr=subprocess.PIPE) as locker:
            try:
                self.ready(locker)
                yield
            finally:
                locker.communicate(b"go\n",timeout=5)

    def test_busy(self):
        with self.paused("retry") as p:
            with self.hold(123,5):
                start = time.monotonic()
                p.stdin.write(b"go\n")
                p.stdin.flush()
                self.ready(p)
                self.assertGreaterEqual(time.monotonic()-start,4.1)
            self.resume(p,b"-2\n4\n")
        self.assertEqual(state(self.db),self.old)

    def test_publish(self):
        # Stop at the query's WAL mark acquisition after sampling the header.
        # Commit a different end before confirm_slot can compare the copies.
        trace = self.ref.root/"publication.log"
        prefix = ["strace","-qq","-e","trace=fcntl","-o",trace]
        with self.paused("contended",prefix) as p:
            self.resume(p,b"4\n")
        lines = trace.read_text().splitlines()
        ordinal = max(i for i,line in enumerate(lines,1)
                      if "F_RDLCK" in line and any(f"l_start={n}," in line for n in range(124,128)))
        command = [*prefix,"-e",f"inject=fcntl:signal=SIGSTOP:when={ordinal}"]
        with self.paused("contended",command) as p:
            try:
                p.stdin.write(b"go\n")
                p.stdin.flush()
                deadline = time.monotonic()+3
                while "stopped by SIGSTOP" not in trace.read_text():
                    self.assertLess(time.monotonic(),deadline,trace.read_text()[-500:])
                    time.sleep(.002)
                self.db.execute("UPDATE state_floor SET version=402")
            finally:
                os.killpg(p.pid,signal.SIGCONT)
            self.resume(p,b"402\n")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        state(self.db)

    def test_checkpoint(self):
        trace = self.ref.root/"checkpoint.log"
        prefix = ["strace","-qq","-e","trace=fcntl","-o",trace]
        with self.paused("contended",prefix) as p:
            with self.hold(121,1):
                p.stdin.write(b"go\n")
                p.stdin.flush()
                deadline = time.monotonic()+3
                while True:
                    lines = trace.read_text().splitlines()
                    busy = [i for i,line in enumerate(lines) if "l_start=121," in line and "EAGAIN" in line]
                    if len(busy) >= 2:
                        break
                    self.assertLess(time.monotonic(),deadline,lines[-5:])
                    time.sleep(.005)
                between = lines[busy[0]+1:busy[1]]
                self.assertTrue(any("F_UNLCK" in line and any(f"l_start={slot}," in line for slot in range(124,128))
                                    for line in between),between)
                self.db.execute("UPDATE state_floor SET version=402")
            self.resume(p,b"402\n")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        state(self.db)

    def test_batch(self):
        sql = "SELECT max_version FROM memory_meta WHERE worker = ? AND binding = ? AND entity_key = ?"
        self.db.execute("INSERT INTO memory_meta VALUES('w','b',?,3,1)",("a\0b",))
        expected = bytearray()
        for query,values in [(FLOOR,()),(sql,("w","b","a\0b")),(sql,("w","b","missing")),(FLOOR,())]:
            frame = dd_oracle.result(self.db.execute(query,values).fetchall(),1)
            expected.extend(struct.pack("<I",len(frame))+frame)
        before = state(self.db)
        self.run_guest("batch",bytes(expected)*2)
        self.assertEqual(state(self.db),before)

    def test_reject(self):
        for name in ["absent.db","../"+self.path.name,str(self.path),"a"*248]:
            self.run_guest("read",b"",name,3)
        self.assertFalse((self.path.parent/"absent.db").exists())
        with closing(sqlite3.connect(self.path.parent/"wrong.db")) as stock:
            stock.executescript("PRAGMA journal_mode=WAL; CREATE TABLE state_floor(singleton,version);"
                                "INSERT INTO state_floor VALUES(1,40);")
            self.run_guest("read",b"","wrong.db",3)
            self.assertEqual(stock.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.db.execute("UPDATE state_floor SET version=-1")
        self.run_guest("read",b"-1\n")
        self.db.execute("UPDATE state_floor SET version=4")
        self.assertEqual(state(self.db),self.old)

    def test_bindings(self):
        sql = "SELECT max_version FROM memory_meta WHERE worker = ? AND binding = ? AND entity_key = ?"
        self.db.executemany("INSERT INTO memory_meta VALUES('w','b',?,?,1)",
                            [("a\0b",101),("",102),("-123",103)])
        expected = bytearray()
        for entity in ["a\0b","absent","","a\0b",None,-123,b"a\0b",None]:
            row = self.db.execute(sql,("w","b",entity)).fetchone()
            expected.extend(f"{row[0] if row else 0}\n".encode())
        before = state(self.db)
        self.run_guest("meta",bytes(expected))
        self.assertEqual(state(self.db),before)

    def test_unlock_fault(self):
        trace = self.ref.root/"locks.log"
        cmd = ["strace","-qq","-e","trace=fcntl","-o",trace]
        def trace_read(mode,extra):
            p = subprocess.run([*cmd,*extra,*CMD,mode,self.path.name],cwd=self.path.parent,
                               capture_output=True,timeout=10)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b"4\n",b""))
            return trace.read_text().splitlines()

        lines = trace_read("read",[])
        unlocks = [i for i,line in enumerate(lines,1) if "l_start=121," in line and "F_UNLCK" in line]
        self.assertEqual(len(unlocks),2)
        # Fail the query's checkpoint unlock after the open pragmas succeeded.
        fault = trace_read("unlock",["-e",f"inject=fcntl:error=EIO:when={unlocks[-1]}"])
        self.assertIn("INJECTED",fault[unlocks[-1]-1])
        self.assertIn("l_start=121,",fault[unlocks[-1]-1])
        self.assertEqual(state(self.db),self.old)
