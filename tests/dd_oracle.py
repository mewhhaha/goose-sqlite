"""DD reference behavior, isolated from the candidate. Live DD statements run only on stock SQLite."""
import base64
from contextlib import closing
from hashlib import sha256
import json
from pathlib import Path
import shutil
import sqlite3
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

ROOT = Path(__file__).resolve().parents[1]
STRACE = shutil.which("strace") or "strace"
CLI = ROOT / "out/goose-sqlite"
TABLES = ["state_floor", "worker_kv", "memory_state", "memory_meta",
          "memory_commands", "memory_outbox"]


def parameters(data):
    """Decode DD's little-endian SqlParams frame, refusing partial fields."""
    if not data:
        return []
    count, = struct.unpack_from("<I", data)
    pos = 4
    args = []
    for _ in range(count):
        tag = data[pos]
        pos += 1
        if tag == 0:
            value = None
        elif tag in (1, 2):
            value, = struct.unpack_from("<q" if tag == 1 else "<d", data, pos)
            pos += 8
        elif tag in (3, 4):
            size, = struct.unpack_from("<I", data, pos)
            pos += 4
            raw = data[pos:pos+size]
            value = raw.decode() if tag == 3 else raw
            pos += size
        else:
            raise ValueError("unknown parameter tag")
        args.append(value)
    if pos != len(data):
        raise ValueError("invalid parameter length")
    return args


def result(rows, columns):
    buf = bytearray(struct.pack("<II", len(rows), columns))
    for row in rows:
        for value in row:
            if value is None:
                buf.append(0)
            elif isinstance(value, int):
                buf.extend(struct.pack("<Bq", 1, value))
            elif isinstance(value, float):
                buf.extend(struct.pack("<Bd", 2, value))
            else:
                text = isinstance(value, str)
                data = value.encode() if text else value
                buf.extend(struct.pack("<BI", 3 if text else 4, len(data)))
                buf.extend(data)
    return buf


def execute(conn,op,sql,args):
    cur = conn.execute(sql,args)
    rows = cur.fetchall()
    if op == b"Q":
        return len(rows),result(rows,len(cur.description))
    if op == b"E":
        return conn.execute("SELECT changes()").fetchone()[0],b""
    raise ValueError("unexpected SQL operation")


def route(*parts):
    buf = b"".join(struct.pack(">Q", len(p)) + p for p in parts)
    return sha256(buf).digest()[0] & 31


def group_result(line):
    tag, floor, committed, data = line.rstrip(b"\n").split(b" ")
    if tag != b"GROUP":
        raise ValueError("unexpected group result")
    return int(floor), int(committed), base64.b64decode(data, validate=True)


def replies(*items):
    return b"".join(b"\xff"*4 if item is None else struct.pack("<I", len(item))+item
                    for item in items)


GROUP = (7, 3, replies(b'[{"seq":1}]', None, b'["next"]', b'{"replay":"saved"}', b'{}'))
REPLAY = (7, 0, replies(b'{"replay":"saved"}', None))


class StockContract(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.handles = {}
        self.shard = route(b"w", b"b", b"k")
        self.path = self.root / f"fixture/state/shard-{self.shard:02d}.db"
        self.run_consumer()

    def connect(self, path):
        db = sqlite3.connect(path, isolation_level=None, timeout=0.5)
        self.addCleanup(db.close)
        return db

    def run_consumer(self, *args):
        self.group = None
        all_shards = args[:1] == ("routes",)
        cache = args[:1] in (("cache",), ("cache-reopen",))
        # Only this stock oracle receives SQL. The CLI receives a DELETE snapshot.
        with subprocess.Popen([ROOT / "out/dd-consumer", *args], cwd=self.root,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
            try:
                for line in p.stdout:
                    if line.startswith(b"GROUP "):
                        self.assertIsNone(self.group)
                        self.assertFalse(self.handles[3].in_transaction)
                        self.group = group_result(line)
                        continue
                    if line.startswith(b"DONE "):
                        self.assertEqual(int(line[5:]), self.shard)
                        break
                    op, db, sql, params = line.rstrip(b"\n").split(b" ")
                    sql = base64.b64decode(sql, validate=True).decode()
                    args = parameters(base64.b64decode(params, validate=True))
                    payload = b""
                    if op == b"O":
                        path = self.root / sql
                        self.assertTrue(path.resolve().is_relative_to(self.root))
                        path.parent.mkdir(parents=True, exist_ok=True)
                        rc = len(self.handles) + 1
                        self.handles[rc] = self.connect(path)
                    elif op in (b"Q", b"E"):
                        conn = self.handles[int(db)]
                        rc,payload = execute(conn,op,sql,args)
                    else:
                        self.fail(f"unexpected operation {op}")
                    p.stdin.write(str(rc).encode() + b" " + base64.b64encode(payload) + b"\n")
                    p.stdin.flush()
                else:
                    self.fail("DD did not finish the reference trace")
                self.assertEqual(p.wait(timeout=5), 0)
            finally:
                if p.poll() is None:
                    p.kill()
        self.assertEqual(len(self.handles), 2 if cache else 34 if all_shards else 3)
        self.assertTrue((self.root / "fixture/cache.db" if cache else self.path).exists())
        self.db = self.handles[2 if cache else 3 + self.shard if all_shards else 3]
        self.assertEqual(self.db.execute("PRAGMA journal_mode").fetchone(), ("wal",))
        self.assertEqual(self.db.execute("PRAGMA synchronous").fetchone(), (2,))

    def test_memory_group(self):
        for mode, expected in [("group", GROUP), ("replay-group", REPLAY)]:
            for conn in self.handles.values():
                conn.close()
            self.handles.clear()
            self.run_consumer(mode)
            self.assertEqual(self.group, expected)
            self.assertEqual(self.db.execute("SELECT * FROM state_floor").fetchall(), [(1,7)])
            self.assertEqual(self.db.execute("SELECT item_key,value,version FROM memory_state ORDER BY item_key").fetchall(),
                             [("x",b"final",6), ("z",b"last",7)])
            self.assertEqual(self.db.execute("SELECT idempotency_key,result_blob,revision FROM memory_commands ORDER BY revision").fetchall(),
                             [("id",b"ok",4), ("g1",b"saved",5), ("g2",b"second",6), ("g3",b"third",7)])
            self.assertEqual(self.db.execute("SELECT effect_id,payload_blob FROM memory_outbox ORDER BY revision,ordinal").fetchall(),
                             [("4:0",b"a"), ("4:1",b"b"), ("5:0",b"A"), ("5:1",b"B"),
                              ("6:0",b"C"), ("7:0",b"D")])
            self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])

    def test_dd_operations(self):
        self.check_dd_operations()

    def check_dd_operations(self):
        all_rows = lambda sql: self.db.execute(sql).fetchall()
        self.assertEqual(all_rows("SELECT * FROM state_floor"), [(1, 4)])
        self.assertEqual(all_rows("SELECT * FROM worker_kv"), [("w","b","k",b"latest","text",0,3)])
        self.assertEqual(all_rows("SELECT * FROM memory_state"), [("w","b","k","x",b"one","v1",0,4)])
        self.assertEqual(all_rows("SELECT * FROM memory_meta"), [("w","b","k",4,1)])
        self.assertEqual(all_rows("SELECT * FROM memory_commands"), [("w","b","k","id",b"ok",4)])
        self.assertEqual(all_rows("""SELECT effect_id,revision,ordinal,kind,payload_blob,status,
                                  attempt_count FROM memory_outbox ORDER BY ordinal"""),
                         [("4:0",4,0,"log",b"a","pending",0), ("4:1",4,1,"log",b"b","pending",0)])
        self.assertEqual(self.handles[2].execute("SELECT cache_key FROM cache_entries").fetchall(),
                         [("live",)])
        self.assertEqual(all_rows("PRAGMA integrity_check"), [("ok",)])

    def test_goose_shard_reopen(self):
        # Obtain expected DDL independently from the empty-directory DD run.
        query = "SELECT rowid,* FROM sqlite_schema ORDER BY rowid"
        expected = self.db.execute(query).fetchall()
        for conn in self.handles.values():
            conn.close()
        self.handles.clear()
        self.root = self.root / "goose"
        self.path = self.root / f"fixture/state/shard-{self.shard:02d}.db"
        self.path.parent.mkdir(parents=True)
        made = subprocess.run([CLI, "create-shard"], check=True, capture_output=True, timeout=5)
        self.assertEqual(len(made.stdout), 12 * 4096)
        with self.path.open("xb") as f:
            f.write(made.stdout)
        with closing(sqlite3.connect(self.path)) as initial:
            self.assertEqual(initial.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            self.assertEqual(initial.execute(query).fetchall(), expected)
            self.assertEqual(initial.execute("SELECT * FROM state_floor").fetchall(), [(1, 0)])
            for table in TABLES[1:]:
                self.assertEqual(initial.execute(f"SELECT * FROM {table}").fetchall(), [])
        self.run_consumer()
        self.check_dd_operations()
        for conn in self.handles.values():
            conn.close()
        self.handles.clear()
        self.run_consumer("reopen")
        self.assertEqual(self.db.execute("SELECT * FROM state_floor").fetchall(), [(1, 5)])
        self.assertEqual(self.db.execute("SELECT value,version FROM worker_kv").fetchall(),
                         [(b"after restart", 5)])
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])

    def test_backup_snapshot(self):
        self.assertTrue(Path(str(self.path) + "-wal").stat().st_size > 32)
        raw = subprocess.run([CLI, "schema"], input=self.path.read_bytes(), capture_output=True)
        self.assertGreater(raw.returncode, 0)
        self.assertIn(b"WAL", raw.stderr)
        other = self.connect(self.path)
        other.execute("BEGIN IMMEDIATE")
        other.execute("UPDATE worker_kv SET value=X'00'")
        path = self.root / "backup.db"
        with closing(sqlite3.connect(path, isolation_level=None)) as dest:
            self.db.backup(dest)
            self.assertEqual(dest.execute("PRAGMA journal_mode=DELETE").fetchone(), ("delete",))
            self.assertEqual(dest.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
        other.rollback()
        self.assertEqual(self.db.execute("PRAGMA journal_mode").fetchone(), ("wal",))
        self.assertEqual(self.db.execute("SELECT value FROM worker_kv").fetchone(), (b"latest",))
        schema = self.db.execute("SELECT rowid,* FROM sqlite_schema ORDER BY rowid").fetchall()
        self.assertEqual([r[2] for r in schema if r[1] == "table"], TABLES)
        self.assertEqual([r[2] for r in schema if r[1] == "index"],
                         [f"sqlite_autoindex_{name}_1" for name in TABLES[1:]])
        for name in ["sqlite_schema", *TABLES]:
            args = ["schema"] if name == "sqlite_schema" else ["rows", name]
            scan = subprocess.run([CLI, *args], input=path.read_bytes(), capture_output=True,
                                  check=True, timeout=5)
            got = [json.loads(line) for line in scan.stdout.splitlines()]
            expected = []
            for key, *fields in self.db.execute(f"SELECT rowid,* FROM {name} ORDER BY rowid"):
                if name == "state_floor":
                    fields[0] = None
                values = [{"blob": x.hex().upper()} if isinstance(x, bytes) else x for x in fields]
                expected.append({"rowid": key, "values": values})
            self.assertEqual(got, expected, name)

    def test_stage_stock_shard(self):
        # Input schema, indexes, content and page packing are all stock-generated.
        source = self.root / "stock.db"
        with closing(sqlite3.connect(source, isolation_level=None)) as dest:
            self.db.backup(dest)
            self.assertEqual(dest.execute("PRAGMA journal_mode=DELETE").fetchone(), ("delete",))
        before = source.read_bytes()
        key = next(str(i) for i in range(1000) if route(b"w", b"b", str(i).encode()) == self.shard)
        cmd = [CLI, "stage-kv", "image", "4", "w", "b", key, "raw", "ff00"]
        p = subprocess.run(cmd, input=before, capture_output=True, timeout=5)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(source.read_bytes(), before)
        self.assertEqual(p.stdout[4*4096:], before[4*4096:])
        for conn in self.handles.values():
            conn.close()
        self.handles.clear()
        self.root = self.root / "candidate"
        self.path = self.root / f"fixture/state/shard-{self.shard:02d}.db"
        self.path.parent.mkdir(parents=True)
        with self.path.open("xb") as f:
            f.write(p.stdout)
        with closing(sqlite3.connect(self.path)) as staged:
            self.assertEqual(staged.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            self.assertEqual(staged.execute("SELECT * FROM state_floor").fetchall(), [(1,5)])
            self.assertEqual(staged.execute("""SELECT value,version FROM worker_kv
                             WHERE worker='w' AND binding='b' AND key=?""", (key,)).fetchall(),
                             [(b"\xff\x00", 5)])
        self.run_consumer("reopen", key)
        self.assertEqual(self.db.execute("SELECT * FROM state_floor").fetchall(), [(1,6)])
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])

    def test_busy_rollback_and_retry(self):
        other = self.connect(self.path)
        self.db.execute("BEGIN IMMEDIATE")
        self.db.execute("UPDATE state_floor SET version=5")
        self.assertEqual(other.execute("SELECT version FROM state_floor").fetchone(), (4,))
        with self.assertRaises(sqlite3.OperationalError) as failure:
            other.execute("BEGIN IMMEDIATE")
        self.assertEqual(failure.exception.sqlite_errorcode, sqlite3.SQLITE_BUSY)
        self.db.rollback()
        other.execute("BEGIN IMMEDIATE")
        self.assertEqual(other.execute("SELECT version FROM state_floor").fetchone(), (4,))
        other.commit()

    def test_process_kill_and_legacy_reopen(self):
        for conn in self.handles.values():
            conn.close()
        for commit, version in [(False, 4), (True, 5)]:
            # Stop at a handshake, never a timing guess. No connection survives the kill.
            child = """
import sqlite3, sys
db = sqlite3.connect(sys.argv[1], isolation_level=None)
db.execute('PRAGMA synchronous=FULL')
db.execute('BEGIN IMMEDIATE')
db.execute('UPDATE state_floor SET version=5')
db.execute('UPDATE worker_kv SET version=5, value=zeroblob(9000)')
if sys.argv[2] == 'True':
    db.commit()
print('ready',flush=True)
sys.stdin.read()
"""
            with subprocess.Popen([sys.executable, "-c", child, self.path, str(commit)],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
                try:
                    self.assertEqual(p.stdout.readline(), b"ready\n")
                finally:
                    p.kill()
                    p.wait(timeout=5)
            with closing(sqlite3.connect(self.path)) as reopened:
                self.assertEqual(reopened.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
                self.assertEqual(reopened.execute("SELECT version FROM state_floor").fetchone(), (version,))
                expected = (5, bytes(9000)) if commit else (3, b"latest")
                self.assertEqual(reopened.execute("SELECT version,value FROM worker_kv").fetchone(), expected)


if __name__ == "__main__":
    print("REFERENCE ONLY · stock SQLite backs DD operations. Candidate DD gate BLOCKED.", flush=True)
    unittest.main(verbosity=2)
