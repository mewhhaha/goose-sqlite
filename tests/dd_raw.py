"""Pinned SQL worker body against independent stock execution of DD's SQL."""
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import struct
import subprocess
from tempfile import TemporaryDirectory
import time
import unittest

from dd_storage import ROOT, SHARD, CMD, index, run, shard, verify

SQL = {r["plan"]:r["sql"] for r in json.loads((ROOT/"out/dd-operations.json").read_text()) if r["plan"]}
MAIN = "entity"
SECOND = next(str(n) for n in range(500) if index(str(n)) == index(MAIN))
EFFECTS = [dict(kind="mail",payload="α\0β"),dict(kind="notify",payload="")]
PUT = dict(op="put",k="item",v="雪\0🙂")
DELETE = dict(op="del",k="item")


def command(expected,token="",ops=(),effects=(),entity=MAIN):
    return expected,entity,dict(ops=ops,idem_key=token,idem_result="result"+token,outbox=effects)


def arguments(floor,batch):
    args = [str(floor)]
    for expected,entity,request in batch:
        args.extend([str(expected),entity,"c"+json.dumps(request,ensure_ascii=False)])
    return args


def execute(db,floor,cmd):
    expected,entity,body = cmd
    key = ("worker","binding",entity)
    token = body["idem_key"]
    if token:
        replay = db.execute(SQL["Saved"],(*key,token)).fetchone()
        if replay:
            return floor,0,json.dumps(dict(replay=replay[0].decode()),separators=(",",":")).encode()
    actual = db.execute(SQL["MemoryVersion"],key).fetchone()
    if expected != (actual or (0,))[0]:
        return floor,0,None
    v = floor+1
    if not db.execute(SQL["Bump"],(v,v)).rowcount:
        v, = db.execute(SQL["Increment"]).fetchone()
    for op in body["ops"]:
        if op["op"] == "del":
            db.execute(SQL["StateDelete"],(*key,op["k"]))
        else:
            db.execute(SQL["StatePut"],(*key,op["k"],op["v"].encode(),op.get("e","v1"),v))
    db.execute(SQL["Meta"],(*key,v))
    if token:
        db.execute(SQL["Receipt"],(*key,token,body["idem_result"].encode(),v))
    for i,effect in enumerate(body["outbox"]):
        if "payload" not in effect:
            return floor,0,None
        db.execute(SQL["Effect"],(*key,f"{v}:{i}",v,i,effect["kind"],effect["payload"].encode(),time.time_ns()//1000000))
    return v,1,b"{}"


def stock(db,floor,batch):
    db.execute(SQL["Begin"])
    rows = bytearray()
    committed = 0
    group = len(batch)>1
    for cmd in batch:
        if group:
            db.execute(SQL["Save"])
        try:
            floor,delta,reply = execute(db,floor,cmd)
        except sqlite3.IntegrityError as exc:
            if exc.sqlite_errorname != "SQLITE_CONSTRAINT_TRIGGER":
                raise
            delta,reply = 0,None
        committed += delta
        if group:
            if reply is None:
                db.execute(SQL["Undo"])
            db.execute(SQL["Release"])
            rows.extend(struct.pack("<i",-1 if reply is None else len(reply)))
        rows.extend(reply or b"")
    db.execute(SQL["Commit" if group or committed else "Rollback"])
    return f"{int(group or reply is not None)}\n{floor}\n{committed}\n".encode()+rows


class TestRaw(unittest.TestCase):
    ddl = SHARD

    def setUp(self):
        self.assertEqual(sqlite3.sqlite_version,"3.46.1")
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        run(self.root,"init",MAIN)
        self.path = shard(self.root,MAIN)
        self.ref = self.root/"ref.db"
        self.con = sqlite3.connect(self.ref,isolation_level=None)
        self.addCleanup(self.con.close)
        self.con.execute("PRAGMA journal_mode=WAL")
        self.con.executescript("".join(SHARD))
        self.start = time.time_ns()//1000000

    def compare(self,floor,*batch):
        expected = stock(self.con,floor,batch)
        output = run(self.root,"raw",*arguments(floor,batch))
        self.assertEqual(output,expected)
        self.assertEqual(self.tables(self.path),self.tables(self.ref))

    def tables(self,path):
        rows = verify(path,self.ddl)
        for row in rows["memory_outbox"]:
            self.assertTrue(self.start <= row[-1] <= time.time_ns()//1000000)
        rows["memory_outbox"] = [r[:-1] for r in rows["memory_outbox"]]
        return rows

    def test_single(self):
        self.compare(0,command(0,"first",[DELETE,PUT,DELETE,PUT],EFFECTS))
        self.compare(1,command(0,"first",[DELETE],EFFECTS))  # replay before stale check
        self.compare(1,command(0,"stale",[DELETE]))
        self.compare(1,command(1,"late",[DELETE],[*EFFECTS,dict(kind="bad")]))
        self.compare(1,command(1,ops=[DELETE]))
        self.compare(2,command(2,"last",[dict(PUT,v="",e="custom")],EFFECTS))

    def test_group(self):
        self.compare(0,command(0,"one",[PUT],EFFECTS),
            command(1,"late",[DELETE],[*EFFECTS,dict(kind="bad")]),
            command(0,"one",[DELETE]),command(0,"stale",[DELETE]),
            command(0,"one",[PUT],EFFECTS,SECOND),
            command(1,"two",[DELETE,dict(PUT,v="last")],EFFECTS))
        self.compare(3,command(0,"two"),command(0,"one"),command(1,"stale"))
        self.compare(3,command(2,"late",[DELETE],entity=SECOND),command(3,"late",[DELETE]))

    def test_trigger(self):
        triggers = [
            """CREATE TRIGGER "block mail" BEFORE INSERT ON memory_outbox
               WHEN NEW.kind='don''t' BEGIN SELECT RAISE(ABORT,'can''t send'); END;""",
            """CREATE TRIGGER another before insert on memory_outbox
               when new.KIND = 'other' begin select raise(abort, 'another'); end;"""]
        with closing(sqlite3.connect(self.path,isolation_level=None)) as writer:
            for db in (writer,self.con):
                db.executescript("".join(triggers))
            self.ddl = SHARD + triggers
            bad = [EFFECTS[0],dict(kind="don't",payload="blocked")]
            # Different case is a BINARY mismatch. The second effect of
            # the next command must undo the first, receipt, state and floor.
            self.compare(0,command(0,"ok",[PUT],[dict(kind="DON'T",payload="ok")]))
            self.compare(1,command(1,"retry",[DELETE],bad))
            self.compare(1,command(1,"first",[PUT],EFFECTS),
                         command(2,"retry",[dict(PUT,v="x"*5000)],bad),
                         command(2,"also",[DELETE],[dict(kind="other",payload="")]),
                         command(2,"last",[dict(PUT,v="kept")],EFFECTS))
            self.assertEqual(writer.execute(SQL["Floor"]).fetchone(),(3,))
            for db in (writer,self.con):
                db.executescript('DROP TRIGGER "block mail"; DROP TRIGGER another;')
            self.ddl = SHARD
            retry = command(3,"retry",[DELETE],bad)
            self.compare(3,retry)
            self.compare(4,retry)

    def test_unknown_trigger(self):
        with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
            for suffix in ("SELECT 1;", "SELECT RAISE(IGNORE);", ""):
                body = "SELECT RAISE(ABORT,'blocked'); " + suffix
                field = "kind" if suffix else "worker"
                db.execute(f"""CREATE TRIGGER extra BEFORE INSERT ON memory_outbox
                               WHEN NEW.{field}='bad' BEGIN {body} END""")
                run(self.root,"init",MAIN,rc=4)
                db.execute("DROP TRIGGER extra")
        self.compare(0,command(0,"valid",[PUT],EFFECTS))

    def test_mixed(self):
        v = 2**53+7
        with closing(sqlite3.connect(self.path,isolation_level=None)) as writer, closing(
                sqlite3.connect(self.path,isolation_level=None)) as pinned:
            for db in (writer,self.con):
                db.execute("UPDATE state_floor SET version=?",(v,))
                db.execute("INSERT INTO memory_meta VALUES ('worker','binding','entity',?,71)",(v,))
            pinned.execute("BEGIN")
            old = pinned.execute(SQL["Floor"]).fetchone()
            self.compare(0,command(v,"one",[PUT],EFFECTS),command(v+1,"two",[DELETE]))
            self.assertEqual(pinned.execute(SQL["Floor"]).fetchone(),old)
            self.assertEqual(pinned.execute("SELECT * FROM memory_commands").fetchall(),[])
            pinned.execute("COMMIT")
            self.assertEqual(pinned.execute(SQL["Floor"]).fetchone(),(v+2,))
            self.assertEqual(writer.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
            for db in (writer,self.con):
                stock(db,v+2,[command(v+2,"stock",[PUT],EFFECTS)])
            self.compare(v+2,command(v,"stock"),command(v+3,"three",[DELETE]))
            self.assertEqual(writer.execute("SELECT max_version,owner_epoch FROM memory_meta").fetchone(),(v+4,71))

    def test_guard(self):
        run(self.root,"raw-guard")
        for key in (MAIN,"other"):
            self.assertEqual(self.tables(shard(self.root,key)),self.tables(self.ref))
        # A valid DD request outside the bound BLOB budget must back out
        # both the floor and previous changes, then release the savepoint.
        big = command(1,"big",[DELETE,dict(PUT,v="x"*12289)])
        first = command(0,"start",[PUT])
        last = command(1,"end",[dict(PUT,v="kept")])
        got = run(self.root,"raw",*arguments(0,[first,big,last]))
        expected = stock(self.con,0,[first,command(0,"stale"),last])
        self.assertEqual(got,expected)
        self.assertEqual(self.tables(self.path),self.tables(self.ref))

    def test_pages(self):
        big = dict(PUT,v="x"*5000)
        self.compare(0,command(0,"first",[big]))
        self.compare(1,command(1,"replace",[dict(PUT,v="y"*12288)]))
        # Rolling back the second savepoint must restore the freelist,
        # newly appended pages and previous rows before the next item.
        self.compare(2,command(2,ops=[big]),
            command(3,"late",[DELETE,dict(PUT,v="z"*9000)],[dict(kind="bad")]),
            command(3,"after",[dict(PUT,k="second",v="v"*5000)]))
        self.compare(4,command(4,ops=[DELETE,dict(DELETE,k="second")]))
        with closing(sqlite3.connect(self.path)) as db:
            pages = db.execute("PRAGMA page_count").fetchone()[0]
            self.assertGreater(pages,12)
            self.assertEqual(db.execute("PRAGMA freelist_count").fetchone()[0],pages-12)
        self.compare(5,command(5,ops=[big]))
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(db.execute("PRAGMA page_count").fetchone()[0],pages)

    def test_split(self):
        # Split both the rowid table and the primary index, then collapse
        # them again without disturbing a KV row on the same shard.
        with closing(sqlite3.connect(self.path,isolation_level=None)) as other:
            for db in (self.con,other):
                db.execute("INSERT INTO worker_kv VALUES('worker','binding','k',zeroblob(6000),'bytes',0,0)")
        ops = [dict(PUT,k=str(i)+"k"*140,v="x"*160) for i in range(33)]
        self.compare(0,command(0,ops=ops))
        with closing(sqlite3.connect(self.path)) as db:
            for name in ("memory_state","sqlite_autoindex_memory_state_1"):
                self.assertGreater(db.execute("SELECT count(*) FROM dbstat WHERE name=?",(name,)).fetchone()[0],1)
        self.compare(1,command(1,ops=[dict(DELETE,k=op["k"]) for op in ops]))

    def test_interrupted(self):
        batch = [command(0,"one",[PUT],EFFECTS),command(1,"two",[dict(PUT,v="last")],EFFECTS)]
        before = self.tables(self.path)
        stock(self.con,0,batch)
        after = self.tables(self.ref)
        trace = self.root/"trace"
        def attempt(label,inject=None):
            data = self.root/label
            data.mkdir()
            run(data,"init",MAIN)
            flags = ["-e","inject="+inject] if inject else []
            p = subprocess.run(["strace","-qq","-o",trace,"-e","trace=fsync,pwrite64",
                *flags,*CMD,"disposable-storage","raw",*arguments(0,batch)],cwd=data,
                capture_output=True,timeout=10)
            return p,shard(data,MAIN)
        p,path = attempt("normal")
        self.assertEqual((p.returncode,self.tables(path)),(0,after))
        lines = trace.read_text().splitlines()
        sizes = [int(s.split(" = ")[-1]) for s in lines if s.startswith("pwrite64(")]
        self.assertEqual(sizes[-20:],[24,4096]*10)
        syncs = sum(s.startswith("fsync(") for s in lines)
        self.assertGreater(syncs,0)
        end = len(sizes)
        for i,(fault,expected) in enumerate([
            (f"pwrite64:signal=SIGKILL:when={end-6}",before),
            (f"pwrite64:error=ENOSPC:when={end}",before),
            (f"fsync:signal=SIGKILL:when={syncs}",after),
            (f"fsync:error=EIO:when={syncs}",after)]):
            with self.subTest(fault=fault):
                p,path = attempt(f"cut{i}",fault)
                self.assertIn("SIGKILL" if "SIGKILL" in fault else "INJECTED",trace.read_text())
                self.assertEqual(p.returncode,-9 if "SIGKILL" in fault else 0)
                self.assertEqual(p.stdout,b"" if "SIGKILL" in fault else b"0\n2\n2\n")
                self.assertEqual(self.tables(path),expected)
