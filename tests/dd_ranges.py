"""DD #83/#84 storage calls on a pinned stock WAL. No HTTP or JS timings."""
from contextlib import closing
import base64
import json
from pathlib import Path
import random
import select
import struct
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_oracle import STRACE
from dd_sql import CMD
from dd_storage import index, shard


class TestRanges(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.assertEqual(self.invoke("list","","","1"),b"[]")

    def invoke(self,*args,trace=False,rc=0,mode="plain",full_bytes=None):
        log = self.root/"trace"
        prefix = [STRACE,"-qq","-yy","-e","trace=pread64,pwrite64,mmap,munmap,write,writev","-o",log] if trace else []
        p = subprocess.run([*prefix,*CMD,"disposable-storage",*args,mode],cwd=self.root,
                           env={},capture_output=True,timeout=45)
        self.assertEqual((p.returncode,p.stderr),(rc,b"measured\n"+(b"warm\n" if mode=="pair" else b"")))
        if not trace:
            return p.stdout
        events = log.read_text().splitlines()
        begin, = [i for i,s in enumerate(events) if "measured\\n" in s and s.startswith("write")]
        counts = {}
        split = len(events)
        if mode=="pair":
            split, = [i for i,s in enumerate(events) if "warm\\n" in s and s.startswith("write")]
        for tag,lines in (("startup",events[:begin]),("query",events[begin+1:split]),("warm",events[split+1:])):
            db = wal = scans = 0
            for line in lines:
                if "/state/shard-" not in line:
                    continue
                self.assertFalse(line.startswith("pwrite64("))
                if line.startswith("mmap(") and ".db-wal>" in line and " = -" not in line:
                    self.assertIn("PROT_READ, MAP_SHARED",line)
                    self.assertIn(", 0x1000)",line)
                    wal += int(line.split(", ")[1])
                if not line.startswith("pread64("):
                    continue
                size = int(line.rsplit(" = ",1)[1])
                self.assertGreater(size,0)
                if ".db-wal>" in line:
                    wal += size
                    if size == 32 and line.split(") = ")[0].endswith(", 0"):
                        scans += 1
                elif ".db>" in line:
                    db += size
            counts[tag] = (db,wal,scans)
        print("DD",args,mode,"bytes (base, WAL) and header scans",counts,"reply",len(p.stdout),flush=True)
        # These fixtures change only the floor in the WAL. No queried
        # payload lives there. Count each full validation and every
        # header recheck, regardless of host syscall chunk sizes.
        path = shard(self.root,"entity").with_suffix(".db-wal")
        size = full_bytes or path.stat().st_size
        scans = 42 if args[0]=="list" else (2 if args[1]=="get" else 1)
        full = scans
        if mode=="pair":
            full = 32 if args[0]=="list" else 1
            self.assertEqual(counts["warm"],(counts["query"][0],(full_bytes or 32)*scans,scans))
        self.assertEqual(counts["query"][1:],(size*full+32*(scans-full),scans))
        self.assertLessEqual(counts["query"][0],4096*(1200 if args[0]=="list" else 32))
        return p.stdout,counts["query"][1]

    def compare(self,args):
        body,baseline = self.invoke(*args,trace=True)
        again,first = self.invoke(*args,trace=True,mode="pair")
        self.assertEqual(body,again)
        self.assertLessEqual(first,baseline)
        # No strace in timing runs. Check all replies inside the guest
        # and compare the final value with the independent stock fixture.
        raw = self.invoke(*args,mode="bench")
        *times,value = raw.split(b"\n",31*3)
        self.assertEqual(value,body)
        self.assertEqual(len(times),93)
        report = {}
        for i,name in enumerate(("full","cold","warm")):
            ns = sorted(map(int,times[i::3]))
            self.assertGreater(ns[0],0)
            report[name] = (ns[15],ns[29])
        print("DD latency ns p50 p95",args,report,flush=True)
        return body,baseline

    def test_reads(self):
        keys = [""]+[f"k{i:06d}" for i in range(99997)]+["zé","λ"]
        partitions = [[] for _ in range(32)]
        values = {}
        for i,k in enumerate(keys):
            body = bytes([i%251])*151
            dead = i%101==99
            partitions[index(k)].append((k,body,int(dead)))
            if not dead:
                values[k] = body
        files = []
        for i,items in enumerate(partitions):
            path = self.root/"state"/f"shard-{i:02d}.db"
            db = sqlite3.connect(path,isolation_level=None,timeout=0)
            self.addCleanup(db.close)
            db.execute("PRAGMA wal_autocheckpoint=0")
            db.execute("BEGIN")
            db.executemany("INSERT INTO worker_kv VALUES('worker','binding',?,?,'raw',?,1)",items)
            if i==index("entity"):
                db.execute("INSERT INTO memory_meta VALUES('worker','binding','entity',1,0)")
                db.executemany("INSERT INTO memory_state VALUES('worker','binding','entity',?,?,'text',0,1)",
                               [(f"k{j:04d}",b'v'*151) for j in range(1,1001)])
            db.execute("UPDATE state_floor SET version=1")
            db.commit()
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            self.assertGreater(path.stat().st_size,128*4096)
            db.execute("UPDATE state_floor SET version=2")
            pin = sqlite3.connect(path,isolation_level=None)
            self.addCleanup(pin.close)
            pin.execute("BEGIN")
            self.assertEqual(pin.execute("SELECT version FROM state_floor").fetchone(),(2,))
            files.append((db,pin))
        def page(pre,cursor,limit,trace=False):
            args = ("list",pre,cursor,str(limit))
            raw = self.compare(args) if trace else self.invoke(*args)
            data,total = raw if trace else (raw,0)
            selected = [k for k in values if k.startswith(pre) and (not cursor or k>cursor)][:limit]
            self.assertEqual(json.loads(data),[dict(key=k,val_b64=base64.b64encode(values[k]).decode(),
                                                  enc="raw") for k in selected])
            return total
        def memory(op,key,prior):
            data,n = self.compare(("entity",op,key,str(prior)))
            ver,body = data.split(b"\n",1)
            self.assertEqual(ver,b"1")
            if op=="point":
                self.assertEqual(body,b"v"*151 if key=="k1000" else b"")
            else:
                result = json.loads(body)
                self.assertEqual(result["items"],[dict(k=f"k{i:04d}",v="v"*151)
                    for i in (range(1,5) if op=="open" else [1000])])
                self.assertEqual(result.get("partial",False),op=="open")
            return n
        def workload():
            return (page("","k090000",10,True),memory("open","",-1),
                    memory("point","k1000",-1),memory("get","k1000",1))
        page("","",1)
        page("k090","a",12)
        page("k090","z",1)
        page("missing","",10)
        page("","k099996",5)
        page("","k000098",2)
        page("k","k060000",200)
        small = workload()
        for db,pin in files:
            for _ in range(32):
                db.execute("UPDATE state_floor SET version=version+1")
            self.assertEqual(pin.execute("SELECT version FROM state_floor").fetchone(),(2,))
        large = workload()
        for a,b in zip(small,large):
            self.assertGreater(b,20*a)
        memory("point","absent",-1)
        db = files[index("entity")][0]
        db.executescript("""BEGIN; UPDATE memory_meta SET max_version=2;
          UPDATE memory_state SET value=x'6e6577',version=2 WHERE item_key='k1000'; COMMIT;""")
        self.assertEqual(self.invoke("entity","get","k1000","1",rc=8),b"")
        self.assertEqual(self.invoke("entity","point","k1000","-1"),b"2\nnew")
        for db,pin in files:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    point = ("entity","point","k1000","-1")

    def seed(self):
        self.path = shard(self.root,"entity")
        self.wal = self.path.with_suffix(".db-wal")
        db = sqlite3.connect(self.path,isolation_level=None,timeout=0)
        self.addCleanup(db.close)
        db.execute("PRAGMA wal_autocheckpoint=0")
        db.executescript("""BEGIN;
            INSERT INTO memory_meta VALUES('worker','binding','entity',1,0);
            INSERT INTO memory_state VALUES('worker','binding','entity','k1000',x'61','text',0,1);
            UPDATE state_floor SET version=1; COMMIT;""")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        return db

    def edit(self,db):
        db.executescript("""BEGIN;
            UPDATE memory_meta SET max_version=max_version+1;
            UPDATE memory_state SET version=version+1,value=CAST(version+1 AS BLOB);
            UPDATE state_floor SET version=version+1; COMMIT;""")

    def stock_point(self,db):
        v,b = db.execute("SELECT max_version,value FROM memory_meta,memory_state").fetchone()
        return str(v).encode()+b"\n"+b

    def interleave(self,db,change,*,mode="race",reject=False,writing=False):
        before = self.stock_point(db)
        with subprocess.Popen([*CMD,"disposable-storage",*self.point,mode],cwd=self.root,
                              env={},stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE,bufsize=0) as p:
            try:
                for msg in (b"measured\n",b"ready\n"):
                    self.assertTrue(select.select([p.stderr],[],[],10)[0])
                    self.assertEqual(p.stderr.readline(),msg)
                change()
                if writing:
                    self.assertEqual(p.stdout.read(len(before)),before)
                    p.stdin.write(b"go\n")
                    self.assertFalse(select.select([p.stdout],[],[],0.12)[0])
                    db.commit()
                    before = b""
                out,err = p.communicate(None if writing else b"go\n",timeout=10)
                self.assertEqual((err,p.returncode),(b"",8 if reject else 0))
                self.assertEqual(out,before+(b"" if reject else self.stock_point(db)))
            finally:
                if p.poll() is None:
                    p.kill()

    def test_generation(self):
        db = self.seed()
        self.edit(db)
        # A nonzero mark prevents recycle but still permits appending.
        self.interleave(db,lambda:self.edit(db))
        def checkpoint():
            busy,end,done = db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
            self.assertEqual((busy,done),(1,end))
            self.assertGreater(end,0)
        self.interleave(db,checkpoint)
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.edit(db)
        def recycle():
            head = self.wal.read_bytes()
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            self.edit(db)
            new = self.wal.read_bytes()
            self.assertEqual(len(head),len(new))
            self.assertNotEqual(head[16:24],new[16:24])
        # Same DD handles, new generation with the same frame count.
        self.interleave(db,recycle,mode="renew")
        want = self.stock_point(db)
        self.assertEqual(self.invoke(*self.point,mode="pair"),want)
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        db.close()
        self.assertEqual(self.invoke(*self.point,mode="pair"),want)
        with sqlite3.connect(self.path) as fresh:
            self.assertEqual(self.stock_point(fresh),want)
            self.assertEqual(fresh.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        fresh.close()

    def test_cancel(self):
        db = self.seed()
        self.edit(db)
        self.assertEqual(self.invoke(*self.point,mode="close",rc=8),b"")
        with subprocess.Popen([*CMD,"disposable-storage",*self.point,"cancel"],cwd=self.root,
                              env={},stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE,bufsize=0) as p:
            def expect(msg):
                self.assertTrue(select.select([p.stderr],[],[],10)[0])
                self.assertEqual(p.stderr.readline(),msg)
                self.assertFalse(select.select([p.stdout],[],[],0)[0])
            def truncate():
                return db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
            try:
                expect(b"measured\n")
                expect(b"ready\n")
                self.assertEqual(truncate()[0],1)
                p.stdin.write(b"go\n")
                expect(b"ready\n")
                self.assertEqual(truncate(),(0,0,0))
                self.edit(db)
                p.stdin.write(b"go\n")
                expect(b"ready\n")
                self.assertEqual(truncate()[0],1)
                out,err = p.communicate(b"go\n",timeout=10)
                self.assertEqual((out,err,p.returncode),(self.stock_point(db),b"",0))
                self.assertEqual(truncate(),(0,0,0))
                self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))
            finally:
                if p.poll() is None:
                    p.kill()

    def test_busy(self):
        db = self.seed()
        self.edit(db)
        def begin():
            db.execute("BEGIN IMMEDIATE")
            db.execute("UPDATE memory_state SET value=x'6e6577',version=3")
            db.execute("UPDATE memory_meta SET max_version=3")
            db.execute("UPDATE state_floor SET version=3")
        self.interleave(db,begin,writing=True)
        self.assertEqual(self.invoke(*self.point,mode="abandon"),b"3\nnew")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def test_damage(self):
        db = self.seed()
        self.edit(db)
        self.edit(db)
        clean = self.wal.read_bytes()
        # Includes obsolete payload damage behind a later committed
        # version. The publication and both checksum words stay identical.
        for at in (17,32+24+231,32+4120+16,len(clean)-1,None):
            def damage():
                with self.wal.open("r+b",buffering=0) as f:
                    if at is None:
                        f.truncate(len(clean)-1)
                    else:
                        f.seek(at)
                        f.write(bytes([clean[at]^1]))
            try:
                self.interleave(db,damage,reject=True)
            finally:
                with self.wal.open("r+b") as f:
                    f.write(clean)
            self.assertEqual(self.invoke(*self.point,mode="pair"),self.stock_point(db))
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def test_guarded(self):
        db = self.seed()
        self.edit(db)
        shm = self.path.with_suffix(".db-shm")
        original = shm.read_bytes()[:96]
        self.assertEqual(original[:48],original[48:])
        # After the first read, split either copy or present two matching
        # copies with an invalid checksum. Keep stock idle until restored.
        for positions in ((40,),(48+40,),(40,48+40)):
            def damage():
                with shm.open("r+b",buffering=0) as f:
                    for offset in positions:
                        f.seek(offset)
                        f.write(bytes([original[offset]^1]))
            try:
                self.interleave(db,damage,reject=True)
            finally:
                with shm.open("r+b",buffering=0) as f:
                    f.write(original)
            self.assertEqual(self.invoke(*self.point),self.stock_point(db))
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_lookup(self):
        db = self.seed()
        db.execute("PRAGMA synchronous=NORMAL")
        db.execute("BEGIN")
        db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(151),'raw',0,1)",
                       [(f"k{i:06d}",) for i in range(5200)])
        db.commit()
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertGreater(self.path.stat().st_size,128*4096)
        cmd=[*CMD,"disposable-storage","lookup",str(self.path.relative_to(self.root))]
        def verify(count):
            self.assertEqual(self.wal.stat().st_size,32+4120*count if count else 0)
            latest={}
            with self.wal.open("rb") as f:
                for i in range(1,count+1):
                    f.seek(32+4120*(i-1))
                    page,pages=struct.unpack(">II",f.read(8))
                    latest[page]=i
            total=db.execute("PRAGMA page_count").fetchone()[0]
            if count:
                self.assertEqual(pages,total)
            log=self.root/"lookup.trace"
            trace=[STRACE,"-qq","-yy","-e","trace=mmap","-o",log] if count==8 else []
            result=subprocess.run([*trace,*cmd],cwd=self.root,env={},capture_output=True,timeout=30)
            self.assertEqual((result.returncode,result.stderr),(0,b""))
            expected=[count,total]+[v for pair in sorted(latest.items()) for v in pair]
            self.assertEqual(list(map(int,result.stdout.split())),expected)
            if trace:
                maps=[s for s in log.read_text().splitlines() if s.startswith("mmap(")]
                first=next(i for i,s in enumerate(maps,1) if f"<{self.wal}>" in s)
                fault=["-e",f"inject=mmap:error=ENOMEM:when={first}"]
                fallback=[v if v!="lookup" else "lookup-fallback" for v in cmd]
                retry=subprocess.run([*trace,*fault,*fallback],cwd=self.root,env={},
                                     capture_output=True,timeout=30)
                self.assertEqual((retry.returncode,retry.stderr,retry.stdout),(0,b"",result.stdout))
                injected,=[s for s in log.read_text().splitlines() if "INJECTED" in s]
                self.assertIn(f"<{self.wal}>",injected)
            self.assertEqual(self.invoke(*self.point),self.stock_point(db))
        verify(0)
        rng=random.Random(4062)
        def fill(start,end):
            for i in range(start+1,end+1):
                # Consecutive duplicates cross each boundary. Elsewhere,
                # revisit leaves in both directions with gaps between hits.
                k=1 if i<=33 or i in (4062,4063,8158,8159) else rng.randrange(1,5201)
                db.execute("UPDATE worker_kv SET value=? WHERE rowid=?",(i.to_bytes(151,'big'),k))
        last=0
        with closing(sqlite3.connect(self.path,isolation_level=None)) as old:
            for n in (1,7,8,33,4062,4063,8158,8159,12254):
                fill(last,n)
                last=n
                if n==1:
                    old.execute("BEGIN")
                    old_value=old.execute("SELECT value FROM worker_kv WHERE rowid=1").fetchone()
                verify(n)
                self.assertEqual(old.execute("SELECT value FROM worker_kv WHERE rowid=1").fetchone(),old_value)
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,12254,1))
            verify(last)
            # Damage an obsolete frame in each of the first two
            # regions. The following frame supersedes the same page.
            for frame in (4062,8158):
                offset=32+(frame-1)*4120+24+311
                with self.wal.open("r+b",buffering=0) as f:
                    f.seek(offset)
                    original=f.read(1)
                    def damage():
                        f.seek(offset)
                        f.write(bytes([original[0]^1]))
                    try:
                        self.interleave(db,damage,reject=True)
                    finally:
                        f.seek(offset)
                        f.write(original)
            old.commit()
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        verify(0)
        self.edit(db)
        verify(3)
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_checksum(self):
        expected = []
        for endian in ("<",">"):
            a,b = 0xffffffff,0xfffffff1
            for i in range(68):
                if i < 67:
                    page = bytes(0 if i==0 else 255 if i==1 else (j*71+3)%256 if i==2
                                 else j//64+1 if j%64==i-3 else 0 for j in range(4096))
                else:
                    page = page[:24]
                for x,y in struct.iter_unpack(endian+"II",page):
                    a = (x+a+b)&0xffffffff
                    b = (y+b+a)&0xffffffff
                expected.extend([a,b])
        result = subprocess.run([*CMD,"disposable-storage","checksum"],cwd=self.root,
                                env={},capture_output=True,check=True,timeout=20)
        self.assertEqual(list(map(int,result.stdout.split())),expected)
        db = self.seed()
        rng = random.Random(0x377f0682)
        for size in [3100,1,64,255,2048,3000,17,1024,65,2600,3001]:
            db.execute("BEGIN")
            db.execute("UPDATE memory_state SET value=?,version=version+1",(rng.randbytes(size),))
            db.execute("UPDATE memory_meta SET max_version=max_version+1")
            db.execute("UPDATE state_floor SET version=version+1")
            db.commit()
        self.assertEqual(self.wal.stat().st_size,32+33*4120)
        self.assertEqual(self.invoke(*self.point),self.stock_point(db))
        self.interleave(db,lambda: self.edit(db))
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        self.assertEqual(self.invoke(*self.point),self.stock_point(db))

    def test_transfer(self):
        db = self.seed()
        for _ in range(33):
            db.execute("UPDATE state_floor SET version=version+1")
        self.assertEqual(self.invoke(*self.point,mode="pair",trace=True)[0],self.stock_point(db))
        log = self.root/"trace"
        lines = log.read_text().splitlines()
        start = next(i for i,s in enumerate(lines) if 'measured\\n' in s)
        maps = [i for i,s in enumerate(lines) if i>start and s.startswith("mmap(") and ".db-wal>" in s]
        self.assertEqual(len(maps),1)
        call = lines[maps[0]]
        self.assertIn(", 131072, PROT_READ, MAP_SHARED,",call)
        self.assertIn(f"munmap({call.split(' = ')[1]}, 131072)",'\n'.join(lines[maps[0]+1:]))
        n = sum(s.startswith("mmap(") for s in lines[:maps[0]+1])
        p = subprocess.run([STRACE,"-qq","-yy","-o",log,"-e","trace=mmap,pread64,write",
            "-e",f"inject=mmap:error=ENOMEM:when={n}",*CMD,"disposable-storage",*self.point,"pair"],
            cwd=self.root,env={},timeout=20,capture_output=True)
        self.assertEqual((p.returncode,p.stdout),(0,self.stock_point(db)))
        failed, = [s for s in log.read_text().splitlines() if "INJECTED" in s]
        self.assertIn(".db-wal>",failed)
        events = log.read_text().split('measured\\n',1)[1].split('warm\\n',1)[0]
        self.assertEqual(sum(int(s.split(" = ")[-1]) for s in events.splitlines()
            if s.startswith("pread64(") and ".db-wal>" in s),32+33*4120)
        # Even obsolete pages in the mapped middle are checksummed.
        clean = self.wal.read_bytes()
        for at in (4096,32+16*4120+24+123,33*4096-1):
            def damage():
                with self.wal.open("r+b",buffering=0) as f:
                    f.seek(at)
                    f.write(bytes([clean[at]^1]))
            try:
                self.interleave(db,damage,reject=True)
            finally:
                with self.wal.open("r+b") as f:
                    f.write(clean)
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_bounds(self):
        db = self.seed()
        for _ in range(256):
            db.execute("UPDATE state_floor SET version=version+1")
        self.assertEqual(self.wal.stat().st_size,32+256*4120)
        self.assertEqual(self.invoke(*self.point,trace=True,mode="pair")[0],b"1\na")
        # A partial tail is invisible to this reader, but forbids reuse.
        with self.wal.open("ab") as f:
            f.write(b"short")
        try:
            self.assertEqual(self.invoke(*self.point,trace=True,mode="pair",
                                         full_bytes=32+256*4120)[0],b"1\na")
        finally:
            with self.wal.open("r+b") as f:
                f.truncate(32+256*4120)
        db.execute("UPDATE state_floor SET version=version+1")
        self.assertEqual(self.invoke(*self.point,trace=True,mode="pair",
                                     full_bytes=32+257*4120)[0],b"1\na")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))
