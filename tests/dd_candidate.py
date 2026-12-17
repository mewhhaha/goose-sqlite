"""Differential synchronous DD traces against a separate direct-AOT candidate."""
from contextlib import closing
import sqlite3
import re
import random
import select
import time
import subprocess
import unittest

import dd_oracle as oracle
from freelist import audit


class CandidateContract(unittest.TestCase):
    # Share the independent reference transport without inheriting its tests.
    setUp = oracle.StockContract.setUp
    connect = oracle.StockContract.connect
    run_consumer = oracle.StockContract.run_consumer

    def close_stock(self):
        for db in self.handles.values():
            db.close()
        self.handles.clear()

    def snapshot(self):
        self.fixture = self.root / "candidate"
        path = self.fixture / f"fixture/state/shard-{self.shard:02d}.db"
        path.parent.mkdir(parents=True)
        with closing(sqlite3.connect(path, isolation_level=None)) as dest:
            self.db.backup(dest)
            self.assertEqual(dest.execute("PRAGMA journal_mode=DELETE").fetchone(), ("delete",))
            self.assertEqual(self.contents(dest), self.contents(self.db))
        self.assertEqual(self.db.execute("PRAGMA journal_mode").fetchone(), ("wal",))
        return path

    def contents(self, db):
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
        return {name: db.execute(f"SELECT rowid,* FROM {name} ORDER BY rowid").fetchall()
                for name in ["sqlite_schema", *oracle.TABLES]}

    def candidate(self, path, key):
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "disposable", key]
        p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=12)
        self.assertEqual(p.returncode, 0, (p.stderr, p.stdout))
        self.assertEqual(p.stdout, f"DONE {self.shard}\n".encode())
        self.assertEqual(list(path.parent.iterdir()), [path])

    def test_routed_group(self):
        path = self.snapshot()
        key = next(str(n) for n in range(1000)
                   if oracle.route(b"w", b"b", str(n).encode()) == self.shard)
        self.close_stock()
        self.run_consumer("kv", key)
        expected = self.contents(self.db)
        self.assertEqual(expected["state_floor"], [(1, 1, 9)])
        self.assertEqual(expected["worker_kv"], [
            (1,"w","b","k",b"latest","text",0,8), (2,"w","b",key,b"\xff\x00","raw",0,9)])
        self.close_stock()
        inode = path.stat().st_ino
        self.candidate(path, key)
        self.assertEqual(path.stat().st_ino, inode)
        with closing(sqlite3.connect(path)) as actual:
            self.assertEqual(self.contents(actual), expected)
        # Revert to the stock DD build on the exact candidate file. Verify both
        # KV entries and command replay before DD advances the persisted floor.
        self.root = self.fixture
        self.path = path
        self.run_consumer("reopen", key)
        reopened = self.contents(self.db)
        self.assertEqual(reopened["state_floor"], [(1, 1, 10)])
        self.assertEqual(reopened["worker_kv"][0], (1,"w","b","k",b"after restart","text",0,10))
        for table in ["sqlite_schema", *oracle.TABLES[2:]]:
            self.assertEqual(reopened[table], expected[table])

    def test_all_shards(self):
        keys = []
        for idx in range(32):
            parts = (b"a", b"bc") if idx % 2 else (b"ab", b"c")
            keys.append(next(f"δ{n}" for n in range(2000)
                             if oracle.route(*parts, f"δ{n}".encode()) == idx))
        self.close_stock()
        candidate = self.root / "candidate"
        candidate.mkdir()
        self.root = self.root / "reference"
        self.root.mkdir()
        self.path = self.root / f"fixture/state/shard-{self.shard:02d}.db"
        self.run_consumer("routes", *keys)
        expected = [self.contents(self.handles[3+i]) for i in range(32)]
        self.close_stock()

        empty = subprocess.check_output([oracle.CLI, "create-shard"], timeout=5)
        files = [candidate / f"shard-{i:02d}.db" for i in range(32)]
        for path in files:
            path.write_bytes(empty)
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "routes", *keys]
        p = subprocess.run(cmd, cwd=candidate, capture_output=True, timeout=15)
        self.assertEqual(p.returncode, 0, (p.stderr, p.stdout))
        self.assertEqual(sorted(candidate.iterdir()), files)
        for i, path in enumerate(files):
            with closing(sqlite3.connect(path)) as actual:
                self.assertEqual(self.contents(actual), expected[i])
                self.assertEqual(actual.execute("SELECT key,value,version FROM worker_kv").fetchall(),
                                 [(keys[i], keys[i].encode(), 1)])

    def test_reader_isolation(self):
        path = self.snapshot()
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "read"]

        def read(code, value):
            p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=12)
            self.assertEqual(p.returncode, code, p.stderr)
            self.assertEqual(p.stdout, value)

        with closing(sqlite3.connect(path, isolation_level=None)) as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("UPDATE worker_kv SET value=?", (b"changed",))
            read(0, b"latest")
            db.commit()
            read(0, b"changed")
            db.execute("BEGIN EXCLUSIVE")
            read(7, b"")
            db.rollback()
            read(0, b"changed")

    def test_busy_schedule(self):
        path = self.snapshot()
        before = path.read_bytes()
        trace = ["strace", "-qq", "-e", "trace=clock_nanosleep,nanosleep,fcntl"]
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "put"]

        def delays(p):
            return [int(n) for n in re.findall(rb"tv_sec=0, tv_nsec=(\d+)", p.stderr)]

        with closing(sqlite3.connect(path, isolation_level=None)) as db:
            db.execute("BEGIN IMMEDIATE")
            stock = subprocess.run([*trace, "sqlite3", "-cmd", ".timeout 500", path, "BEGIN IMMEDIATE"],
                                   capture_output=True, timeout=10)
            self.assertIn(b"database is locked", stock.stderr)
            schedule = delays(stock)
            self.assertEqual(sum(schedule), 500_000_000)
            expected = []
            for n in range(8):
                if n:
                    expected.append(n * 5_000_000)
                expected.extend(schedule)
            candidate = subprocess.run([*trace, *cmd], cwd=path.parent, capture_output=True, timeout=12)
            self.assertEqual(candidate.returncode, 7, candidate.stderr)
            self.assertEqual(delays(candidate), expected)
            self.assertEqual(path.read_bytes(), before)
            self.assertFalse(path.with_suffix(".db-journal").exists())
            db.rollback()
        # No busy sleeps on a real I/O failure.
        failure = subprocess.run([*trace, "-e", "inject=fcntl:error=EIO:when=1", *cmd],
                                 cwd=path.parent, capture_output=True, timeout=5)
        self.assertIn(b"(INJECTED)", failure.stderr)
        self.assertEqual(failure.returncode, 7)
        self.assertEqual(delays(failure), [])
        self.assertEqual(path.read_bytes(), before)

    def test_reserve_and_upgrade(self):
        path = self.snapshot()
        trace = self.root / "wait.trace"
        cmd = ["strace", "-qq", "-o", trace, "-e", "trace=nanosleep",
               oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "hold"]

        def wait_for_sleep():
            until = time.monotonic() + 3
            while time.monotonic() < until:
                if trace.exists() and "nanosleep(" in trace.read_text():
                    return
                time.sleep(.005)
            self.fail("candidate did not wait for lock release")

        with closing(sqlite3.connect(path, isolation_level=None, timeout=0)) as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("UPDATE state_floor SET version=20")
            with subprocess.Popen(cmd, cwd=path.parent, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
                try:
                    wait_for_sleep()
                    # A subsequent poll may briefly hold SHARED between sleeps.
                    db.execute("PRAGMA busy_timeout=500")
                    db.commit()
                    db.execute("PRAGMA busy_timeout=0")
                    self.assertTrue(select.select([p.stdout], [], [], 3)[0])
                    self.assertEqual(p.stdout.readline(), b"reserved\n")
                    with self.assertRaisesRegex(sqlite3.OperationalError, "locked"):
                        db.execute("BEGIN IMMEDIATE")
                    db.execute("BEGIN")
                    self.assertEqual(db.execute("SELECT value FROM worker_kv").fetchone(), (b"latest",))
                    size = trace.stat().st_size
                    p.stdin.write(b"go\n")
                    p.stdin.flush()
                    until = time.monotonic() + 3
                    while time.monotonic() < until and trace.stat().st_size == size:
                        time.sleep(.005)
                    self.assertGreater(trace.stat().st_size, size)
                    self.assertFalse(path.with_suffix(".db-journal").exists())
                    db.rollback()
                    self.assertEqual(p.wait(timeout=5), 0)
                finally:
                    if p.poll() is None:
                        p.stdin.close()
                        db.rollback()
                        p.wait(timeout=10)
            self.assertEqual(db.execute("SELECT value,version FROM worker_kv").fetchone(), (b"winner",21))
            self.assertEqual(db.execute("SELECT version FROM state_floor").fetchone(), (21,))
            self.contents(db)

    def test_memory(self):
        path = self.snapshot()
        self.close_stock()
        start = time.time_ns() // 1_000_000
        self.run_consumer("memory")
        expected = self.contents(self.db)
        self.close_stock()
        self.assertEqual(expected["state_floor"], [(1,1,5)])
        self.assertEqual(expected["memory_state"], [
            (2,"w","b","k","z",b"three","v1",0,5), (3,"w","b","k","a",b"two","text",0,5)])
        self.assertEqual(expected["memory_commands"][-1], (2,"w","b","k","again",b"accepted",5))
        self.assertEqual([r[4] for r in expected["memory_outbox"]], ["4:0","4:1","5:0","5:1"])
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "memory"]
        p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=8)
        self.assertEqual(p.returncode, 0, (p.stderr, p.stdout))
        end = time.time_ns() // 1_000_000
        self.assertEqual(list(path.parent.iterdir()), [path])
        with closing(sqlite3.connect(path)) as db:
            actual = self.contents(db)
        # Only the new effects use different, independently sampled wall clocks.
        for rows in (expected, actual):
            effects = rows["memory_outbox"]
            for i in (2,3):
                self.assertIs(type(effects[i][-1]), int)
                self.assertTrue(start <= effects[i][-1] <= end, effects[i])
                effects[i] = effects[i][:-1]
        self.assertEqual(actual, expected)
        self.root = self.fixture
        self.path = path
        self.run_consumer("reopen")
        self.assertEqual(self.db.execute("SELECT version FROM state_floor").fetchone(), (6,))
        self.assertEqual(self.db.execute("SELECT result_blob FROM memory_commands WHERE idempotency_key='again'").fetchall(),
                         [(b"accepted",)])
        self.contents(self.db)

    def test_memory_cuts(self):
        path = self.snapshot()
        original = path.read_bytes()
        before = self.contents(self.db)
        run = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "memory"]
        trace = ["strace", "-qq", "-yy", "-e", "trace=pwrite64,fsync,unlinkat"]
        control = subprocess.run([*trace, *run], cwd=path.parent, check=True, capture_output=True,
                                 text=True, timeout=10)
        with closing(sqlite3.connect(path)) as db:
            after = self.contents(db)
        writes = [s for s in control.stderr.splitlines() if s.startswith("pwrite64(")]
        physical = [(i, int(s.split(", ")[-1].split(")")[0]) // 4096 + 1)
                    for i, s in enumerate(writes, 1) if f"<{path}>" in s]
        self.assertEqual([p for _,p in physical], [2,5,6,7,9,10,11,12,1])
        self.assertEqual(control.stderr.count("unlinkat("), 1)
        self.assertEqual(control.stderr.count("fsync("), 5)
        faults = [f"pwrite64:error=ENOSPC:when={i}" for i, _ in physical]
        faults += ["fsync:signal=SIGKILL:when=4", "fsync:signal=SIGKILL:when=5"]
        for fault in faults:
            with self.subTest(fault=fault):
                path.write_bytes(original)
                p = subprocess.run([*trace, "-e", "inject=" + fault, *run], cwd=path.parent,
                                   capture_output=True, text=True, timeout=10)
                self.assertNotEqual(p.returncode, 0, p.stdout)
                self.assertIn("SIGKILL" if "signal=" in fault else "(INJECTED)", p.stderr)
                committed = fault == "fsync:signal=SIGKILL:when=5"
                self.assertEqual(path.with_suffix(".db-journal").exists(), not committed)
                with closing(sqlite3.connect(path)) as db:
                    rows = self.contents(db)
                if committed:
                    # New effect timestamps legitimately differ across executions.
                    for data in (rows, after):
                        data["memory_outbox"][2:] = [r[:-1] for r in data["memory_outbox"][2:]]
                    self.assertEqual(rows, after)
                else:
                    self.assertEqual(rows, before)
                    self.assertEqual(path.read_bytes(), original)
                self.assertFalse(path.with_suffix(".db-journal").exists())

    def test_repeated_recovery(self):
        path = self.snapshot()
        original = path.read_bytes()
        log = path.with_suffix(".db-journal")
        before = self.contents(self.db)

        def invoke(action, fault=None):
            cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", action]
            if fault:
                cmd = ["strace", "-qq", "-e", "inject=" + fault, *cmd]
            p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=10)
            if fault:
                self.assertNotEqual(p.returncode, 0)
                self.assertIn(b"SIGKILL" if "signal" in fault else b"(INJECTED)", p.stderr)
                self.assertFalse(p.stdout)
            else:
                self.assertEqual(p.returncode, 0, p.stderr)
            return p.stdout

        for action in ("read", "put"):
            with self.subTest(action=action):
                path.write_bytes(original)
                invoke("memory", "fsync:signal=SIGKILL:when=4")
                dirty = path.read_bytes()
                self.assertNotEqual(dirty, original)
                journal = log.read_bytes()
                invoke(action, "pwrite64:error=EIO:when=3")
                self.assertEqual(log.read_bytes(), journal)
                self.assertNotIn(path.read_bytes(), [dirty, original])
                # No intervening stock open. Another candidate must recover
                # before it can return a value or reserve the next version.
                value = invoke(action)
                self.assertFalse(log.exists())
                if action == "read":
                    self.assertEqual(value, b"latest")
                    self.assertEqual(path.read_bytes(), original)
                with closing(sqlite3.connect(path)) as db:
                    actual = self.contents(db)
                if action == "put":
                    self.assertEqual(actual["worker_kv"], [(1,"w","b","k",b"winner","text",0,5)])
                    self.assertEqual(actual["state_floor"], [(1,1,5)])
                for table in oracle.TABLES[2:]:
                    self.assertEqual(actual[table], before[table])

        # A nonmatching checksum must stop both callers before any write.
        path.write_bytes(original)
        invoke("memory", "fsync:signal=SIGKILL:when=4")
        damaged = bytearray(log.read_bytes())
        damaged[-1] ^= 1
        log.write_bytes(damaged)
        dirty = path.read_bytes()
        for action in ("read", "put"):
            cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", action]
            p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=5)
            self.assertEqual((p.returncode,p.stdout), (7,b""))
            self.assertEqual(path.read_bytes(), dirty)
            self.assertEqual(log.read_bytes(), damaged)

    def cache_copy(self):
        path = self.root / "cache-test/fixture/cache.db"
        path.parent.mkdir(parents=True)
        with closing(sqlite3.connect(path, isolation_level=None)) as dest:
            self.handles[2].backup(dest)
            self.assertEqual(dest.execute("PRAGMA journal_mode=DELETE").fetchone(), ("delete",))
            self.assertEqual(dest.execute("PRAGMA integrity_check").fetchone(), ("ok",))
        self.assertEqual(path.stat().st_size, 12288)
        return path

    def test_overflow_recovery(self):
        # Identical caller for an initial extension, eviction and reuse.
        # At each cut let either stock or Goose own the first recovery.
        cmd = [oracle.ROOT/"out/state-candidate","--allow-files",".","--"]
        trace = self.root/"spill.trace"
        for cache,path in ((False,self.snapshot()),(True,self.cache_copy())):
            roots = 3 if cache else 12
            journal = path.with_suffix(".db-journal")
            check = "expire" if cache else "read"
            for step in ("fill","evict","reuse"):
                action = ("cache-" if cache else "kv-")+("drop" if step=="evict" else "spill")
                old = path.read_bytes()
                p = subprocess.run(["strace","-qq","-o",trace,"-e","trace=pwrite64,fsync,unlinkat",*cmd,action],
                                   cwd=path.parent,capture_output=True,timeout=10)
                self.assertEqual((p.returncode,p.stdout,p.stderr),(0,b"",b""))
                new = path.read_bytes()
                self.assertEqual(len(new),(roots+3)*4096)
                with closing(sqlite3.connect(path)) as db:
                    self.assertEqual(audit(self,db),(roots+3,set(range(roots+1,roots+4)) if step=="evict" else set()))
                    if cache:
                        rows = db.execute("SELECT rowid,body FROM cache_entries ORDER BY rowid").fetchall()
                        self.assertEqual(rows,[(1,b"body")]+([] if step=="evict" else [(2,b"Z"*12288)]))
                    else:
                        row = db.execute("SELECT rowid,value,deleted,version FROM worker_kv WHERE key='k'").fetchone()
                        self.assertEqual(row,(1,b"" if step=="evict" else b"Z"*12288,int(step=="evict"),
                                              {"fill":5,"evict":6,"reuse":7}[step]))
                ops = [line.split("(")[0] for line in trace.read_text().splitlines()]
                self.assertEqual((ops.count("fsync"),ops.count("unlinkat")),(5,1))
                writes = ops.count("pwrite64")
                sync = [i for i,op in enumerate(ops) if op=="fsync"]
                preimages = ops[:sync[2]].count("pwrite64")
                self.assertEqual(writes-preimages,4 if step=="evict" else 6)
                cuts = [("pwrite64",i) for i in range(preimages+1,writes+1)]
                cuts += [("fsync",4),("unlinkat",1),("fsync",5)]
                for syscall,n in cuts:
                    for recover in ("goose","stock"):
                        with self.subTest(cache=cache,step=step,syscall=syscall,n=n,recover=recover):
                            path.write_bytes(old)
                            fault = f"inject={syscall}:signal=SIGKILL:when={n}"
                            p = subprocess.run(["strace","-qq","-e",fault,*cmd,action],
                                               cwd=path.parent,capture_output=True,timeout=10)
                            self.assertEqual((p.returncode,p.stdout),(-9,b""))
                            self.assertIn(b"SIGKILL",p.stderr)
                            committed = syscall=="fsync" and n==5
                            self.assertEqual(journal.exists(),not committed)
                            if recover=="goose":
                                subprocess.run([*cmd,check],cwd=path.parent,check=True,capture_output=True,timeout=10)
                                self.assertFalse(journal.exists())
                            with closing(sqlite3.connect(path)) as db:
                                audit(self,db)
                            self.assertFalse(journal.exists())
                            if committed:
                                # Cache timestamp is supplied by the live DD caller.
                                if cache:
                                    with closing(sqlite3.connect(path)) as db:
                                        self.assertEqual(db.execute("SELECT body FROM cache_entries WHERE cache_key='spill'").fetchall(),
                                                         [] if step=="evict" else [(b"Z"*12288,)])
                                else:
                                    self.assertEqual(path.read_bytes(),new)
                            else:
                                self.assertEqual(path.read_bytes(),old)
                path.write_bytes(new)

    def test_cache_cut(self):
        path = self.cache_copy()
        base = path.read_bytes()
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--"]
        p = subprocess.run(["strace", "-qq", "-e", "inject=fsync:signal=SIGKILL:when=4",
                            *cmd, "cache"], cwd=path.parent, capture_output=True, timeout=8)
        self.assertIn(b"SIGKILL", p.stderr)
        self.assertNotEqual(p.returncode, 0)
        self.assertNotEqual(path.read_bytes(), base)
        self.assertTrue(path.with_suffix(".db-journal").exists())
        subprocess.run([*cmd, "expire"], cwd=path.parent, check=True, timeout=8)
        self.assertEqual(path.read_bytes(), base)
        self.assertEqual(list(path.parent.iterdir()), [path])
        with closing(sqlite3.connect(path)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(), ("ok",))

    def test_cache_renewal(self):
        path = self.cache_copy()
        trace = self.root / "renewal.trace"
        with closing(sqlite3.connect(path, isolation_level=None, timeout=0.5)) as db:
            db.execute("INSERT INTO cache_entries VALUES ('ns','old',200,'[]',x'00','',1,1)")
            db.execute("BEGIN IMMEDIATE")
            db.execute("UPDATE cache_entries SET expires_at_ms=NULL,body=x'ff' WHERE cache_key='old'")
            cmd = ["strace", "-qq", "-e", "trace=nanosleep", "-o", trace,
                   oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "expire"]
            with subprocess.Popen(cmd, cwd=path.parent) as child:
                until = time.monotonic() + 3
                while time.monotonic() < until:
                    if trace.exists() and "nanosleep(" in trace.read_text():
                        break
                    time.sleep(.005)
                else:
                    self.fail("expiry failed to contend with renewal")
                db.commit()
                self.assertEqual(child.wait(timeout=8), 0)
            self.assertEqual(db.execute("SELECT body,expires_at_ms FROM cache_entries WHERE cache_key='old'").fetchall(),
                             [(b"\xff",None)])
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(), ("ok",))

    def test_cache(self):
        path = self.cache_copy()
        self.close_stock()
        start = time.time_ns() // 1_000_000
        self.run_consumer("cache")
        query = "SELECT rowid,* FROM cache_entries ORDER BY rowid"
        expected = self.db.execute(query).fetchall()
        schema = self.db.execute("SELECT rowid,* FROM sqlite_schema ORDER BY rowid").fetchall()
        self.close_stock()
        self.assertEqual([r[:-1] for r in expected], [
            (1,"ns","live",202,"[]",b"new","",None),
            (2,"alt","live",201,"[]",b"\xff\x00","x",4102444800000)])
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "cache"]
        p = subprocess.run(cmd, cwd=path.parent, capture_output=True, timeout=8)
        self.assertEqual(p.returncode, 0, (p.stderr, p.stdout))
        end = time.time_ns() // 1_000_000
        self.assertEqual(list(path.parent.iterdir()), [path])
        with closing(sqlite3.connect(path)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            self.assertEqual(db.execute("SELECT rowid,* FROM sqlite_schema ORDER BY rowid").fetchall(), schema)
            actual = db.execute(query).fetchall()
        self.assertEqual([r[:-1] for r in expected], [r[:-1] for r in actual])
        for record in expected + actual:
            self.assertIs(type(record[-1]), int)
            self.assertTrue(start <= record[-1] <= end)
        self.root = path.parent.parent
        self.run_consumer("cache-reopen")
        self.assertEqual(self.db.execute(query).fetchall(), actual)
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])

    def test_mixed_writers(self):
        from concurrent.futures import ThreadPoolExecutor
        import threading

        path = self.snapshot()
        self.close_stock()
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "put"]
        barrier = threading.Barrier(8, timeout=15)

        def writer(i):
            barrier.wait()
            versions = []
            for _ in range(5):
                if i < 4:
                    subprocess.run(cmd, cwd=path.parent, capture_output=True, check=True, timeout=12)
                else:
                    with closing(sqlite3.connect(path, timeout=6, isolation_level=None)) as db:
                        db.execute("BEGIN IMMEDIATE")
                        prior = db.execute("SELECT version FROM state_floor").fetchone()[0]
                        version = db.execute("UPDATE state_floor SET version=version+1 RETURNING version").fetchone()[0]
                        self.assertEqual(version, prior+1)
                        db.execute("UPDATE worker_kv SET version=?,value=?", (version,b"stock"))
                        db.commit()
                        versions.append(version)
            return versions

        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(writer,range(8)))
        stock = [version for versions in results for version in versions]
        self.assertEqual(len(set(stock)), 20)
        self.assertTrue(all(5 <= version <= 44 for version in stock))
        with closing(sqlite3.connect(path)) as db:
            self.assertEqual(db.execute("SELECT version FROM state_floor").fetchall(), [(44,)])
            value = b"stock" if 44 in stock else b"winner"
            self.assertEqual(db.execute("SELECT value,version FROM worker_kv").fetchall(), [(value,44)])
            self.contents(db)
        self.assertEqual(list(path.parent.iterdir()), [path])

    def test_group(self):
        path = self.snapshot()
        prior = path.read_bytes()
        self.close_stock()
        start = time.time_ns() // 1_000_000
        self.run_consumer("group")
        self.assertEqual(self.group, oracle.GROUP)
        expected = self.contents(self.db)
        self.close_stock()
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--"]
        trace = ["strace", "-qq", "-yy", "-e", "trace=pwrite64,fsync,unlinkat"]
        p = subprocess.run([*trace, *cmd, "group"], cwd=path.parent, capture_output=True, timeout=10)
        self.assertEqual(p.returncode, 0, p.stderr)
        end = time.time_ns() // 1_000_000
        line, done = p.stdout.splitlines()
        self.assertEqual(oracle.group_result(line), self.group)
        self.assertEqual(done, f"DONE {self.shard}".encode())
        # A single transaction publishes the final version of each page once.
        calls = p.stderr.decode().splitlines()
        offsets = [int(s.split(", ")[-1].split(")")[0]) for s in calls
                   if s.startswith("pwrite64(") and f"<{path}>" in s]
        self.assertEqual(offsets, [4096*(n-1) for n in (2,5,6,7,9,10,11,12,1)])
        self.assertEqual(sum(s.startswith("fsync(") for s in calls), 5)
        self.assertEqual(sum(s.startswith("unlinkat(") for s in calls), 1)
        committed = path.read_bytes()
        self.assertEqual(int.from_bytes(committed[24:28],"big"), int.from_bytes(prior[24:28],"big")+1)
        with closing(sqlite3.connect(path)) as db:
            actual = self.contents(db)
        for content in (expected,actual):
            effects = content["memory_outbox"]
            self.assertEqual(len(effects), 6)
            for i in range(2,6):
                self.assertIs(type(effects[i][-1]), int)
                self.assertTrue(start <= effects[i][-1] <= end)
                effects[i] = effects[i][:-1]
        self.assertEqual(actual, expected)
        # No writes, including page one, when all commands replay or fail.
        p = subprocess.run([*trace,*cmd,"replay-group"], cwd=path.parent, capture_output=True, timeout=10)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(oracle.group_result(p.stdout.splitlines()[0]), oracle.REPLAY)
        self.assertEqual(p.stderr, b"")
        self.assertEqual(path.read_bytes(), committed)
        self.assertEqual(list(path.parent.iterdir()), [path])
        self.root = self.fixture
        self.path = path
        self.run_consumer("replay-group")
        self.assertEqual(self.group, oracle.REPLAY)
        self.assertEqual(self.contents(self.db)["memory_commands"], expected["memory_commands"])

    def test_group_outer_failure(self):
        path = self.snapshot()
        before = self.contents(self.db)
        original = path.read_bytes()
        cmd = [oracle.ROOT / "out/state-candidate", "--allow-files", ".", "--", "group"]
        for fault in ("pwrite64:error=ENOSPC:when=18", "fsync:error=EIO:when=4",
                      "fsync:signal=SIGKILL:when=5"):
            with self.subTest(fault=fault):
                path.write_bytes(original)
                p = subprocess.run(["strace","-qq","-e","inject="+fault,*cmd],
                                   cwd=path.parent, capture_output=True, timeout=10)
                self.assertEqual(p.stdout, b"", "leaked replies from an unacknowledged group")
                committed = "SIGKILL" in fault
                if committed:
                    self.assertIn(b"SIGKILL", p.stderr)
                    self.assertNotEqual(p.returncode, 0)
                else:
                    self.assertIn(b"(INJECTED)", p.stderr)
                    self.assertEqual(p.returncode, 8)
                self.assertEqual(path.with_suffix(".db-journal").exists(), not committed)
                with closing(sqlite3.connect(path)) as db:
                    actual = self.contents(db)
                if not committed:
                    self.assertEqual(actual, before)
                    self.assertEqual(path.read_bytes(), original)
                else:
                    self.assertEqual(actual["state_floor"], [(1,1,7)])
                    self.assertEqual([r[4] for r in actual["memory_commands"]], ["id","g1","g2","g3"])
                    self.assertEqual([r[4] for r in actual["memory_outbox"]],
                                     ["4:0","4:1","5:0","5:1","6:0","7:0"])
                    p = subprocess.run([*cmd[:-1],"replay-group"], cwd=path.parent, check=True,
                                       capture_output=True, timeout=8)
                    self.assertEqual(oracle.group_result(p.stdout.splitlines()[0]),oracle.REPLAY)

    def test_index_trace(self):
        # Seed an already-split stock tree first. From there run identically
        # framed groups in the pinned DD SQL oracle and the typed candidate.
        rng = random.Random(0xA8EC259)
        ids = []
        for i in range(160):
            w,b = rng.choice([("w","b"),("a","bc"),("ab","c"),("α","雪")])
            prefix = f"{i:03d}-" + "k"*rng.choice([3,49,57,105,117,126,191,320])
            k = next(prefix+str(n) for n in range(4096)
                     if oracle.route(w.encode(),b.encode(),(prefix+str(n)).encode()) == self.shard)
            ids.append((w,b,k))
        rng.shuffle(ids)
        floor = 4
        for group in range(4):
            fresh = ids[group*40:(group+1)*40]
            ops = [(*key,"v"*rng.randrange(1,90)) for key in fresh]
            for i in range(20):
                key = rng.choice(ids[:(group+1)*40])
                ops.append((*key,"-" if i%3 == 0 else f"again-{group}-{i}"))
            args = ["index",*(v for op in ops for v in op)]
            self.close_stock()
            self.run_consumer(*args)
            floor += len(ops)
            expected = self.contents(self.db)
            self.assertEqual(expected["state_floor"],[(1,1,floor)])
            if group == 0:
                path = self.snapshot()
                self.assertEqual(path.read_bytes()[3*4096],2)
                inode = path.stat().st_ino
                continue
            p = subprocess.run([oracle.ROOT/"out/state-candidate","--allow-files",".","--",*args],
                               cwd=path.parent,capture_output=True,timeout=12)
            self.assertEqual(p.returncode,0,p.stderr)
            self.assertEqual(p.stdout,f"DONE {self.shard}\n".encode())
            self.assertEqual(path.stat().st_ino,inode)
            self.assertEqual(list(path.parent.iterdir()),[path])
            with closing(sqlite3.connect(path)) as db:
                self.assertEqual(self.contents(db),expected)
                pk = "sqlite_autoindex_worker_kv_1"
                rows = db.execute(f"""SELECT worker,binding,key,rowid FROM worker_kv
                                  INDEXED BY {pk} ORDER BY worker,binding,key""").fetchall()
                self.assertEqual(rows,sorted((r[1],r[2],r[3],r[0]) for r in expected["worker_kv"]))
                for w,b,key,rowid in rows:
                    self.assertEqual(db.execute(f"""SELECT rowid FROM worker_kv INDEXED BY {pk}
                        WHERE worker=? AND binding=? AND key=?""",(w,b,key)).fetchall(),[(rowid,)])
                if group == 3:
                    self.assertGreaterEqual(db.execute("SELECT count(*) FROM dbstat WHERE name=? AND pagetype='leaf'",
                                                       (pk,)).fetchone()[0],4)
        self.close_stock()
        self.root = self.fixture
        self.path = path
        self.run_consumer("reopen")
        restored = self.contents(self.db)
        self.assertEqual(restored["worker_kv"][1:],expected["worker_kv"][1:])
        self.assertEqual(restored["state_floor"],[(1,1,floor+1)])

    def test_pending_window(self):
        # Freeze an arriving reader between its shared PENDING-byte lock
        # and acquisition of the SHARED range. A reserved writer may wait.
        import fcntl
        path = self.snapshot()
        self.close_stock()
        trace = self.root/"pending.trace"
        cmd = ["strace","-qq","-o",trace,"-e","trace=fcntl,nanosleep",
               oracle.ROOT/"out/state-candidate","--allow-files",".","--","put"]
        with path.open("rb") as reader:
            fcntl.lockf(reader,fcntl.LOCK_SH,1,0x40000000)
            with subprocess.Popen(cmd, cwd=path.parent,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                try:
                    until = time.monotonic()+3
                    while time.monotonic()<until and p.poll() is None:
                        if trace.exists() and "nanosleep(" in trace.read_text():
                            break
                        time.sleep(.005)
                    events = trace.read_text()
                    self.assertRegex(events,r"F_WRLCK.*l_start=1073741824,.*= -1 EAGAIN")
                    self.assertIn("nanosleep(",events)
                    self.assertFalse(path.with_suffix(".db-journal").exists())
                finally:
                    fcntl.lockf(reader,fcntl.LOCK_UN,1,0x40000000)
                self.assertEqual(p.communicate(timeout=5),(b"",b""))
                self.assertEqual(p.returncode,0)
        with closing(sqlite3.connect(path)) as db:
            self.assertEqual(db.execute("SELECT version FROM state_floor").fetchall(),[(5,)])
            self.assertEqual(db.execute("SELECT value,version FROM worker_kv").fetchall(),[(b"winner",5)])
            self.contents(db)
