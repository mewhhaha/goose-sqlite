"""Stock WAL-index growth with real commits, native mappings and independent reopen."""
from contextlib import closing
import sqlite3
import struct
import subprocess
import sys

from wal_append import CMD, STEP, raw, state, recover
from wal_live import PinChecks
from wal_passive import PassivePair, PASSIVE, progress
from wal_recover import Cold, oracle, pair

REGION = 32768
LIMIT = 12254


def fill(db,start,end):
    # Vary page numbers and build long hash chains in each region.
    db.execute("PRAGMA synchronous=NORMAL")
    for n in range(start+1,end+1):
        if n%31==0:
            db.execute("UPDATE memory_outbox SET attempt_count=attempt_count+1")
        else:
            db.execute("UPDATE worker_kv SET value=?",(str(n).encode(),))
    db.execute("PRAGMA synchronous=FULL")


class Regions(Cold):
    def seed(self,count):
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.base = raw(self.path)
        fill(self.db,0,count)
        self.old = state(self.db)
        self.prefix = raw(self.wal)
        self.assertEqual(len(self.prefix),32+STEP*count)


class TestRegionRecovery(Regions):
    def test_rebuild(self):
        self.seed(8160)
        expected,index = oracle(self.base,self.prefix)
        self.assertEqual(len(index),3*REGION)
        self.assertEqual(expected,self.old)
        for stop in ("grow9","grow16","grow17","grow24","mapped3","lookup0","extended0","half0"):
            with self.subTest(stop=stop):
                self.cold(stop,stale=bytes(REGION))
                inode = self.shm.stat().st_ino
                self.kill(self.start(stop))
                if stop.startswith("grow"):
                    self.assertEqual(self.shm.stat().st_size,int(stop[4:])*4096)
                owner = self.start("ready0")
                self.assertEqual(raw(self.shm),index)
                self.assertEqual(self.shm.stat().st_ino,inode)
                self.assertEqual(raw(self.wal),self.prefix)
                with closing(sqlite3.connect(self.path,isolation_level=None)) as db:
                    self.assertEqual(state(db),expected)
                    db.execute("UPDATE state_floor SET version=6")
                    self.assertEqual(state(db),{**expected,"state_floor":[(1,1,6)]})
                self.finish(owner)

    def test_space(self):
        self.seed(4063)
        expected,index = oracle(self.base,self.prefix)
        for when in (1,4,8):
            self.cold(str(when),stale=bytes(REGION))
            trace = self.ref.root/"space.trace"
            self.finish(self.start(trace=trace,inject=f"pwrite64:error=ENOSPC:when={when}"),6)
            self.assertRegex(trace.read_text(),r"db-shm>.*ENOSPC.*INJECTED")
            self.assertEqual(raw(self.shm),bytes(REGION+4096*(when-1)))
            self.assertEqual(raw(self.path),self.base)
            self.assertEqual(raw(self.wal),self.prefix)
            self.finish(self.start())
            self.assertEqual(raw(self.shm),index)
            with closing(sqlite3.connect(self.path)) as db:
                self.assertEqual(state(db),expected)

    def test_backfill(self):
        self.seed(8160)
        twin = self.ref.root/"control.db"
        pair(twin,self.base,self.prefix)
        with closing(sqlite3.connect(twin)) as db:
            self.assertEqual(state(db),self.old)
            self.assertEqual(db.execute("PRAGMA wal_checkpoint(FULL)").fetchone(),(0,8160,8160))
            expected = raw(twin)
        self.cold("candidate")
        self.finish(self.start(mode="checkpoint"),output=b"checkpointed\n")
        self.assertEqual(raw(self.path),expected)
        self.assertEqual(raw(self.wal),self.prefix)
        self.assertEqual(struct.unpack_from("<I",raw(self.shm),96),(8160,))
        self.finish(self.start(mode="reset"),output=b"reset\n")
        self.assertEqual(self.shm.stat().st_size,3*REGION)
        self.assertEqual(raw(self.wal),b"")
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(state(db),self.old)


class TestRegionWriter(Regions,PinChecks):
    def cross(self,end,reuse=False):
        self.seed(end)
        before = raw(self.shm)
        size = (2 if end==4060 else 3)*REGION
        self.assertEqual(len(before),size if reuse else size-REGION)
        inode = self.shm.stat().st_ino
        self.cmd = [CMD[0].with_name("wal-read"),*CMD[1:],"disposable",self.path.name]
        expected = recover(self.base,self.prefix,True)
        with closing(self.ref.connect(self.path)) as reader:
            reader.execute("BEGIN")
            self.assertEqual(state(reader),self.old)
            goose = self.pin()
            trace = self.ref.root/"write.trace"
            # Observe the first lookup in the new region before publication.
            p = self.start("entry2",mode="disposable",trace=trace)
            during = raw(self.shm)
            self.assertEqual(self.shm.stat().st_ino,inode)
            self.assertEqual(len(during),size)
            self.assertEqual(before[:96],during[:96])
            self.assertEqual(state(reader),self.old)
            self.assertEqual(state(self.db),self.old)
            with self.assertRaises(sqlite3.OperationalError) as busy:
                self.db.execute("BEGIN IMMEDIATE")
            self.assertEqual(busy.exception.sqlite_errorcode,sqlite3.SQLITE_BUSY)
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(1,-1,-1))
            self.finish(p,output=b"committed\n")
            log = raw(self.wal)
            self.assertEqual(log[:len(self.prefix)],self.prefix)
            self.assertEqual(len(log),32+(end+4)*STEP)
            rows,index = oracle(self.base,log)
            self.assertEqual(rows,expected)
            actual = raw(self.shm)
            self.assertEqual(actual[136:],index[136:])
            self.assertEqual(actual[12:40],index[12:40])
            self.assertEqual(actual[:48],actual[48:96])
            self.assertEqual(state(self.db),expected)
            self.assertEqual(state(reader),self.old)
            self.db.execute("UPDATE state_floor SET version=6")
            # The pinned readers are behind the Goose commit spanning
            # regions. Let Goose advance first, then check stock progress.
            self.finish(self.start(mode="passive"),output=f"0 {end+5} {end}\n".encode())
            self.assertEqual(progress(self.path)[:2],(end+5,end))
            self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(PASSIVE)").fetchone(),(0,end+5,end))
            self.assertEqual(state(reader),self.old)
            self.read(goose,self.old,"previous.db")
            self.read(self.pin(allocate=True),{**expected,"state_floor":[(1,1,6)]},"current.db")
        self.finish(self.start(mode="passive"),output=f"0 {end+5} {end+5}\n".encode())
        calls = [l for l in trace.read_text().splitlines() if l.startswith("pwrite64(")]
        count = 0 if reuse else 8
        self.assertEqual(len(calls),count+8)
        for i,line in enumerate(calls[:count]):
            self.assertRegex(line,rf"db-shm>.* 1, {len(before)+4096*(i+1)-1}\) += 1")
        self.assertTrue(all("db-wal>" in l for l in calls[count:]))
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(state(self.db),{**expected,"state_floor":[(1,1,6)]})

    def test_second(self):
        self.cross(4060)
        # Preserve stale capacity but restore the original logical input.
        self.db.executescript("DELETE FROM worker_kv WHERE key='73'; UPDATE state_floor SET version=4;")
        self.cross(4060,True)

    def test_third(self):
        self.cross(8156)

    def test_lookup_edges(self):
        self.seed(8160)
        owner = self.owner("edges")
        before = raw(self.shm)
        self.assertEqual(len(before),3*REGION)
        # Every byte matters, including unused tail slots and both sides
        # of the transfer boundaries starting at byte 136. Stock holds
        # an independent read mark while this writer checks the directory.
        for pos in (136,16383,16384,REGION-1,REGION,REGION+135,REGION+136,
                    2*REGION+135,2*REGION+136,len(before)-1):
            with self.subTest(pos=pos), self.shm.open("r+b",buffering=0) as f:
                f.seek(pos)
                f.write(bytes([before[pos]^1]))
                try:
                    self.finish(self.start(mode="disposable"),9)
                    self.assertEqual(raw(self.wal),self.prefix)
                    self.assertEqual(raw(self.shm)[:96],before[:96])
                finally:
                    f.seek(pos)
                    f.write(before[pos:pos+1])
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        self.restart(owner,recover(self.base,self.prefix,True))

    def test_bound(self):
        self.seed(LIMIT-4)
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        full = raw(self.wal)
        self.assertEqual(len(full),32+LIMIT*STEP)
        self.finish(self.start(mode="disposable",floor=5),3)
        self.assertEqual(raw(self.wal),full)
        self.assertEqual(self.shm.stat().st_size,3*REGION)
        self.db.execute("UPDATE state_floor SET version=6")
        self.assertEqual(self.shm.stat().st_size,4*REGION)
        self.assertEqual(state(self.db)["state_floor"],[(1,1,6)])

    def test_remap_failure(self):
        # Find the exact mmap call on this binary. An injected failure must
        # hit the new SHM extent, never an unrelated runtime allocation.
        self.seed(4060)
        trace = self.ref.root/"map.trace"
        probe = self.start("mapped2",mode="disposable",trace=trace)
        calls = [l for l in trace.read_text().splitlines() if l.startswith("mmap(")]
        self.assertRegex(calls[-1],r"65536, .*MAP_SHARED.*db-shm>")
        self.finish(probe,output=b"committed\n")
        owner = self.owner("failed")
        self.finish(self.start(mode="disposable",trace=trace,inject=f"mmap:error=ENOMEM:when={len(calls)}"),6)
        self.assertRegex(trace.read_text(),r"65536, .*MAP_SHARED.*db-shm>.*ENOMEM.*INJECTED")
        self.assertEqual(raw(self.wal),self.prefix)
        self.assertEqual(self.shm.stat().st_size,2*REGION)
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        self.restart(owner,recover(self.base,self.prefix,True))

    def test_interrupt(self):
        self.seed(4060)
        suffix = self.encode(self.prefix)
        self.new = recover(self.base,self.prefix,True)
        sizes = dict.fromkeys(("grow9","grow12","grow16","mapped2","cleared0"),0)
        sizes.update(frame1=2*STEP,header2=2*STEP+24,frame2=3*STEP)
        sizes.update(dict.fromkeys(("frame3","synced0","entry1","entry2","half48","copy48",
                                    "half0","copy0","released0"),4*STEP))
        for stop,size in sizes.items():
            with self.subTest(stop=stop):
                owner = self.owner(stop)
                self.kill(self.start(stop,mode="disposable"))
                log = raw(self.wal)
                self.assertEqual(log,self.prefix+suffix[:size])
                stale = raw(self.shm)
                self.assertEqual(raw(self.path),self.base)
                expected = self.new if size==len(suffix) else self.old
                self.restart(owner,expected)
                self.cold("recover-"+stop,log,stale)
                p = self.start("ready0")
                with closing(sqlite3.connect(self.path)) as db:
                    self.assertEqual(state(db),expected)
                self.finish(p)

    def test_space(self):
        self.seed(8156)
        before = raw(self.shm)
        trace = self.ref.root/"space.trace"
        self.finish(self.start(mode="disposable",trace=trace,inject="pwrite64:error=ENOSPC:when=4"),6)
        self.assertRegex(trace.read_text(),r"db-shm>.*ENOSPC.*INJECTED")
        self.assertEqual(raw(self.wal),self.prefix)
        self.assertEqual(raw(self.shm)[:96],before[:96])
        self.assertEqual(self.shm.stat().st_size,2*REGION+3*4096)
        self.finish(self.start(mode="disposable"),output=b"committed\n")
        self.assertEqual(state(self.db),recover(self.base,self.prefix,True))


class TestRegionPassive(PassivePair):
    def advance(self,start,stop):
        for db in self.owners:
            fill(db,start,stop)
        self.assertEqual(progress(self.path)[0],stop)
        self.assertEqual(progress(self.twin)[0],stop)

    def test_marks(self):
        self.advance(0,4061)
        self.sql("UPDATE memory_state SET value=x'1234'")
        first = self.pin()
        self.sql("UPDATE memory_meta SET max_version=101")
        second = self.pin()
        self.advance(4063,8157)
        self.sql("UPDATE state_floor SET version=5")
        third = self.pin()
        self.sql("UPDATE worker_kv SET value=x'fedc'")
        fourth = self.pin()
        self.sql("UPDATE memory_outbox SET attempt_count=1001")
        # Interrupt after the first eligible page. Stock can still read
        # every revision. The retry must converge to exactly its checkpoint.
        self.kill(self.start("page5",mode="passive"))
        self.assertEqual(progress(self.path)[:2],(8160,0))
        self.assertEqual(progress(self.path)[-1],4062)
        pins = [first,second,third,fourth]
        for i,end in enumerate((4062,4063,8158,8159)):
            self.run_passive((0,8160,end))
            for pinned in pins[i:]:
                self.check_pin(pinned)
            self.check_pin(pins[i],release=True)
        self.run_passive((0,8160,8160))
        self.reopen()

    def test_race(self):
        self.advance(0,8157)
        writers = [self.ref.connect(path) for path in self.paths]
        for db in writers:
            db.executescript("""PRAGMA wal_autocheckpoint=0; BEGIN IMMEDIATE;
                UPDATE state_floor SET version=5; UPDATE memory_state SET value=x'1234';""")
        held = self.start("mapped2",mode="passive")
        self.assertEqual(self.db.execute(PASSIVE).fetchone(),(1,-1,-1))
        self.assertEqual(self.stock.execute(PASSIVE).fetchone(),(0,8157,8157))
        for db in writers:
            db.commit()
            db.close()
        self.assertEqual(self.shm.stat().st_size,3*REGION)
        self.finish(held,output=b"0 8157 8157\n")
        self.assertEqual(progress(self.path)[:2],(8159,8157))
        self.same()
        self.run_passive((0,8159,8159))
        self.reopen()

    def test_damage(self):
        self.advance(0,8160)
        shm = raw(self.shm)
        def replace(offset,data):
            # Keep the owner's POSIX locks intact. No other process
            # accesses the fixture until we restore the damaged field.
            subprocess.run([sys.executable,"-B","-c",
                "import sys; f=open(sys.argv[1],'r+b'); f.seek(int(sys.argv[2])); f.write(sys.stdin.buffer.read())",
                self.shm,str(offset)],input=data,check=True,timeout=5)
        for off in (REGION,2*REGION):
            slot = next(pos for pos in range(off+16384,off+REGION,2) if shm[pos:pos+2]!=b"\0\0")
            for pos in (off,slot):
                with self.subTest(pos=pos):
                    replace(pos,b"\0\0")
                    try:
                        self.finish(self.start(mode="passive"),3)
                        self.assertEqual(raw(self.path),self.base)
                        self.assertEqual(raw(self.shm)[:136],shm[:136])
                    finally:
                        replace(pos,shm[pos:pos+2])
        self.run_passive((0,8160,8160))
        self.reopen()
