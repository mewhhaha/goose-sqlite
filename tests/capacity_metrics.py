"""Linux child peak RSS and end-to-end DD cache timing on a disposable stock tree."""
from contextlib import closing
import json
from pathlib import Path
import random
import resource
import sqlite3
import statistics
from tempfile import TemporaryDirectory
import time

from dd_cache import payload
from dd_storage import run


def measure(root, path, keys):
    # Run as an isolated process. Only the native DD executable is a child.
    with closing(sqlite3.connect(path,isolation_level=None)) as db:
        db.execute("BEGIN")
        db.executemany("INSERT INTO cache_entries VALUES(?,?,200,'{}',?,'',NULL,1)",
                       [(*key,key[1].encode()*3) for key in keys])
        db.commit()
        if db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()!=(0,0,0):
            raise RuntimeError("initial checkpoint")
        pages, = db.execute("PRAGMA page_count").fetchone()
        if not 64<pages<=128:
            raise RuntimeError("unexpected stock tree geometry")
        times = {"delete":[],"put":[]}
        body = bytes(range(256))*2
        for key in keys[:7]:
            for action,args in (("delete",()),("put",(payload(body),))):
                start = time.perf_counter_ns()
                reply = run(root,"cache",action,*key,*args)
                times[action].append((time.perf_counter_ns()-start)/1e6)
                expected = [] if action=="delete" else [(body,)]
                got = db.execute("SELECT body FROM cache_entries WHERE namespace=? AND cache_key=?",key).fetchall()
                if reply!=b"1\n" or got!=expected:
                    raise RuntimeError("cache mismatch")
            if not json.loads(run(root,"checkpoint"))["checkpoint"]["cache"]:
                raise RuntimeError("incomplete DD checkpoint")
        if db.execute("PRAGMA integrity_check").fetchall()!=[("ok",)]:
            raise RuntimeError("stock integrity failure")
    return dict(rows=len(keys),stock_pages=pages,final_bytes=path.stat().st_size,
                child_maxrss_kib=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss,
                median_ms={k:round(statistics.median(v),3) for k,v in times.items()},runs_each=7)


if __name__=="__main__":
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        run(root,"init")
        keys = [("ns",f"{i:04d}/"+"p"*151) for i in range(360)]
        random.Random(7890).shuffle(keys)
        print(json.dumps(measure(root,root/"cache.db",keys)))
