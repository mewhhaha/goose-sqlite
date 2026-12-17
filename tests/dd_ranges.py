"""DD #83/#84 storage calls on a pinned stock WAL. No HTTP or JS timings."""
import base64
import json
from pathlib import Path
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_sql import CMD
from dd_storage import index, shard


class TestRanges(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.assertEqual(self.invoke("list","","","1"),b"[]")

    def invoke(self,*args,trace=False,rc=0):
        log = self.root/"trace"
        prefix = ["strace","-qq","-yy","-e","trace=pread64,pwrite64,write,writev","-o",log] if trace else []
        p = subprocess.run([*prefix,*CMD,"disposable-storage",*args],cwd=self.root,
                           env={},capture_output=True,timeout=45)
        self.assertEqual((p.returncode,p.stderr),(rc,b"measured\n"))
        if not trace:
            return p.stdout
        events = log.read_text().splitlines()
        begin, = [i for i,s in enumerate(events) if "measured\\n" in s and s.startswith("write")]
        counts = {}
        for tag,lines in (("startup",events[:begin]),("query",events[begin+1:])):
            db = wal = scans = 0
            for line in lines:
                if "/state/shard-" not in line:
                    continue
                self.assertFalse(line.startswith("pwrite64("))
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
        print("DD",args,"bytes (base, WAL) and header scans",counts,"reply",len(p.stdout),flush=True)
        # These fixtures change only the floor in the WAL. No queried
        # payload lives there. Require a full committed prefix per statement,
        # regardless of host syscall chunk sizes.
        path = shard(self.root,"entity").with_suffix(".db-wal")
        size = path.stat().st_size
        scans = 42 if args[0]=="list" else (2 if args[1]=="get" else 1)
        self.assertEqual(counts["query"][1:],(size*scans,scans))
        self.assertLessEqual(counts["query"][0],4096*(1200 if args[0]=="list" else 32))
        return p.stdout,counts["query"][1]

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
            raw = self.invoke(*args,trace=trace)
            data,total = raw if trace else (raw,0)
            selected = [k for k in values if k.startswith(pre) and (not cursor or k>cursor)][:limit]
            self.assertEqual(json.loads(data),[dict(key=k,val_b64=base64.b64encode(values[k]).decode(),
                                                  enc="raw") for k in selected])
            return total
        def memory(op,key,prior):
            data,n = self.invoke("entity",op,key,str(prior),trace=True)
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
