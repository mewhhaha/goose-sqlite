"""DD worker KV transaction against an independently executed stock WAL shard."""
from contextlib import closing, contextmanager
from pathlib import Path
import random
import select
import sqlite3
import struct
import subprocess
import time

from dd_oracle import result
from dd_sql import CMD, FLOOR
from wal_append import Fixture, raw, recover, state
from wal_recover import pair

RESERVE = "UPDATE state_floor SET version = MAX(version, ?) + ? WHERE singleton = 1"
UPSERT = ("INSERT INTO worker_kv (worker, binding, key, value, encoding, deleted, version) "
          "VALUES (?, ?, ?, ?, ?, ?, (SELECT version FROM state_floor WHERE singleton = 1) - ?) "
          "ON CONFLICT(worker, binding, key) DO UPDATE SET value = excluded.value, "
          "encoding = excluded.encoding, deleted = excluded.deleted, version = excluded.version "
          "WHERE excluded.version > worker_kv.version")
EXAMPLE = [("73",b"a\0b",0,3),("k",b"",1,2),("73",b"last\0",0,0)]


def field(data):
    return struct.pack("<I",len(data))+data


def statement(sql,values=()):
    params = bytearray(struct.pack("<I",len(values)))
    for v in values:
        if isinstance(v,int):
            params.extend(struct.pack("<Bq",1,v))
        elif v is None:
            params.append(0)
        else:
            params.append(4 if isinstance(v,bytes) else 3)
            params.extend(field(v if isinstance(v,bytes) else v.encode()))
    return field(sql.encode())+field(params)


def arguments(op):
    key,value,deleted,remaining = op
    return "w","b",key,value,"json" if deleted else "text",deleted,remaining


def batch(hint,count,ops):
    return (statement(RESERVE,(hint,count))+
            b"".join(statement(UPSERT,arguments(op)) for op in ops)+statement(FLOOR))


def apply(db,hint=7,count=5,ops=EXAMPLE):
    db.execute("BEGIN IMMEDIATE")
    try:
        if db.execute(RESERVE,(hint,count)).rowcount != 1:
            raise AssertionError("stock reservation")
        for op in ops:
            if db.execute(UPSERT,arguments(op)).rowcount != 1:
                db.rollback()
                return b""
        reply = field(result(db.execute(FLOOR).fetchall(),1))
        db.commit()
        return reply
    except BaseException:
        db.rollback()
        raise


class Bound(Fixture):
    def setUp(self):
        super().setUp()
        oracle = self.ref.root/"independent.db"
        pair(oracle,self.base,self.prefix)
        self.stock = self.ref.connect(oracle)
        self.assertEqual(state(self.stock),self.old)

    def cmd(self,mode):
        return [*CMD,"disposable-write",self.path.name,mode]

    def run_write(self,expected,mode="normal",data=b"",rc=0):
        p = subprocess.run(self.cmd(mode),cwd=self.path.parent,input=data,
                           capture_output=True,timeout=12)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(rc,expected,b""))

    def compare(self):
        expected = state(self.stock)
        self.assertEqual(state(self.db),expected)
        self.assertEqual(recover(raw(self.path),raw(self.wal)),expected)
        with closing(sqlite3.connect(self.path)) as reopened:
            self.assertEqual(state(reopened),expected)

    @contextmanager
    def paused(self,mode):
        cmd = self.cmd(mode) if mode != "pin" else [*CMD,"pin",self.path.name]
        with subprocess.Popen(cmd,cwd=self.path.parent,stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                self.assertTrue(select.select([p.stderr],[],[],10)[0])
                self.assertEqual(p.stderr.readline(),b"ready\n")
                yield p
            finally:
                if p.poll() is None:
                    p.kill()

    def finish(self,p,expected,code=0):
        self.assertEqual(p.communicate(b"go\n",timeout=10),(expected,b""))
        self.assertEqual(p.returncode,code)


class TestBound(Bound):
    def test_worker(self):
        self.run_write(apply(self.stock))
        self.compare()
        self.assertEqual(self.db.execute("SELECT key,version,deleted FROM worker_kv ORDER BY key").fetchall(),
                         [("73",12,0),("k",10,1)])
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.run_write(apply(self.stock))
        self.compare()
        self.db.close()
        with closing(sqlite3.connect(self.path)) as legacy:
            self.assertEqual(state(legacy),state(self.stock))
            legacy.execute("UPDATE state_floor SET version=99")
            legacy.commit()
            self.assertEqual(legacy.execute("PRAGMA integrity_check").fetchone(),("ok",))
            self.assertEqual(subprocess.check_output([*CMD,"read",self.path.name],
                             cwd=self.path.parent,timeout=5),b"99\n")

    def test_mixed(self):
        reader = self.ref.connect(self.path)
        reader.execute("BEGIN")
        self.assertEqual(state(reader),self.old)
        with self.paused("pin") as goose, self.paused("hold") as writer:
            self.assertEqual(raw(self.wal),self.prefix)
            self.assertEqual(state(self.db),self.old)
            with self.assertRaises(sqlite3.OperationalError) as err:
                self.db.execute("BEGIN IMMEDIATE")
            self.assertEqual(err.exception.sqlite_errorcode,sqlite3.SQLITE_BUSY)
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone()[0],1)
            self.finish(writer,apply(self.stock))
            self.assertEqual(state(reader),self.old)
            self.compare()
            self.finish(goose,b"4\n12\n")
        reader.rollback()
        self.assertEqual(state(reader),state(self.stock))

    def test_handoff(self):
        self.db.execute("BEGIN IMMEDIATE")
        self.db.execute("UPDATE state_floor SET version=100")
        with subprocess.Popen(self.cmd("normal"),cwd=self.path.parent,
                              stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
            try:
                time.sleep(.12)
                self.assertIsNone(p.poll())
                self.assertEqual(raw(self.wal),self.prefix)
                self.db.commit()
                self.stock.execute("UPDATE state_floor SET version=100")
                self.assertEqual(p.communicate(timeout=10),(apply(self.stock),b""))
                self.assertEqual(p.returncode,0)
            finally:
                if p.poll() is None:
                    p.kill()
        self.compare()

    def test_abort(self):
        self.run_write(b"","stale",rc=7)
        # Independently reproduce the benchmark's zero-change second upsert.
        self.stock.execute("BEGIN IMMEDIATE")
        self.stock.execute(RESERVE,(7,2))
        args = ("worker","STORE","key",b"uncommitted","text",0,1)
        self.assertEqual([self.stock.execute(UPSERT,args).rowcount for _ in range(2)],[1,0])
        self.stock.rollback()
        for mode in ["rollback","cancel"]:
            with self.paused(mode) as p:
                self.assertEqual(state(self.db),self.old)
                self.finish(p,b"",7)
            self.assertEqual(raw(self.wal),self.prefix)
            self.db.execute("BEGIN IMMEDIATE")
            self.db.rollback()
            self.compare()
        self.run_write(apply(self.stock))
        self.compare()

    def test_invalid(self):
        for data in [batch(7,5,EXAMPLE)[:-1],batch(7,5,EXAMPLE[:-1]),
                     batch(7,2,[("k",b"x",0,1),("k",b"y",0,1)]),
                     batch(2**63-1,1,[("k",b"z",0,0)]),
                     batch(1,257,EXAMPLE),batch(0,1,[("k",b"x"*4096,0,0)]),
                     batch(0,2,[("k",b"ok",0,1),("73",None,0,0)]),
                     batch(1,1,[("73",b"x",2,0)]),batch(1,1,[("73",b"x",0,-1)])]:
            self.run_write(b"","raw",data,7)
            self.assertEqual(raw(self.wal),self.prefix)
            self.compare()

    def test_random(self):
        rng = random.Random(938748)
        for i in range(20):
            count = rng.randrange(2,13)
            n = rng.randrange(1,count+1)
            positions = sorted(rng.sample(range(1,count),n-1))+[count]
            hint = rng.randrange(0,200)
            ops = []
            for pos in positions:
                key = rng.choice(["k","73","é","nul\0key","z"])
                deleted = int(rng.random()<.25)
                value = b"" if deleted else rng.randbytes(rng.randrange(52))
                ops.append((key,value,deleted,count-pos))
            with self.subTest(i=i):
                expected = apply(self.stock,hint,count,ops)
                if i%4 == 3:
                    self.assertEqual(apply(self.db,hint,count,ops),expected)
                else:
                    self.run_write(expected,"raw",batch(hint,count,ops))
                self.compare()

    def test_growth(self):
        ops = [(f"key{i:03d}",bytes([i])*230,0,31-i) for i in range(32)]
        self.run_write(apply(self.stock,0,32,ops),"raw",batch(0,32,ops))
        self.compare()
        self.assertGreater(self.db.execute("PRAGMA page_count").fetchone()[0],12)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.compare()
