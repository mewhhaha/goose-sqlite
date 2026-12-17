"""Differential checks against the stock SQLite shell, using only temp databases."""
import json
import random
import sqlite3
import struct
from freelist import audit
from contextlib import closing
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "out" / "goose-sqlite"


def sqlite(path, sql):
    return subprocess.run(
        ["sqlite3", "-batch", "-bail", "-init", "/dev/null", "-json", path],
        input=sql.encode(), capture_output=True, check=True, timeout=20
    ).stdout


def query(path, sql):
    return json.loads(sqlite(path, sql) or b"[]")


def blob(value):
    return None if value is None else {"blob": value}


class TestReader(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "fixture.db"

    def create(self, sql):
        sqlite(self.path, sql)
        self.assertEqual(query(self.path, "PRAGMA integrity_check;"), [{"integrity_check": "ok"}])
        self.image = self.path.read_bytes()

    def scan(self, *args):
        p = subprocess.run([CLI, *args], input=self.image, capture_output=True, timeout=10)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stderr, b"")
        return [json.loads(line) for line in p.stdout.splitlines()]

    def reject(self, image, message, *args):
        p = subprocess.run([CLI, *args], input=image, capture_output=True, timeout=5)
        self.assertGreater(p.returncode, 0)
        self.assertIn(b"goose-sqlite: " + message.encode(), p.stderr)

    def compare(self, name, projection, transform=lambda values: values):
        expected = query(self.path, f'SELECT rowid AS k,{projection} FROM "{name}" ORDER BY rowid;')
        actual = self.scan("rows", name)
        self.assertEqual(len(actual), len(expected))
        for got, row in zip(actual, expected):
            key = row.pop("k")
            values = transform(list(row.values()))
            self.assertEqual(got, {"rowid": key, "values": values})
            # JSON numeric equality alone would miss integer-vs-real regressions.
            self.assertEqual(list(map(type, got["values"])), list(map(type, values)))

    def check_schema(self):
        expected = query(self.path, "SELECT rowid,* FROM sqlite_schema ORDER BY rowid;")
        self.assertEqual(self.scan("schema"), [
            {"rowid": r.pop("rowid"), "values": list(r.values())} for r in expected
        ])

    def test_dd_and_all_serial_types(self):
        self.create((ROOT / "tests" / "fixture.sql").read_text())
        self.assertEqual(self.image[100], 5)  # interior page one
        self.check_schema()
        self.compare("empty", "*")
        self.compare("state_floor", "NULL, version")
        example = subprocess.run([ROOT / "out" / "example"], input=self.image,
                                 capture_output=True, check=True, timeout=5)
        self.assertEqual(example.stdout.strip(), b"4001")
        self.compare("worker_kv", "worker,binding,key,hex(value),encoding,deleted,version",
                     lambda v: [*v[:3], blob(v[3]), *v[4:]])
        # Hex protects embedded NULs from the shell's JSON text rendering.
        self.compare("samples", """NULL,number,ratio,
                     iif(label IS NULL,NULL,hex(label)) AS l,
                     iif(data IS NULL,NULL,hex(data)) AS b""",
                     lambda v: [*v[:3], None if v[3] is None else bytes.fromhex(v[3]).decode(),
                                blob(v[4])])
        for name in ("missing", "labels", "labels_only"):
            self.reject(self.image, "table not found", "rows", name)
        self.reject(self.image, "expected rowid table", "rows", "keyed")
        self.assertEqual(self.path.read_bytes(), self.image)

    def test_page_sizes_and_wide_header(self):
        cols = ",".join(f"c{i}" for i in range(150))
        values = ",".join(map(str, range(150)))
        for size in (512, 1024, 2048, 4096, 8192, 16384, 32768, 65536):
            with self.subTest(page_size=size):
                self.path = self.path.with_name(f"{size}.db")
                self.create(f"""PRAGMA page_size={size};
                    CREATE TABLE "wide table"({cols});
                    INSERT INTO "wide table" VALUES({values});
                    CREATE TABLE empty(x);""")
                self.check_schema()
                self.compare("wide table", "*")
                self.compare("empty", "*")

    def test_overflow_boundaries(self):
        sizes = [0, 1, 39, 57, 58, 473, 474, 475, 505, 543, 544, 545, 981, 982, 983, 8192]
        self.create("PRAGMA page_size=512; CREATE TABLE t(b);"
                    + "".join(f"INSERT INTO t VALUES(randomblob({n}));" for n in sizes))
        self.compare("t", "hex(b)", lambda v: [blob(v[0])])

    def test_unsupported_images_and_values(self):
        for name, sql, message in [
            ("wal", "PRAGMA journal_mode=WAL;", "WAL"),
            ("utf16", "PRAGMA encoding='UTF-16le';", "expected schema"),
        ]:
            self.path = self.path.with_name(f"{name}.db")
            self.create(sql + "CREATE TABLE t(x);")
            self.reject(self.image, message, "schema")
        self.path = self.path.with_name("infinite.db")
        self.create("CREATE TABLE t(x); INSERT INTO t VALUES(1e999);")
        self.reject(self.image, "unsupported non-finite REAL", "rows", "t")

    def test_headers(self):
        self.create("CREATE TABLE t(x);")
        self.reject(b"", "bad SQLite header", "schema")
        self.reject(self.image[:-1], "inconsistent", "schema")
        for offset, patch, message in [
            (0, b"X", "bad SQLite header"), (16, b"\x03\x00", "bad page size"),
            (18, b"\x02\x02", "WAL"), (21, b"\0", "bad payload fractions"),
            (59, b"\x02", "expected schema"), (95, b"\xff", "inconsistent"),
            (103, b"\xff\xff", "bad cell area"), (108, b"\0\0", "bad cell pointer"),
        ]:
            changed = bytearray(self.image)
            changed[offset:offset+len(patch)] = patch
            self.reject(changed, message, "schema")

    def test_record_errors(self):
        self.create("PRAGMA page_size=512; CREATE TABLE t(x); INSERT INTO t VALUES('A');")
        # Cell [payload length, rowid, header size, serial type, ASCII A].
        self.assertEqual(self.image[-5:], bytes([3, 1, 2, 15, 65]))
        for pos, byte, message in [
            (-5, 127, "short local"), (-3, 4, "bad record header"),
            (-2, 10, "bad serial"), (-2, 11, "bad serial"),
            (-2, 128, "bad serial"), (-2, 0, "extra record"),
            (-2, 17, "short record"), (-1, 255, "invalid UTF-8"),
        ]:
            changed = bytearray(self.image)
            changed[pos] = byte
            self.reject(changed, message, "rows", "t")
        self.reject(self.image[:-5] + b"\x80"*5, "bad or oversized", "rows", "t")

    def test_cycles_and_truncated_links(self):
        self.create("""PRAGMA page_size=512; CREATE TABLE t(x);
                    INSERT INTO t VALUES(zeroblob(2000));""")
        self.assertEqual(int.from_bytes(self.image[1020:1024], "big"), 3)
        for link in (0, 2, 3, 99999):
            changed = bytearray(self.image)
            changed[1024:1028] = link.to_bytes(4, "big")
            self.reject(changed, "bad or repeated overflow", "rows", "t")
        self.reject(self.image[:-512] + b"\0\0\0\x03" + self.image[-508:],
                    "long overflow", "rows", "t")
        self.path = self.path.with_name("tree.db")
        self.create("""PRAGMA page_size=512; CREATE TABLE t(x);
                    INSERT INTO t VALUES(zeroblob(300)), (zeroblob(300));""")
        self.assertEqual(self.image[512], 5)
        changed = bytearray(self.image)
        changed[520:524] = (2).to_bytes(4, "big")
        self.reject(changed, "bad or repeated tree", "rows", "t")


class TestWriter(unittest.TestCase):
    schema = "CREATE TABLE entries(id INTEGER PRIMARY KEY, label TEXT NOT NULL, data BLOB NOT NULL)"

    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)

    def create(self, name, rows, pages=2):
        args = [field for key, label, data in rows for field in (str(key), label, data.hex())]
        p = subprocess.run([CLI, "create", *args], stdin=subprocess.DEVNULL,
                           capture_output=True, check=True, timeout=5)
        self.assertEqual(p.stderr, b"")
        self.assertEqual(len(p.stdout), 4096*pages)
        path = self.directory / name
        with path.open("xb") as f:
            f.write(p.stdout)
        self.check_image(path, rows)
        self.assertEqual(path.read_bytes(), p.stdout)
        return path

    def check_image(self, path, rows):
        self.assertEqual(query(path, "PRAGMA integrity_check;"), [{"integrity_check": "ok"}])
        self.assertEqual(query(path, "SELECT sql FROM sqlite_schema;"), [{"sql": self.schema}])
        actual = query(path, """SELECT id,label,hex(data) AS b,typeof(id) AS i,
                              typeof(label) AS t,typeof(data) AS d FROM entries ORDER BY id;""")
        self.assertEqual(actual, [
            dict(id=k, label=l, b=b.hex().upper(), i="integer", t="text", d="blob")
            for k, l, b in rows
        ])
        with path.open("rb") as f:
            scan = subprocess.run([CLI, "rows", "entries"], stdin=f, capture_output=True,
                                  check=True, timeout=5)
        self.assertEqual([json.loads(line) for line in scan.stdout.splitlines()], [
            {"rowid": k, "values": [None, l, blob(b.hex().upper())]} for k, l, b in rows
        ])

    def test_goose_to_sqlite_and_back(self):
        keys = [-2**63, -1, 0, 1]
        for shift in range(7, 57, 7):
            keys.extend([2**shift - 1, 2**shift])
        keys.append(2**63 - 1)
        rows = [(k, f"🪿 '{k}'\n", bytes([i, 0, 255])) for i, k in enumerate(keys)]
        original = self.create("goose.db", rows)
        # Let stock SQLite split pages and allocate overflow on a disposable copy.
        copy = self.directory / "copy.db"
        copy.write_bytes(original.read_bytes())
        sqlite(copy, """UPDATE entries SET label='updated',data=zeroblob(9000) WHERE id=-1;
                     DELETE FROM entries WHERE id=0;
                     INSERT INTO entries VALUES(2,'new',X'00FF');""")
        changed = [row for row in rows if row[0] not in (-1, 0)]
        changed.extend([(-1, "updated", bytes(9000)), (2, "new", b"\x00\xff")])
        self.check_image(copy, sorted(changed))
        self.check_image(original, rows)

    def test_sqlite_to_goose_to_new_image(self):
        stock = self.directory / "stock.db"
        sqlite(stock, f"""PRAGMA page_size=512; {self.schema};
               INSERT INTO entries VALUES(99,'',X''),(-9,'雪',X'00A0'),(0,'abc',X'12');""")
        self.assertEqual(query(stock, "PRAGMA integrity_check;"), [{"integrity_check": "ok"}])
        before = stock.read_bytes()
        p = subprocess.run([CLI, "rows", "entries"], input=before, capture_output=True,
                           check=True, timeout=5)
        rows = []
        for line in p.stdout.splitlines():
            record = json.loads(line)
            alias, label, data = record["values"]
            self.assertIsNone(alias)
            rows.append((record["rowid"], label, bytes.fromhex(data["blob"])))
        self.assertEqual(rows, [(-9, "雪", b"\x00\xa0"), (0, "abc", b"\x12"), (99, "", b"")])
        self.create("rebuilt.db", rows)
        self.assertEqual(stock.read_bytes(), before)

    def test_capacity(self):
        self.create("empty.db", [])
        self.create("serial.db", [(n, "a"*n, bytes(n)) for n in (0, 57, 58, 60, 61, 127, 128)])
        # Five header bytes + 4056 text bytes = maximum local payload (4096 - 35).
        self.create("limit.db", [(0, "x"*4056, b"")])
        self.create("spill.db", [(0, "x"*4057, b"")], pages=3)
        # 8 header bytes, 128 8-byte rows, 340 9-byte rows and 4 extra text bytes.
        full = [(n, "abcd" if n == 0 else "", b"") for n in range(468)]
        self.create("packed.db", full)
        self.create("split.db", full+[(468,"",b"")], pages=4)

    def test_writer_limits(self):
        # The API probe rejects one byte over the record limit and an
        # oversized image before producing the maximum legal record.
        path = self.directory / "maximum.db"
        with path.open("xb") as f:
            subprocess.run([ROOT/"out/writer-limits"],stdout=f,check=True,timeout=30)
        self.assertEqual(query(path, "PRAGMA integrity_check;"), [{"integrity_check":"ok"}])
        self.assertEqual(query(path, "SELECT sum(payload) AS size FROM dbstat WHERE name='entries';"),
                         [{"size":2**24}])
        with closing(sqlite3.connect(f"file:{path}?mode=ro", uri=True)) as db:
            rows = db.execute("SELECT id,label,data FROM entries").fetchall()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0][:2], (0,""))
        self.assertTrue(rows[0][2] == b"\x00" + b"\xa5"*(2**24-9) + b"\xff",
                        "blob changed across overflow pages")

    def test_write_overflow(self):
        # Let stock SQLite choose the local prefix, page count and final
        # fragment independently. For these lengths the header is five bytes.
        shape = """SELECT pagetype,payload FROM dbstat WHERE name='entries'
                   ORDER BY path;"""
        for size in (4061, 4062, 4580, 4581, 4582, 8153, 8154, 8189):
            with self.subTest(payload=size):
                stock = self.directory / f"stock-{size}.db"
                label = "a"*(size-5)
                sqlite(stock, f"""PRAGMA page_size=4096; {self.schema};
                                INSERT INTO entries VALUES(-1,'{label}',x'');""")
                layout = query(stock, shape)
                self.assertEqual(sum(r["payload"] for r in layout), size)
                fresh = self.create(f"fresh-{size}.db", [(-1,label,b"")], pages=1+len(layout))
                self.assertEqual(query(fresh,shape), layout)
        # Spills occur before a split, on the row that causes it and after it.
        # Use nonuniform bytes so duplicate or swapped fragments cannot pass.
        rows = [(i,"雪"*100,bytes((j*17+i)%251 for j in range(29900))) for i in range(10)]
        # Each 30207-byte record keeps 1563 bytes and spills seven full pages.
        path = self.create("mixed.db",rows,pages=1+1+5+70)
        self.assertEqual(query(path, """SELECT count(*) AS n FROM dbstat
                                          WHERE name='entries' AND pagetype='overflow';"""), [{"n":70}])
        sqlite(path, """DELETE FROM entries WHERE id=3;
                       UPDATE entries SET data=x'00' WHERE id=0;
                       INSERT INTO entries VALUES(20,'stock',zeroblob(48000));""")
        self.check_image(path,[(0,rows[0][1],b"\x00")]+rows[1:3]+rows[4:]+[(20,"stock",bytes(48000))])
        self.reject("ids must strictly increase","1","z"*25000,"","1","bad","")

    def test_interior_growth(self):
        # One large local record per leaf. The 274th child forces a second
        # level even with negative rowids requiring all nine separator bytes.
        for count in (2, 273, 274):
            ids = [-2**63+i for i in range(count-1)]+[2**63-1]
            rows = [(key,"x"*2050,bytes([i % 256])) for i,key in enumerate(ids)]
            interior = 3 if count == 274 else 1
            path = self.create(f"tree-{count}.db", rows, pages=1+count+interior)
            self.assertEqual(query(path,"PRAGMA page_count;"), [{"page_count":1+count+interior}])
            self.assertEqual(query(path,"SELECT rootpage FROM sqlite_schema;"), [{"rootpage":2}])
            self.assertEqual(query(path,"SELECT pagetype,count(*) AS n FROM dbstat WHERE name='entries' GROUP BY pagetype ORDER BY pagetype;"),
                             [{"pagetype":"internal","n":interior},{"pagetype":"leaf","n":count}])
            # Require stock point lookup on either side of the parent divider.
            for i in (0, count//2-1, count//2, count-1):
                self.assertEqual(query(path,f"SELECT id FROM entries WHERE id={ids[i]};"), [{"id":ids[i]}])
            sqlite(path, f"DELETE FROM entries WHERE id={ids[0]}; INSERT INTO entries VALUES(0,'gap',x'AA');")
            self.check_image(path, sorted(rows[1:]+[(0,"gap",b"\xaa")]))
        # Fail only after growing the image. No partial bytes may escape.
        self.reject("ids must strictly increase", "1", "x"*2500, "", "2", "x"*2500, "", "2", "", "")

    def reject(self, message, *args):
        p = subprocess.run([CLI, "create", *args], stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=5)
        self.assertGreater(p.returncode, 0)
        self.assertEqual(p.stdout, b"")
        self.assertIn(b"goose-sqlite: " + message.encode(), p.stderr)

    def test_invalid_arguments_emit_no_image(self):
        self.reject("usage", "path.db")
        for bad in ("", "1.0", "9223372036854775808", "-9223372036854775809"):
            self.reject("invalid signed", bad, "name", "")
        self.reject("invalid UTF-8", "1", b"\xff", "")
        self.reject("expected an even number", "0", "", "F")
        self.reject("invalid hex", "1", "", "12", "2", "", "xz")
        for second in ("-1", "0"):
            self.reject("ids must strictly increase", "0", "ok", "", second, "bad", "")


class TestPager(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "shard.db"
        self.base = subprocess.check_output([CLI, "create-shard"], timeout=5)

    def stage(self, image, floor, *fields, error=None, output="image"):
        p = subprocess.run([CLI, "stage-kv", output, str(floor), *fields],
                           input=image, capture_output=True, timeout=5)
        if error is not None:
            self.assertGreater(p.returncode, 0)
            self.assertEqual(p.stdout, b"")
            self.assertIn(error.encode(), p.stderr)
            return
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stderr, b"")
        return p.stdout

    def verify(self, image, floor):
        self.path.write_bytes(image)
        self.assertEqual(query(self.path, "PRAGMA integrity_check;"), [{"integrity_check": "ok"}])
        self.assertEqual(query(self.path, "SELECT version FROM state_floor;"), [{"version": floor}])
        self.assertEqual(self.path.read_bytes(), image)

    def test_kv_index_and_floor(self):
        image = self.base
        identities = [("w","b","z"), ("w","b","a"), ("w","b","雪"), ("w","a","b"),
                      ("a","b","c"), ("w","b","aa"), ("w","b","A"), ("w","b","")]
        identities.extend(("w","b",f"{i:03d}") for i in reversed(range(35)))
        for n, identity in enumerate(identities):
            new = self.stage(image, n, *identity, "raw", "00FF")
            self.assertEqual(new[4*4096:], image[4*4096:])
            self.assertEqual(int.from_bytes(new[24:28], "big"), n + 2)
            self.assertEqual(new[24:28], new[92:96])
            image = new
        n = len(identities)
        self.verify(image, n)
        rows = query(self.path, """SELECT rowid,worker,binding,key FROM worker_kv
                     INDEXED BY sqlite_autoindex_worker_kv_1 ORDER BY worker,binding,key""")
        self.assertEqual([(r["worker"], r["binding"], r["key"], r["rowid"]) for r in rows],
                         sorted((*k, i+1) for i, k in enumerate(identities)))
        tombstone = self.stage(image, n, *identities[0])
        self.verify(tombstone, n+1)
        self.assertEqual(tombstone[3*4096:], image[3*4096:])
        self.assertEqual(query(self.path, """SELECT rowid,deleted,encoding,typeof(value) AS t,
                         hex(value) AS v,version FROM worker_kv WHERE key='z'"""),
                         [dict(rowid=1, deleted=1, encoding="json", t="blob", v="", version=n+1)])
        updated = self.stage(tombstone, n+1, *identities[0], "bytes", "AB00FF")
        self.verify(updated, n+2)
        self.assertEqual(query(self.path, """SELECT rowid,deleted,hex(value) AS v,version
                         FROM worker_kv WHERE key='z'"""),
                         [dict(rowid=1, deleted=0, v="AB00FF", version=n+2)])

    def test_fragmented_index(self):
        self.path.write_bytes(self.base)
        # Leave three noncontiguous freeblocks on a stock primary index leaf.
        keys = [str(i) + "k"*420 for i in range(9)]
        sql = "".join(f"INSERT INTO worker_kv VALUES('w','b','{key}',X'00','raw',0,0);"
                      for key in keys)
        sqlite(self.path, "BEGIN;" + sql + "DELETE FROM worker_kv WHERE rowid IN (2,4,6); COMMIT;")
        before = self.path.read_bytes()
        old = before[3*4096:4*4096]
        self.assertNotEqual(old[1:3], b"\x00\x00")
        self.assertLess(int.from_bytes(old[5:7], "big"), 300)
        for key in ("3", "3" + "y"*400):
            updated = self.stage(before, 0, "w", "b", key, "raw", "00ff")
            self.verify(updated, 1)
            index = updated[3*4096:4*4096]
            if len(key) == 1:
                # The short insertion changes only two header fields, the slot
                # array and the new cell. The existing cell area stays verbatim.
                start = int.from_bytes(old[5:7], "big")
                self.assertEqual(index[start:], old[start:])
                self.assertEqual(index[1:3], old[1:3])
                self.assertEqual(index[8:12], old[8:12])
                self.assertEqual(index[14:22], old[12:20])
            else:
                self.assertEqual(index[1:3], b"\x00\x00")  # compaction
            actual = query(self.path, """SELECT key FROM worker_kv
                          INDEXED BY sqlite_autoindex_worker_kv_1 ORDER BY worker,binding,key""")
            self.assertEqual([r["key"] for r in actual],
                             sorted([keys[i] for i in (0,2,4,6,7,8)] + [key]))

    def test_stock_round_trip(self):
        self.path.write_bytes(self.base)
        for width in (7, 15, 23, 31, 47, 62):
            floor = 2**width - 1
            sqlite(self.path, f"""BEGIN IMMEDIATE;
                UPDATE state_floor SET version={floor};
                INSERT OR REPLACE INTO worker_kv(rowid,worker,binding,key,value,encoding,deleted,version)
                VALUES({floor},'w','b','other',X'00','blob',0,{floor});
                COMMIT;""")
            base = self.path.read_bytes()
            image = self.stage(base, floor, "w","b","k","text","6162")
            self.assertEqual(self.path.read_bytes(), base)
            self.verify(image, floor + 1)
            self.assertEqual(query(self.path, "SELECT version FROM worker_kv WHERE key='k';"),
                             [{"version": floor + 1}])
            sqlite(self.path, "UPDATE worker_kv SET value=X'CD' WHERE key='k';")
            read = subprocess.check_output([CLI, "rows", "worker_kv"], input=self.path.read_bytes())
            row, = [json.loads(s) for s in read.splitlines() if json.loads(s)["values"][2] == "k"]
            self.assertEqual(row["values"], ["w","b","k",blob("CD"),"text",0,floor+1])

    def test_stock_hot_journal_recovery(self):
        # Cover a new key (index dirtied) and replacement (index unchanged).
        before = self.stage(self.base, 0, "w", "b", "old", "text", "61")
        for key, dirty in [("new", [2, 3, 4, 1]), ("old", [2, 3, 1])]:
            args = (before, 1, "w", "b", key, "raw", "00ff")
            after = self.stage(*args)
            journal = self.stage(*args, output="journal")
            self.assertEqual(journal[:8], bytes.fromhex("d9d505f920a163d7"))
            self.assertEqual(len(journal), 4096 + len(dirty)*4104)
            self.assertEqual(int.from_bytes(journal[8:12], "big"), len(dirty))
            seed = int.from_bytes(journal[12:16], "big")
            for i, pg in enumerate(dirty):
                pos = 4096 + i*4104
                self.assertEqual(int.from_bytes(journal[pos:pos+4], "big"), pg)
                page = before[(pg-1)*4096:pg*4096]
                self.assertEqual(journal[pos+4:pos+4100], page)
                checksum = (seed + sum(page[3896::-200])) % 2**32
                self.assertEqual(int.from_bytes(journal[pos+4100:pos+4104], "big"), checksum)
            sidecar = Path(str(self.path) + "-journal")
            # Synthesize complete-page prefixes, a torn page and a fully written
            # database before journal deletion. SQLite must undo every such case.
            for prefix in range(len(dirty) + 1):
                with self.subTest(key=key, prefix=prefix):
                    partial = bytearray(before)
                    for pg in dirty[:prefix]:
                        start = 4096*(pg-1)
                        partial[start:start+4096] = after[start:start+4096]
                    if prefix < len(dirty):
                        start = 4096*(dirty[prefix]-1)
                        partial[start:start+512] = after[start:start+512]
                    self.path.write_bytes(partial)
                    with sidecar.open("xb") as f:
                        f.write(journal)
                    self.assertEqual(query(self.path, "PRAGMA integrity_check;"),
                                     [{"integrity_check": "ok"}])
                    self.assertFalse(sidecar.exists())
                    self.assertEqual(self.path.read_bytes(), before)
                    self.assertEqual(query(self.path, "SELECT version FROM state_floor;"),
                                     [{"version": 1}])
            # Once DELETE finalization has happened, stock keeps the new version.
            self.verify(after, 2)
        self.stage(before, 0, "w","b","k", output="journal", error="stale floor")

    def replay(self, image, journal, error=None):
        root = self.path.parent
        (root / "database.copy").write_bytes(image)
        (root / "journal.copy").write_bytes(journal)
        p = subprocess.run([ROOT / "out/replay-example", "--allow-files", ".", "--"],
                           cwd=root, capture_output=True, timeout=5)
        self.assertEqual((root / "database.copy").read_bytes(), image)
        self.assertEqual((root / "journal.copy").read_bytes(), journal)
        if error is None:
            self.assertEqual(p.returncode, 0, p.stderr)
            return p.stdout
        self.assertGreater(p.returncode, 0)
        self.assertEqual(p.stdout, b"")
        self.assertIn(error.encode(), p.stderr)

    def test_stock_spill_replay(self):
        # SQLite alone decides the record order, checksums and segment boundaries.
        # Save a matching pair while the only connection is idle between statements.
        from contextlib import closing
        self.path.write_bytes(self.base)
        with closing(sqlite3.connect(self.path, isolation_level=None)) as stock:
            stock.executescript("""
                PRAGMA journal_mode=DELETE;
                PRAGMA synchronous=FULL;
                PRAGMA cache_size=1;
                PRAGMA cache_spill=1;
                BEGIN IMMEDIATE;
                UPDATE state_floor SET version=1;
                INSERT INTO worker_kv VALUES('a','b','c',X'AA','text',0,1);
                INSERT INTO memory_meta VALUES('w','b','k',1,2);
                INSERT INTO memory_commands VALUES('w','b','k','cmd',X'00',1);
            """)
            partial = self.path.read_bytes()
            journal = Path(str(self.path) + "-journal").read_bytes()
            self.assertNotEqual(partial, self.base)
            self.assertGreaterEqual(journal.count(bytes.fromhex("d9d505f920a163d7")), 2)
            stock.rollback()
        self.assertEqual(self.path.read_bytes(), self.base)
        restored = self.replay(partial, journal)
        self.assertEqual(restored, self.base)
        self.verify(restored, 0)

    def test_index_limits(self):
        # Four long local records per leaf and four promoted entries. A
        # fifth divider would overflow the root before the file cap.
        image = self.base
        for i in range(24):
            image = self.stage(image,i,"w","b",f"{i:02d}"+"q"*990,"raw","")
        self.verify(image,24)
        self.assertEqual(query(self.path,"""SELECT ncell FROM dbstat
                         WHERE name='sqlite_autoindex_worker_kv_1' AND pagetype='internal'"""),
                         [{"ncell":4}])
        # Promote past the original root twice. Stock must see the
        # complete sorted projection including every interior key.
        deep = image
        for i in range(24,130):
            args = deep,i,"w","b",f"{i:03d}"+"q"*989,"raw",""
            grown = self.stage(*args)
            if i in (24,124):
                self.assertEqual(self.replay(grown,self.stage(*args,output="journal")),deep)
            deep = grown
        self.verify(deep,130)
        with closing(sqlite3.connect(self.path)) as db:
            depth = db.execute("""SELECT max(length(path)-length(replace(path,'/','')))
                                  FROM dbstat WHERE name='sqlite_autoindex_worker_kv_1'""").fetchone()
            self.assertEqual(depth,(4,))
            rows = db.execute("""SELECT key,rowid FROM worker_kv INDEXED BY sqlite_autoindex_worker_kv_1
                                 ORDER BY worker,binding,key""").fetchall()
            self.assertEqual(rows,sorted([(f"{i:02d}"+"q"*990,i+1) for i in range(24)]+
                                         [(f"{i:03d}"+"q"*989,i+1) for i in range(24,130)]))
        # An update preserves the preexisting branch and every index leaf.
        changed = self.stage(image,24,"w","b","04"+"q"*990,"raw","ff")
        self.verify(changed,25)
        for entry in query(self.path,"SELECT pageno FROM dbstat WHERE name='sqlite_autoindex_worker_kv_1'"):
            end = entry["pageno"]*4096
            self.assertEqual(changed[end-4096:end],image[end-4096:end])
        root = 3*4096
        first = root + int.from_bytes(image[root+12:root+14],"big")
        for mode in ("ownership","duplicate","divider"):
            bad = bytearray(image)
            if mode == "divider":
                bad[image.index(b"qqqq",first,root+4096)] ^= 1
            elif mode == "ownership":
                bad[first:first+4] = image[2*4096+8:2*4096+12]
            else:
                bad[first:first+4] = image[root+8:root+12]
            self.stage(bad,24,"w","b","x","raw","00",
                       error="inconsistent KV index" if mode=="divider" else "unsupported shard layout")

    def test_random_indexes(self):
        for seed in (923,2851):
            rng = random.Random(seed)
            image = self.base
            identities = [(rng.choice(["a","ab","雪"]),rng.choice(["bc","c"]),
                           f"{i:04d}-"+"x"*rng.choice([4,56,57,112,119,127,250])) for i in range(135)]
            rng.shuffle(identities)
            trace = identities + rng.choices(identities,k=45)
            with closing(sqlite3.connect(":memory:")) as stock:
                stock.deserialize(self.base)
                for i, key in enumerate(trace):
                    delete = i>=135 and rng.randrange(4)==0
                    blob = b"" if delete else rng.randbytes(rng.randrange(60))
                    enc = "json" if delete else "raw"
                    fields = [*key] if delete else [*key,enc,blob.hex()]
                    image = self.stage(image,i,*fields)
                    stock.execute("""INSERT INTO worker_kv VALUES (?,?,?,?,?,?,?)
                        ON CONFLICT(worker,binding,key) DO UPDATE SET value=excluded.value,
                        encoding=excluded.encoding,deleted=excluded.deleted,version=excluded.version""",
                        (*key,blob,enc,int(delete),i+1))
                    stock.commit()
                    with closing(sqlite3.connect(":memory:")) as actual:
                        actual.deserialize(image)
                        self.assertEqual(actual.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
                        self.assertEqual(actual.execute("SELECT version FROM state_floor").fetchone(),(i+1,))
                        for sql in ("SELECT rowid,* FROM worker_kv NOT INDEXED ORDER BY rowid",
                                    "SELECT worker,binding,key,rowid FROM worker_kv INDEXED BY sqlite_autoindex_worker_kv_1 ORDER BY worker,binding,key"):
                            self.assertEqual(actual.execute(sql).fetchall(),stock.execute(sql).fetchall(),(seed,i))

    def test_shard_growth_bounds(self):
        image = self.base
        for i in range(116):
            args = image,i,"w","b",f"{115-i:03d}","raw",(bytes([i])*2500).hex()
            grown = self.stage(*args)
            self.assertEqual(len(grown),4096*(12 if i==0 else 13+i))
            if i in (1,2,23,24,115):
                self.assertEqual(self.replay(grown,self.stage(*args,output="journal")),image)
            image = grown
        self.path.write_bytes(image)
        self.assertEqual(query(self.path,"PRAGMA integrity_check;"),[{"integrity_check":"ok"}])
        self.assertEqual(query(self.path,"SELECT key,rowid,version FROM worker_kv ORDER BY worker,binding,key;"),
                         [dict(key=f"{i:03d}",rowid=116-i,version=116-i) for i in range(116)])
        self.stage(image,116,"w","b","limit","raw","00"*2500,error="KV page limit")
        for kind in ("child","divider"):
            broken = bytearray(image)
            root = 2*4096
            first = root+int.from_bytes(image[root+12:root+14],"big")
            if kind=="child":
                broken[first:first+4] = (4).to_bytes(4,"big")
            else:
                broken[first+4] ^= 1
            self.stage(broken,116,"w","b","bad",error="unsupported shard layout")

    def test_free_reuse(self):
        # Stock creates a multi-page value. Remove it with a Goose
        # tombstone. Reuse a noncontiguous stock-compatible trunk chain.
        self.path.write_bytes(self.base)
        with closing(sqlite3.connect(self.path)) as db:
            db.execute("UPDATE state_floor SET version=1")
            db.execute("INSERT INTO worker_kv VALUES ('w','b','k',zeroblob(12288),'raw',0,1)")
            db.commit()
            self.assertEqual(audit(self,db),(15,set()))
        original = self.path.read_bytes()
        args = (original,1,"w","b","k")
        free = self.stage(*args)
        self.assertEqual(self.replay(free,self.stage(*args,output="journal")),original)
        self.path.write_bytes(free)
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(audit(self,db),(15,{13,14,15}))
            self.assertEqual(db.execute("SELECT rowid,value,deleted,version FROM worker_kv").fetchone(),(1,b"",1,2))
        # Two trunks, including a zero-leaf trunk. Validate with stock
        # before allocating from it. The payload must span all three.
        mixed = bytearray(free)
        struct.pack_into(">II",mixed,32,14,3)
        struct.pack_into(">II",mixed,13*4096,15,0)
        struct.pack_into(">III",mixed,14*4096,0,1,13)
        self.path.write_bytes(mixed)
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(audit(self,db),(15,{13,14,15}))
        value = bytes(range(256))*48
        args = (mixed,2,"w","b","k","raw",value.hex())
        new = self.stage(*args)
        self.assertEqual(self.replay(new,self.stage(*args,output="journal")),mixed)
        self.path.write_bytes(new)
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(audit(self,db),(15,set()))
            self.assertEqual(db.execute("SELECT rowid,value,deleted,version FROM worker_kv").fetchone(),(1,value,0,3))
            db.execute("UPDATE worker_kv SET value=x'01'")
            db.commit()
            self.assertEqual(audit(self,db),(15,{13,14,15}))
        final = self.stage(self.path.read_bytes(),3,"w","b","k","raw","ab"*5610)
        self.path.write_bytes(final)
        with closing(sqlite3.connect(self.path)) as db:
            n,spare = audit(self,db)
            self.assertEqual((n,len(spare)),(15,2))
            self.assertEqual(db.execute("SELECT value FROM worker_kv").fetchone(),(b"\xab"*5610,))

    def test_free_corruption(self):
        live = self.stage(self.base,0,"w","b","k","raw","ff"*12288)
        free = self.stage(live,1,"w","b","k")
        head, = struct.unpack_from(">I",free,32)
        trunk = (head-1)*4096
        leaf, = struct.unpack_from(">I",free,trunk+8)
        for tag,offset,value in (("root",32,2),("past",32,16),("missing",32,0),
                ("zero",36,0),("short",36,2),("long",36,4),("cycle",trunk,head),
                ("excess",trunk+4,0xffffffff),("self",trunk+8,head),("alias",trunk+8,4),
                ("duplicate",trunk+12,leaf),("orphan",trunk+4,1)):
            with self.subTest(tag=tag):
                bad = bytearray(free)
                struct.pack_into(">I",bad,offset,value)
                self.stage(bad,2,"w","b","k",error="unsupported shard layout")
        # Forge a well-formed empty trunk on the last active spill page.
        bad = bytearray(live)
        struct.pack_into(">II",bad,32,15,1)
        struct.pack_into(">II",bad,14*4096,0,0)
        self.stage(bad,1,"w","b","k",error="unsupported shard layout")

    def test_bad_journal(self):
        args = (self.base, 0, "w", "b", "k", "raw", "0080")
        after = self.stage(*args)
        journal = self.stage(*args, output="journal")
        self.assertEqual(self.replay(after, journal), self.base)
        self.replay(after, journal[:-1], "short journal record")
        for offset, message in [(0, "invalid journal segment"), (19, "geometry"),
                                (23, "sector size"), (4096, "bad journal page"),
                                (4100 + 3896, "checksum"), (len(journal)-1, "checksum")]:
            broken = bytearray(journal)
            broken[offset] ^= 1
            self.replay(after, broken, message)
        duplicate = bytearray(journal)
        duplicate[4100 + 4100:4100 + 4104] = journal[4096:4100]
        self.replay(after, duplicate, "bad journal page")

    def test_rejected_changes(self):
        self.stage(self.base, 1, "w","b","k", error="stale floor")
        # The row fits on page 3, but its PK needs overflow on page 4.
        self.stage(self.base, 0, "w","b","x"*1000,"text","01", error="overflow")
        image = self.stage(self.base, 0, "w","b","z","text","ff")
        bad = bytearray(image)
        bad[4*4096 - 1] ^= 1
        self.stage(bad, 1, "w","b","k", error="inconsistent KV index")
        self.path.write_bytes(image)
        sqlite(self.path, "UPDATE state_floor SET version=0;")
        self.stage(self.path.read_bytes(), 0, "w","b","k", error="invalid KV record")
        sqlite(self.path, "INSERT INTO memory_meta VALUES('w','b','k',9,1);")
        self.stage(self.path.read_bytes(), 0, "w","b","k", error="floor behind Memory")
        sqlite(self.path, "UPDATE state_floor SET version=9223372036854775807;")
        self.stage(self.path.read_bytes(), 2**63-1, "w","b","k", error="version exhausted")
        sqlite(self.path, "CREATE TRIGGER extra AFTER INSERT ON worker_kv BEGIN SELECT 1; END;")
        self.stage(self.path.read_bytes(), 0, "w","b","k", error="unsupported shard layout")


if __name__ == "__main__":
    unittest.main(verbosity=2)
