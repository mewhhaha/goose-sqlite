"""Live existing-generation WAL writer against an independent SQLite owner."""
from contextlib import closing
import select
import resource
import signal
import sys
import sqlite3
import struct
import subprocess

from wal_append import CMD, STEP, Fixture, raw, recover, state


def directory(log):
    """Derive the complete first-region lookup area independently from disk."""
    pages = [0]*4062
    slots = [0]*8192
    for i, pos in enumerate(range(32,len(log),STEP)):
        page, = struct.unpack_from(">I",log,pos)
        pages[i] = page
        slot = (page*383) % len(slots)
        while slots[slot]:
            slot = (slot+1) % len(slots)
        slots[slot] = i+1
    return struct.pack("<4062I8192H",*pages,*slots)


class TestWrite(Fixture):
    def launch(self, stop="-", floor=4, trace=None, inject=None):
        cmd = [*CMD,"disposable",self.path.name,str(floor),stop]
        if trace:
            fault = ["-e","inject="+inject] if inject else []
            cmd = ["strace","-qq","-yy","-e","trace=fcntl,pwrite64,fsync","-o",trace,*fault,*cmd]
        p = subprocess.Popen(cmd, cwd=self.path.parent, stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        def cleanup():
            if p.poll() is None:
                p.kill()
            p.communicate(timeout=5)
        self.addCleanup(cleanup)
        if stop != "-":
            self.assertTrue(select.select([p.stderr],[],[],10)[0],stop)
            self.assertEqual(p.stderr.readline(),b"pause\n",stop)
        return p

    def finish(self,p,code=0):
        out,err = p.communicate(b"resume\n",timeout=15)
        self.assertEqual((p.returncode,out,err),(code,b"" if code else b"committed\n",b""))

    def reader(self):
        reader = self.ref.connect(self.path)
        reader.execute("BEGIN")
        self.assertEqual(state(reader),self.old)
        return reader

    def test_publish(self):
        pinned = self.reader()
        trace = self.ref.root/"trace"
        before = raw(self.shm)
        suffix = self.encode(self.prefix)
        end = (len(self.prefix)-32)//STEP
        inode = self.path.stat().st_ino
        p = self.launch("entry3",trace=trace)
        self.assertEqual(raw(self.wal),self.prefix+suffix)
        during = raw(self.shm)
        self.assertEqual(during[:136],before[:136])
        self.assertEqual(during[136:],directory(self.prefix+suffix))
        # Includes collisions on both halves of a native word. Old readers
        # can probe through new entries but may not follow newer frames.
        self.assertEqual(state(pinned),self.old)
        self.assertEqual(state(self.db),self.old)
        with self.assertRaises(sqlite3.OperationalError) as busy:
            self.db.execute("BEGIN IMMEDIATE")
        self.assertEqual(busy.exception.sqlite_errorcode,sqlite3.SQLITE_BUSY)
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone()[0],1)
        self.finish(p)
        after = raw(self.shm)
        self.assertEqual(after[96:],during[96:])
        self.assertEqual(after[:48],after[48:96])
        self.assertEqual(struct.unpack_from("<I",after,8)[0],struct.unpack_from("<I",before,8)[0]+1)
        self.assertEqual(struct.unpack_from("<4I",after,16),
                         (end+4,12,*struct.unpack_from(">II",suffix,3*STEP+16)))
        self.assertEqual(raw(self.path),self.base)
        self.assertEqual(state(pinned),self.old)
        self.assertEqual(state(self.db),self.new)
        self.assertEqual(recover(self.base,raw(self.wal)),self.new)
        # A separate stock process must also observe the published header.
        self.assertEqual(subprocess.check_output(["sqlite3",self.path,
                         "SELECT version FROM state_floor; PRAGMA integrity_check;"]),b"5\nok\n")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,end+4,end))
        pinned.execute("ROLLBACK")
        self.db.executescript("BEGIN IMMEDIATE; UPDATE state_floor SET version=6; COMMIT;")
        self.finish(self.launch(floor=6))
        latest = state(self.db)
        self.assertEqual(latest["state_floor"][0][-1],7)
        self.assertEqual(latest["worker_kv"][-1],(*self.new["worker_kv"][-1][:-1],7))
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.db.close()
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),latest)
        self.assertEqual(self.path.stat().st_ino,inode)
        lines = trace.read_text().splitlines()
        operations = [line for line in lines if "l_start=120," in line
                      or line.startswith(("pwrite64(","fsync("))]
        self.assertEqual(len(operations),11)
        self.assertIn("F_WRLCK",operations[0])
        self.assertIn("F_UNLCK",operations[-1])
        self.assertRegex(operations[-2],r"^fsync\(.*db-wal>\) += 0$")
        for i,line in enumerate(operations[1:-2]):
            width = (24,4096)[i%2]
            offset = len(self.prefix)+(i//2)*STEP+24*(i%2)
            self.assertRegex(line,rf"^pwrite64\(.*db-wal>.* {width}, {offset}\) += {width}$")

    def test_stale(self):
        self.db.execute("BEGIN IMMEDIATE")
        self.finish(self.launch(),7)
        self.db.execute("ROLLBACK")
        self.finish(self.launch(floor=3),3)
        self.assertEqual(raw(self.wal),self.prefix)
        p = self.launch("pinned0")
        self.db.execute("UPDATE worker_kv SET value=x'1234'")
        changed = raw(self.wal)
        self.finish(p,7)
        self.assertEqual(raw(self.wal),changed)
        self.assertEqual(state(self.db)["worker_kv"][0][4],b"\x12\x34")
        self.db.execute("PRAGMA wal_checkpoint(PASSIVE)")
        self.finish(self.launch(),3)
        self.assertEqual(raw(self.wal),changed)

    def test_region(self):
        # Change a non-version field, one real frame per stock transaction.
        # Exercise clustered collisions, both u16 lanes and the 4062/4063 cut.
        count = (len(self.prefix)-32)//STEP
        for i in range(4058-count):
            self.db.execute("UPDATE worker_kv SET value=?",(str(i).encode(),))
        self.assertEqual(self.wal.stat().st_size,32+4058*STEP)
        self.finish(self.launch())
        self.assertEqual(self.wal.stat().st_size,32+4062*STEP)
        self.assertEqual(state(self.db)["state_floor"][0][-1],5)
        full = raw(self.wal)
        self.assertEqual(raw(self.shm)[136:],directory(full))
        self.finish(self.launch(floor=5),3)
        self.assertEqual(raw(self.wal),full)
        self.db.execute("UPDATE state_floor SET version=6")
        self.assertEqual(self.wal.stat().st_size,32+4063*STEP)
        self.finish(self.launch(floor=6),3)
        self.assertEqual(state(self.db)["state_floor"][0][-1],6)

    def owner(self, name):
        # Recover a new fixture using stock alone. Keep the original transaction
        # open in a separate process so no cleanup checkpoint runs after a kill.
        self.path = self.ref.root/(name+".db")
        self.wal = self.path.with_suffix(".db-wal")
        self.shm = self.path.with_suffix(".db-shm")
        self.path.write_bytes(self.base)
        self.wal.write_bytes(self.prefix)
        program = """
import sqlite3,sys
db = sqlite3.connect(sys.argv[1], isolation_level=None)
db.executescript('PRAGMA synchronous=FULL; PRAGMA wal_autocheckpoint=0; BEGIN;')
while True:
    floor = db.execute('SELECT version FROM state_floor').fetchone()[0]
    count = db.execute("SELECT count(*) FROM worker_kv WHERE key='73'").fetchone()[0]
    ok = db.execute('PRAGMA integrity_check').fetchone()[0]
    print(floor,count,ok,flush=True)
    if not sys.stdin.readline():
        break
"""
        p = subprocess.Popen([sys.executable,"-B","-c",program,self.path],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        def cleanup():
            if p.poll() is None:
                p.kill()
            p.communicate(timeout=5)
        self.addCleanup(cleanup)
        self.check_old(p)
        return p

    def check_old(self,p):
        self.assertTrue(select.select([p.stdout],[],[],5)[0])
        self.assertEqual(p.stdout.readline(),b"4 0 ok\n")

    def restart(self,p,expected):
        p.stdin.write(b"read\n")
        p.stdin.flush()
        self.check_old(p)
        p.kill()
        self.assertEqual(p.communicate(timeout=5),(b"",b""))
        self.assertTrue(self.shm.exists())
        with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
            self.assertEqual(state(db),expected)
            db.execute("UPDATE state_floor SET version=8")
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),{**expected,"state_floor":[(1,1,8)]})

    def test_kill(self):
        suffix = self.encode(self.prefix)
        cuts = {"locked0":0}
        for i in range(4):
            cuts[f"header{i}"] = i*STEP+24
            cuts[f"frame{i}"] = (i+1)*STEP
        for phase in ("synced0","entry0","entry1","entry2","entry3","half48","copy48",
                      "half0","copy0","unlocked0","released0","ack"):
            cuts[phase] = len(suffix)
        for stop,size in cuts.items():
            with self.subTest(stop=stop):
                owner = self.owner(stop)
                if stop == "ack":
                    self.finish(self.launch())
                else:
                    writer = self.launch(stop)
                    writer.kill()
                    self.assertEqual(writer.communicate(timeout=5),(b"",b""))
                    self.assertEqual(writer.returncode,-9)
                actual = raw(self.wal)
                self.assertEqual(actual,self.prefix+suffix[:size])
                expected = self.new if size==len(suffix) else self.old
                self.assertEqual(recover(self.base,actual),expected)
                if stop in ("half48","copy48","half0"):
                    self.finish(self.launch(),3)
                elif stop in ("copy0","unlocked0","released0","ack"):
                    with closing(sqlite3.connect(self.path)) as db:
                        self.assertEqual(state(db),self.new)
                elif size:
                    self.finish(self.launch(),9)
                    with closing(sqlite3.connect(self.path)) as db:
                        self.assertEqual(state(db),self.old)
                self.assertEqual(raw(self.wal),actual)
                self.restart(owner,expected)

    def test_io(self):
        suffix = self.encode(self.prefix)
        cases = [(f"pwrite64:error=ENOSPC:when={n}",(n//2)*STEP if n%2 else (n//2-1)*STEP+24)
                 for n in range(1,9)]
        cases.extend([("pwrite64:retval=0:when=8",3*STEP+24),
                      ("fsync:error=EIO:when=1",4*STEP),
                      ("fcntl:error=EIO:when=11",4*STEP)])
        for i,(fault,size) in enumerate(cases):
            with self.subTest(fault=fault):
                owner = self.owner(f"fault{i}")
                trace = self.ref.root/"trace"
                self.finish(self.launch(trace=trace,inject=fault),5)
                self.assertIn("INJECTED",trace.read_text())
                self.assertEqual(raw(self.wal),self.prefix+suffix[:size])
                self.assertEqual(raw(self.path),self.base)
                if fault.startswith("fcntl"):
                    with closing(sqlite3.connect(self.path)) as db:
                        self.assertEqual(state(db),self.new)
                else:
                    with closing(sqlite3.connect(self.path)) as db:
                        self.assertEqual(state(db),self.old)
                    if size:
                        self.finish(self.launch(),9)
                self.restart(owner,self.new if size==len(suffix) else self.old)

    def test_short(self):
        owner = self.owner("short")
        cut = 3*STEP+24+1777
        limit = len(self.prefix)+cut
        def constrain():
            signal.signal(signal.SIGXFSZ,signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE,(limit,limit))
        p = subprocess.run([*CMD,"disposable",self.path.name,"4","-"], cwd=self.path.parent,
                           preexec_fn=constrain, capture_output=True, timeout=10)
        self.assertEqual((p.returncode,p.stdout,p.stderr),(5,b"",b""))
        self.assertEqual(raw(self.wal),self.prefix+self.encode(self.prefix)[:cut])
        self.finish(self.launch(),9)
        self.restart(owner,self.old)

    def test_directory(self):
        owner = self.owner("debris")
        # An unused but nonzero directory entry cannot belong to this prefix.
        before = raw(self.shm)
        with self.shm.open("r+b") as f:
            f.seek(136+4*123)
            f.write(struct.pack("<I",1))
        self.finish(self.launch(),9)
        self.assertEqual(raw(self.wal),self.prefix)
        self.assertEqual(raw(self.shm)[:96],before[:96])
        self.restart(owner,self.old)
