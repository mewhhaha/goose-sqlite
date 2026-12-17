"""Disposable direct-AOT Linux pager vs independent stock SQLite sessions."""
from contextlib import closing, contextmanager
from pathlib import Path
import json
import growth
import select
import signal
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import unittest

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "out/goose-sqlite"
DRIVE = ROOT / "out/shard-io"


def command(action="put", stop=0):
    return [DRIVE, "--allow-files", ".", "--", "disposable", action, str(stop)]


class TestLinuxIO(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.base = subprocess.check_output([CLI, "create-shard"], timeout=5)
        args = ["0", "w", "b", "k", "text", b"candidate".hex()]
        cls.new = subprocess.check_output([CLI, "stage-kv", "image", *args], input=cls.base, timeout=5)

    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.db = self.root / "shard.db"
        self.log = self.root / "shard.db-journal"
        self.db.write_bytes(self.base)

    def invoke(self, action="put", code=0, inject=None):
        cmd = command(action)
        if inject:
            cmd = ["strace", "-qq", "-o", "trace", "-e", "inject=" + inject, *cmd]
        p = subprocess.run(cmd, cwd=self.root, capture_output=True, text=True, timeout=5)
        if inject:
            self.assertIn("(INJECTED)", (self.root / "trace").read_text())
        self.assertEqual(p.returncode, code, p.stderr)
        success = "committed\n" if action != "recover" else "recovered\n"
        self.assertEqual(p.stdout, "" if code else success)

    @contextmanager
    def paused(self, stop, action="put"):
        with subprocess.Popen(command(action, stop), cwd=self.root, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as p:
            try:
                self.assertTrue(select.select([p.stdout], [], [], 5)[0], "barrier timeout")
                self.assertEqual(p.stdout.readline(), b"pause\n")
                yield
            finally:
                p.kill()
                p.wait(timeout=5)
            self.assertEqual(p.returncode, -signal.SIGKILL)

    def reopen(self, committed):
        with closing(sqlite3.connect(f"file:{self.db}?mode=rw", uri=True, timeout=0)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            self.assertEqual(db.execute("SELECT * FROM state_floor").fetchall(), [(1, int(committed))])
            self.assertEqual(db.execute("SELECT * FROM worker_kv").fetchall(),
                             [("w","b","k",b"candidate","text",0,1)] if committed else [])
        self.assertEqual(self.db.read_bytes(), self.new if committed else self.base)

    def test_large_journal(self):
        # Force real preimages well beyond the old 160,000-byte read cap.
        # Stock packed one BLOB per leaf. A new first version rewrites
        # those leaves under the same transaction as its floor and index.
        with closing(sqlite3.connect(self.db)) as db:
            db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(2500),'raw',0,0)",
                           [(f"row-{n}",) for n in range(64)])
            db.commit()
            self.assertEqual(db.execute("PRAGMA page_count").fetchone(),(76,))
        before = self.db.read_bytes()
        with self.paused(70):
            self.assertGreater(self.log.stat().st_size,160000)
            self.assertNotEqual(self.db.read_bytes(),before)
        twin = self.root/"stock.db"
        twin.write_bytes(self.db.read_bytes())
        twin.with_suffix(".db-journal").write_bytes(self.log.read_bytes())
        self.invoke("recover")
        self.assertFalse(self.log.exists())
        for path in (twin,self.db):
            with closing(sqlite3.connect(path)) as db:
                self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                self.assertEqual(db.execute("SELECT version FROM state_floor").fetchone(),(0,))
                self.assertEqual(db.execute("SELECT count(*) FROM worker_kv").fetchone(),(64,))
            self.assertEqual(path.read_bytes(),before)
        self.invoke()
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("SELECT value FROM worker_kv WHERE key='k'").fetchone(),(b"candidate",))
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_commit(self):
        inode = self.db.stat().st_ino
        self.invoke()
        self.assertEqual(self.db.stat().st_ino, inode)
        self.assertFalse(self.log.exists())
        self.invoke(code=8)  # stale expected floor
        self.reopen(True)
        subprocess.run(["sqlite3", self.db, "BEGIN IMMEDIATE; UPDATE worker_kv SET value=x'ff'; COMMIT"],
                       check=True, timeout=5)
        rows = subprocess.check_output([CLI, "rows", "worker_kv"], input=self.db.read_bytes(), timeout=5)
        self.assertEqual(json.loads(rows), {"rowid":1, "values":["w","b","k",{"blob":"FF"},"text",0,1]})

    def test_batch(self):
        # Compare the implicit PK index and exact rowids to a stock transaction.
        with closing(sqlite3.connect(":memory:")) as reference:
            reference.deserialize(self.base)
            for base in (7, 12):
                reference.execute("UPDATE state_floor SET version=?", (base+5,))
                for offset, (key, value, deleted) in enumerate([
                    ("z", b"first", 0), ("a", b"second", 0), ("z", b"", 1),
                    ("k", b"candidate", 0), ("a", b"final", 0),
                ], 1):
                    reference.execute("""INSERT INTO worker_kv VALUES('w','b',?,?,?,?,?)
                        ON CONFLICT(worker,binding,key) DO UPDATE SET value=excluded.value,
                        encoding=excluded.encoding,deleted=excluded.deleted,version=excluded.version
                        WHERE excluded.version > worker_kv.version""",
                        (key, value, "json" if deleted else "text", deleted, base+offset))
                reference.commit()
                self.invoke("batch")
                with closing(sqlite3.connect(self.db)) as db:
                    for query in ["SELECT * FROM state_floor",
                                  "SELECT rowid,* FROM worker_kv ORDER BY rowid",
                                  "SELECT key,rowid FROM worker_kv ORDER BY worker,binding,key"]:
                        self.assertEqual(db.execute(query).fetchall(), reference.execute(query).fetchall())
                    self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])

    def test_batch_rollback(self):
        self.invoke("late", 8)
        self.assertFalse(self.log.exists())
        self.reopen(False)
        with self.paused(16, "batch"):
            self.assertNotEqual(self.db.read_bytes(), self.base)
        self.reopen(False)
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("UPDATE state_floor SET version=9223372036854775803")
            db.commit()
        before = self.db.read_bytes()
        self.invoke("batch", 8)
        self.assertEqual(self.db.read_bytes(), before)
        self.assertFalse(self.log.exists())

    def test_stock_owners(self):
        with closing(sqlite3.connect(self.db, isolation_level=None, timeout=0)) as db:
            db.execute("BEGIN")
            db.execute("SELECT * FROM worker_kv").fetchall()
            self.invoke(code=7)
            self.assertFalse(self.log.exists())
            db.execute("ROLLBACK")
            db.execute("BEGIN IMMEDIATE")
            self.invoke(code=7)
            db.execute("UPDATE state_floor SET version=99")
            before = self.log.read_bytes()
            self.invoke("recover", 7)
            self.invoke(code=7)
            self.assertEqual(self.log.read_bytes(), before)
            db.execute("ROLLBACK")
            db.execute("BEGIN EXCLUSIVE")
            self.invoke(code=7)
            db.execute("ROLLBACK")
        self.reopen(False)
        self.invoke()
        self.reopen(True)

    def test_goose_owners(self):
        for stop in (3, 4, 5, 14):
            with self.subTest(stop=stop), self.paused(stop):
                self.invoke(code=7)
                with closing(sqlite3.connect(self.db, isolation_level=None, timeout=0)) as db:
                    if stop == 3:  # RESERVED still admits readers
                        self.assertEqual(db.execute("SELECT version FROM state_floor").fetchone(), (0,))
                    else:  # PENDING and EXCLUSIVE exclude new readers
                        with self.assertRaisesRegex(sqlite3.OperationalError, "locked"):
                            db.execute("SELECT version FROM state_floor")
                    with self.assertRaisesRegex(sqlite3.OperationalError, "locked"):
                        db.execute("BEGIN IMMEDIATE")
            self.reopen(False)

    def test_kill_reopen(self):
        # Published header through final directory sync. Stock performs recovery.
        for stop in range(10, 20):
            with self.subTest(stop=stop):
                self.db.write_bytes(self.base)
                with self.paused(stop):
                    self.assertEqual(self.log.exists(), stop < 18)
                self.reopen(stop >= 18)
                self.assertFalse(self.log.exists())

    def test_interrupted_recovery(self):
        with self.paused(17):
            self.assertEqual(self.db.read_bytes(), self.new)
        self.invoke(code=9)
        with self.paused(7, "recover"):  # two pages restored
            self.assertNotIn(self.db.read_bytes(), [self.base, self.new])
            self.assertTrue(self.log.exists())
        self.invoke("recover")
        self.assertFalse(self.log.exists())
        self.reopen(False)

    def test_killed_stock_writer(self):
        # Force a multi-segment spill in stock SQLite. The only operation
        # between the process kill and Goose recovery is reading raw bytes.
        with subprocess.Popen(["sqlite3", "-batch", "-bail", self.db],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as stock:
            try:
                stock.stdin.write(b"""
                    PRAGMA synchronous=FULL;
                    PRAGMA cache_size=1;
                    PRAGMA cache_spill=1;
                    BEGIN IMMEDIATE;
                    UPDATE state_floor SET version=1;
                    INSERT INTO worker_kv VALUES('a','b','c',X'AA','text',0,1);
                    INSERT INTO memory_meta VALUES('w','b','k',1,2);
                    INSERT INTO memory_commands VALUES('w','b','k','cmd',X'00',1);
                    SELECT 'spilled';
                """)
                stock.stdin.flush()
                self.assertTrue(select.select([stock.stdout], [], [], 5)[0])
                self.assertEqual(stock.stdout.readline(), b"spilled\n")
                self.invoke("recover", 7)
            finally:
                stock.kill()
                stock.wait(timeout=5)
            self.assertEqual(stock.returncode, -signal.SIGKILL)
        self.assertNotEqual(self.db.read_bytes(), self.base)
        self.assertGreaterEqual(self.log.read_bytes().count(bytes.fromhex("d9d505f920a163d7")), 2)
        self.invoke("recover")
        self.assertFalse(self.log.exists())
        self.assertEqual(self.db.read_bytes(), self.base)
        self.reopen(False)

    def test_refusals(self):
        self.invoke("unknown", 2)
        self.invoke("recover", 8)
        for suffix in ("wal", "shm", "journal"):
            file = self.root / f"shard.db-{suffix}"
            file.write_bytes(b"keep")
            self.invoke(code=9 if suffix == "journal" else 6)
            if suffix == "journal":
                self.invoke("recover", 9)
            self.assertEqual(file.read_bytes(), b"keep")
            file.unlink()
        original = self.db.rename(self.root / "original")
        self.db.symlink_to(original)
        self.invoke(code=4)
        self.assertEqual(original.read_bytes(), self.base)

    def test_kernel_faults(self):
        for fault, code in [
            ("fcntl:error=EIO:when=1", 6), ("pread64:error=EINTR:when=2", 6),
            ("pwrite64:error=ENOSPC:when=9", 9), ("unlinkat:error=EIO:when=1", 5),
            *((f"fsync:error=EIO:when={n}", 9 if n < 5 else 5) for n in range(1,6)),
        ]:
            with self.subTest(fault=fault):
                self.db.write_bytes(self.base)
                self.invoke(code=code, inject=fault)
                self.reopen(fault == "fsync:error=EIO:when=5")
                # A zero-magic unpublished journal may remain after a read.
                self.log.unlink(missing_ok=True)

    def test_extension(self):
        old = growth.seed(self,self.db)
        inode = self.db.stat().st_ino
        with closing(sqlite3.connect(self.db, isolation_level=None)) as reader:
            reader.execute("BEGIN")
            reader.execute("SELECT * FROM worker_kv").fetchall()
            self.invoke(code=7)
            self.assertFalse(self.log.exists())
            self.assertEqual(self.db.read_bytes(),old)
        self.invoke()
        self.assertEqual(self.db.stat().st_ino,inode)
        growth.verify(self,self.db,old,True)
        # Stock may edit a grown tree. A subsequent Goose batch replaces z
        # with a smaller tombstone while retaining both leaves and all rowids.
        with closing(sqlite3.connect(self.db)) as db:
            db.execute("UPDATE worker_kv SET value=x'00ff' WHERE key='k'")
            db.commit()
        self.invoke("batch")
        with closing(sqlite3.connect(self.db)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            self.assertEqual(db.execute("SELECT rowid,key,value,deleted FROM worker_kv ORDER BY rowid").fetchall(),
                             [(1,"z",b"",1),(2,"k",b"candidate",0),(3,"a",b"final",0)])
        self.assertEqual(self.db.stat().st_size,14*4096)

    def test_extension_cuts(self):
        original = growth.seed(self,self.db)
        inode = self.db.stat().st_ino
        for stop in range(12,22):
            for engine in ("stock","goose"):
                with self.subTest(stop=stop,engine=engine):
                    self.db.write_bytes(original)
                    with self.paused(stop):
                        if stop < 20:
                            log = self.log.read_bytes()
                            self.assertEqual(int.from_bytes(log[16:20],"big"),12)
                            self.assertEqual(int.from_bytes(log[8:12],"big"),4)
                            self.assertEqual([int.from_bytes(log[i:i+4],"big")
                                              for i in range(4096,len(log),4104)],[2,3,4,1])
                        self.assertEqual(self.db.stat().st_size,4096*(12+(stop>=16)+(stop>=17)))
                    if engine == "goose" and stop < 20:
                        self.invoke("recover")
                        self.assertEqual(self.db.read_bytes(),original)
                    growth.verify(self,self.db,original,stop>=20)
                    self.assertEqual(self.db.stat().st_ino,inode)
                    self.assertFalse(self.log.exists())

    def test_extension_faults(self):
        old = growth.seed(self,self.db)
        for fault, pages in [("pwrite64:error=ENOSPC:when=11",12),("pwrite64:error=EIO:when=12",13),
                      ("pwrite64:error=EIO:when=13",14),("fsync:error=EIO:when=4",14)]:
            with self.subTest(commit=fault):
                self.invoke(code=9,inject=fault)
                self.assertEqual(self.db.stat().st_size,pages*4096)
                self.assertTrue(self.log.exists())
                self.invoke("recover")
                self.assertEqual(self.db.read_bytes(),old)
                growth.verify(self,self.db,old,False)
        for fault in ["ftruncate:error=EIO:when=1","fsync:error=EIO:when=1",9,10,11]:
            with self.subTest(recovery=fault):
                with self.paused(19):
                    undo = self.log.read_bytes()
                if isinstance(fault,int):
                    with self.paused(fault,"recover"):
                        self.assertEqual(self.db.stat().st_size,(14 if fault==9 else 12)*4096)
                else:
                    self.invoke("recover",9,inject=fault)
                self.assertEqual(self.log.read_bytes(),undo)
                self.invoke("recover")
                self.assertFalse(self.log.exists())
                self.assertEqual(self.db.read_bytes(),old)
                growth.verify(self,self.db,old,False)

    def test_stock_extension_replay(self):
        before = growth.seed(self,self.db)
        with subprocess.Popen(["sqlite3","-batch","-bail",self.db],
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE) as stock:
            try:
                stock.stdin.write(b"""
                    PRAGMA synchronous=FULL;
                    PRAGMA cache_size=1;
                    PRAGMA cache_spill=1;
                    BEGIN IMMEDIATE;
                    UPDATE state_floor SET version=10;
                    INSERT INTO worker_kv VALUES('w','b','b',zeroblob(3800),'text',0,2);
                    INSERT INTO worker_kv VALUES('w','b','c',zeroblob(3800),'text',0,3);
                    INSERT INTO worker_kv VALUES('w','b','d',zeroblob(3800),'text',0,4);
                    INSERT INTO memory_meta VALUES('w','b','k',1,2);
                    INSERT INTO memory_commands VALUES('w','b','k','cmd',X'00',1);
                    SELECT 'spilled';
                """)
                stock.stdin.flush()
                self.assertTrue(select.select([stock.stdout],[],[],5)[0])
                self.assertEqual(stock.stdout.readline(),b"spilled\n")
                self.assertGreater(self.db.stat().st_size,len(before))
                self.invoke("recover",7)
            finally:
                stock.kill()
                stock.wait(timeout=5)
        self.assertEqual(stock.returncode,-signal.SIGKILL)
        self.assertGreaterEqual(self.log.read_bytes().count(bytes.fromhex("d9d505f920a163d7")),2)
        self.invoke("recover")
        self.assertEqual(self.db.read_bytes(),before)
        growth.verify(self,self.db,before,False)

    def test_index_growth(self):
        old = growth.seed_index(self,self.db)
        inode = self.db.stat().st_ino
        self.invoke()
        growth.verify_index(self,self.db,old,True)
        for stop in range(15,24):
            for engine in ("stock","goose"):
                with self.subTest(stop=stop,engine=engine):
                    self.db.write_bytes(old)
                    with self.paused(stop):
                        if stop < 22:
                            log = self.log.read_bytes()
                            self.assertEqual(int.from_bytes(log[16:20],"big"),14)
                            self.assertEqual([int.from_bytes(log[i:i+4],"big")
                                              for i in range(4096,len(log),4104)],[2,3,4,13,14,1])
                        self.assertEqual(self.db.stat().st_size,(14+(stop>=18)+(stop>=19))*4096)
                    if engine == "goose" and stop < 22:
                        self.invoke("recover")
                        self.assertEqual(self.db.read_bytes(),old)
                    growth.verify_index(self,self.db,old,stop>=22)
                    self.assertEqual(self.db.stat().st_ino,inode)
                    self.assertFalse(self.log.exists())
        for fault,pages in [("pwrite64:error=ENOSPC:when=15",14),("pwrite64:error=EIO:when=16",15),
                            ("fsync:error=EIO:when=4",16)]:
            with self.subTest(fault=fault):
                self.db.write_bytes(old)
                self.invoke(code=9,inject=fault)
                self.assertEqual(self.db.stat().st_size,pages*4096)
                if pages > 14:
                    undo = self.log.read_bytes()
                    self.invoke("recover",9,inject="ftruncate:error=EIO:when=1")
                    self.assertEqual(self.log.read_bytes(),undo)
                self.invoke("recover")
                self.assertEqual(self.db.read_bytes(),old)
                growth.verify_index(self,self.db,old,False)
