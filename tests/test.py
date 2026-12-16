"""Differential checks against the stock SQLite shell, using only temp databases."""
import json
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
