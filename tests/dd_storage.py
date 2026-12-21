"""Stock DD schema and routing differentials through the direct memory64 owner."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import threading
import unittest

from dd_oracle import ROOT, STRACE, route
from dd_sql import CMD

if not __debug__:
    raise RuntimeError("Storage oracle requires assertions")

CACHE = (ROOT/"out/dd-cache.sql").read_text().splitlines()
SHARD = (ROOT/"out/dd-state_shard.sql").read_text().splitlines()


def index(key):
    return route(b"worker",b"binding",key.encode())


def shard(data,key):
    return data/"state"/f"shard-{index(key):02d}.db"


def run(data,op,*keys,rc=0,trace=()):
    p = subprocess.run([*trace,*CMD,"disposable-storage",op,*keys],cwd=data,
                       env={},capture_output=True,timeout=20)
    if p.returncode!=rc or p.stderr:
        raise AssertionError((op,keys,p.returncode,p.stdout,p.stderr))
    return p.stdout


def schema(db):
    return db.execute("SELECT rowid,* FROM sqlite_schema ORDER BY rowid").fetchall()


def verify(path,ddl):
    if not path.is_file():
        raise AssertionError(path)
    with closing(sqlite3.connect(path)) as db, closing(sqlite3.connect(":memory:")) as ref:
        ref.executescript("".join(ddl))
        assert schema(db)==schema(ref),path
        assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
        assert db.execute("PRAGMA journal_mode").fetchone()==("wal",)
        return {name:db.execute(f"SELECT rowid,* FROM {name} ORDER BY rowid").fetchall()
                for _,kind,name,*_ in schema(ref) if kind=="table"}


class TestStorage(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.assertEqual((len(CACHE),len(SHARD)),(1,7))

    def folder(self,name):
        data = self.root/name
        data.mkdir()
        return data

    def test_attach(self):
        data = self.root
        path = shard(data,"x")
        name = str(path.relative_to(data))
        run(data,"attach",name,rc=7)
        self.assertFalse(path.parent.exists())
        run(data,"put","x")
        self.assertEqual(run(data,"attach",name),b"1\n")
        for bad in ("state/shard-32.db","state/../"+path.name,"state/shard-0a.db"):
            run(data,"attach",bad,rc=7)
        other = self.folder("other")
        (other/"state").symlink_to(path.parent,target_is_directory=True)
        run(other,"attach",name,rc=7)
        alias = path.parent/("shard-31.db" if index("x")!=31 else "shard-00.db")
        run(data,"attach",str(alias.relative_to(data)),rc=7)
        self.assertFalse(alias.exists())
        shutil.copyfile(path,alias)
        run(data,"attach",str(alias.relative_to(data)),rc=7)
        alias.unlink()
        original = path.with_name("actual.db")
        path.rename(original)
        path.symlink_to(original)
        run(data,"attach",name,rc=7)
        path.unlink()
        original.rename(path)
        alias.symlink_to(path)
        run(data,"attach",str(alias.relative_to(data)),rc=7)
        self.assertEqual(verify(path,SHARD)["state_floor"],[(1,1,1)])

    def test_routes(self):
        data = self.root
        self.assertEqual(run(data,"init"),b"")
        self.assertFalse((data/"state").exists())
        self.assertEqual(verify(data/"cache.db",CACHE),{"cache_entries":[]})
        keys = {}
        for n in range(1024):
            key = f"k-{n}-λ"
            keys.setdefault(index(key),key)
        self.assertEqual(set(keys),set(range(32)))
        batch = [keys[i] for i in range(32)]
        self.assertEqual(list(map(int,run(data,"put",*batch).split())),
                         [v for i in range(32) for v in (i,0,1)])
        info = run(data,"checkpoint",*batch).splitlines()
        self.assertEqual(json.loads(info[-1]),dict(ok=True,checkpoint=dict(state_shards=32,cache=True,control=True)))
        self.assertEqual(list(map(int,info[:-1])),[v for i in range(32) for v in (i,1)])
        self.assertEqual(len(list((data/"state").glob("*.db"))),32)
        for key in batch:
            rows = verify(shard(data,key),SHARD)
            self.assertEqual(rows["worker_kv"],[(1,"worker","binding",key,key.encode(),"text",0,1)])
            self.assertEqual(rows["state_floor"],[(1,1,1)])

    def test_prefixes(self):
        for mode in ("delete","wal","live"):
            for count in range(8):
                with self.subTest(mode=mode,count=count):
                    data = self.folder(mode+str(count))
                    path = shard(data,"x")
                    path.parent.mkdir()
                    with closing(sqlite3.connect(path,isolation_level=None)) as db:
                        if mode!="delete":
                            db.execute("PRAGMA journal_mode=WAL")
                        db.executescript("PRAGMA user_version=73;PRAGMA application_id=99;"+"".join(SHARD[:count]))
                        if count>=2:
                            db.execute("UPDATE state_floor SET version=51")
                        if count>=3:
                            db.execute("INSERT INTO worker_kv VALUES('w','b','k',x'ff','bytes',0,4)")
                        if mode!="live":
                            db.close()
                        expect = [index("x"),51 if count>=2 else 0]
                        self.assertEqual(list(map(int,run(data,"init","x").split())),expect)
                        run(data,"checkpoint","x")
                    rows = verify(path,SHARD)
                    self.assertEqual(rows["state_floor"],[(1,1,expect[1])])
                    if count>=3:
                        self.assertEqual(rows["worker_kv"],[(1,"w","b","k",b"\xff","bytes",0,4)])
                    with closing(sqlite3.connect(path)) as db:
                        for pragma,n in (("user_version",73),("application_id",99),("schema_version",6)):
                            self.assertEqual(db.execute("PRAGMA "+pragma).fetchone(),(n,))

    def test_memory_tail(self):
        from wal_append import checksum, raw, STEP

        # Use stock page images and remove the last commit word to model
        # DD's write order, where page one carries the commit separately.
        source = shard(self.root,"x")
        source.parent.mkdir()
        with closing(sqlite3.connect(source)) as db:
            db.executescript("PRAGMA journal_mode=WAL;"+"".join(SHARD))
            db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
            base = raw(source)
            db.executescript("""BEGIN;
                UPDATE state_floor SET version=1;
                INSERT INTO memory_state VALUES ('w','b','e','i',x'01','bytes',0,1);
                INSERT INTO memory_meta VALUES ('w','b','e',1,1);
                INSERT INTO memory_commands VALUES ('w','b','e','once',x'02',1);
                COMMIT;""")
            log = bytearray(raw(source.with_suffix(".db-wal")))
        self.assertEqual([int.from_bytes(log[i:i+4],"big") for i in range(32,len(log),STEP)],
                         [2,5,6,7,8,9,10])
        log[-STEP+4:-STEP+8] = bytes(4)
        log = checksum(log)

        def copy(name,tail):
            data = self.folder(name)
            path = shard(data,"x")
            path.parent.mkdir()
            path.write_bytes(base)
            path.with_suffix(".db-wal").write_bytes(tail)
            return data,path

        for size in (32+STEP+4,32+2*STEP,32+4*STEP+21,len(log)-1,len(log)):
            with self.subTest(size=size):
                data,path = copy(str(size),log[:size])
                self.assertEqual(list(map(int,run(data,"put","x").split())),[index("x"),0,1])
                rows = verify(path,SHARD)
                for table in ("memory_state","memory_meta","memory_commands"):
                    self.assertEqual(rows[table],[])
        for fault in ("checksum","mixed"):
            bad = bytearray(log)
            if fault=="mixed":
                bad[32+2*STEP+3] = 3
                bad = checksum(bad)
            else:
                bad[-1] ^= 1
            data,path = copy(fault,bad)
            run(data,"init","x",rc=4)
            self.assertEqual(path.with_suffix(".db-wal").read_bytes(),bad)

    def test_maxima(self):
        path = shard(self.root,"x")
        path.parent.mkdir()
        with closing(sqlite3.connect(path,isolation_level=None)) as db:
            db.executescript("".join(SHARD))
            db.execute("INSERT INTO worker_kv VALUES('w','b','k',x'00','bytes',1,12)")
            db.execute("INSERT INTO memory_state VALUES('w','b','e','i',x'ff','bytes',0,44)")
            db.execute("INSERT INTO memory_meta VALUES('w','b','e',57,0)")
        self.assertEqual(list(map(int,run(self.root,"put","x").split())),[index("x"),57,58])
        rows = verify(path,SHARD)
        self.assertEqual(rows["state_floor"],[(1,1,58)])
        self.assertEqual(rows["memory_meta"],[(1,"w","b","e",57,0)])
        self.assertEqual(rows["worker_kv"][-1][-1],58)

    def test_reject(self):
        data = self.folder("bad")
        for name in ("state/shard-32.db","state/shard-0.db","state/../cache.db","state/shard-00.db-wal","../control.db"):
            run(data,"reject",name)
        self.assertFalse((data/"state").exists())
        outside = self.folder("outside")
        (data/"state").symlink_to(outside,target_is_directory=True)
        run(data,"init","x",rc=4)
        self.assertEqual(list(outside.iterdir()),[])
        for i,sql in enumerate(("CREATE TABLE junk(a);",SHARD[0]+"INSERT INTO state_floor VALUES(2,1);",
                                SHARD[0]+SHARD[1]+SHARD[3],CACHE[0])):
            data = self.folder(str(i))
            path = shard(data,"x")
            path.parent.mkdir()
            with closing(sqlite3.connect(path)) as db:
                db.executescript(sql)
            before = path.read_bytes()
            run(data,"init","x",rc=4)
            self.assertEqual(path.read_bytes(),before)
        data = self.folder("partial")
        cache = data/"cache.db"
        cache.write_bytes(b"SQLite format 3\0"+bytes(3100))
        run(data,"init",rc=3)
        self.assertEqual(cache.stat().st_size,3116)

    def test_race(self):
        for trial in range(3):
            data = self.folder(str(trial))
            keys = [str(i) for i in range(1000) if index(str(i))==trial][:6]
            barrier = threading.Barrier(6)
            def first(key):
                barrier.wait(timeout=10)
                return run(data,"put",key)
            with ThreadPoolExecutor(6) as pool:
                out = list(pool.map(first,keys))
            self.assertEqual(sorted(int(r.split()[-1]) for r in out),list(range(1,7)))
            rows = verify(shard(data,keys[0]),SHARD)
            self.assertEqual(sorted(row[3] for row in rows["worker_kv"]),sorted(keys))
            self.assertEqual(rows["state_floor"],[(1,1,6)])
            verify(data/"cache.db",CACHE)

    def cut(self,data,spec,*keys):
        trace = self.root/"trace"
        args = [STRACE,"-qq","-o",trace,"-e","trace=fsync,pwrite64,unlinkat","-e","inject="+spec]
        rc = -9 if "SIGKILL" in spec else (4 if keys else 3)
        run(data,"init",*keys,rc=rc,trace=args)
        self.assertIn("SIGKILL" if rc==-9 else "INJECTED",trace.read_text())

    def test_creation(self):
        for kind in ("cache","shard","seed"):
            keys = [] if kind=="cache" else ["x"]
            template = self.folder("base"+kind)
            run(template,"init")
            if not keys:
                with closing(sqlite3.connect(template/"cache.db")) as db:
                    db.execute("SELECT * FROM cache_entries")
                (template/"cache.db").unlink()
            if kind=="seed":
                seed = shard(template,"x")
                seed.parent.mkdir()
                with closing(sqlite3.connect(seed)) as db:
                    db.execute(SHARD[0])
            count = 5 if not keys else 14
            cuts = [f"pwrite64:signal=SIGKILL:when={n}" for n in range(1,count+1)]
            cuts += ["pwrite64:error=ENOSPC:when=4","fsync:error=EIO:when=4","unlinkat:signal=SIGKILL:when=1"]
            for n,spec in enumerate(cuts):
                with self.subTest(kind=kind,spec=spec):
                    data = shutil.copytree(template,self.root/(kind+str(n)))
                    self.cut(data,spec,*keys)
                    path = shard(data,"x") if keys else data/"cache.db"
                    twin = shutil.copytree(data,self.root/("stock"+kind+str(n)))
                    with closing(sqlite3.connect(twin/path.relative_to(data))) as db:
                        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                        self.assertIn(len(schema(db)),(1,11) if kind=="seed" else (0,11 if keys else 2))
                    run(data,"init",*keys)
                    verify(path,SHARD if keys else CACHE)

    def test_migration_wal(self):
        for kind in ("cache","shard"):
            keys = [] if kind=="cache" else ["x"]
            template = self.folder("base"+kind)
            run(template,"init")
            path = shard(template,"x") if keys else template/"cache.db"
            if keys:
                path.parent.mkdir()
            with closing(sqlite3.connect(path,isolation_level=None)) as db:
                if not keys:
                    db.execute("DROP TABLE cache_entries")
                    db.execute("VACUUM")
                db.execute("PRAGMA journal_mode=WAL")
                if keys:
                    db.execute(SHARD[0])
            for n in (1,2,3,4,5):
                with self.subTest(kind=kind,cut=n):
                    data = shutil.copytree(template,self.root/(kind+str(n)))
                    self.cut(data,f"pwrite64:signal=SIGKILL:when={n}",*keys)
                    run(data,"checkpoint",*keys)
                    verify(data/path.relative_to(template),SHARD if keys else CACHE)

    def test_rebuild(self):
        run(self.root,"put","x")
        path = shard(self.root,"x")
        before = verify(path,SHARD)
        cache = self.root/"cache.db"
        with closing(sqlite3.connect(cache,isolation_level=None)) as db:
            db.execute("INSERT INTO cache_entries VALUES ('ns','k',203,'{}',x'ff','',NULL,7)")
        run(self.root,"checkpoint","x")
        self.assertEqual(verify(cache,CACHE)["cache_entries"],[(1,"ns","k",203,"{}",b"\xff","",None,7)])
        cache.rename(self.root/"old.db")
        run(self.root,"init","x")
        self.assertEqual(verify(cache,CACHE),{"cache_entries":[]})
        self.assertEqual(verify(path,SHARD),before)

    def test_resize(self):
        for kind,ddl in (("cache",CACHE),("shard",SHARD)):
            seed = self.folder(kind)
            keys = ["x"] if kind=="shard" else []
            path = shard(seed,"x") if keys else seed/"cache.db"
            path.parent.mkdir(exist_ok=True)
            with closing(sqlite3.connect(path)) as db:
                db.execute("PRAGMA journal_mode=WAL")
            base = path.read_bytes()
            run(seed,"init",*keys)
            log = Path(str(path)+"-wal").read_bytes()
            run(seed,"checkpoint",*keys)
            final = path.read_bytes()
            self.assertEqual((len(base),len(final)),(4096,4096*(12 if keys else 3)))
            for n in (4097,8192,len(final)-1,len(final)):
                with self.subTest(kind=kind,size=n):
                    data = self.folder(kind+str(n))
                    dest = data/path.relative_to(seed)
                    dest.parent.mkdir(exist_ok=True)
                    dest.write_bytes(base+final[4096:n])
                    Path(str(dest)+"-wal").write_bytes(log)
                    twin = shutil.copytree(data,self.root/("stock"+kind+str(n)))
                    expected = verify(twin/dest.relative_to(data),ddl)
                    run(data,"checkpoint",*keys)
                    self.assertEqual(dest.read_bytes(),final)
                    self.assertEqual(verify(dest,ddl),expected)
