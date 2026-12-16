"""Execute the Goose coordinator on a fault disk and let stock SQLite reopen each cut."""
from contextlib import closing
from pathlib import Path
import sqlite3
import growth
import subprocess
from tempfile import TemporaryDirectory
import unittest

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "out/goose-sqlite"
DRIVE = ROOT / "out/drive"
WRITE = """shared inspect reserved read pending exclusive check create preimages
           sync-preimages publish sync-journal sync-create page page page page
           sync-database unlink sync-delete release""".split()
RECOVER = """shared inspect pending exclusive inspect read read-journal page page page page
             sync-database unlink sync-delete release""".split()


class TestTransaction(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.base = subprocess.check_output([CLI, "create-shard"], timeout=5)
        args = ["0", "w", "b", "k", "text", b"candidate".hex()]
        cls.new = subprocess.check_output([CLI, "stage-kv", "image", *args], input=cls.base, timeout=5)
        cls.journal = subprocess.check_output([CLI, "stage-kv", "journal", *args], input=cls.base,
                                              timeout=5)

    def drive(self, image, log=None, action="put", at=0, fault="before"):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / "input.db").write_bytes(image)
        if log is not None:
            (root / "input.db-journal").write_bytes(log)
        cmd = [DRIVE, "--allow-files", ".", "--", action, str(at), fault]
        p = subprocess.run(cmd, cwd=root, text=True, capture_output=True, timeout=5)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual((root / "input.db").read_bytes(), image)
        *trace, result = p.stdout.splitlines()
        self.assertEqual(trace[-1], "release")
        return root, trace, result

    def reopen(self, path, committed):
        with closing(sqlite3.connect(f"file:{path}?mode=rw", uri=True, timeout=0)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            self.assertEqual(db.execute("SELECT version FROM state_floor").fetchone(), (int(committed),))
            self.assertEqual(db.execute("SELECT * FROM worker_kv").fetchall(),
                             [("w","b","k",b"candidate","text",0,1)] if committed else [])
        self.assertEqual(path.read_bytes(), self.new if committed else self.base)

    def test_commit_and_busy(self):
        root, trace, outcome = self.drive(self.base)
        self.assertEqual(trace, WRITE)
        self.assertEqual(outcome, "committed")
        for name in ("visible", "synced"):
            self.assertFalse((root / f"{name}.db-journal").exists())
            self.reopen(root / f"{name}.db", True)
        for step in ("shared", "inspect", "reserved", "pending", "exclusive"):
            root, trace, outcome = self.drive(self.base, at=WRITE.index(step)+1, fault="busy")
            self.assertEqual(outcome, "busy")
            self.assertNotIn("create", trace)
            self.reopen(root / "visible.db", False)
        root, trace, outcome = self.drive(self.new)
        self.assertEqual(outcome, "rejected")  # floor already advanced
        self.assertNotIn("create", trace)
        self.reopen(root / "visible.db", True)

    def test_every_commit_cut(self):
        for at, step in enumerate(WRITE, 1):
            modes = ["before", "after"]
            if step in ("preimages", "publish", "page"):
                modes.append("torn")
            for mode in modes:
                with self.subTest(at=at, step=step, fault=mode):
                    root, trace, outcome = self.drive(self.base, at=at, fault=mode)
                    self.assertEqual(trace, WRITE[:at] + (["release"] if at < len(WRITE) else []))
                    self.assertNotIn(outcome, ("committed", "recovered"))
                    if at >= WRITE.index("unlink")+1:
                        self.assertEqual(outcome, "uncertain")
                    # An unsynced unlink may or may not survive a crash.
                    done = at if mode == "after" else at-1
                    self.reopen(root / "visible.db", done > WRITE.index("unlink"))
                    self.reopen(root / "synced.db", done > WRITE.index("sync-delete"))

    def test_recovery_cuts(self):
        root, trace, outcome = self.drive(self.new, self.journal)
        self.assertEqual(outcome, "recovery")
        self.assertNotIn("create", trace)
        self.assertEqual((root / "visible.db-journal").read_bytes(), self.journal)
        root, trace, outcome = self.drive(self.new, self.journal, "recover")
        self.assertEqual(trace, RECOVER)
        self.assertNotIn("reserved", trace)
        self.assertEqual(outcome, "recovered")
        self.reopen(root / "visible.db", False)
        self.reopen(root / "synced.db", False)
        for at, step in enumerate(RECOVER, 1):
            for mode in ["before", "after"] + (["torn"] if step == "page" else []):
                with self.subTest(at=at, step=step, fault=mode):
                    root, trace, outcome = self.drive(self.new, self.journal, "recover", at, mode)
                    self.assertNotIn(outcome, ("committed", "recovered"))
                    self.reopen(root / "visible.db", False)
                    self.reopen(root / "synced.db", False)
        broken = self.journal[:-1]
        root, trace, outcome = self.drive(self.new, broken, "recover")
        self.assertEqual(outcome, "recovery")
        self.assertNotIn("page", trace)
        self.assertEqual((root / "visible.db-journal").read_bytes(), broken)

    def test_extension_torn(self):
        with TemporaryDirectory() as d:
            path = Path(d)/"shard.db"
            path.write_bytes(self.base)
            old = growth.seed(self,path)
        order = WRITE[:WRITE.index("sync-database")]+["page","page"]+WRITE[WRITE.index("sync-database"):]
        root, trace, status = self.drive(old)
        self.assertEqual((trace,status),(order,"committed"))
        growth.verify(self,root/"visible.db",old,True)
        for i in range(6):
            with self.subTest(write=i):
                root, trace, status = self.drive(old,at=order.index("page")+i+1,fault="torn")
                self.assertEqual(status,"recovery")
                partial = (root/"visible.db").read_bytes()
                log = (root/"visible.db-journal").read_bytes()
                if i in (3,4):
                    self.assertEqual(len(partial),(12+i-3)*4096+2048)
                # Require both recovery engines on the identical torn write.
                repaired, trace, status = self.drive(partial,log,"recover")
                self.assertEqual(status,"recovered")
                self.assertEqual("truncate" in trace,i>=3)
                for name in ("visible.db","synced.db"):
                    self.assertEqual((repaired/name).read_bytes(),old)
                    growth.verify(self,root/name,old,False)
        # Geometry and preimage damage must fail before any restoration.
        for bad in [log[:16]+(11).to_bytes(4,"big")+log[20:],log[:-1]]:
            rejected, trace, status = self.drive(partial,bad,"recover")
            self.assertEqual(status,"recovery")
            self.assertNotIn("truncate",trace)
            self.assertNotIn("page",trace)
            self.assertEqual((rejected/"visible.db").read_bytes(),partial)

    def test_index_torn(self):
        with TemporaryDirectory() as d:
            path = Path(d)/"shard.db"
            path.write_bytes(self.base)
            old = growth.seed_index(self,path)
        for i in range(8):
            with self.subTest(page=i):
                root, trace, status = self.drive(old,at=WRITE.index("page")+i+1,fault="torn")
                self.assertEqual(status,"recovery")
                partial = (root/"visible.db").read_bytes()
                log = (root/"visible.db-journal").read_bytes()
                if i in (5,6):
                    self.assertEqual(len(partial),(14+i-5)*4096+2048)
                repaired, trace, status = self.drive(partial,log,"recover")
                self.assertEqual(status,"recovered")
                self.assertEqual("truncate" in trace,i>=5)
                self.assertEqual((repaired/"visible.db").read_bytes(),old)
                growth.verify_index(self,root/"visible.db",old,False)
