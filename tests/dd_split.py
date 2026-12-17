"""Replay the two exact stock extents from the d35ccaf compatibility probe."""
from contextlib import closing
import json
import select
import subprocess
import random
import sqlite3
import unittest

import dd_ranges as ranges
from dd_storage import run
from dd_oracle import ROOT, result


def populate(db,large,codec=False):
    rng = random.Random(5884)
    db.execute("BEGIN")
    def value(i):
        if codec:
            return ('{"$dd":1,"o":[],"r":"'+str(i).zfill(128)+'"}').encode()
        return rng.randbytes(151)
    db.executemany("INSERT INTO memory_state VALUES('worker','binding','entity',?,?,'text',0,1)",
                   [(f"k{j:04d}",value(j)) for j in range(1,1000)])
    if large:
        db.executemany("INSERT INTO worker_kv VALUES('worker','binding',?,zeroblob(151),'raw',0,1)",
                       [(f"v{j:06d}",) for j in range(3125)])
    db.commit()
    assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
    assert db.execute("PRAGMA page_count").fetchone()==(247 if large else 72,)
    assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
    return rng


class TestSplit(unittest.TestCase):
    setUp = ranges.TestRanges.setUp
    invoke = ranges.TestRanges.invoke
    seed = ranges.TestRanges.seed
    interleave = ranges.TestRanges.interleave
    point = ranges.TestRanges.point

    def stock_point(self,db):
        v,b = db.execute("SELECT max_version,value FROM memory_meta,memory_state WHERE item_key='k1000'").fetchone()
        return str(v).encode()+b"\n"+b

    def exercise(self,large):
        db = self.seed()
        rng = populate(db,large)
        def edit():
            db.execute("BEGIN")
            db.execute("UPDATE memory_state SET version=version+1,value=? WHERE item_key='k1000'",
                       (rng.randbytes(151),))
            db.execute("UPDATE memory_meta SET max_version=max_version+1")
            db.execute("UPDATE state_floor SET version=version+1")
            db.commit()
        edit()
        self.assertEqual(self.invoke(*self.point),self.stock_point(db))
        self.interleave(db,edit)
        self.assertEqual(self.invoke(*self.point,mode="pair"),self.stock_point(db))
        self.assertEqual(self.invoke("entity","get","k1000","2",rc=8),b"")
        self.assertEqual(self.invoke("entity","point","missing","-1"),b"3\n")
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))
        before = db.execute("SELECT rowid,* FROM memory_state ORDER BY rowid").fetchall()
        want = self.stock_point(db)
        db.close()
        self.assertEqual(self.invoke(*self.point),want)
        run(self.root,"checkpoint","entity")
        with closing(sqlite3.connect(self.path)) as fresh:
            self.assertEqual(fresh.execute("SELECT rowid,* FROM memory_state ORDER BY rowid").fetchall(),before)
            self.assertEqual(fresh.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def test_compact(self):
        self.exercise(False)

    def test_window(self):
        self.exercise(True)

    def reject(self,large):
        db = self.seed()
        populate(db,large)
        db.close()
        original = self.path.read_bytes()
        table,index = 4*4096,5*4096
        def ptr(root,i):
            return root+int.from_bytes(original[root+12+2*i:root+14+2*i],"big")
        first = ptr(table,0)
        key = ptr(index,0)
        leaf = (int.from_bytes(original[first:first+4],"big")-1)*4096
        self.assertEqual((original[table],original[index],original[leaf]),(5,2,13))
        corrupt = {
            "cycle": (table+8,(5).to_bytes(4,"big")),
            "duplicate": (table+8,original[first:first+4]),
            "root alias": (first,(9).to_bytes(4,"big")),
            "wrong owner": (key,original[first:first+4]),
            "divider": (first+4,b"\x01"),
            "overlapping cell": (leaf+8,original[leaf+10:leaf+12]),
            "promoted key": (key+4+9,b"?"),
            "index alias": (index+8,original[key:key+4]),
            "free alias": (32,original[first:first+4]+(1).to_bytes(4,"big")),
        }
        for name,(off,data) in corrupt.items():
            with self.subTest(damage=name):
                broken = original[:off]+data+original[off+len(data):]
                self.assertNotEqual(original,broken)
                self.path.write_bytes(broken)
                run(self.root,"init","entity",rc=4)
                self.assertEqual(self.path.read_bytes(),broken)
                self.assertFalse(self.wal.exists())
        self.path.write_bytes(original)
        self.assertEqual(self.invoke(*self.point),b"1\na")

    def test_bad_compact(self):
        self.reject(False)

    def test_bad_window(self):
        self.reject(True)

    def snapshot(self,db,entity="entity"):
        import json
        query = """SELECT NULL AS item_key,COALESCE((SELECT max_version FROM memory_meta
                   WHERE worker=?1 AND binding=?2 AND entity_key=?3),0),NULL
                   UNION ALL SELECT item_key,value,encoding FROM memory_state
                   WHERE worker=?1 AND binding=?2 AND entity_key=?3 AND deleted=0 ORDER BY item_key"""
        rows = db.execute(query,("worker","binding",entity)).fetchall()
        expected = dict(version=str(rows[0][1]),items=[
            dict(k=k,v=v.decode(),e=e) for k,v,e in rows[1:]])
        actual = run(self.root,"snapshot","worker","binding",entity)
        self.assertEqual(json.loads(actual),expected)
        return expected

    def test_snapshot(self):
        db = self.seed()
        populate(db,False,True)
        db.executescript("""BEGIN;
           UPDATE memory_state SET encoding='v1';
           UPDATE memory_state SET value=x'31303030' WHERE item_key='k1000';
           INSERT INTO memory_state VALUES('worker','binding','entity','dead',x'31','v1',1,1);
           UPDATE memory_meta SET max_version=9007199254740993;
           UPDATE state_floor SET version=9007199254740993;
           COMMIT;""")
        self.assertEqual(self.snapshot(db,"missing"),dict(version="0",items=[]))
        result = self.snapshot(db)
        self.assertEqual(len(result['items']),1000)
        self.assertEqual(result["version"],"9007199254740993")
        with closing(sqlite3.connect(self.path)) as old:
            old.execute("BEGIN")
            old.execute("SELECT * FROM memory_meta").fetchall()
            db.executescript("""BEGIN; UPDATE memory_state SET value=x'32',version=9007199254740994
              WHERE item_key='k1000'; UPDATE memory_meta SET max_version=max_version+1;
              UPDATE state_floor SET version=version+1; COMMIT;""")
            updated = self.snapshot(db)
            self.assertEqual(updated["version"],"9007199254740994")
            self.assertEqual(updated["items"][-1]["v"],"2")
            self.assertEqual(self.stock_point(old),b"9007199254740993\n1000")
        self.assertEqual(self.invoke(*self.point),b"9007199254740994\n2")
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def test_snapshot_limit(self):
        db = self.seed()
        populate(db,True,True)
        db.executemany("INSERT INTO memory_state VALUES('worker','binding','entity',?,?,'v1',0,1)",
                       [(f"x{i:04d}",b"123") for i in range(24)])
        self.assertEqual(len(self.snapshot(db)["items"]),1024)
        db.execute("INSERT INTO memory_state VALUES('worker','binding','entity','λ',x'30','v1',0,1)")
        self.assertEqual(run(self.root,"snapshot","worker","binding","entity",rc=8),b"")
        self.assertEqual(self.invoke(*self.point),b"1\na")
        db.execute("UPDATE memory_state SET deleted=1 WHERE item_key='λ'")
        db.execute("UPDATE memory_state SET value=CAST(printf('%0600d',1) AS BLOB)")
        self.assertEqual(run(self.root,"snapshot","worker","binding","entity",rc=8),b"")
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def prefix_sql(self):
        queries = json.loads((ROOT/"out/dd-operations.json").read_text())
        sql, = [r["sql"] for r in queries if "dd_storage.goose:1196" in r["sites"]]
        return sql

    def test_rowid_order(self):
        # BINARY order runs forward, jumps across children and falls back
        # across an earlier divider. Force cache eviction between revisits.
        db = self.seed()
        ids = list(range(1,1000))
        blocks = [ids[i:i+37] for i in range(0,len(ids),37)]
        random.Random(4120).shuffle(blocks)
        db.execute("BEGIN")
        db.executemany("INSERT INTO memory_state VALUES('worker','binding','entity',?,?,'text',0,1)",
                       [(f"k{i:04d}",str(i).zfill(220).encode()) for block in blocks for i in block])
        db.commit()
        self.assertEqual(len(self.snapshot(db)["items"]),1000)
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        db.executescript("""BEGIN;
            UPDATE memory_state SET rowid=rowid+4000;
            UPDATE memory_state SET rowid=6000-rowid;
            UPDATE state_floor SET version=2;
            UPDATE memory_meta SET max_version=2;
            COMMIT;""")
        self.assertEqual(len(self.snapshot(db)["items"]),1000)
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_prefix_binding(self):
        db = self.seed()
        db.executemany("INSERT INTO memory_state VALUES('worker','binding','entity',?,?,'v1',0,1)",
                       [("17",b""),("170",b"\x00\xff"),("18",b"x"),("λ",bytes(range(256)))])
        for arg,key in [("null",None),("number",17),("blob",b"17"),("17","17"),("",""),("λ","λ")]:
            rows = db.execute(self.prefix_sql(),("worker","binding","entity",key)).fetchall()
            self.assertEqual(run(self.root,"bind-prefix",arg),result(rows,2))

    def prefix(self,db,key,version=1,mode="plain"):
        sql = self.prefix_sql()
        # Four parameters even though the lower and upper bound both use ?4.
        rows = db.execute(sql,("worker","binding","entity",key)).fetchall()
        reply = self.invoke("entity","prefix",key,str(version),mode=mode)
        self.assert_prefix(reply,rows,version)
        return rows

    def assert_prefix(self,reply,rows,version):
        rev,body = reply.split(b"\n",1)
        self.assertEqual(int(rev),version)
        self.assertEqual(json.loads(body),dict(items=[dict(k=k,v=v.decode()) for k,v in rows]))

    def test_prefix(self):
        db = self.seed()
        populate(db,False,True)
        extra = ["","é","éx","é猫","é😀","é","ê","λ","λx","λ\0after","λ😀"]
        db.execute("BEGIN")
        db.executemany("INSERT INTO memory_state VALUES('worker','binding','entity',?,?,'v1',0,1)",
                       [(k,b"v"*5001 if k=="λx" else k.encode()) for k in reversed(extra)])
        db.execute("UPDATE memory_state SET deleted=1 WHERE item_key IN ('k0001','k0500','k0999')")
        db.executemany("INSERT INTO memory_state VALUES(?,?,?,'k0500',x'61','v1',0,1)",
                       [("worker","binding","entity+"),("worker","binding+","entity"),("worker+","binding","entity")])
        db.commit()
        for prefix in ("","k","k0","k00","k050","k0001","k0999","k1000","k10000","zz","é","λ","λ😀","🐈"):
            with self.subTest(prefix=prefix):
                self.prefix(db,prefix,mode="pair")
        self.assertEqual(self.invoke("entity","prefix","k","-1",rc=8),b"")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(len(self.prefix(db,"λ")),4)
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_prefix_limit(self):
        db = self.seed()
        populate(db,True,True)
        db.execute("BEGIN")
        db.executemany("INSERT INTO memory_state VALUES('worker','binding','entity',?,?,'v1',0,1)",
                       [(f"k2{i:03d}",b"value") for i in range(24)])
        db.commit()
        self.assertEqual(len(self.prefix(db,"k")),1024)
        db.execute("INSERT INTO memory_state VALUES('worker','binding','entity','k3',x'61','v1',0,1)")
        self.assertEqual(self.invoke("entity","prefix","k","1",rc=8),b"")
        self.assertEqual(len(self.prefix(db,"k2")),24)
        db.execute("UPDATE memory_state SET deleted=1 WHERE item_key='k3'")
        db.execute("UPDATE memory_state SET value=CAST(printf('%0600d',1) AS BLOB)")
        self.assertEqual(self.invoke("entity","prefix","","1",rc=8),b"")
        self.assertEqual(len(self.prefix(db,"k09")),100)
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def test_prefix_revision(self):
        db = self.seed()
        populate(db,True,True)
        rev = 2**53+1
        db.execute("UPDATE memory_meta SET max_version=?",(rev,))
        db.execute("UPDATE state_floor SET version=?",(rev,))
        def resume(change,success):
            cmd = [*ranges.CMD,"disposable-storage","entity","prefix","k100","-1","continue"]
            with subprocess.Popen(cmd,cwd=self.root,env={},stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE,bufsize=0) as p:
                try:
                    for msg in (b"measured\n",b"ready\n"):
                        self.assertTrue(select.select([p.stderr],[],[],10)[0])
                        self.assertEqual(p.stderr.readline(),msg)
                    change()
                    out,err = p.communicate(b"go\n",timeout=10)
                    self.assertEqual((p.returncode,err),(0 if success else 8,b""))
                    if success:
                        self.assert_prefix(out,[("k1000",b"a")],rev)
                    else:
                        self.assertEqual(out,b"")
                finally:
                    if p.poll() is None:
                        p.kill()
        resume(lambda:db.execute("UPDATE state_floor SET version=version+1"),True)
        def publish():
            db.executescript("""BEGIN; UPDATE memory_meta SET max_version=max_version+1;
              UPDATE memory_state SET version=(SELECT max_version FROM memory_meta),value=x'62'
              WHERE item_key='k1000'; COMMIT;""")
        with closing(sqlite3.connect(self.path)) as old:
            old.execute("BEGIN")
            self.assertEqual(old.execute("SELECT max_version FROM memory_meta").fetchone(),(rev,))
            resume(publish,False)
            self.assertEqual(self.prefix(db,"k100",rev+1),[("k1000",b"b")])
            self.assertEqual(old.execute("SELECT value FROM memory_state WHERE item_key='k1000'").fetchone(),(b"a",))
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.invoke("entity","prefix","k100",str(rev),rc=8),b"")
        self.assertEqual(self.prefix(db,"k100",rev+1),[("k1000",b"b")])
