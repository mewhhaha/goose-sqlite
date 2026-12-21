"""DD cache bridge, prepared statements and persistent WAL against stock SQLite."""
import base64
from contextlib import closing, contextmanager
import json
from pathlib import Path
import random
from freelist import audit
import select
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import time
import unittest

from dd_oracle import STRACE, result
from dd_sql import CMD
from dd_storage import CACHE, run


READ = "SELECT status,headers_json,body,vary,expires_at_ms FROM cache_entries WHERE namespace=? AND cache_key=?"
KEY = ("ns","k")
FUTURE = 4102444800000


def payload(body,**kw):
    return json.dumps(dict(body_b64=base64.b64encode(body).decode(),**kw),separators=(",",":"))


class TestCache(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.data = Path(tmp.name)
        self.path = self.data/"cache.db"
        self.log = self.data/"cache.db-wal"
        run(self.data,"init")
        self.db = self.connect()
        self.db.execute("PRAGMA wal_autocheckpoint=0")

    def connect(self):
        db = sqlite3.connect(self.path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        return db

    def stock(self,body,expiry=None):
        self.db.execute("INSERT INTO cache_entries VALUES (?,?,202,'{}',?,'',?,10) "
                        "ON CONFLICT(namespace,cache_key) DO UPDATE SET body=excluded.body,"
                        "expires_at_ms=excluded.expires_at_ms",(*KEY,body,expiry))

    def cache(self,op,*args,key=KEY):
        return run(self.data,"cache",op,*key,*args)

    def compare(self,key=KEY):
        rows = self.db.execute(READ,key).fetchall()
        self.assertEqual(self.cache("raw",key=key),result(rows,5))
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        return rows

    @contextmanager
    def paused(self,op,*args):
        with subprocess.Popen([*CMD,"disposable-storage","cache",op,*KEY,*args],env={},cwd=self.data,
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                self.ready(p)
                yield p
            finally:
                if p.poll() is None:
                    p.kill()
                    p.wait()

    def ready(self,p):
        self.assertTrue(select.select([p.stderr],[],[],5)[0])
        self.assertEqual(p.stderr.readline(),b"ready\n")

    def resume(self,p,expected=b""):
        self.assertEqual(p.communicate(b"go\n",timeout=5),(expected,b""))
        self.assertEqual(p.returncode,0)

    def test_bridge(self):
        self.assertEqual(self.cache("get"),b"null")
        headers = dict(pairs=[["custom","λ"],["custom","two"]],__req_vary={"accept":"x"})
        for body in (b"first",b"\x00\xffa\x00",b""):
            data = payload(body,status=201,headers=headers,vary="accept")
            start = time.time_ns()//1000000
            self.assertEqual(self.cache("put",data),b"1\n")
            stamp, = self.db.execute("SELECT updated_at_ms FROM cache_entries WHERE rowid=1").fetchone()
            self.assertTrue(start<=stamp<=time.time_ns()//1000000)
            self.assertEqual(json.loads(self.cache("get")),json.loads(data))
            row, = self.compare()
            self.assertEqual((row[0],json.loads(row[1]),*row[2:]),(201,headers,body,"accept",None))
        other = ("λ","k")
        self.assertEqual(self.cache("put",payload(b"other"),key=other),b"1\n")
        self.assertEqual(self.cache("delete"),b"1\n")
        before = self.log.read_bytes()
        self.assertEqual(self.cache("delete"),b"0\n")
        self.assertEqual(self.log.read_bytes(),before)
        self.assertEqual(self.compare(),[])
        self.assertEqual(self.compare(other)[0][2],b"other")

    def test_expiry(self):
        for expiry in (None,FUTURE,1,0):
            self.stock(b"stock",expiry)
            self.assertEqual(self.compare()[0][4],expiry)
            got = json.loads(self.cache("get"))
            expired = expiry is not None and expiry<=time.time_ns()//1000000
            self.assertEqual(got is None,expired)
            self.assertEqual(len(self.compare()),int(not expired))
        for expiry in (-1,0,FUTURE,1):
            self.assertEqual(self.cache("put",payload(b"test",expires_at_ms=expiry)),b"1\n")
            self.assertEqual(self.compare()[0][4],expiry if expiry>0 else None)
            self.assertEqual(self.cache("get")==b"null",expiry==1)
            self.assertEqual(len(self.compare()),int(expiry!=1))

    def test_race(self):
        # DD issues a separate unconditional DELETE. Also exercise a proposed
        # guarded cleanup, explicitly separate from the pinned caller.
        with closing(sqlite3.connect(":memory:")) as twin:
            twin.execute("CREATE TABLE t(namespace,cache_key,expires_at_ms)")
            for mode in ("race","guard"):
                for expiry in (None,FUTURE,1):
                    twin.execute("DELETE FROM t")
                    twin.execute("INSERT INTO t VALUES('ns','k',1)")
                    self.stock(b"old",1)
                    with self.paused(mode) as p:
                        self.stock(b"new",expiry)
                        refreshed = self.log.read_bytes()
                        twin.execute("UPDATE t SET expires_at_ms=?",(expiry,))
                        sql = "DELETE FROM t WHERE namespace=? AND cache_key=?"
                        guard = mode=="guard"
                        twin.execute(sql+(" AND expires_at_ms<=?" if guard else ""),
                                     (*KEY,time.time_ns()//1000000) if guard else KEY)
                        self.resume(p,b"0\n")
                    rows = self.compare()
                    self.assertEqual([r[4] for r in rows],
                                     [r[0] for r in twin.execute("SELECT expires_at_ms FROM t")])
                    if guard and expiry!=1:
                        self.assertEqual(rows[0][2],b"new")
                        self.assertEqual(self.log.read_bytes(),refreshed)
                    else:
                        self.assertEqual(rows,[])
                        self.assertNotEqual(self.log.read_bytes(),refreshed)

    def test_revision(self):
        self.stock(b"one")
        ref = self.connect()
        def version():
            return ref.execute("PRAGMA data_version").fetchone()[0]
        base = version()
        with self.paused("watch") as p:
            self.assertEqual((p.stdout.readline(),p.stdout.readline()),(b"2\n",b"one\n"))
            self.db.execute("BEGIN IMMEDIATE")
            self.stock(b"rollback")
            p.stdin.write(b"go\n")
            p.stdin.flush()
            self.ready(p)
            self.assertEqual(version(),base)
            self.assertEqual((p.stdout.readline(),p.stdout.readline()),(b"2\n",b"one\n"))
            self.db.execute("ROLLBACK")
            self.stock(b"two")
            self.assertEqual(version(),base+1)
            self.resume(p,b"3\ntwo\n")

    def test_overlap(self):
        body = bytes(range(256))*48
        for key,value in (("k",b"first"),("middle",b"abc"*103),("last",body)):
            self.db.execute("INSERT INTO cache_entries VALUES('ns',?,200,'{}',?,'',NULL,1)",(key,value))
        self.assertEqual(self.cache("overlap"),body)

    def test_readers(self):
        self.stock(b"one")
        ref = self.connect()
        ref.execute("BEGIN")
        self.assertEqual(ref.execute(READ,KEY).fetchone()[2],b"one")
        with self.paused("pin") as p:
            self.assertEqual(self.cache("put",payload(b"second")),b"1\n")
            self.assertEqual(ref.execute(READ,KEY).fetchone()[2],b"one")
            ref.execute("COMMIT")
            self.assertEqual(self.compare()[0][2],b"second")
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0],1)
            self.resume(p,b"one")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.cache("delete"),b"1\n")
        self.assertEqual(self.compare(),[])

    def test_cancel(self):
        self.stock(b"intact")
        before = self.log.read_bytes()
        for op in ("cancel","abandon"):
            with self.paused(op) as p:
                self.resume(p)
        self.cache("malformed")
        self.assertEqual(self.log.read_bytes(),before)
        self.assertEqual(self.compare()[0][2],b"intact")

    def test_reuse(self):
        old = bytes(range(256))*48
        self.stock(old)
        self.assertEqual(audit(self,self.db),(6,set()))
        ref = self.connect()
        ref.execute("BEGIN")
        self.assertEqual(ref.execute(READ,KEY).fetchone()[2],old)
        with self.paused("pin") as reader:
            self.assertEqual(self.cache("delete"),b"1\n")
            self.assertEqual(audit(self,self.db),(6,{4,5,6}))
            body = old[::-1]
            self.assertEqual(self.cache("put",payload(body)),b"1\n")
            self.assertEqual(self.compare()[0][2],body)
            self.assertEqual(audit(self,self.db),(6,set()))
            self.assertEqual(ref.execute(READ,KEY).fetchone()[2],old)
            ref.rollback()
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0],1)
            self.resume(reader,old)
        self.assertTrue(json.loads(run(self.data,"checkpoint"))["checkpoint"]["cache"])
        self.assertEqual((self.path.stat().st_size,self.log.stat().st_size),(6*4096,0))
        self.assertEqual(self.compare()[0][2],body)
        # Stock expiry followed by DD's live cleanup, then stock reuse.
        self.stock(old,1)
        self.assertEqual(self.cache("get"),b"null")
        self.assertEqual(audit(self,self.db),(6,{4,5,6}))
        self.stock(body)
        self.assertEqual(self.compare()[0][2],body)
        self.assertEqual(audit(self,self.db),(6,set()))

    def test_evictions(self):
        # Force a root split. Alternate stock and DD, shrink to an empty
        # table, then fill it again without increasing the high water mark.
        expected = {}
        keys = [("ns",str(i)) for i in range(6)]
        for cycle in range(4):
            for i,key in enumerate(keys):
                body = bytes([i+cycle])*5610
                if cycle==0 and i<4:
                    self.db.execute("INSERT INTO cache_entries VALUES(?,?,200,'{}',?,'',NULL,10)",(*key,body))
                else:
                    self.assertEqual(self.cache("put",payload(body),key=key),b"1\n")
                expected[key] = body
                self.assertEqual(self.compare(key)[0][2],body)
                audit(self,self.db)
            self.assertEqual(self.db.execute("SELECT pagetype FROM dbstat WHERE pageno=2").fetchone(),("internal",))
            pages,free = audit(self,self.db)
            if cycle==0:
                peak = pages
            self.assertEqual(pages,peak)
            for i in (1,4,0,3,5,2):
                key = keys[i]
                if i==1:
                    self.db.execute("DELETE FROM cache_entries WHERE namespace=? AND cache_key=?",key)
                else:
                    self.assertEqual(self.cache("delete",key=key),b"1\n")
                del expected[key]
                rows = self.db.execute("SELECT namespace,cache_key,body FROM cache_entries").fetchall()
                self.assertEqual({(ns,k):v for ns,k,v in rows},expected)
                self.assertEqual(audit(self,self.db)[0],peak)
            self.assertEqual(audit(self,self.db),(peak,set(range(4,peak+1))))
            self.assertTrue(json.loads(run(self.data,"checkpoint"))["checkpoint"]["cache"])
            self.assertEqual(self.path.stat().st_size,peak*4096)
            self.assertEqual(self.log.stat().st_size,0)

    def test_capacity(self):
        self.capacity(151,3,1)

    def test_deep(self):
        self.capacity(228,1,3)

    def capacity(self,width,repeats,branches):
        keys = [("ns",f"{i:04d}/"+"p"*width) for i in range(360)]
        rng = random.Random(7890)
        rng.shuffle(keys)
        self.db.execute("BEGIN")
        self.db.executemany("INSERT INTO cache_entries VALUES(?,?,200,'{}',?,'',NULL,1)",
                            [(*key,key[1].encode()*repeats) for key in keys])
        self.db.commit()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        pages,_ = audit(self,self.db)
        self.assertGreater(pages,64)
        self.assertLessEqual(pages,128)
        nodes = self.db.execute("SELECT name,count(*) FROM dbstat WHERE pagetype='internal' GROUP BY name").fetchall()
        self.assertEqual(dict(nodes),{"cache_entries":1,"sqlite_autoindex_cache_entries_1":branches})
        old = self.db.execute("SELECT rowid,namespace,cache_key,body FROM cache_entries ORDER BY rowid").fetchall()
        ref = self.connect()
        ref.execute("BEGIN")
        ref.execute("SELECT count(*) FROM cache_entries").fetchone()
        for key in keys[::89]:
            self.assertEqual(self.compare(key)[0][2],key[1].encode()*repeats)
            self.assertEqual(self.cache("delete",key=key),b"1\n")
        for key in keys[::89]:
            self.assertEqual(self.cache("put",payload(b"replaced"),key=key),b"1\n")
        self.assertEqual(ref.execute("SELECT rowid,namespace,cache_key,body FROM cache_entries ORDER BY rowid").fetchall(),old)
        ref.rollback()
        if branches>1:
            self.assertGreater(self.db.execute("SELECT count(*) FROM dbstat WHERE name='sqlite_autoindex_cache_entries_1' AND pagetype='internal'").fetchone()[0],1)
        self.assertTrue(json.loads(run(self.data,"checkpoint"))["checkpoint"]["cache"])
        self.assertEqual(self.log.stat().st_size,0)
        self.assertEqual(audit(self,self.db)[0],pages)
        self.db.close()
        run(self.data,"init")
        self.db = self.connect()
        self.assertEqual(self.db.execute("SELECT count(*) FROM cache_entries").fetchone(),(len(keys),))
        self.assertEqual(dict(self.db.execute("SELECT cache_key,body FROM cache_entries")),
                         {k:b"replaced" if (ns,k) in keys[::89] else k.encode()*repeats for ns,k in keys})
        audit(self,self.db)

    def test_index(self):
        self.index_cycle(48,390,30)

    def test_collapse(self):
        self.index_cycle(32,810,24)

    def index_cycle(self,count,width,seed_count):
        # Stock builds the original interior node with its own split policy.
        # Promotions are *entries*. Select the first by the left leaf's
        # cardinality, independently of the candidate partition algorithm.
        name = "sqlite_autoindex_cache_entries_1"
        inventory = "SELECT path,pageno,ncell FROM dbstat WHERE name=? ORDER BY path"
        rows = """SELECT rowid,namespace,cache_key,status,headers_json,body,vary,expires_at_ms
                  FROM cache_entries ORDER BY namespace,cache_key"""
        upsert = """INSERT INTO cache_entries VALUES(?,?,200,?,?,'',?,1700000000000)
                    ON CONFLICT(namespace,cache_key) DO UPDATE SET status=excluded.status,
                    headers_json=excluded.headers_json,body=excluded.body,vary=excluded.vary,
                    expires_at_ms=excluded.expires_at_ms"""
        remove = "DELETE FROM cache_entries WHERE namespace=? AND cache_key=?"
        twin = sqlite3.connect(":memory:",isolation_level=None)
        self.addCleanup(twin.close)
        twin.executescript("".join(CACHE))
        def check():
            expected = twin.execute(rows).fetchall()
            self.assertEqual(self.db.execute(rows).fetchall(),expected)
            pages,free = audit(self,self.db)
            nodes = self.db.execute(inventory,(name,)).fetchall()
            self.assertEqual(nodes[0][1],3)
            self.assertEqual(sum(n for _,_,n in nodes),len(expected))
            return pages,free,nodes
        def put(key,body,expiry=None,stock=False):
            params = (*key,'{"pairs":[],"__req_vary":{}}',body,expiry)
            if stock:
                self.db.execute(upsert,params)
            else:
                self.assertEqual(self.cache("put",payload(body,expires_at_ms=expiry or 0),key=key),b"1\n")
            twin.execute(upsert,params)
        def fetch(key):
            got = json.loads(self.cache("get",key=key))
            expected = twin.execute(READ,key).fetchone()
            if expected is None or expected[-1]==1:
                self.assertIsNone(got)
                twin.execute(remove,key)
            else:
                self.assertEqual(base64.b64decode(got["body_b64"]),expected[2])
        def index_bytes():
            image = self.db.serialize()
            return {n:image[(n-1)*4096:n*4096] for _,n,_ in self.db.execute(inventory,(name,))}
        rng = random.Random(5941)
        keys = [(["a","λ","ab"][i%3],f"{i:03d}/"+"k"*(width+i%59)) for i in range(count)]
        rng.shuffle(keys)
        put(KEY,b"old",stock=True)
        for key in keys[:seed_count]:
            put(key,b"stock",stock=True)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        put(KEY,b"old",stock=True)
        old = twin.execute(rows).fetchall()
        _,_,nodes = check()
        self.assertGreaterEqual(len(nodes),4)
        ref = self.connect()
        ref.execute("BEGIN")
        self.assertEqual(ref.execute(rows).fetchall(),old)
        with self.paused("pin") as reader:
            for key in keys[seed_count:]:
                put(key,b"fresh")
            peak,_,nodes = check()
            self.assertGreaterEqual(len(nodes),6)
            leftmost, = self.db.execute("""SELECT ncell FROM dbstat WHERE name=? AND pagetype='leaf'
                                           ORDER BY path LIMIT 1""",(name,)).fetchone()
            divider = twin.execute(rows).fetchall()[leftmost][1:3]
            before = index_bytes()
            put(divider,b"refresh",FUTURE)
            fetch(divider)
            self.assertEqual(index_bytes(),before)
            put(divider,b"expired",1)
            fetch(divider)
            self.assertEqual(self.compare(divider),[])
            self.assertEqual(self.cache("delete"),b"1\n")
            twin.execute(remove,KEY)
            remaining = len(nodes)
            for key in keys:
                if key==divider:
                    continue
                self.assertEqual(self.cache("delete",key=key),b"1\n")
                twin.execute(remove,key)
                pages,free,now = check()
                self.assertEqual(pages,peak)
                self.assertLessEqual(len(now),remaining)
                remaining = len(now)
            self.assertEqual((remaining,free),(1,set(range(4,peak+1))))
            put(KEY,b"new")
            for key in keys:
                put(key,b"again")
            self.assertEqual(check()[0],peak)
            for key in keys[::4]:
                fetch(key)
            self.assertEqual(ref.execute(rows).fetchall(),old)
            ref.rollback()
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0],1)
            self.resume(reader,b"old")
        self.assertTrue(json.loads(run(self.data,"checkpoint"))["checkpoint"]["cache"])
        self.assertEqual(self.log.stat().st_size,0)
        self.db.close()
        run(self.data,"init")
        self.db = self.connect()
        check()
        fetch(divider)
        self.db.execute(remove,divider)
        twin.execute(remove,divider)
        put(divider,b"restart")
        check()

    def test_bad_index(self):
        self.db.executemany("INSERT INTO cache_entries VALUES(?,?,200,'{}',x'01','',NULL,1)",
                            [("ns",str(i)+"x"*820) for i in range(8)])
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.db.close()
        image = self.path.read_bytes()
        root = 8192
        self.assertEqual(image[root],2)
        ptr = root+int.from_bytes(image[root+12:root+14],"big")
        for defect in ("root","sibling","table","divider"):
            with self.subTest(defect=defect):
                bad = bytearray(image)
                if defect=="divider":
                    bad[ptr+20] ^= 1
                else:
                    bad[ptr:ptr+4] = {"root":(3).to_bytes(4,"big"),
                        "sibling":image[root+8:root+12],"table":image[4104:4108]}[defect]
                self.path.write_bytes(bad)
                run(self.data,"init",rc=3)
                self.assertEqual(self.path.read_bytes(),bad)
                self.assertFalse(self.log.exists() and self.log.stat().st_size)

    def test_bounds(self):
        for size in (4012,4013,4097,12288,12289,28672):
            self.assertEqual(self.cache("put",payload(bytes(size))),b"1\n")
            self.assertEqual(self.compare()[0][2],bytes(size))
        for size in (524288,28672,524288):
            self.assertEqual(self.cache("fill",str(size)),b"1\n")
            self.assertEqual(self.compare()[0][2],bytes(i%251 for i in range(size)))
        before = self.log.read_bytes()
        self.assertEqual(self.cache("fill","524289"),b"0\n")
        self.assertEqual(self.log.read_bytes(),before)
        self.assertEqual(self.cache("delete"),b"1\n")
        for n in (995,996,4097):
            key = ("ns","x"*n)
            before = self.log.read_bytes()
            reply = self.cache("put","{}",key=key)
            if n==995:
                self.assertEqual(reply,b"1\n")
                self.assertEqual(self.compare(key)[0][2],b"")
            else:
                self.assertEqual(reply,b"0\n")
                self.assertEqual(self.log.read_bytes(),before)

    def test_large_recovery(self):
        self.stock(b"old")
        self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        self.assertEqual(self.cache("fill","524288"),b"1\n")
        log = self.log.read_bytes()
        self.assertGreater(len(log),128*4120)
        # Reopen without SHM before and after the cache crosses 128 pages.
        # Incomplete chains and a torn commit must preserve the prior row.
        for i,cut in enumerate((32+20*4120,32+128*4120,len(log)-9,len(log))):
            dest = self.data/str(i)
            dest.mkdir()
            path = dest/"cache.db"
            path.write_bytes(self.path.read_bytes())
            (dest/"cache.db-wal").write_bytes(log[:cut])
            run(dest,"init")
            with closing(sqlite3.connect(path)) as db:
                expected = bytes(j%251 for j in range(524288)) if cut==len(log) else b"old"
                self.assertEqual(db.execute(READ,KEY).fetchone()[2],expected)
                self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_interrupted(self):
        self.stock(b"old")
        prefix = self.log.read_bytes()
        trace = self.data/"trace"
        def write(name,fault=None):
            root = self.data/name
            root.mkdir()
            for path in (self.path,self.log,self.data/"control.db"):
                (root/path.name).write_bytes(path.read_bytes())
            args = ["-e","inject="+fault] if fault else []
            p = subprocess.run([STRACE,"-qq","-o",trace,"-e","trace=pwrite64,fsync",*args,
                *CMD,"disposable-storage","cache","put","ns","new",payload(b"new")],
                cwd=root,env={},capture_output=True,timeout=10)
            return root,p
        _,baseline = write("baseline")
        self.assertEqual((baseline.returncode,baseline.stdout),(0,b"1\n"))
        lines = trace.read_text().splitlines()
        sizes = [int(s.split(" = ")[-1]) for s in lines if s.startswith("pwrite64(")]
        pre = len(sizes)-6
        self.assertEqual(sizes,[1]*pre+[24,4096]*3)
        self.assertTrue(lines[-1].startswith("fsync("))
        sync = sum(line.startswith("fsync(") for line in lines)
        cuts = [(f"pwrite64:signal=SIGKILL:when={pre+i}",False) for i in range(1,7)]
        cuts += [(f"fsync:signal=SIGKILL:when={sync}",True),(f"fsync:error=EIO:when={sync}",True),
                 (f"pwrite64:error=ENOSPC:when={pre+6}",False)]
        for i,(fault,visible) in enumerate(cuts):
            with self.subTest(fault=fault):
                root,p = write(str(i),fault)
                self.assertEqual((p.returncode,p.stdout),(-9,b"") if "SIGKILL" in fault else (0,b"0\n"))
                self.assertIn("SIGKILL" if "SIGKILL" in fault else "INJECTED",trace.read_text())
                self.assertTrue((root/self.log.name).read_bytes().startswith(prefix))
                for path in (self.path,self.log):
                    (root/path.name.replace("cache","twin")).write_bytes((root/path.name).read_bytes())
                with closing(sqlite3.connect(root/"twin.db")) as db:
                    self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))
                    for key,body in (("k",b"old"),("new",b"new" if visible else None)):
                        rows = db.execute(READ,("ns",key)).fetchall()
                        self.assertEqual([r[2] for r in rows],[body] if body else [])
                        self.assertEqual(run(root,"cache","raw","ns",key),result(rows,5))

    @staticmethod
    def request(method="GET",headers=""):
        return f"{method} /v HTTP/1.1\r\nHost: worker.example.com\r\n{headers}\r\n"

    def test_front(self):
        key = ("front:v3:ns","k")
        pairs = [["cache-control",'max-age=600, s-maxage="60"'],["Vary","X-Mode"]]
        response = payload(b"x\x00y",headers=pairs)
        js = "X-Mode: a\r\nx-mode: b\r\n"
        def lookup(method="GET",headers=js,data="{}",dep="ns"):
            return self.cache("front",data,self.request(method,headers),key=(dep,"k"))
        start = time.time_ns()//1000000
        self.assertEqual(lookup(data=response),b"miss")
        row, = self.compare(key)
        self.assertEqual((row[0],json.loads(row[1]),row[2],row[3]),(200,pairs,b"x\x00y",'X-Mode\n["a","b",]'))
        self.assertTrue(start<=row[4]-60000<=time.time_ns()//1000000)
        for method in ("HEAD","GET"):
            headers,body = lookup(method).split(b"\r\n\r\n")
            self.assertTrue(headers.startswith(b"HTTP/1.1 200 OK"))
            self.assertIn(b"x-dd-cache: HIT",headers)
            self.assertIn(b"content-length: 3",headers)
            self.assertEqual(body,b"" if method=="HEAD" else b"x\x00y")
        for method,extra in (("POST",""),("GET","Cookie: x\r\n"),("GET","Authorization: x\r\n")):
            self.assertEqual(lookup(method,js+extra,payload(b"wrong",headers=pairs)),b"miss")
        self.assertEqual(lookup(headers="X-Mode: b\r\nX-Mode: a\r\n"),b"miss")
        self.assertEqual(lookup(dep="another"),b"miss")
        self.assertEqual(self.compare(key),[row])
        self.db.execute("UPDATE cache_entries SET expires_at_ms=1")
        self.assertEqual(lookup(),b"miss")
        self.assertEqual(self.compare(key),[])

    def test_admission(self):
        cc = ["cache-control","max-age=60"]
        for directives in ("private","no-cache","no-store","max-age=1","s-maxage=0","s-maxage=-1"):
            data = payload(b"private",headers=[cc,["Cache-Control",directives]])
            self.assertEqual(self.cache("front",data,self.request()),b"miss")
            self.assertEqual(self.db.execute("SELECT * FROM cache_entries").fetchall(),[])
        for method,status,extra in (("HEAD",200,[]),("GET",201,[]),("GET",200,[["set-cookie","id=1"]]),
                                    ("GET",200,[["vary","*"]])):
            data = payload(b"private",status=status,headers=[cc,*extra])
            self.assertEqual(self.cache("front",data,self.request(method)),b"miss")
            self.assertEqual(self.db.execute("SELECT * FROM cache_entries").fetchall(),[])

    def test_suspended(self):
        args = payload(b"later",headers=[["cache-control","max-age=60"]]),self.request()
        key = ("front:v3:ns","k")
        with self.paused("cancel-http",*args) as p:
            self.stock(b"active")
            before = self.log.read_bytes()
            self.resume(p,b"miss")
        self.assertEqual(self.log.read_bytes(),before)
        self.assertEqual(self.db.execute("SELECT body FROM cache_entries").fetchall(),[(b"active",)])
        with self.paused("delay-http",*args) as p:
            self.assertEqual(self.cache("put",payload(b"concurrent"),key=key),b"1\n")
            self.db.execute("BEGIN")
            self.assertEqual(self.compare(key)[0][2],b"concurrent")
            self.resume(p,b"miss")
            self.assertEqual(self.db.execute(READ,key).fetchone()[2],b"concurrent")
            self.db.execute("COMMIT")
        self.assertEqual(self.compare(key)[0][2],b"later")

    def test_mixed(self):
        # Keep SQLite's reference database independent of the candidate's
        # row packing, rowid allocator and index edits. Every guest restarts.
        rng = random.Random(0xCA6DFF2)
        upsert = """INSERT INTO cache_entries VALUES(?,?,?,?,?,?,?,?)
                    ON CONFLICT(namespace,cache_key) DO UPDATE SET
                    status=excluded.status, headers_json=excluded.headers_json,
                    body=excluded.body, vary=excluded.vary,
                    expires_at_ms=excluded.expires_at_ms, updated_at_ms=excluded.updated_at_ms"""
        remove = "DELETE FROM cache_entries WHERE namespace=? AND cache_key=?"
        rows = """SELECT rowid,namespace,cache_key,status,headers_json,body,vary,expires_at_ms
                  FROM cache_entries ORDER BY rowid"""
        with closing(sqlite3.connect(":memory:",isolation_level=None)) as twin:
            twin.executescript("".join(CACHE))
            for i in range(240):
                key = (rng.choice(["ns","π","ABC"]),str(rng.randrange(6)))
                action = rng.randrange(5)
                with self.subTest(i=i,key=key,action=action):
                    if action<=2:
                        body = rng.randbytes(rng.randrange(128))
                        status = rng.choice([200,206,301,404])
                        expiry = rng.choice([1,FUTURE,None])
                        record = (*key,status,'{"pairs":[],"__req_vary":{}}',body,"",expiry,1)
                        if action==0:
                            self.db.execute(upsert,record)
                        else:
                            data = payload(body,status=status,expires_at_ms=expiry or 0)
                            self.assertEqual(self.cache("put",data,key=key),b"1\n")
                        twin.execute(upsert,record)
                    elif action==3:
                        self.assertEqual(int(self.cache("delete",key=key)),twin.execute(remove,key).rowcount)
                    else:
                        expected = twin.execute(READ,key).fetchall()
                        self.assertEqual(self.cache("raw",key=key),result(expected,5))
                        if expected and expected[0][-1]==1:
                            twin.execute(remove,key)
                            expected = []
                        self.assertEqual(self.cache("get",key=key)==b"null",not expected)
                    self.assertEqual(self.db.execute(rows).fetchall(),twin.execute(rows).fetchall())
                    self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                    if i%40==39:
                        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
