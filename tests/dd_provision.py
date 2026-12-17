"""Creation through DD's memory64 owner. Every case owns a new directory."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest

from dd_deploy import ROOT, arguments, result, snapshot, raw, RESTORE

SETTINGS = b"".join(result([(v,)],1) for v in ("wal",2,1))
DDL = (ROOT/"out/dd-control.sql").read_text().strip().splitlines()
TABLES = ["deployments","active_deployments","deploy_tokens"]


class TestProvision(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.path = self.root/"control.db"
        self.assertEqual(len(DDL),3)
        with closing(sqlite3.connect(":memory:")) as stock:
            stock.executescript("".join(DDL))
            self.schema = snapshot(stock)["sqlite_schema"]

    def run_owner(self,path,op="init",key="",rc=0):
        p = subprocess.run(arguments(path,op,key),cwd=path.parent,capture_output=True,timeout=10)
        self.assertEqual((p.returncode,p.stderr),(rc,b""),(path,op,p))
        if op=="init" and not rc:
            self.assertEqual(p.stdout,SETTINGS)
        return p.stdout

    def child(self,name):
        root = self.root/name
        root.mkdir()
        return root/"control.db"

    def oracle(self,path):
        with closing(sqlite3.connect(path,isolation_level=None)) as stock:
            self.assertEqual(stock.execute("PRAGMA journal_mode").fetchone(),("wal",))
            self.assertEqual(stock.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            rows = snapshot(stock)
            self.assertEqual(rows["sqlite_schema"],self.schema)
            self.assertEqual(self.run_owner(path,"restore"),result(stock.execute(RESTORE).fetchall(),9))
            return rows

    def stock_prefix(self,path,count,mode):
        db = sqlite3.connect(path,isolation_level=None)
        self.assertEqual(db.execute("PRAGMA journal_mode="+mode).fetchone(),(mode,))
        db.executescript("PRAGMA user_version=37; PRAGMA application_id=137;")
        for ddl in DDL[:count]:
            db.execute(ddl)
        if count:
            db.execute("INSERT INTO deployments VALUES('old','w','stock','{}','[]','[]',NULL,11,0,NULL)")
        if count>1:
            db.execute("INSERT INTO active_deployments VALUES('w','old',11)")
        if count>2:
            db.execute("INSERT INTO deploy_tokens VALUES('id',NULL,'hash',7,NULL,1,0,NULL,'{}')")
        return db

    def test_new(self):
        # The ordinary settings path has no creation capability.
        self.run_owner(self.path,"settings",rc=3)
        self.assertFalse(self.path.exists())
        self.run_owner(self.root/"other.db",rc=3)
        self.assertFalse((self.root/"other.db").exists())
        for name in ("missing","zero","vacuum","empty-wal"):
            path = self.child(name)
            if name=="zero":
                path.touch()
            if name in ("vacuum","empty-wal"):
                with closing(sqlite3.connect(path)) as conn:
                    conn.execute("VACUUM" if name=="vacuum" else "PRAGMA journal_mode=WAL")
            self.run_owner(path)
            inode = path.stat().st_ino
            self.assertEqual(self.oracle(path)["deployments"],[])
            # Last stock close has removed the sidecars.
            self.assertFalse(Path(str(path)+"-wal").exists())
            self.assertEqual(self.run_owner(path,"start-save","new"),b"1\n")
            self.run_owner(path)
            self.assertEqual(self.run_owner(path,"checkpoint"),b"0\n")
            self.assertEqual(self.oracle(path)["active_deployments"][0][1:3],("fixture","new"))
            self.assertEqual(path.stat().st_ino,inode)
            self.assertEqual(subprocess.check_output(["sqlite3","-bail",path,"PRAGMA integrity_check;"]),b"ok\n")

    def test_migration(self):
        for count in range(4):
            for mode in ("delete","wal","live"):
                with self.subTest(mode=mode,count=count):
                    path = self.child(mode+str(count))
                    with closing(self.stock_prefix(path,count,"wal" if mode=="live" else mode)) as db:
                        old = {t:db.execute(f"SELECT rowid,* FROM {t}").fetchall() for t in TABLES[:count]}
                        cookie = db.execute("PRAGMA schema_version").fetchone()[0]
                        if mode!="live":
                            db.close()
                        self.run_owner(path)
                        self.run_owner(path)
                        self.assertEqual(self.run_owner(path,"checkpoint"),b"0\n")
                    with closing(sqlite3.connect(path)) as after:
                        for pragma,want in [("user_version",37),("application_id",137),("schema_version",cookie+3-count)]:
                            self.assertEqual(after.execute("PRAGMA "+pragma).fetchone(),(want,))
                    rows = self.oracle(path)
                    for name,want in old.items():
                        self.assertEqual(rows[name],want)

    def test_reject(self):
        for i,sql in enumerate(["CREATE TABLE deployments(x)",DDL[1],DDL[0]+"CREATE INDEX extra ON deployments(source);",
                               "PRAGMA page_size=1024;VACUUM;"]):
            path = self.child("wrong"+str(i))
            with closing(sqlite3.connect(path)) as db:
                db.executescript(sql)
            before = raw(path)
            self.run_owner(path,rc=3)
            self.assertEqual(raw(path),before)
            self.assertEqual(list(path.parent.iterdir()),[path])
        seed = self.child("seed")
        self.run_owner(seed)
        for size in (1,99,100,512,4095,4096,4097,12288,32767):
            path = self.child("short"+str(size))
            data = raw(seed)[:size]
            path.write_bytes(data)
            self.run_owner(path,rc=3)
            self.assertEqual(raw(path),data)
        for suffix in ("-wal","-shm","-journal"):
            path = self.child(suffix)
            stray = Path(str(path)+suffix)
            stray.write_bytes(b"unrelated")
            self.run_owner(path,rc=3)
            self.assertFalse(path.exists())
            self.assertEqual(raw(stray),b"unrelated")
        path = self.child("symlink")
        path.symlink_to(seed)
        self.run_owner(path,rc=3)
        self.assertTrue(path.is_symlink())

    def test_compete(self):
        for trial in range(4):
            path = self.child(str(trial))
            if trial%2:
                with closing(sqlite3.connect(path)) as db:
                    db.execute("PRAGMA journal_mode=WAL")
            barrier = threading.Barrier(6)
            def first(i):
                barrier.wait(timeout=5)
                return self.run_owner(path,"start-save",str(i))
            with ThreadPoolExecutor(6) as pool:
                self.assertEqual(list(pool.map(first,range(6))),[b"1\n"]*6)
            rows = self.oracle(path)
            self.assertEqual(sorted(r[1] for r in rows["deployments"]),list("012345"))
            self.assertEqual(rows["active_deployments"][0][2],rows["deployments"][-1][1])

    def test_pinned(self):
        with closing(self.stock_prefix(self.path,1,"wal")) as db:
            db.execute("BEGIN")
            self.assertEqual(db.execute("SELECT name FROM sqlite_schema WHERE type='table'").fetchall(),[("deployments",)])
            self.run_owner(self.path)
            self.assertEqual(db.execute("SELECT name FROM sqlite_schema WHERE type='table'").fetchall(),[("deployments",)])
            self.assertEqual(self.run_owner(self.path,"checkpoint"),b"-2\n")
            db.rollback()
            self.assertEqual(snapshot(db)["sqlite_schema"],self.schema)
            db.execute("INSERT INTO active_deployments VALUES ('w','old',11)")
            self.assertEqual(self.run_owner(self.path,"checkpoint"),b"0\n")
        self.assertEqual(self.oracle(self.path)["active_deployments"],[(1,"w","old",11)])

    def interrupted(self,path,spec):
        trace = self.root/"trace"
        cmd = ["strace","-qq","-o",trace,"-e","trace=fsync,pwrite64,unlinkat,ftruncate",
               "-e","inject="+spec,*arguments(path,"init")]
        p = subprocess.run(cmd,cwd=path.parent,capture_output=True,timeout=10)
        killed = "SIGKILL" in spec
        self.assertEqual((p.returncode,p.stdout,p.stderr),(-9 if killed else 3,b"",b""),spec)
        self.assertIn("SIGKILL" if killed else "INJECTED",trace.read_text())

    def test_creation_cuts(self):
        for count in (0,1):
            specs = [f"pwrite64:signal=SIGKILL:when={i}" for i in range(1,11)]
            specs += [f"fsync:signal=SIGKILL:when={i}" for i in range(1,8)]
            specs += ["unlinkat:signal=SIGKILL:when=1","pwrite64:error=ENOSPC:when=7",
                      "fsync:error=EIO:when=4","fsync:error=EIO:when=5"]
            for n,spec in enumerate(specs):
                with self.subTest(spec=spec,count=count):
                    path = self.child(f"boot{count}-{n}")
                    if count:
                        self.stock_prefix(path,count,"delete").close()
                    self.interrupted(path,spec)
                    twin = self.root/f"legacy{count}-{n}"/path.name
                    shutil.copytree(path.parent,twin.parent)
                    with closing(sqlite3.connect(twin)) as db:
                        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                        tables = db.execute("SELECT name FROM sqlite_schema WHERE type='table'").fetchall()
                        committed = spec.startswith("fsync:") and int(spec.split("=")[-1])>=5
                        self.assertEqual(tables,[(t,) for t in TABLES[:3 if committed else count]])
                    self.run_owner(path)
                    self.assertEqual(len(self.oracle(path)["deployments"]),count)

    def test_torn(self):
        for count in (0,1):
            path = self.child(f"original{count}")
            if count:
                self.stock_prefix(path,count,"delete").close()
            self.interrupted(path,"fsync:signal=SIGKILL:when=4")
            journal = Path(str(path)+"-journal")
            self.assertTrue(journal.exists())
            image = raw(path)
            for size in ([1,99,512,4095,4097,32767] if count==0 else [12288,12299,16385,32767]):
                with self.subTest(size=size):
                    cut = self.child("torn"+str(size)+"-"+str(count))
                    cut.write_bytes(image[:size])
                    Path(str(cut)+"-journal").write_bytes(raw(journal))
                    self.run_owner(cut)
                    self.assertEqual(len(self.oracle(cut)["deployments"]),count)
            damaged = bytearray(raw(journal))
            damaged[-1] ^= 1
            journal.write_bytes(damaged)
            self.run_owner(path,rc=3)
            self.assertEqual((raw(path),raw(journal)),(image,damaged))

    def cold_stock(self,path,count):
        twin = path.parent/"stock.db"
        twin.write_bytes(raw(path))
        Path(str(twin)+"-wal").write_bytes(raw(Path(str(path)+"-wal")))
        with closing(sqlite3.connect(twin)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
            tables = db.execute("SELECT name FROM sqlite_schema WHERE type='table'").fetchall()
            self.assertEqual(tables,[(t,) for t in TABLES[:count]])

    def test_wal_cuts(self):
        for count in (0,1):
            seed = self.child(f"wal{count}")
            with closing(self.stock_prefix(seed,count,"wal")) as db:
                base = raw(seed)
                wal = Path(str(seed)+"-wal")
                start = len(raw(wal))
                self.run_owner(seed)
                log = raw(wal)
                self.assertGreater(len(log),start)
            for size in [start+1,start+24,start+4096,len(log)-1,len(log)]:
                with self.subTest(size=size,count=count):
                    cut = self.child(f"tail{count}-{size}")
                    cut.write_bytes(base)
                    Path(str(cut)+"-wal").write_bytes(log[:size])
                    self.cold_stock(cut,3 if size==len(log) else count)
                    self.run_owner(cut)
                    self.assertEqual(self.run_owner(cut,"checkpoint"),b"0\n")
                    self.assertEqual(len(self.oracle(cut)["deployments"]),count)

    def test_stock_start(self):
        # The first stock opener still owns an uncommitted deployment table.
        # Observe a real lock conflict before committing its transaction.
        for mode in ("delete","wal"):
            path = self.child(mode)
            trace = self.root/"trace"
            with closing(sqlite3.connect(path,isolation_level=None)) as db:
                db.execute("PRAGMA journal_mode="+mode)
                db.execute("BEGIN IMMEDIATE")
                db.execute(DDL[0])
                db.execute("INSERT INTO deployments VALUES('stock','a','one','{}','[]','[]',NULL,1,0,NULL)")
                cmd = ["strace","-qq","-o",trace,"-e","trace=fcntl",*arguments(path,"start-save","goose")]
                with subprocess.Popen(cmd,cwd=path.parent,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
                    try:
                        target = "l_start=120, l_len=2" if mode=="wal" else "l_start=1073741824, l_len=512"
                        deadline = time.monotonic()+5
                        while time.monotonic()<deadline and p.poll() is None:
                            if trace.exists() and any(target in line and "EAGAIN" in line
                                    for line in trace.read_text().splitlines()):
                                break
                            time.sleep(.002)
                        else:
                            self.fail(f"missing {mode} contention {p.poll()}")
                        db.commit()
                        self.assertEqual(p.communicate(timeout=8),(b"1\n",b""))
                        self.assertEqual(p.returncode,0)
                    finally:
                        db.rollback()
                        if p.poll() is None:
                            p.kill()
                self.assertEqual([r[1] for r in self.oracle(path)["deployments"]],["stock","goose"])

    def test_first_generation(self):
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(db.execute("PRAGMA journal_mode=WAL").fetchone(),("wal",))
        base = raw(self.path)
        self.run_owner(self.path)
        log = raw(Path(str(self.path)+"-wal"))
        self.assertEqual(len(log),32+8*4120)
        for size in (1,15,31,32,33,56,4151,4152,len(log)-1,len(log)):
            with self.subTest(size=size):
                path = self.child(str(size))
                path.write_bytes(base)
                Path(str(path)+"-wal").write_bytes(log[:size])
                self.cold_stock(path,3 if size==len(log) else 0)
                self.run_owner(path)
                self.assertEqual(self.run_owner(path,"checkpoint"),b"0\n")
                self.assertEqual(self.oracle(path)["deployments"],[])
        # Unrecognized physical tails require investigation. Don't trim a
        # partial frame whose bytes disagree with the planned catalog.
        path = self.child("corrupt")
        path.write_bytes(base)
        wal = Path(str(path)+"-wal")
        wrong = bytearray(log[:-1])
        wrong[83] ^= 1
        wal.write_bytes(wrong)
        self.run_owner(path,rc=3)
        self.assertEqual((raw(path),raw(wal)),(base,wrong))

    def test_resize(self):
        # Start from a one-page WAL database, then commit the missing
        # seven pages and data without a checkpoint. Simulate the pager's
        # ascending body writes before the final page-one update.
        with closing(sqlite3.connect(self.path)) as db:
            db.execute("PRAGMA journal_mode=WAL")
        base = raw(self.path)
        self.assertEqual(self.run_owner(self.path,"start-save","fresh"),b"1\n")
        log = raw(Path(str(self.path)+"-wal"))
        self.assertEqual(self.run_owner(self.path,"checkpoint"),b"0\n")
        final = raw(self.path)
        self.assertEqual((len(base),len(final)),(4096,32768))
        for size in (4097,8191,8192,16391,28672,32767,32768):
            with self.subTest(size=size):
                path = self.child(f"resize{size}")
                path.write_bytes(base+final[4096:size])
                Path(str(path)+"-wal").write_bytes(log)
                self.cold_stock(path,3)
                self.run_owner(path)
                self.assertEqual(self.run_owner(path,"checkpoint"),b"0\n")
                self.assertEqual(raw(path),final)
                self.assertEqual(self.oracle(path)["active_deployments"][0][2],"fresh")

    def test_control_tail(self):
        self.run_owner(self.path)
        self.assertEqual(self.run_owner(self.path,"checkpoint"),b"0\n")
        wal = Path(str(self.path)+"-wal")
        for prior in (0,1):
            if prior:
                self.assertEqual(self.run_owner(self.path,"save","one"),b"1\n")
            base,prefix = raw(self.path),raw(wal)
            p = subprocess.run(arguments(self.path,"save","two","fixture","x"*5610),
                               cwd=self.root,capture_output=True,timeout=10)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b"1\n",b""))
            full = raw(wal)
            start = max(32,len(prefix))
            frames = 6-prior
            self.assertEqual(len(full),start+frames*4120)
            offsets = [1,3,4,8,13,24,108,4120,2*4120+24,(frames-1)*4120,frames*4120-1]
            if not prior:
                offsets.extend([-31,-10,-1,0])
            for offset in offsets:
                with self.subTest(prior=prior,offset=offset):
                    path = self.child(f"tail-{prior}-{offset}")
                    path.write_bytes(base)
                    side = Path(str(path)+"-wal")
                    side.write_bytes(full[:start+offset])
                    self.cold_stock(path,3)
                    # Generic readers never trim. First-owner provisioning
                    # can resume this valid unfinished transaction.
                    self.run_owner(path,"settings")
                    self.assertEqual(raw(side),full[:start+offset])
                    self.run_owner(path)
                    self.assertEqual((raw(path),raw(side)),(base,prefix))
                    self.assertEqual(self.run_owner(path,"save","retry"),b"1\n")
                    self.assertEqual(self.run_owner(path,"checkpoint"),b"0\n")
                    self.assertEqual([row[1] for row in self.oracle(path)["deployments"]],
                                     (["one"] if prior else [])+["retry"])
            for syscall in ("ftruncate","fsync"):
                for inject in ("signal=SIGKILL","error=EIO"):
                    with self.subTest(prior=prior,syscall=syscall,inject=inject):
                        path = self.child(f"{prior}-{syscall}-{inject}")
                        path.write_bytes(base)
                        side = Path(str(path)+"-wal")
                        tail = full[:start+3*4120]
                        side.write_bytes(tail)
                        self.interrupted(path,syscall+":"+inject+":when=1")
                        self.assertIn(raw(side),(prefix,tail))
                        self.cold_stock(path,3)
                        self.run_owner(path)
                        self.assertEqual((raw(path),raw(side)),(base,prefix))
            for i,where in enumerate((22,100,4120+8,2*4120+8,2*4120+3,2*4120+7)):
                with self.subTest(prior=prior,damage=where):
                    path = self.child(f"damage-{prior}-{i}")
                    path.write_bytes(base)
                    side = Path(str(path)+"-wal")
                    damage = bytearray(full[:start+2*4120+24])
                    damage[start+where] ^= 1
                    side.write_bytes(damage)
                    self.run_owner(path,rc=3)
                    self.assertEqual((raw(path),raw(side)),(base,damage))
            # Reset our private source for the second generation.
            wal.write_bytes(prefix)
