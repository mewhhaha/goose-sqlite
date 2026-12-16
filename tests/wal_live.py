"""Live read-only WAL attachment. Only the independent stock DD owner writes."""
from contextlib import closing
import fcntl
import select
import sqlite3
import subprocess
import unittest

import dd_oracle


class TestLiveReader(unittest.TestCase):
    def setUp(self):
        self.ref = dd_oracle.StockContract()
        self.addCleanup(self.ref.doCleanups)
        self.ref.setUp()
        self.path = self.ref.path
        self.db = self.ref.db
        self.db.execute("PRAGMA busy_timeout=0")
        self.db.execute("PRAGMA wal_autocheckpoint=0")
        self.cmd = [dd_oracle.ROOT/"out/wal-read", "--allow-files", ".", "--",
                    "disposable", self.path.name]

    def capture(self, db):
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
        return {t: db.execute(f"SELECT rowid,* FROM {t} ORDER BY rowid").fetchall()
                for t in ["sqlite_schema", *dd_oracle.TABLES]}

    def pin(self):
        p = subprocess.Popen(self.cmd, cwd=self.path.parent, stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        def cleanup():
            if p.poll() is None:
                p.kill()
            p.communicate(timeout=5)
        self.addCleanup(cleanup)
        self.assertTrue(select.select([p.stderr], [], [], 5)[0])
        self.assertEqual(p.stderr.readline(), b"pinned\n")
        return p

    def read(self, p, expected, name):
        image, err = p.communicate(b"read\n", timeout=5)
        floor = expected["state_floor"][0][-1]
        self.assertEqual((p.returncode,err), (0,f"{floor}\n".encode()))
        path = self.ref.root / name
        path.write_bytes(image)
        with closing(sqlite3.connect(path)) as restored:
            self.assertEqual(self.capture(restored),expected)

    def refuse(self):
        p = subprocess.run(self.cmd, cwd=self.path.parent, input=b"read\n",
                           capture_output=True, timeout=5)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(3,b"",b"refused\n"))

    def test_dd_checkpoint(self):
        original = self.capture(self.db)
        self.assertEqual(original["state_floor"][0][-1],4)
        frames = (self.path.with_suffix(".db-wal").stat().st_size-32)//4120
        reader = self.pin()
        # Use a second set of DD handles, retaining the original stock owner.
        self.ref.handles.clear()
        self.ref.run_consumer("group")
        self.assertEqual(self.ref.group,dd_oracle.GROUP)
        current = self.capture(self.db)
        self.assertEqual(current["state_floor"][0][-1],7)
        busy, end, copied = self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone()
        self.assertEqual((busy,copied),(0,frames))
        self.assertGreater(end,frames)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(1,end,frames))
        # The first payload read deliberately occurs AFTER the newer commit
        # and partial checkpoint. A stale whole-file copy cannot satisfy this.
        self.read(reader,original,"revision4.db")
        self.read(self.pin(),current,"revision7.db")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.refuse()
        self.db.execute("UPDATE state_floor SET version=8")
        latest = self.capture(self.db)
        self.assertEqual(latest["state_floor"][0][-1],8)
        self.read(self.pin(),latest,"reused.db")

    def test_killed_reader(self):
        self.capture(self.db)
        reader = self.pin()
        self.db.execute("UPDATE state_floor SET version=5")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0],1)
        reader.kill()
        self.assertEqual(reader.communicate(timeout=5),(b"",b""))
        self.assertEqual(reader.returncode,-9)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.capture(self.db)["state_floor"][0][-1],5)

    def test_spill(self):
        original = self.capture(self.db)
        log = self.path.with_suffix(".db-wal")
        size = log.stat().st_size
        writer = self.ref.connect(self.path)
        writer.executescript("""
            PRAGMA cache_size=1;
            PRAGMA cache_spill=1;
            BEGIN IMMEDIATE;
            UPDATE worker_kv SET value=x'AA';
            UPDATE memory_state SET value=x'BB';
            UPDATE memory_meta SET max_version=100;
            UPDATE memory_commands SET result_blob=x'CC';
        """)
        self.assertGreater(log.stat().st_size, size)
        self.read(self.pin(),original,"spill.db")
        writer.rollback()
        self.assertEqual(self.capture(self.db),original)

    def test_detached(self):
        # Work exclusively on a disposable duplicate. Never modify the real
        # stock owner's index or open its shm from this process (POSIX locks).
        self.capture(self.db)
        duplicate = self.ref.root / "copy"
        duplicate.mkdir()
        subprocess.run(["cp", self.path, self.path.with_suffix(".db-wal"),
                        self.path.with_suffix(".db-shm"), duplicate], check=True)
        self.path = duplicate / self.path.name
        self.refuse()  # no external DMS owner
        with self.path.with_suffix(".db-shm").open("r+b", buffering=0) as shm:
            fcntl.lockf(shm,fcntl.LOCK_SH|fcntl.LOCK_NB,1,128)
            original = shm.read(136)
            self.read(self.pin(),self.capture(self.db),"control.db")
            for variant in ("torn", "checksum", "marks", "backfill"):
                with self.subTest(variant=variant):
                    changed = bytearray(original)
                    if variant == "torn":
                        changed[56] ^= 1
                    if variant == "checksum":
                        changed[8] ^= 1
                        changed[56] ^= 1
                    if variant == "marks":
                        changed[104:120] = b"\xff"*16
                    if variant == "backfill":
                        changed[96:100] = b"\xff"*4
                    shm.seek(0)
                    shm.write(changed)
                    self.refuse()
            shm.seek(0)
            shm.write(original)
            # Simulate a competing checkpointer during the database copy.
            reader = self.pin()
            fcntl.lockf(shm,fcntl.LOCK_EX|fcntl.LOCK_NB,1,121)
            self.assertEqual(reader.communicate(b"read\n",timeout=5),(b"",b""))
            self.assertEqual(reader.returncode,4)
            fcntl.lockf(shm,fcntl.LOCK_UN,1,121)
            # Checksum and salt mismatch after pin must fail closed.
            wal = self.path.with_suffix(".db-wal")
            pristine = wal.read_bytes()
            for index in (16, 80, len(pristine)-1):
                changed = bytearray(pristine)
                changed[index] ^= 1
                reader = self.pin()
                wal.write_bytes(changed)
                self.assertEqual(reader.communicate(b"read\n",timeout=5),(b"",b""))
                self.assertEqual(reader.returncode,4)
                wal.write_bytes(pristine)
