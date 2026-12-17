"""Replay the two exact stock extents from the d35ccaf compatibility probe."""
from contextlib import closing
import random
import sqlite3
import unittest

import dd_ranges as ranges
from dd_storage import run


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
