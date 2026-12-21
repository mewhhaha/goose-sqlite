"""DD's first shard open is a sequence of autocommit statements."""
from contextlib import contextmanager
from hashlib import sha256
from pathlib import Path
import re
import select
import subprocess
from dd_sql import CMD
import sqlite3
import tarfile
from tempfile import TemporaryDirectory
import unittest

from dd_storage import SHARD, shard
from dd_oracle import ROOT, STRACE


def queries():
    digest = "abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67"
    archive = ROOT/"toolchain"/digest
    assert __debug__ and sha256(archive.read_bytes()).hexdigest()==digest
    with tarfile.open(archive,"r:gz") as tar:
        base = "dd-ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/"
        source = tar.extractfile(base+"dd_storage.goose").read().decode()
        host = tar.extractfile(base+"sqlite/host.goose").read().decode()
    body, = re.findall(r'^fn ensure_state_shard\(.*?^}',source,re.S|re.M)
    assert "if !init_state_shard_schema(db)" in body and "BEGIN" not in body
    assert "sql_finish(stmt);" in host and "return db_run(db, sql, params, true, out);" in host
    selects = re.findall(r'if sql_query\(db, "(.*?)", p, res\)',body)
    assert len(selects)==4 and all(t in q for t,q in zip(
        ["state_floor","worker_kv","memory_state","memory_meta"],selects))
    return selects


READS = queries()


class TestStartup(unittest.TestCase):
    def setUp(self):
        self.assertEqual(sqlite3.sqlite_version,"3.46.1")
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.path = shard(self.root,"x")
        self.path.parent.mkdir()
        self.writer = self.connect()
        self.writer.execute("PRAGMA journal_mode=WAL")
        self.writer.executescript("".join(SHARD))
        self.writer.execute("BEGIN")
        self.writer.executemany("INSERT INTO worker_kv VALUES ('w','b',?,?,'raw',0,3)",
                                [(str(i),bytes(800)) for i in range(1100)])
        self.writer.execute("INSERT INTO memory_state VALUES ('w','b','e','k',x'61','v1',0,4)")
        self.writer.execute("INSERT INTO memory_meta VALUES ('w','b','e',5,0)")
        self.writer.execute("COMMIT")
        self.assertEqual(self.checkpoint(),(0,0,0))
        self.assertGreater(self.path.stat().st_size,128*4096)
        self.advance(33)

    def connect(self):
        db = sqlite3.connect(self.path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        db.execute("PRAGMA wal_autocheckpoint=0")
        return db

    def advance(self,n):
        for i in range(n):
            self.writer.execute("UPDATE state_floor SET version=version+1")

    def checkpoint(self):
        return self.writer.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()

    def commit(self):
        self.writer.executescript("""
            BEGIN IMMEDIATE;
            UPDATE state_floor SET version=83;
            UPDATE worker_kv SET version=79 WHERE key='0';
            UPDATE memory_state SET version=81;
            UPDATE memory_meta SET max_version=82;
            COMMIT;""")

    def test_stock(self):
        old = self.connect()
        old.execute("BEGIN")
        self.assertEqual(old.execute(READS[0]).fetchall(),[(33,)])
        reader = self.connect()
        for sql in SHARD:
            reader.execute(sql).fetchall()
        self.assertEqual(reader.total_changes,0)
        visible = [reader.execute(READS[0]).fetchone()[0]]
        self.writer.executescript("BEGIN; UPDATE worker_kv SET version=777; ROLLBACK;")
        self.assertEqual(reader.execute(READS[1]).fetchall(),[(3,)])
        self.commit()
        visible.extend(reader.execute(q).fetchone()[0] for q in READS[1:])
        self.assertEqual(visible,[33,79,81,82])
        self.assertEqual([old.execute(q).fetchone()[0] for q in READS],[33,3,4,5])
        self.assertEqual(self.checkpoint()[0],1)
        old.rollback()
        self.assertEqual(self.checkpoint(),(0,0,0))
        self.advance(1)
        self.assertEqual(reader.execute(READS[0]).fetchall(),[(84,)])
        self.assertEqual(self.checkpoint(),(0,0,0))
        self.assertEqual(reader.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def invoke(self,mode,trace=()):
        return [*trace,*CMD,"disposable-storage","unit",mode]

    def ready(self,p,message=b"ready\n"):
        self.assertTrue(select.select([p.stderr],[],[],10)[0])
        self.assertEqual(p.stderr.readline(),message)

    @contextmanager
    def session(self,mode="pause",trace=(),rejected=False):
        with subprocess.Popen(self.invoke(mode,trace),cwd=self.root,env={},stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=0) as p:
            try:
                if rejected:
                    self.ready(p,b"rejected\n")
                self.ready(p)
                yield p
            finally:
                if p.poll() is None:
                    p.kill()

    def finish(self,p,expected):
        out,err=p.communicate(b"go\n",timeout=10)
        self.assertEqual((p.returncode,out,err),(0,b"".join(f"{x}\n".encode() for x in expected),b""))

    def test_visibility(self):
        old=self.connect()
        old.execute("BEGIN")
        old.execute(READS[0]).fetchall()
        with self.session() as p:
            self.commit()
            self.assertEqual([old.execute(q).fetchone()[0] for q in READS],[33,3,4,5])
            self.assertEqual(self.checkpoint()[0],1)
            old.rollback()
            # One extra reader remains until the next statement or cleanup.
            self.assertEqual(self.checkpoint()[0],1)
            p.stdin.write(b"go\n")
            self.ready(p)
            self.assertEqual(self.checkpoint(),(0,0,0))
            self.advance(33)
            self.finish(p,[33,79,81,82,82,116])
        self.assertEqual(self.writer.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_rollback(self):
        with self.session() as p:
            self.writer.execute("BEGIN IMMEDIATE")
            self.writer.execute("UPDATE worker_kv SET version=102")
            p.stdin.write(b"go\n")
            self.assertFalse(select.select([p.stderr],[],[],.02)[0])
            self.writer.rollback()
            self.ready(p)
            self.assertEqual(self.checkpoint(),(0,0,0))
            self.finish(p,[33,3,4,5,33,33])

    def test_checkpoint(self):
        with self.session() as p:
            self.assertEqual(self.writer.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,33,33))
            self.assertEqual(self.checkpoint()[0],1)
            p.stdin.write(b"go\n")
            self.ready(p)
            self.assertEqual(self.checkpoint(),(0,0,0))
            self.advance(33)
            self.finish(p,[33,3,4,5,33,66])

    def test_owner(self):
        with self.session("owner") as p:
            self.assertEqual(self.checkpoint(),(0,0,0))
            self.finish(p,[])

    def test_damage(self):
        wal=Path(str(self.path)+"-wal")
        clean=wal.read_bytes()
        self.assertEqual(len(clean),32+33*4120)
        for offset in [17,32+12*4120+44,len(clean)-1,None]:
            with self.subTest(offset=offset), self.session() as p:
                try:
                    with wal.open("r+b",buffering=0) as file:
                        if offset is None:
                            file.truncate(len(clean)-1)
                        else:
                            file.seek(offset)
                            file.write(bytes([clean[offset]^1]))
                    p.stdin.write(b"go\n")
                    self.ready(p,b"rejected\n")
                    self.ready(p)
                finally:
                    with wal.open("r+b",buffering=0) as file:
                        file.write(clean)
                # Check before process exit. A leaked read mark blocks reset.
                self.assertEqual(self.checkpoint(),(0,0,0))
                self.finish(p,[33])
                self.writer.execute("UPDATE state_floor SET version=0")
                self.assertEqual(self.checkpoint(),(0,0,0))
                self.advance(33)
                clean=wal.read_bytes()
        self.assertEqual(self.writer.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_scans(self):
        for count in [33,1,0,257]:
            if count!=33:
                self.assertEqual(self.checkpoint(),(0,0,0))
                self.advance(count)
            for mode in ("plain","unit"):
                trace=self.root/"log"
                cmd=self.invoke(mode,[STRACE,"-qq","-yy","-e","trace=pread64,mmap,fcntl,pwrite64,mkdirat,fsync","-o",trace])
                p=subprocess.run(cmd,cwd=self.root,capture_output=True,timeout=15,check=True)
                self.assertEqual(int(p.stdout),self.writer.execute(READS[0]).fetchone()[0])
                calls=trace.read_text().splitlines()
                self.assertFalse(any(s.startswith("mkdirat(") and '"state"' in s for s in calls))
                self.assertTrue(any(s.startswith("fsync(") and f"<{self.root}>" in s for s in calls))
                lines=[s for s in calls if str(self.path) in s]
                self.assertFalse(any(s.startswith("pwrite64(") for s in lines))
                locks=[s for s in lines if s.startswith("fcntl(") and "db-shm>" in s]
                marks=[s for s in locks if "F_RDLCK" in s and re.search(r'l_start=12[3-7],',s)]
                reads=[s for s in lines if "db-wal>" in s and s.startswith("pread64(")]
                maps=[s for s in lines if "db-wal>" in s and s.startswith("mmap(")]
                size=sum(int(s.rsplit(" = ",1)[1]) for s in reads)+sum(int(s.split(", ")[1]) for s in maps)
                scans=2 if mode=="unit" and 0<count<=256 else 12
                self.assertEqual(len(marks),scans)
                self.assertEqual(size,0 if not count else 12*32+scans*count*4120+4096*(1+(mode=="unit")))
                print("Startup",mode,count,"marks/SHM locks/WAL bytes",len(marks),len(locks),size,flush=True)

    def test_generation(self):
        wal=Path(str(self.path)+"-wal")
        prior=wal.read_bytes()
        self.assertEqual(self.checkpoint(),(0,0,0))
        self.advance(33)
        current=wal.read_bytes()
        self.assertEqual(len(current),len(prior))
        self.assertNotEqual(prior[16:24],current[16:24])
        with self.session() as p:
            try:
                # Restore a valid older file while stock is idle. Neither
                # length nor a valid but unrelated checksum chain suffices.
                with wal.open("r+b",buffering=0) as f:
                    f.write(prior)
                p.stdin.write(b"go\n")
                self.ready(p,b"rejected\n")
                self.ready(p)
            finally:
                with wal.open("r+b",buffering=0) as f:
                    f.write(current)
            self.assertEqual(self.checkpoint(),(0,0,0))
            self.finish(p,[66])
        self.assertEqual(self.writer.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_names(self):
        # Stop after the floor read with a live reader mark. Restore the
        # original inodes before asking the idle stock owner to checkpoint.
        import os
        for suffix in ("","-wal","-shm","-journal"):
            path=Path(str(self.path)+suffix)
            saved=path.with_name("saved")
            for kind in (["journal"] if suffix=="-journal" else
                         ["missing","different","symlink","fifo","denied"]):
                with self.subTest(file=suffix,kind=kind), self.session() as p:
                    if kind!="journal":
                        path.rename(saved)
                    try:
                        if kind=="different":
                            path.write_bytes(saved.read_bytes())
                            self.assertNotEqual(path.stat().st_ino,saved.stat().st_ino)
                        if kind=="symlink":
                            path.symlink_to(saved.name)
                        if kind=="fifo":
                            os.mkfifo(path)
                        if kind=="denied":
                            os.link(saved,path)
                            path.chmod(0)
                        if kind=="journal":
                            path.touch()
                        p.stdin.write(b"go\n")
                        self.ready(p,b"rejected\n")
                        self.ready(p)
                    finally:
                        path.unlink(missing_ok=True)
                        if kind!="journal":
                            if kind=="denied":
                                saved.chmod(0o600)
                            saved.rename(path)
                    self.assertEqual(self.checkpoint(),(0,0,0))
                    self.finish(p,[33])
                    self.writer.execute("UPDATE state_floor SET version=0")
                    self.assertEqual(self.checkpoint(),(0,0,0))
                    self.advance(33)
        self.assertEqual(self.writer.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_metadata(self):
        log=self.root/"identity"
        trace=[STRACE,"-qq","-yy","-e","trace=fcntl,openat2,fstat,close","-o",log]
        subprocess.run(self.invoke("unit"),cwd=self.root,capture_output=True,timeout=10,check=True)
        dry=subprocess.run(self.invoke("unit",trace),cwd=self.root,capture_output=True,timeout=10,check=True)
        self.assertEqual(dry.stdout,b"33\n")
        calls=log.read_text().splitlines()
        starts=[i for i,s in enumerate(calls) if s.startswith("openat2(")
                and '"shard-17.db-journal"' in s and "F_RDLCK" in calls[i-1]
                and "l_start=120, l_len=2" in calls[i-1]]
        self.assertEqual(len(starts),10)
        for start in starts:
            block=calls[start:start+13]
            self.assertEqual([s.split("(")[0] for s in block],
                             ["openat2"]+["openat2","fstat","fstat","close"]*3)
            self.assertIn("ENOENT",block[0])
            for k,suffix in enumerate(("","-wal","-shm")):
                opened,fresh,owned,closed=block[1+4*k:5+4*k]
                self.assertIn('"shard-17.db'+suffix+'"',opened)
                self.assertIn("O_RDONLY|O_NONBLOCK|O_NOFOLLOW",opened)
                self.assertIn("RESOLVE_BENEATH",opened)
                for line in (fresh,owned,closed):
                    self.assertIn(str(self.path)+suffix+">",line)
                self.assertNotEqual(fresh.split("<")[0],owned.split("<")[0])
            self.assertIn("F_UNLCK",calls[start+13])
            self.assertIn("l_start=120, l_len=1",calls[start+13])
        # Fail every operation at the last guard. Confirm rejection and
        # release in the live process. Re-establish an identical stock WAL.
        for pos in range(starts[-1],starts[-1]+13):
            op=calls[pos].split("(")[0]
            serial=sum(s.startswith(op+"(") for s in calls[:pos+1])
            fail=[*trace,"-e",f"inject={op}:error=EIO:when={serial}"]
            with self.subTest(pos=pos,operation=op), self.session("unit",fail,rejected=True) as p:
                self.assertEqual(self.checkpoint(),(0,0,0))
                self.finish(p,[])
            hit,=[s for s in log.read_text().splitlines() if "INJECTED" in s]
            self.assertIn("shard-17.db",hit)
            self.writer.execute("UPDATE state_floor SET version=0")
            self.assertEqual(self.checkpoint(),(0,0,0))
            self.advance(33)
            subprocess.run(self.invoke("unit"),cwd=self.root,capture_output=True,timeout=10,check=True)
        self.assertEqual(self.writer.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_unlock(self):
        log=self.root/"calls"
        trace=[STRACE,"-qq","-yy","-e","trace=fcntl","-o",log]
        # First establish the same available read mark on both executions.
        subprocess.run(self.invoke("unit"),cwd=self.root,capture_output=True,timeout=10,check=True)
        dry=subprocess.run(self.invoke("unit",trace),cwd=self.root,capture_output=True,timeout=10,check=True)
        self.assertEqual(dry.stdout,b"33\n")
        calls=[s for s in log.read_text().splitlines() if s.startswith("fcntl(")]
        releases=[i for i,s in enumerate(calls,1) if str(self.path)+"-shm>" in s
                  and "F_UNLCK" in s and re.search(r'l_start=12[4-7],',s)]
        self.assertEqual(len(releases),2)
        fail=[*trace,"-e",f"inject=fcntl:error=EIO:when={releases[-1]}"]
        with subprocess.Popen(self.invoke("unit",fail),cwd=self.root,env={},stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE,stderr=subprocess.PIPE,bufsize=0) as p:
            try:
                self.ready(p,b"rejected\n")
                self.ready(p)
                self.assertEqual(self.checkpoint(),(0,0,0))
                self.finish(p,[])
            finally:
                if p.poll() is None:
                    p.kill()
        hit,=[s for s in log.read_text().splitlines() if "INJECTED" in s]
        self.assertIn("F_UNLCK",hit)
        self.assertIn(str(self.path)+"-shm>",hit)
        self.assertRegex(hit,r"l_start=12[4-7],")
