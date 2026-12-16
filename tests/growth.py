"""Independent SQLite seed and assertions for the first live KV root split."""
from contextlib import closing
import sqlite3

PAGE = 4096
SEED = ("w","b","z",bytes(4040),"text",0,0)
PUT = ("w","b","k",b"candidate","text",0,1)


def seed(test, path):
    with closing(sqlite3.connect(path)) as db:
        db.execute("INSERT INTO worker_kv VALUES (?,?,?,?,?,?,?)", SEED)
        db.commit()
        test.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
        test.assertEqual(db.execute("SELECT unused FROM dbstat WHERE name='worker_kv'").fetchall(), [(27,)])
    test.assertEqual(path.stat().st_size, 12*PAGE)
    return path.read_bytes()


def verify(test, path, original, committed):
    with closing(sqlite3.connect(f"file:{path}?mode=rw",uri=True,timeout=0)) as db:
        test.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
        test.assertEqual(db.execute("SELECT * FROM state_floor").fetchall(), [(1,int(committed))])
        test.assertEqual(db.execute("SELECT rowid,* FROM worker_kv ORDER BY rowid").fetchall(),
                         [(1,*SEED)]+([(2,*PUT)] if committed else []))
        test.assertEqual(db.execute("""SELECT key,rowid FROM worker_kv
                           INDEXED BY sqlite_autoindex_worker_kv_1 ORDER BY worker,binding,key""").fetchall(),
                         ([("k",2)] if committed else [])+[("z",1)])
        test.assertEqual(db.execute("""SELECT pageno,pagetype FROM dbstat
                         WHERE name='worker_kv' ORDER BY pageno""").fetchall(),
                         [(3,"internal"),(13,"leaf"),(14,"leaf")] if committed else [(3,"leaf")])
    test.assertEqual(path.stat().st_size,(14 if committed else 12)*PAGE)
    if not committed:
        test.assertEqual(path.read_bytes(),original)
