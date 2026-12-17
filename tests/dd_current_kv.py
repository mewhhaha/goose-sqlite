"""Compare current DD's range and encoded-value statements with stock SQLite."""
from pathlib import Path
import sqlite3
import struct
import subprocess
import sys
import tempfile


def compare(exe, work):
    path = "shard-00.db"
    db = sqlite3.connect(work / path)
    db.execute("PRAGMA journal_mode=WAL")
    db.executescript(exe.with_name("dd-state_shard.sql").read_text())
    keys = ["", "a", "ab", "ac", "a\\", "a\U0010ffff", "b", "é"]
    for version, key in enumerate(keys, 1):
        db.execute("INSERT INTO worker_kv VALUES('worker','binding',?,?,?,?,?)",
                   (key, b"\x00\xff", "binary", int(key == "ab"), version))
    db.execute("UPDATE state_floor SET version=?", (len(keys),))
    db.commit()

    def check(sql, *args):
        rows = db.execute(sql, ("worker", "binding", *args))
        fields = [v.encode() if isinstance(v, str) else v for row in rows for v in row]
        expected = b"".join(struct.pack("<I", len(field)) + field for field in fields)
        output = subprocess.check_output(
            [exe, "--allow-files", ".", "--", "current-kv", path, sql, *map(str, args)],
            cwd=work, timeout=15)
        assert output == expected, (sql, args, expected, output)

    query = "SELECT key FROM worker_kv WHERE worker=?1 AND binding=?2 AND deleted=0 AND key"
    check(query + ">=?3 ORDER BY key LIMIT ?4", "", 2)
    check(query + ">?3 ORDER BY key LIMIT ?4", "", 2)
    check(query + ">=?3 AND key<(?5||x'ff') ORDER BY key LIMIT ?4", "a", 2, "a")
    check(query + ">?3 AND key<(?5||x'ff') ORDER BY key LIMIT ?4", "ac", 2, "a")
    point = "SELECT value, encoding FROM worker_kv WHERE worker = ? AND binding = ? AND key = ? AND deleted = 0"
    for key in ("a", "ab", "absent"):
        check(point, key)
    assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
    db.close()
    print("Current DD KV range and encoded-value projections passed")


if __name__ == "__main__":
    if not __debug__:
        sys.exit("enable assertions")
    with tempfile.TemporaryDirectory() as tmp:
        compare(Path(sys.argv[1]).resolve(), Path(tmp))
