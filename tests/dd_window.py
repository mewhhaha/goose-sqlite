"""Physical I/O and stock SQLite oracles for bounded DD statements."""
from pathlib import Path
import select
import struct
import shutil
import time
from itertools import chain, islice
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_cache import READ, payload
from dd_write import apply, batch
from contextlib import closing
from dd_oracle import STRACE, result
from dd_sql import CMD
from dd_storage import SHARD, run, shard


class TestWindow(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        run(self.root,"init","x")
        self.cache = self.root/"cache.db"
        self.state = shard(self.root,"x")

    def seed(self,path,count,size,exact=None):
        db = sqlite3.connect(path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        db.execute("PRAGMA wal_autocheckpoint=0")
        db.execute("BEGIN")
        if path==self.cache:
            db.executemany("INSERT INTO cache_entries VALUES('ns',?,201,'{}',zeroblob(?),'',NULL,42)",
                           [(f"k{i:06d}",size) for i in range(count)])
        else:
            db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(?),'raw',0,1)",
                           [(f"k{i:06d}",size) for i in range(count)])
            db.execute("INSERT INTO worker_kv VALUES('w','b','k',x'616263','raw',0,2)")
            db.execute("UPDATE state_floor SET version=2")
        db.commit()
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        if exact is None:
            self.assertGreater(path.stat().st_size,128*4096)
        else:
            self.assertEqual(path.stat().st_size,exact*4096)
        return db

    def trace(self,path,*command,stdin=b""):
        trace = self.root/"trace"
        proc = subprocess.run([STRACE,"-qq","-yy","-e","trace=pread64,pwrite64,mmap","-o",trace,
                               *CMD,*command],cwd=path.parent,input=stdin,env={},capture_output=True,timeout=20)
        self.assertEqual((proc.returncode,proc.stderr),(0,b""))
        lines = trace.read_text().splitlines()
        base = [int(s.split(" = ")[-1]) for s in lines if s.startswith("pread64(") and f"<{path}>" in s]
        self.assertTrue(base)
        self.assertEqual(set(base),{4096})
        self.assertLessEqual(len(base),32)
        def total(op,filename):
            return sum(int(line.split(" = ")[-1]) for line in lines if line.startswith(op+"(")
                       and f"<{filename}>" in line and " = -" not in line)
        wal = path.with_suffix(".db-wal")
        mapped = sum(int(s.split(", ")[1]) for s in lines if s.startswith("mmap(")
                     and f"<{wal}>" in s and " = -" not in s)
        self.counts = (sum(base),mapped+total("pread64",wal),total("pwrite64",path),total("pwrite64",wal))
        print("window",command[0],path.stat().st_size,"base/WAL bytes read then written",self.counts,flush=True)
        return proc.stdout

    def test_cache_read(self):
        for count in (256,4096):
            dest = self.root/str(count)
            dest.mkdir()
            run(dest,"init")
            self.cache = dest/"cache.db"
            db = self.seed(self.cache,count,5610)
            k = f"k{count-1:06d}"
            expected = result(db.execute(READ,("ns",k)).fetchall(),5)
            args = ("disposable-storage","cache","raw","ns",k)
            self.assertEqual(self.trace(self.cache,*args),expected)
            db.execute("UPDATE cache_entries SET body=randomblob(5610) WHERE cache_key=?",(k,))
            changed = result(db.execute(READ,("ns",k)).fetchall(),5)
            self.assertNotEqual(changed,expected)
            self.assertEqual(self.trace(self.cache,*args),changed)
            db.close()
            self.assertEqual(self.trace(self.cache,*args),changed)
            self.assertEqual(run(dest,"cache","get","ns","missing"),b"null")

    def test_kv_read(self):
        db = self.seed(self.state,2048,2400)
        self.assertEqual(self.trace(self.state,"disposable-observe",self.state.name,stdin=b"fetch\n"),b"3\nabc")
        db.execute("UPDATE worker_kv SET value=x'7879' WHERE key='k'")
        self.assertEqual(self.trace(self.state,"disposable-observe",self.state.name,stdin=b"fetch\n"),b"2\nxy")
        db.close()
        self.assertEqual(run(self.root,"init","x").split()[-1],b"2")

    def test_shard_catalog(self):
        # Stock creates all 11 entries, including implicit primary indexes.
        self.state.unlink()
        with closing(sqlite3.connect(self.state)) as db:
            self.assertEqual(db.execute("PRAGMA journal_mode=WAL").fetchone(),("wal",))
            db.executescript("".join(SHARD))
        db=self.seed(self.state,512,1800)
        self.assertEqual(run(self.root,"init","x").split()[-1],b"2")
        db.execute("CREATE TRIGGER allowed BEFORE INSERT ON memory_outbox "
                   "WHEN NEW.kind='bad' BEGIN SELECT RAISE(ABORT,'rejected'); END")
        self.assertEqual(run(self.root,"init","x").split()[-1],b"2")
        db.execute("CREATE TRIGGER unexpected AFTER DELETE ON worker_kv BEGIN SELECT 1; END")
        run(self.root,"init","x",rc=4)
        db.execute("DROP TRIGGER unexpected")
        db.execute("DROP TRIGGER allowed")
        db.close()
        # Before any sidecar exists, independently change the rowid and
        # the final payload byte of every stock schema record.
        original=self.state.read_bytes()
        self.assertEqual(original[100],13)
        self.assertEqual(struct.unpack_from(">H",original,103)[0],11)
        for i in range(11):
            start=struct.unpack_from(">H",original,108+2*i)[0]
            rowid=start+(2 if original[start]&128 else 1)
            self.assertEqual(original[rowid],i+1)
            size=original[start] if rowid==start+1 else ((original[start]&127)<<7)+original[start+1]
            for offset in (rowid,rowid+size):
                damaged=bytearray(original)
                damaged[offset]^=1
                self.state.write_bytes(damaged)
                run(self.root,"init","x",rc=4)
                self.assertFalse(Path(str(self.state)+"-wal").exists())
                self.assertEqual(self.state.read_bytes(),damaged)
        self.state.write_bytes(original)
        self.assertEqual(run(self.root,"init","x").split()[-1],b"2")
        with closing(sqlite3.connect(self.state)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            db.execute("ALTER TABLE worker_kv ADD COLUMN extra INTEGER")
            run(self.root,"init","x",rc=4)
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_ceiling(self):
        # A sparse extension inconsistent with page one must still fail.
        db = self.seed(self.cache,256,5610)
        db.close()
        before = self.cache.read_bytes()
        with self.cache.open("r+b") as f:
            f.truncate(128*1024*1024+4096)
        run(self.root,"init",rc=3)
        self.assertEqual(self.cache.stat().st_size,128*1024*1024+4096)
        with self.cache.open("rb") as f:
            self.assertEqual(f.read(len(before)),before)
        self.assertFalse(self.cache.with_suffix(".db-wal").exists())

    def test_siblings(self):
        db = self.seed(self.cache,4096,900)
        key = ("ns","k002000")
        count = db.execute("PRAGMA page_count").fetchone()[0]
        before = db.execute("SELECT rowid,cache_key,body FROM cache_entries ORDER BY rowid").fetchall()
        db.execute("BEGIN")
        self.assertEqual(db.execute(READ,key).fetchone()[2],bytes(900))
        body = b"x"*2620
        put = ("disposable-storage","cache","put",*key,payload(body))
        self.assertEqual(self.trace(self.cache,*put),b"1\n")
        self.assertEqual(db.execute(READ,key).fetchone()[2],bytes(900))
        with closing(sqlite3.connect(self.cache)) as new:
            self.assertEqual(new.execute("PRAGMA page_count").fetchone()[0],count+1)
            before[2000] = (2001,key[1],body)
            self.assertEqual(new.execute("SELECT rowid,cache_key,body FROM cache_entries ORDER BY rowid").fetchall(),before)
            self.assertEqual(new.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        wal = self.cache.with_suffix(".db-wal")
        frames = (wal.stat().st_size-32)//4120
        self.assertTrue(4<=frames<=6,frames)
        db.rollback()
        db.execute("UPDATE cache_entries SET status=203 WHERE cache_key=?",(key[1],))
        self.assertEqual(run(self.root,"cache","raw",*key),result(db.execute(READ,key).fetchall(),5))
        self.assertEqual(run(self.root,"cache","put",*key,payload(b"new")),b"1\n")
        self.assertEqual(db.execute(READ,key).fetchone()[2],b"new")
        self.assertEqual(db.execute("PRAGMA page_count").fetchone()[0],count+1)
        for expiry in (0,1):
            self.assertEqual(run(self.root,"cache","put","ns","new",payload(b"v",expires_at_ms=expiry)),b"1\n")
            if expiry:
                self.assertEqual(run(self.root,"cache","get","ns","new"),b"null")
            else:
                self.assertEqual(run(self.root,"cache","delete","ns","new"),b"1\n")
            self.assertEqual(db.execute(READ,("ns","new")).fetchall(),[])
        # Replace a local row with an overflow chain, then reclaim and
        # reuse its pages without changing the existing rowid.
        body = bytes(range(256))*112
        pages = None
        for data in (body,b"small",body):
            self.assertEqual(run(self.root,"cache","put",*key,payload(data)),b"1\n")
            self.assertEqual(db.execute("SELECT rowid,body FROM cache_entries WHERE cache_key=?",
                                        (key[1],)).fetchone(),(2001,data))
            self.assertEqual(run(self.root,"cache","raw",*key),result(db.execute(READ,key).fetchall(),5))
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            current = db.execute("PRAGMA page_count").fetchone()[0]
            if pages is None:
                pages = current
            self.assertEqual(current,pages)
            if data == b"small":
                self.assertGreaterEqual(db.execute("PRAGMA freelist_count").fetchone()[0],7)
        run(self.root,"checkpoint")
        self.assertEqual(wal.stat().st_size,0)
        self.assertEqual(self.cache.stat().st_size,pages*4096)
        db.close()
        with closing(sqlite3.connect(self.cache)) as reopened:
            self.assertEqual(reopened.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            self.assertEqual(run(self.root,"cache","raw",*key),result(reopened.execute(READ,key).fetchall(),5))

    def test_floor(self):
        db = self.seed(self.state,2048,900)
        ref = sqlite3.connect(":memory:",isolation_level=None)
        self.addCleanup(ref.close)
        db.backup(ref)
        def compare():
            for query in ("SELECT * FROM state_floor","SELECT rowid,* FROM worker_kv ORDER BY rowid","PRAGMA integrity_check"):
                self.assertEqual(db.execute(query).fetchall(),ref.execute(query).fetchall())
        def write(ops,rc=0):
            p = subprocess.run([*CMD,"disposable-write",self.state.name,"raw"],
                input=batch(2,len(ops),ops),cwd=self.state.parent,capture_output=True,timeout=15)
            self.assertEqual((p.returncode,p.stderr),(rc,b""))
            if rc==0:
                self.assertEqual(p.stdout,apply(ref,2,len(ops),ops))
            compare()
        for key in ("k001000","k","a"):
            write([(key,b"r"*2850,0,0)])
        for dest in (db,ref):
            apply(dest,8,1,[("k",b"external",0,0)])
        write([("k",b"",1,0)])
        write([("k",b"old",0,1),("k",b"new",0,0)])
        write([("k",bytes(4061),0,0)],7)
        run(self.root,"checkpoint","x")
        self.assertEqual(self.state.with_suffix(".db-wal").stat().st_size,0)
        db.close()
        db = sqlite3.connect(self.state,isolation_level=None)
        self.addCleanup(db.close)
        compare()
        self.assertEqual(run(self.root,"init","x").split()[-1],b"12")

    def test_revision_map(self):
        self.revision_map(1400,3072,1)

    def test_revision_dense(self):
        self.revision_map(12000,151,2)

    def revision_map(self,count,size,fail_at):
        db = self.seed(self.state,count,size)
        db.execute("UPDATE worker_kv SET version=95 WHERE key=?",(f"k{count-12:06d}",))
        leaves, = db.execute("SELECT count(*) FROM dbstat WHERE name='worker_kv' AND pagetype='leaf'").fetchone()
        self.assertGreater(leaves,256*fail_at)
        if fail_at>1:
            self.assertLess(leaves,count//10)
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        log = self.root/"revision.trace"
        def read(fault=None):
            cmd = [STRACE,"-qq","-yy","-s","0","-o",log,"-e","trace=pread64,mmap,munmap"]
            if fault:
                cmd.extend(["-e",f"inject=mmap:error=ENOMEM:when={fault}"])
            self.assertEqual(run(self.root,"init","x",trace=cmd).split()[-1],b"95")
            lines = log.read_text().splitlines()
            calls = [int(s.rsplit(" = ",1)[1]) for s in lines if s.startswith("pread64(") and f"<{self.state}>" in s]
            maps = [(i,s) for i,s in enumerate((s for s in lines if s.startswith("mmap(")),1) if f"<{self.state}>" in s]
            self.assertTrue(maps)
            if fault:
                self.assertEqual(len(maps),fail_at)
                self.assertIn("ENOMEM",maps[-1][1])
                self.assertGreaterEqual(len(calls),leaves-256*(fail_at-1))
            else:
                self.assertLess(len(calls),100)
                for _,s in maps:
                    self.assertIn("PROT_READ, MAP_SHARED",s)
                    self.assertLessEqual(int(s.split(", ")[1]),1048576)
            print("revision scan fallback",bool(fault),"pread calls/bytes",len(calls),sum(calls),
                  "mapping attempts",len(maps),flush=True)
            return maps[fail_at-1][0]
        read(read())
        # Keep an older stock reader while an external writer lowers the
        # only maximum, without advancing state_floor or changing the width.
        with closing(sqlite3.connect(self.state)) as old:
            old.execute("BEGIN")
            query = "SELECT max(version) FROM worker_kv"
            self.assertEqual(old.execute(query).fetchone(),(95,))
            db.execute("UPDATE worker_kv SET version=11 WHERE version=95")
            self.assertEqual(db.execute(query).fetchone(),(11,))
            self.assertEqual(run(self.root,"init","x").split()[-1],b"11")
            self.assertEqual(old.execute(query).fetchone(),(95,))
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(run(self.root,"init","x").split()[-1],b"11")
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_revision_literals(self):
        db = self.seed(self.state,5200,151)
        db.execute("UPDATE state_floor SET version=0")
        db.execute("UPDATE worker_kv SET version=0")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        with closing(sqlite3.connect(self.state)) as old:
            old.execute("BEGIN")
            query = "SELECT max(version) FROM worker_kv"
            self.assertEqual(old.execute(query).fetchone(),(0,))
            for n in (0,1,128,255,1,0):
                db.execute("UPDATE worker_kv SET version=?,deleted=? WHERE rowid IN (324,325)",(n,n%2))
                self.assertEqual(run(self.root,"init","x").split()[-1],str(db.execute(query).fetchone()[0]).encode())
                self.assertEqual(old.execute(query).fetchone(),(0,))
        db.execute("UPDATE worker_kv SET version=1")
        db.execute("UPDATE worker_kv SET encoding=cast(x'ff6162' AS TEXT) WHERE rowid=325")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        p = subprocess.run([*CMD,"disposable-write",self.state.name,"raw"],
                           input=batch(99,1,[("k",b"new",0,0)]),cwd=self.state.parent,
                           capture_output=True,timeout=15)
        self.assertEqual((p.returncode,p.stderr),(7,b""))
        self.assertEqual(self.state.with_suffix(".db-wal").stat().st_size,0)

    def test_revision_damage(self):
        db = self.seed(self.state,450,3072)
        db.execute("UPDATE worker_kv SET version=12 WHERE key<>'k'")
        for change in ("version=-7","encoding=cast(x'ff6162' AS TEXT)","deleted=2"):
            with self.subTest(change=change):
                db.execute(f"UPDATE worker_kv SET {change} WHERE key='k000324'")
                self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
                # An ample reservation would let the write through if
                # the scan trusted the previous row's values or text.
                p = subprocess.run([*CMD,"disposable-write",self.state.name,"raw"],
                                   input=batch(99,1,[("k",b"new",0,0)]),cwd=self.state.parent,
                                   capture_output=True,timeout=15)
                self.assertEqual((p.returncode,p.stderr),(7,b""))
                self.assertEqual(self.state.with_suffix(".db-wal").stat().st_size,0)
                self.assertEqual(db.execute("SELECT version FROM state_floor").fetchone(),(2,))
                db.execute("UPDATE worker_kv SET version=12,encoding='raw',deleted=0 WHERE key='k000324'")

    def test_revision_runs(self):
        from dd_observer import Observed
        from wal_append import raw
        self.path = self.state
        db = self.seed(self.state,1600,3072)
        wal = self.path.with_suffix(".db-wal")
        # Valid multibyte text inside one field. Adjacent invalid fields
        # below spell valid UTF-8 only if wrongly treated as one string.
        db.execute("UPDATE worker_kv SET key='é00324' WHERE rowid=325")
        db.execute("INSERT INTO memory_state VALUES('w','b','e','x',x'00','raw',0,1)")
        db.execute("INSERT INTO memory_meta VALUES('w','b','e',1,0)")
        db.execute("INSERT INTO memory_meta VALUES('w','b','f',1,1)")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        with Observed.actor(self,mode="disposable-checkpoint") as (step,proc):
            def write(floor):
                step("one",floor)
                self.assertEqual(db.execute("SELECT value,version FROM worker_kv WHERE key='k'").fetchone(),
                                 (b"single",floor))
                self.assertEqual(db.execute("SELECT version FROM state_floor").fetchone(),(floor,))
                self.assertNotIn(str(self.path)+"\n",Path(f"/proc/{proc.pid}/maps").read_text())
            def refuse(floor):
                prior = raw(wal)
                step("refuse-one",floor)
                self.assertEqual(prior,raw(wal))
            write(3)
            with closing(sqlite3.connect(self.path)) as old:
                old.execute("BEGIN")
                self.assertEqual(old.execute("SELECT max(version) FROM worker_kv").fetchone(),(3,))
                # Hit scattered WAL overlays within otherwise sequential runs.
                for n in (4,17,255,256,257,1223,1599):
                    db.execute("UPDATE worker_kv SET version=120 WHERE rowid=?",(n,))
                    refuse(3)
                    db.execute("UPDATE worker_kv SET version=1 WHERE rowid=?",(n,))
                write(4)
                self.assertEqual(old.execute("SELECT max(version) FROM worker_kv").fetchone(),(3,))
            for mode,table,col in (("RESTART","memory_state","version"),("TRUNCATE","memory_meta","max_version")):
                self.assertEqual(db.execute("PRAGMA wal_checkpoint("+mode+")").fetchone()[0],0)
                db.execute(f"UPDATE {table} SET {col}=?",(2**53+5,))
                refuse(4)
                db.execute(f"UPDATE {table} SET {col}=1")
            write(5)
            step("checkpoint")
            step("close")
            db.execute("UPDATE worker_kv SET worker=cast(x'c3' AS TEXT),binding=cast(x'a9' AS TEXT) WHERE rowid=325")
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            step("reopen")
            refuse(5)
            db.execute("UPDATE worker_kv SET worker='w',binding='b' WHERE rowid=325")
            write(6)
        run(self.root,"checkpoint","x")
        with closing(sqlite3.connect(self.path)) as check:
            self.assertEqual(check.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            self.assertEqual(check.execute("SELECT max(version) FROM worker_kv").fetchone(),(6,))

    def test_writer_prefix(self):
        self.writer_prefix(False)

    def test_writer_growth(self):
        self.writer_prefix(True)

    def writer_prefix(self,grow):
        import os
        from dd_observer import Observed
        from wal_append import raw, STEP
        self.path = self.state
        db = self.seed(self.state,800,3072)
        wal = self.path.with_suffix(".db-wal")
        other = sqlite3.connect(self.path.parent/"other.db",isolation_level=None)
        self.addCleanup(other.close)
        db.backup(other)
        other.execute("UPDATE state_floor SET version=40")
        trace = self.root/"writer.log"
        def reads():
            return sum(int(s.rsplit(" = ",1)[1]) for s in trace.read_text().splitlines()
                       if s.startswith("pread64(") and f"<{wal}>" in s and " = -" not in s)
        # Retain an old snapshot through multiple transactions. Fill two
        # index regions with a valid, uncheckpointed stock prefix.
        with closing(sqlite3.connect(self.state)) as old:
            old.execute("BEGIN")
            query = "SELECT version FROM state_floor"
            self.assertEqual(old.execute(query).fetchone(),(2,))
            db.execute("PRAGMA synchronous=NORMAL")
            for i in range(4080):
                db.execute("UPDATE state_floor SET version=version+1")
            db.execute("PRAGMA synchronous=FULL")
            self.assertEqual(wal.stat().st_size,32+4080*STEP)
            base = self.state.stat().st_size
            extra = 0
            if grow:
                db.execute("BEGIN IMMEDIATE")
                db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(3072),'raw',0,1)",
                               [(f"z{i:06d}",) for i in range(300)])
                db.commit()
                self.assertEqual(self.state.stat().st_size,base)
                extra = db.execute("PRAGMA page_count").fetchone()[0]*4096-base
                self.assertGreaterEqual(extra,299*4096)
                leaf = db.execute("SELECT pageno FROM dbstat WHERE name='worker_kv' AND pagetype='leaf' "
                                  "ORDER BY path DESC LIMIT 1").fetchone()[0]
                self.assertGreater(leaf,base//4096)
            with Observed.actor(self,STRACE,"-qq","-yy","-s","0","-o",trace,"-e","trace=pread64",
                                mode="disposable-checkpoint") as (step,_):
                step("floor",4082)
                for action in ("rollback","close","commit","stamp","evict","damage"):
                    before = db.execute(query).fetchone()[0]
                    length = wal.stat().st_size
                    start = reads()
                    step("begin",int(action not in ("rollback","commit")))
                    step("stage",before+5)
                    after = reads()
                    self.assertGreaterEqual(after-start,length)
                    self.assertLess(after-start,length+65536)
                    if action in ("rollback","close"):
                        step(action)
                        if action=="close":
                            step("reopen")
                        self.assertEqual(db.execute(query).fetchone(),(before,))
                        continue
                    if action=="evict":
                        step("other-begin")
                        step("other-close")
                    if action in ("stamp","damage"):
                        if action=="damage":
                            # Out-of-protocol damage on this disposable WAL.
                            with wal.open("r+b") as f:
                                f.seek(32+STEP*10+55)
                                offset = f.tell()
                                byte = f.read(1)
                                f.seek(offset)
                                f.write(bytes([byte[0]^1]))
                        stamp = wal.stat().st_mtime_ns - 2_000_000_000
                        os.utime(wal,ns=(stamp,stamp))
                    if action=="damage":
                        damaged = raw(wal)
                        step("reject-commit")
                        self.assertEqual(raw(wal),damaged)
                        step("rollback")
                        with wal.open("r+b") as f:
                            f.seek(offset)
                            f.write(byte)
                        self.assertEqual(db.execute(query).fetchone(),(before,))
                        continue
                    step("commit")
                    delta = reads()-after
                    if action=="commit":
                        # The revision scan still reads the new WAL leaves.
                        self.assertLess(delta,extra+65536)
                        if grow:
                            self.assertGreaterEqual(delta,299*4096)
                    else:
                        self.assertGreaterEqual(delta,length)
                    print("writer growth" if grow else "writer prefix",action,"extent",length,"begin reads",after-start,
                          "commit reads",delta,flush=True)
                    self.assertEqual(db.execute(query).fetchone(),(before+5,))
                    self.assertEqual(old.execute(query).fetchone(),(2,))
                if grow:
                    # A stock-only revision on a WAL-only leaf must defeat
                    # a new reservation while the original reader stays pinned.
                    update = "UPDATE worker_kv SET version=? WHERE key='z000299'"
                    db.execute(update,(2**53+11,))
                    prior = raw(wal)
                    step("refuse-one",4097)
                    self.assertEqual(raw(wal),prior)
                    db.execute(update,(1,))
                    step("one",4098)
                    self.assertEqual(old.execute(query).fetchone(),(2,))
                    self.assertEqual(old.execute("SELECT count(*) FROM worker_kv").fetchone(),(801,))
                    self.assertEqual(db.execute("SELECT value,version FROM worker_kv WHERE key='k'").fetchone(),
                                     (b"single",4098))
                    self.assertEqual(self.state.stat().st_size,base)
        self.assertEqual(other.execute(query).fetchone(),(40,))
        final = 4098 if grow else 4097
        self.assertEqual(db.execute(query).fetchone(),(final,))
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        self.assertEqual(run(self.root,"init","x").split()[-1],str(final).encode())
        if grow:
            self.assertGreaterEqual(self.state.stat().st_size,base+extra)
            with Observed.actor(self,mode="disposable-checkpoint") as (step,_):
                db.execute(update,(2**53+13,))
                step("refuse-one",final)
                db.execute(update,(1,))
                step("one",final+1)
            db.close()
            with closing(sqlite3.connect(self.state)) as check:
                self.assertEqual(check.execute(query).fetchone(),(final+1,))
                self.assertEqual(check.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_revisions(self):
        from dd_observer import Observed
        self.path = self.state
        db = self.seed(self.state,1400,3072)
        db.execute("UPDATE worker_kv SET version=12 WHERE key<>'k'")
        db.execute("UPDATE worker_kv SET version=99 WHERE key='k001398'")
        db.execute("UPDATE worker_kv SET value=zeroblob(5610),version=31 WHERE key='k000011'")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        def expected():
            return max(db.execute("SELECT version FROM state_floor").fetchone()[0],
                       *(db.execute(f"SELECT coalesce(max({column}),0) FROM {table}").fetchone()[0]
                         for table,column in (("worker_kv","version"),("memory_state","version"),("memory_meta","max_version"))))
        def compare():
            step("revisions",expected())
            # A retained DB mapping would outlive its protecting read mark.
            self.assertNotIn(str(self.state)+"\n",Path(f"/proc/{proc.pid}/maps").read_text())
        with Observed.actor(self,mode="disposable-checkpoint") as (step,proc):
            compare()
            with closing(sqlite3.connect(self.state)) as old:
                old.execute("BEGIN")
                self.assertEqual(old.execute("SELECT MAX(version) FROM worker_kv").fetchone(),(99,))
                # Same serial width, then smaller maximum and new widths.
                for v in (118,14,128,32768,2**24,2**32,2**51):
                    db.execute("UPDATE worker_kv SET version=? WHERE key='k001398'",(v,))
                    compare()
                self.assertEqual(old.execute("SELECT MAX(version) FROM worker_kv").fetchone(),(99,))
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            compare()
            db.execute("UPDATE worker_kv SET version=1 WHERE key='k001398'")
            db.execute("INSERT INTO memory_state VALUES('w','b','e','i',x'ff','bytes',0,143)")
            compare()
            db.execute("INSERT INTO memory_meta VALUES('w','b','e',301,0)")
            compare()
            step("checkpoint")
            compare()
            # A fresh catalog must be checked even with a warm owner.
            db.execute("CREATE TABLE unexpected(x)")
            step("floor",-1)
            db.execute("DROP TABLE unexpected")
            compare()
        self.assertEqual(run(self.root,"init","x").split()[-1],str(expected()).encode())
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_large_kv(self):
        # Keep a fully populated copy at the same size for the stock
        # reservation and upsert. Closing the producer retires large SHM.
        self.seed(self.state,34000,3072).close()
        size = self.state.stat().st_size
        self.assertGreater(size,128*1024*1024)
        oracle = self.root/"reference.db"
        shutil.copyfile(self.state,oracle)
        op = [("k033999",b"x"*3072,0,0)]
        key = "SELECT value,version FROM worker_kv WHERE key='k033999'"
        with closing(sqlite3.connect(oracle)) as stock, closing(sqlite3.connect(self.state)) as old:
            expected = apply(stock,2,1,op)
            old.execute("BEGIN")
            self.assertEqual(old.execute(key).fetchone(),(bytes(3072),1))
            start = time.monotonic_ns()
            p = subprocess.run([*CMD,"disposable-write",self.state.name,"raw"],
                               input=batch(2,1,op),cwd=self.state.parent,capture_output=True,timeout=30)
            elapsed = time.monotonic_ns()-start
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,expected,b""))
            self.assertEqual(old.execute(key).fetchone(),(bytes(3072),1))
            wal = self.state.with_suffix(".db-wal").stat().st_size
            self.assertTrue(32+3*4120<=wal<=32+12*4120)
            old.rollback()
            self.assertEqual(old.execute(key).fetchone(),stock.execute(key).fetchone())
            self.assertEqual(old.execute("SELECT * FROM state_floor").fetchall(),[(1,3)])
            run(self.root,"checkpoint","x")
            self.assertEqual(self.state.with_suffix(".db-wal").stat().st_size,0)
            print("populated KV",size,"write process ns",elapsed,"WAL bytes",wal,flush=True)
        with closing(sqlite3.connect(self.state)) as db, closing(sqlite3.connect(oracle)) as stock:
            for conn in (db,stock):
                self.assertEqual(conn.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            query = "SELECT rowid,* FROM worker_kv ORDER BY rowid"
            for actual,expected in zip(db.execute(query),stock.execute(query),strict=True):
                self.assertEqual(actual,expected)
        self.assertEqual(run(self.root,"init","x").split()[-1],b"3")

    def test_group_transition(self):
        db = self.seed(self.state,449,900,128)
        ops = [("k000012",b"r"*3200,0,1),("k000024",b"r"*3200,0,0)]
        with closing(sqlite3.connect(":memory:",isolation_level=None)) as ref:
            db.backup(ref)
            result = apply(ref,2,2,ops)
            p = subprocess.run([*CMD,"disposable-write",self.state.name,"raw"],
                               input=batch(2,2,ops),cwd=self.state.parent,capture_output=True,timeout=15)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,result,b""))
            self.assertEqual(self.state.stat().st_size,128*4096)
            self.assertEqual(db.execute("PRAGMA page_count").fetchone(),(130,))
            run(self.root,"checkpoint","x")
            db.close()
            with closing(sqlite3.connect(self.state)) as reopened:
                for sql in ("SELECT rowid,* FROM worker_kv ORDER BY rowid","SELECT * FROM state_floor",
                            "PRAGMA integrity_check"):
                    self.assertEqual(reopened.execute(sql).fetchall(),ref.execute(sql).fetchall())

    def test_transition(self):
        # Stock packs 4 values per leaf. Fill the adapter to its exact end
        # with a partial last leaf. The second refresh needs another leaf.
        for path,rows in ((self.cache,485),(self.state,449)):
            db = self.seed(path,rows,900,128)
            body = b"r"*3200
            for key in ("k000012","k000024"):
                if path==self.cache:
                    self.assertEqual(run(self.root,"cache","put","ns",key,payload(body)),b"1\n")
                else:
                    p = subprocess.run([*CMD,"disposable-write",path.name,"raw"],
                        input=batch(2,1,[(key,body,0,0)]),cwd=path.parent,capture_output=True,timeout=15)
                    self.assertEqual((p.returncode,p.stderr),(0,b""))
            self.assertEqual(path.stat().st_size,128*4096)
            self.assertEqual(db.execute("PRAGMA page_count").fetchone(),(129,))
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            # Detach an exact cold copy before stock can close and backfill.
            dest = self.root/path.stem
            dest.mkdir()
            run(dest,"init","x")
            new = dest/path.relative_to(self.root)
            for suffix in (".db",".db-wal"):
                new.with_suffix(suffix).write_bytes(path.with_suffix(suffix).read_bytes())
            run(dest,"checkpoint","x")
            self.assertEqual(new.stat().st_size,129*4096)
            with closing(sqlite3.connect(new)) as ref:
                self.assertEqual(ref.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                query = "SELECT body FROM cache_entries WHERE cache_key=?" if path==self.cache else (
                    "SELECT value FROM worker_kv WHERE key=?")
                self.assertEqual(ref.execute(query,(key,)).fetchall(),[(body,)])
            run(self.root,"checkpoint","x")
            self.assertEqual(path.stat().st_size,129*4096)
            db.close()

    def pinned_rss(self,key,expected):
        # Read this process's own post-exec high water mark while the DD
        # statement still holds the materialized row and reader slot.
        with subprocess.Popen([*CMD,"disposable-storage","cache","pin","ns",key],cwd=self.root,
                              env={},stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                self.assertTrue(select.select([p.stderr],[],[],5)[0])
                self.assertEqual(p.stderr.readline(),b"ready\n")
                status = Path(f"/proc/{p.pid}/status").read_text()
                peak, = [int(s.split()[1]) for s in status.splitlines() if s.startswith("VmHWM:")]
                self.assertEqual(p.communicate(b"go\n",timeout=10),(expected,b""))
                self.assertEqual(p.returncode,0)
                print("window base bytes",self.cache.stat().st_size,"pinned peak KiB",peak,flush=True)
                return peak
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait()

    def test_extent(self):
        db = self.seed(self.cache,1024,900)
        key = "k000012"
        first = self.pinned_rss(key,bytes(900))
        # Fill to exactly 128 MiB with an independently generated stock
        # tree. Close the producer to retire its oversized, idle SHM file.
        db.execute("BEGIN")
        db.executemany("INSERT INTO cache_entries VALUES('ns',?,201,'{}',zeroblob(2400),'',NULL,42)",
                       ((f"z{i:06d}",) for i in range(32265)))
        db.commit()
        db.close()
        self.assertEqual(self.cache.stat().st_size,128*1024*1024)
        with closing(sqlite3.connect(self.cache,isolation_level=None)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            peak = self.pinned_rss(key,bytes(900))
            self.assertLess(peak-first,8*1024)
            wal = self.cache.with_suffix(".db-wal")
            args = ("disposable-storage","cache","put","ns",key)
            self.assertEqual(self.trace(self.cache,*args,payload(b"r"*3200)),b"1\n")
            self.assertEqual(db.execute(READ,("ns",key)).fetchone()[2],b"r"*3200)
            pages, = db.execute("PRAGMA page_count").fetchone()
            self.assertGreater(pages,32768)
            self.assertLessEqual(wal.stat().st_size,32+12*4120)
            run(self.root,"checkpoint")
            self.assertEqual(self.cache.stat().st_size,pages*4096)
            self.assertEqual(wal.stat().st_size,0)
            self.assertEqual(self.trace(self.cache,*args,payload(b"r"*200)),b"1\n")
            self.assertEqual(db.execute(READ,("ns",key)).fetchone()[2],b"r"*200)
            run(self.root,"checkpoint")
            self.assertEqual(wal.stat().st_size,0)
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        self.assertLess(self.pinned_rss(key,b"r"*200),first+8*1024)

    def sparse_cache(self,last):
        # Relocate a stock leaf without changing a single record, make
        # the old page the first freelist trunk and leave the lock page
        # untouched. Stock integrity_check must accept the result first.
        with closing(sqlite3.connect(self.cache)) as stock:
            stock.executemany("INSERT INTO cache_entries VALUES('ns',?,201,'{}',zeroblob(2400),'',NULL,42)",
                              [(f"k{i}",) for i in range(8)])
            stock.commit()
            self.assertEqual(stock.execute("PRAGMA freelist_count").fetchone(),(0,))
        pending = 1+2**30//4096
        original = self.cache.stat().st_size//4096
        with self.cache.open("r+b") as f:
            f.seek(4096)
            root = f.read(4096)
            self.assertEqual(root[0],5)
            old, = struct.unpack_from(">I",root,8)
            f.seek((old-1)*4096)
            leaf = f.read(4096)
            self.assertEqual(leaf[0],13)
            f.seek((last-1)*4096)
            f.write(leaf)
            f.seek(4096+8)
            f.write(struct.pack(">I",last))
            free = chain([old],range(original+1,pending),range(pending+1,last))
            f.seek(28)
            f.write(struct.pack(">III",last,old,last-original-1))
            trunk = next(free)
            while trunk:
                leaves = list(islice(free,1016))
                nxt = next(free,0)
                f.seek((trunk-1)*4096)
                f.write(struct.pack(f">{2+len(leaves)}I",nxt,len(leaves),*leaves).ljust(4096,b"\0"))
                trunk = nxt
        # Allow the stock catalog and one physical trunk per 1017 pages.
        self.assertLess(self.cache.stat().st_blocks*512,(512+last//1017)*4096)
        return last-original-1

    def test_space_limit(self):
        self.check_space(0)

    def test_space_refusal(self):
        self.check_space(1)

    def check_space(self,extra):
        # The ownership bound applies only when lending or retiring pages.
        # Replacing the last row in place must work on both sides of it.
        pages = 4194304+extra
        free = self.sparse_cache(pages)
        with closing(sqlite3.connect(self.cache,isolation_level=None)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            self.assertEqual(db.execute("PRAGMA freelist_count").fetchone(),(free,))
            self.assertEqual(run(self.root,"cache","put","ns","k7",payload(b"s"*2400)),b"1\n")
            self.assertEqual(db.execute(READ,("ns","k7")).fetchone()[2],b"s"*2400)
            wal = self.cache.with_suffix(".db-wal")
            before = wal.read_bytes()
            ack = run(self.root,"cache","put","ns","k8",payload(b"t"*3072))
            after = wal.read_bytes()
            print("pages",pages,"bytes",self.cache.stat().st_size,"allocated bytes",self.cache.stat().st_blocks*512,
                  "WAL before/after split",len(before),len(after),"result",ack,flush=True)
            if extra:
                self.assertEqual(ack,b"0\n")
                self.assertEqual(after,before)
                self.assertEqual(db.execute(READ,("ns","k8")).fetchall(),[])
            else:
                self.assertEqual(ack,b"1\n")
                self.assertEqual(db.execute(READ,("ns","k8")).fetchone()[2],b"t"*3072)
            self.assertEqual(db.execute("PRAGMA freelist_count").fetchone(),(free-1+extra,))
            run(self.root,"checkpoint")
            self.assertEqual(wal.stat().st_size,0)
        with closing(sqlite3.connect(self.cache)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            self.assertEqual(db.execute("SELECT count(*) FROM cache_entries").fetchone(),(9-extra,))
            self.assertEqual(db.execute(READ,("ns","k7")).fetchone()[2],b"s"*2400)
            self.assertEqual(db.execute("PRAGMA page_count").fetchone(),(pages,))
            self.assertEqual(db.execute("PRAGMA freelist_count").fetchone(),(free-1+extra,))

    def test_high_offset(self):
        pages = 2**20+17
        offset = (pages-1)*4096
        free = self.sparse_cache(pages)
        key = ("ns","k7")
        args = ("disposable-storage","cache")
        def check(db):
            self.assertEqual(db.execute("PRAGMA page_count").fetchone(),(pages,))
            self.assertEqual(db.execute("PRAGMA freelist_count").fetchone(),(free,))
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        with closing(sqlite3.connect(self.cache,isolation_level=None)) as old:
            check(old)
            old.execute("BEGIN")
            initial = old.execute(READ,key).fetchall()
            self.assertEqual(self.trace(self.cache,*args,"raw",*key),result(initial,5))
            self.assertIn(f", 4096, {offset}) = 4096",(self.root/"trace").read_text())
            self.assertLess(self.pinned_rss(key[1],bytes(2400)),64*1024)
            body = b"a"*2400
            self.assertEqual(self.trace(self.cache,*args,"put",*key,payload(body)),b"1\n")
            self.assertEqual(old.execute(READ,key).fetchall(),initial)
            self.assertEqual(self.counts[2],0)
            self.assertLessEqual(self.counts[3],32+12*4120)
            wal = self.cache.with_suffix(".db-wal").read_bytes()
            self.assertLessEqual(len(wal),32+12*4120)
            frames = [struct.unpack_from(">II",wal,i) for i in range(32,len(wal),4120)]
            self.assertIn((pages,0),frames)
            self.assertEqual(frames[-1],(1,pages))
            with closing(sqlite3.connect(self.cache)) as latest:
                self.assertEqual(latest.execute(READ,key).fetchone()[2],body)
            old.rollback()
            self.trace(self.cache,"disposable-storage","checkpoint")
            self.assertEqual(self.counts[2:],(len(frames)*4096,0))
            self.assertTrue(any(s.startswith("pwrite64(") and f"<{self.cache}>" in s and
                                f", 4096, {offset}) = 4096" in s for s in (self.root/"trace").read_text().splitlines()))
            self.assertEqual(self.cache.with_suffix(".db-wal").stat().st_size,0)
            old.execute("UPDATE cache_entries SET body=? WHERE cache_key='k7'",(b"s"*2400,))
            latest = old.execute(READ,key).fetchall()
            self.assertEqual(self.trace(self.cache,*args,"raw",*key),result(latest,5))
            self.assertGreaterEqual(self.counts[1],32+4120)
            self.assertLessEqual(self.counts[1],4*(32+4120))
        self.assertEqual(run(self.root,"cache","raw",*key),result(latest,5))
        with closing(sqlite3.connect(self.cache)) as db:
            check(db)
        self.assertLess(self.cache.stat().st_blocks*512,16*1024*1024)

        # A valid-looking duplicate leaf at PENDING_BYTE must never be used.
        with self.cache.open("r+b") as f:
            f.seek(offset)
            page = f.read(4096)
            f.seek(2**30)
            f.write(page)
            f.seek(4096+8)
            f.write(struct.pack(">I",1+2**30//4096))
        self.assertEqual(run(self.root,"cache","put",*key,payload(body)),b"0\n")
        with self.cache.open("rb") as f:
            f.seek(2**30)
            self.assertEqual(f.read(4096),page)

    def test_interrupt(self):
        db = self.seed(self.cache,2048,900)
        key = ("ns","k001000")
        db.execute("UPDATE cache_entries SET status=202 WHERE cache_key=?", (key[1],))
        prefix = self.cache.with_suffix(".db-wal").read_bytes()
        new = b"w"*2620
        def launch(name,log,command,fault=None):
            root = self.root/name
            root.mkdir()
            for file in (self.cache,self.root/"control.db"):
                (root/file.name).write_bytes(file.read_bytes())
            (root/"cache.db-wal").write_bytes(log)
            args = ["-e","inject="+fault] if fault else []
            proc = subprocess.run([STRACE,"-qq","-yy","-o","trace","-e","trace=pwrite64,fsync,ftruncate",
                *args,*CMD,"disposable-storage",*command],env={},cwd=root,capture_output=True,timeout=10)
            lines = (root/"trace").read_text()
            if fault:
                self.assertIn("SIGKILL",lines)
                self.assertEqual(proc.returncode,-9)
            else:
                self.assertEqual((proc.returncode,proc.stderr),(0,b""))
            return root,lines.splitlines()

        def check(root,body):
            # Stock independently recovers an untouched twin before DD
            # performs any trimming, index rebuild or checkpoint.
            for suffix in (".db",".db-wal"):
                (root/("stock"+suffix)).write_bytes((root/("cache"+suffix)).read_bytes())
            with closing(sqlite3.connect(root/"stock.db")) as stock:
                self.assertEqual(stock.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                expected = stock.execute(READ,key).fetchall()
                self.assertEqual(expected[0][2],body)
            self.assertEqual(run(root,"cache","raw",*key),result(expected,5))
            run(root,"checkpoint")
            with closing(sqlite3.connect(root/"cache.db")) as reopened:
                self.assertEqual(reopened.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                self.assertEqual(reopened.execute(READ,key).fetchall(),expected)

        def cuts(lines,syscall,file):
            calls = [line for line in lines if line.startswith(syscall+"(")]
            return [i+1 for i,line in enumerate(calls) if f"/{file}>" in line]

        put = ("cache","put",*key,payload(new))
        complete,lines = launch("commit",prefix,put)
        committed = (complete/"cache.db-wal").read_bytes()
        self.assertTrue(committed.startswith(prefix))
        count = (len(committed)-len(prefix))//4120
        writes = cuts(lines,"pwrite64","cache.db-wal")
        self.assertEqual(len(writes),count*2)
        self.assertGreaterEqual(count,4)
        for i in writes:
            root,_ = launch(f"frame{i}",prefix,put,f"pwrite64:signal=SIGKILL:when={i}")
            check(root,bytes(900))
        sync, = cuts(lines,"fsync","cache.db-wal")
        root,_ = launch("sync",prefix,put,f"fsync:signal=SIGKILL:when={sync}")
        check(root,new)
        bad = bytearray(committed[:-4120])
        bad[-1] ^= 1
        (complete/"cache.db-wal").write_bytes(bad)
        run(complete,"init",rc=3)
        self.assertEqual((complete/"cache.db-wal").read_bytes(),bad)
        cp = ("checkpoint",)
        _,lines = launch("backfill",committed,cp)
        copies = cuts(lines,"pwrite64","cache.db")
        self.assertGreaterEqual(len(copies),count)
        for syscall,file in (("pwrite64","cache.db"),("fsync","cache.db"),("ftruncate","cache.db-wal")):
            events = cuts(lines,syscall,file)
            self.assertTrue(events)
            for i in events:
                root,_ = launch(f"{syscall}{i}",committed,cp,f"{syscall}:signal=SIGKILL:when={i}")
                check(root,new)
