"""Live read-only WAL attachment. Only the independent stock DD owner writes."""
from contextlib import closing
import fcntl
import re
import select
import struct
import sys
import sqlite3
import subprocess
import time
import unittest

import dd_oracle


class PinChecks:
    def capture(self, db):
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
        return {t: db.execute(f"SELECT rowid,* FROM {t} ORDER BY rowid").fetchall()
                for t in ["sqlite_schema", *dd_oracle.TABLES]}

    def command(self, allocate):
        return [*self.cmd[:-2], "disposable-allocate", self.path.name] if allocate else self.cmd

    def pin(self, allocate=False, trace=None):
        cmd = self.command(allocate)
        if trace:
            cmd = ["strace","-qq","-yy","-e","trace=fcntl,pread64,pwrite64","-o",trace,*cmd]
        p = subprocess.Popen(cmd, cwd=self.path.parent, stdin=subprocess.PIPE,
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

    def refuse(self, allocate=False, busy=False):
        p = subprocess.run(self.command(allocate), cwd=self.path.parent, input=b"read\n",
                           capture_output=True, timeout=5)
        self.assertEqual((p.returncode,p.stdout,p.stderr),
                         (7,b"",b"busy\n") if busy else (3,b"",b"refused\n"))


class TestLiveReader(PinChecks, unittest.TestCase):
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
        self.read(self.pin(),current,"truncated.db")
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
        self.refuse(allocate=True)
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
                    if variant != "marks":
                        self.refuse(allocate=True)
                        shm.seek(0)
                        self.assertEqual(shm.read(136),changed)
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

    def sidecars(self):
        # The helper process owns no SQLite locks. Do not drop the stock
        # connections' POSIX locks by opening their files in this process.
        return tuple(subprocess.check_output(["cat",str(self.path)+suffix],timeout=5)
                     for suffix in ("","-wal","-shm"))

    def stock_pin(self, floor):
        reader = self.ref.connect(self.path)
        reader.execute("BEGIN")
        self.assertEqual(reader.execute("SELECT version FROM state_floor").fetchall(),[(floor,)])
        return reader

    def advance(self):
        self.db.execute("UPDATE state_floor SET version=version+1")

    def test_assign(self):
        # The stock writer leaves its previous read mark behind. Keep each
        # new revision pinned by a genuine stock reader to force the next slot.
        held = []
        for slot in range(1,5):
            self.advance()
            base, log, before = self.sidecars()
            mx, = struct.unpack_from("<I",before,16)
            self.assertNotIn(mx,struct.unpack_from("<4I",before,104))
            self.refuse()
            trace = self.ref.root/f"slot-{slot}.log"
            reader = self.pin(allocate=True, trace=trace)
            expected = bytearray(before)
            struct.pack_into("<I",expected,100+4*slot,mx)
            self.assertEqual(self.sidecars(),(base,log,expected))
            # A second reader can share this slot while Goose holds it.
            peer = self.pin()
            stock = self.stock_pin(4+slot)
            held.append(stock)
            rows = self.capture(stock)
            self.read(peer,rows,f"peer-{slot}.db")
            self.read(reader,rows,f"slot-{slot}.db")
            # Require the lock conversion to hit precisely the same byte on
            # both AOT profiles, even if holding EXCLUSIVE would hide a bug.
            locks = re.findall(r"l_type=(F_\w+), l_whence=SEEK_SET, l_start=(\d+), l_len=1\}\) = 0",
                               trace.read_text())
            self.assertEqual([(kind,int(off)) for kind,off in locks if 124 <= int(off) <= 127],
                             [(kind,123+slot) for kind in ("F_WRLCK","F_RDLCK","F_UNLCK")])
        # Four distinct readers hold older snapshots. The new commit needs
        # its own exact mark, and a busy response must leave all bytes alone.
        self.advance()
        before = self.sidecars()
        self.refuse(allocate=True,busy=True)
        self.assertEqual(self.sidecars(),before)
        for i,stock in enumerate(held):
            self.assertEqual(stock.execute("SELECT version FROM state_floor").fetchone(),(5+i,))
        held[1].rollback()
        retry = self.pin(allocate=True)
        self.read(retry,self.capture(self.db),"retry.db")
        for stock in held:
            stock.rollback()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))

    def test_allocated_checkpoint(self):
        old = self.stock_pin(4)
        self.advance()
        self.refuse()
        reader = self.pin(allocate=True)
        selected = self.capture(self.db)
        mx, = struct.unpack_from("<I",self.sidecars()[2],16)
        old.rollback()
        self.advance()
        newest = self.capture(self.db)
        end = struct.unpack_from("<I",self.sidecars()[2],16)[0]
        self.assertGreater(end,mx)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,end,mx))
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(1,end,mx))
        self.read(reader,selected,"allocated.db")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.capture(self.db),newest)
        self.read(self.pin(allocate=True),newest,"empty.db")
        self.advance()
        killed = self.pin(allocate=True)
        self.advance()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0],1)
        killed.kill()
        self.assertEqual(killed.communicate(timeout=5),(b"",b""))
        self.assertEqual(killed.returncode,-9)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.capture(self.db)["state_floor"][0][-1],8)

    def test_assignment_faults(self):
        # Fail the exclusive acquisition and the downgrade separately. An
        # already-published mark is harmless once the failed attempt unlocks.
        self.advance()
        before = self.sidecars()
        for event,kind in ((7,"F_WRLCK"),(8,"F_RDLCK")):
            trace = self.ref.root/"fault.log"
            proc = subprocess.run(["strace","-qq","-o",trace,"-e","trace=fcntl",
                                   "-e",f"inject=fcntl:error=EIO:when={event}",
                                   *self.command(True)],input=b"read\n",capture_output=True,
                                  cwd=self.path.parent,timeout=5)
            self.assertEqual((proc.returncode,proc.stdout,proc.stderr),(3,b"",b"refused\n"))
            failed = [line for line in trace.read_text().splitlines() if "(INJECTED)" in line]
            self.assertEqual(len(failed),1)
            self.assertIn("l_start=124,",failed[0])
            self.assertIn("l_type="+kind,failed[0])
            if event == 7:
                self.assertEqual(self.sidecars(),before)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.capture(self.db)["state_floor"][0][-1],5)

    def test_assignment_race(self):
        self.slot_race(124)

    def test_zero_race(self):
        self.slot_race(123)

    def slot_race(self, byte):
        # Delay the slot acquisition after the initial header read. Observe
        # that exact syscall before allowing the owner to advance.
        for reset in (False,True):
            with self.subTest(reset=reset):
                self.advance()
                if byte == 123:
                    busy,frames,copied = self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone()
                    self.assertEqual((busy,copied),(0,frames))
                before = self.sidecars()[2]
                if byte == 124:
                    self.assertNotIn(struct.unpack_from("<I",before,16)[0],
                                     struct.unpack_from("<4I",before,104))
                trace = self.ref.root/f"race-{reset}.log"
                cmd = ["strace","-qq","-o",trace,"-e","trace=fcntl",
                       "-e","inject=fcntl:delay_enter=1s:when=7",*self.command(True)]
                with subprocess.Popen(cmd,cwd=self.path.parent,stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
                    deadline = time.monotonic()+5
                    while not trace.exists() or f"l_start={byte}," not in trace.read_text():
                        self.assertIsNone(p.poll())
                        self.assertLess(time.monotonic(),deadline)
                        time.sleep(0.002)
                    self.assertNotIn("(DELAYED)",trace.read_text())
                    if reset:
                        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
                    self.advance()
                    latest = self.sidecars()
                    self.assertNotEqual(before[:48],latest[2][:48])
                    if reset:
                        self.assertNotEqual(before[32:40],latest[2][32:40])
                    self.assertEqual(p.communicate(b"read\n",timeout=5),(b"",b"refused\n"))
                    self.assertEqual(p.returncode,3)
                self.assertIn("(DELAYED)",trace.read_text())
                self.assertEqual(self.sidecars(),latest)
                self.read(self.pin(allocate=True),self.capture(self.db),f"after-race-{reset}.db")

    def test_database_only(self):
        for mode in ("PASSIVE","RESTART","TRUNCATE","reopen"):
            with self.subTest(mode=mode):
                if mode == "reopen":
                    self.db.close()
                    self.db = self.ref.connect(self.path)
                    self.db.execute("PRAGMA busy_timeout=0")
                else:
                    busy,end,copied = self.db.execute(f"PRAGMA wal_checkpoint({mode})").fetchone()
                    self.assertEqual((busy,copied),(0,end))
                original = self.capture(self.db)
                before = self.sidecars()
                mx, = struct.unpack_from("<I",before[2],16)
                self.assertEqual(struct.unpack_from("<I",before[2],96)[0],mx)
                if mode in ("TRUNCATE","reopen"):
                    self.assertEqual((mx,len(before[1])),(0,0))
                else:
                    self.assertGreater(mx,0)
                trace = self.ref.root/f"zero-{mode}.log"
                reader = self.pin(allocate=mode in ("RESTART","reopen"), trace=trace)
                self.assertEqual(self.sidecars(),before)
                # A writer can restart and reuse the log, but the base file
                # must remain at the selected revision until this reader exits.
                self.advance()
                newest = self.capture(self.db)
                self.assertNotEqual(newest["state_floor"],original["state_floor"])
                if mx:
                    self.assertNotEqual(before[1][16:24],self.sidecars()[1][16:24])
                self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,1,0))
                self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(1,1,0))
                self.assertEqual(self.sidecars()[0],before[0])
                self.read(reader,original,f"zero-{mode}.db")
                lines = trace.read_text().splitlines()
                slots = [line for line in lines if "F_OFD_SETLK" in line and "l_start=123," in line]
                self.assertEqual(len(slots),2)
                self.assertIn("F_RDLCK",slots[0])
                self.assertIn("F_UNLCK",slots[1])
                self.assertFalse(any(re.search(r"l_start=12[14-7],",line) for line in lines))
                self.assertTrue(any(line.startswith("pread64(") and f"<{self.path}>" in line for line in lines))
                self.assertFalse(any(line.startswith("pwrite64(") or
                                     (line.startswith("pread64(") and ".db-wal>" in line) for line in lines))
                self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
                self.assertEqual(self.capture(self.db),newest)
                self.advance()

    def test_zero_busy(self):
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        # Use an independent FD owner. Closing a second descriptor inside
        # the stock process could release all its POSIX locks.
        lock = """import fcntl,sys
with open(sys.argv[1],"r+b") as shm:
    fcntl.lockf(shm,fcntl.LOCK_EX|fcntl.LOCK_NB,1,123)
    print("locked",flush=True)
    sys.stdin.read()
"""
        with subprocess.Popen([sys.executable,"-c",lock,str(self.path)+"-shm"],
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE) as owner:
            try:
                self.assertTrue(select.select([owner.stdout],[],[],5)[0])
                self.assertEqual(owner.stdout.readline(),b"locked\n")
                before = self.sidecars()
                self.refuse(busy=True)
                self.refuse(allocate=True,busy=True)
                self.assertEqual(self.sidecars(),before)
            finally:
                owner.stdin.close()
                owner.wait(timeout=5)
        reader = self.pin()
        self.advance()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(1,1,0))
        reader.kill()
        self.assertEqual(reader.communicate(timeout=5),(b"",b""))
        self.assertEqual(reader.returncode,-9)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.capture(self.db)["state_floor"][0][-1],5)

    def test_zero_damage(self):
        # Deliberate damage is confined to isolated copies with a synthetic
        # DMS owner. An empty log alone never authorizes reading the base.
        expected = self.capture(self.db)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        root = self.ref.root/"damaged"
        root.mkdir()
        base,log,index = self.sidecars()
        self.path = root/self.path.name
        self.path.write_bytes(base)
        self.path.with_suffix(".db-wal").write_bytes(log)
        self.refuse()
        with self.path.with_suffix(".db-shm").open("w+b",buffering=0) as shm:
            shm.write(index)
            fcntl.lockf(shm,fcntl.LOCK_SH|fcntl.LOCK_NB,1,128)
            self.read(self.pin(),expected,"zero-control.db")
            for offset in (56,96,100,128):
                with self.subTest(offset=offset):
                    changed = bytearray(index)
                    changed[offset] ^= 1
                    shm.seek(0)
                    shm.write(changed)
                    self.refuse()
                    self.refuse(allocate=True)
                    shm.seek(0)
                    self.assertEqual(shm.read(),changed)
            shm.seek(0)
            shm.write(index)
            # Keep the database header internally consistent but disagree
            # with the pinned index's nPage. No result may escape.
            wrong = bytearray(base+bytes(4096))
            struct.pack_into(">I",wrong,28,len(wrong)//4096)
            self.path.write_bytes(wrong)
            reader = self.pin()
            self.assertEqual(reader.communicate(b"read\n",timeout=5),(b"",b""))
            self.assertEqual(reader.returncode,4)
