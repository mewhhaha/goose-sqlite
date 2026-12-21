"""Pinned DD transaction dispatch on matching routed, populated stock shards."""
import base64
from contextlib import closing
from pathlib import Path
import shutil
import sqlite3
import struct
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dd_grouped_kv import INVOICES, invoices, profiled_write, routed, shape
from dd_oracle import ROOT, STRACE, execute, parameters, result
from dd_sql import CMD
from dd_storage import run, shard
from dd_write import batch, field, RESERVE, UPSERT, FLOOR
from wal_append import STEP, raw


class TestScatter(unittest.TestCase):
    def stock_batch(self,path,conn,payload,n):
        """DD opens the supplied shard and executes its worker transaction.
        Only the transport to the pinned stock engine is test code.
        """
        with subprocess.Popen([ROOT/"out/dd-consumer","kv-batch",path.name],cwd=path.parent,
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE,env={}) as p:
            try:
                p.stdin.write(base64.b64encode(payload)+b"\n")
                p.stdin.flush()
                statements = []
                opened = False
                for line in p.stdout:
                    if line.startswith(b"COMMIT "):
                        self.assertTrue(opened)
                        self.assertFalse(conn.in_transaction)
                        self.assertEqual(statements,["BEGIN IMMEDIATE",RESERVE]+[UPSERT]*n+[FLOOR,"COMMIT"])
                        self.assertEqual(p.wait(timeout=5),0)
                        return base64.b64decode(line[7:-1],validate=True)
                    op,handle,query,params = line.rstrip(b"\n").split(b" ")
                    sql = base64.b64decode(query,validate=True).decode()
                    args = parameters(base64.b64decode(params,validate=True))
                    if op == b"O":
                        self.assertEqual((opened,handle,sql,args),(False,b"0",path.name,[]))
                        opened = True
                        rc,data = 1,b""
                    else:
                        self.assertEqual((opened,handle),(True,b"1"))
                        if statements or sql=="BEGIN IMMEDIATE":
                            statements.append(sql)
                        else:
                            self.assertTrue(sql.startswith("PRAGMA "),sql)
                        rc,data = execute(conn,op,sql,args)
                    p.stdin.write(str(rc).encode()+b" "+base64.b64encode(data)+b"\n")
                    p.stdin.flush()
                self.fail("no committed DD reply")
            finally:
                if p.poll() is None:
                    p.kill()

    def compare(self,db,ref):
        for conn in (db,ref):
            self.assertEqual(conn.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        for sql in ("SELECT * FROM state_floor","SELECT rowid,* FROM worker_kv ORDER BY rowid"):
            for a,b in zip(db.execute(sql),ref.execute(sql),strict=True):
                self.assertEqual(a,b)

    def interrupt(self,root,path,cmd,payload,db):
        # Preserve the pinned connections' POSIX locks. Copy the base
        # from a separate process and hold a reader on each fault copy.
        prefix = raw(path.with_suffix(".db-wal"))
        self.assertEqual(len(prefix),32+22*STEP)
        logs = []
        for fault,extra in (("pwrite64:error=ENOSPC:when=128",63*STEP+24),
                            ("fsync:error=EIO:when=1",64*STEP)):
            with TemporaryDirectory(dir=root) as tmp:
                dest = Path(tmp)/path.name
                subprocess.run(["cp",path,dest],check=True)
                log = dest.with_suffix(".db-wal")
                log.write_bytes(prefix)
                trace = Path(tmp)/"trace"
                with closing(sqlite3.connect(dest)) as pin:
                    pin.execute("BEGIN")
                    self.assertEqual(pin.execute(FLOOR).fetchone(),db.execute(FLOOR).fetchone())
                    p = subprocess.run([STRACE,"-qq","-o",trace,"-e","trace=pwrite64,fsync",
                                        "-e","inject="+fault,*cmd[:-1],"raw-uncertain"],
                                       input=payload,cwd=tmp,capture_output=True,env={},timeout=15)
                    self.assertEqual((p.returncode,p.stdout,p.stderr),(7,b"",b""))
                    self.assertIn("INJECTED",trace.read_text())
                    self.assertEqual(pin.execute(FLOOR).fetchone(),db.execute(FLOOR).fetchone())
                    logs.append(raw(log))
                    self.assertTrue(logs[-1].startswith(prefix))
                    self.assertEqual(len(logs[-1]),len(prefix)+extra)
        return logs

    def recover(self,root,path,log,ref):
        # Neither cold opener inherits shared memory or the other opener's
        # recovery. Verify the entire independently committed stock state.
        for goose in (False,True):
            with TemporaryDirectory(dir=root) as tmp:
                cold = Path(tmp)
                dest = cold/path.relative_to(root)
                dest.parent.mkdir()
                subprocess.run(["cp",path,dest],check=True)
                dest.with_suffix(".db-wal").write_bytes(log)
                if goose:
                    shutil.copyfile(root/"control.db",cold/"control.db")
                    run(cold,"checkpoint","x")
                    self.assertEqual(dest.with_suffix(".db-wal").stat().st_size,0)
                with closing(sqlite3.connect(dest)) as actual:
                    self.compare(actual,ref)

    def test_populated(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        run(root,"init","x")
        path = shard(root,"x")
        wal = path.with_suffix(".db-wal")
        cmd = [*CMD,"disposable-write",path.name,"raw"]
        keys = routed("tenant/accounts",34000)
        with closing(sqlite3.connect(path)) as db, db:
            db.executemany("INSERT INTO worker_kv VALUES('w','b',?,zeroblob(3072),'text',0,1)",
                           ((k,) for k in keys))
            db.execute("UPDATE state_floor SET version=1")
        self.assertEqual(path.stat().st_size,141012992)
        stock = root/"stock.db"
        shutil.copyfile(path,stock)
        def change(step):
            return [(keys[i*step],bytes([i+1])*3072,0,19-i) for i in range(20)]
        def dispersed(n):
            return [(keys[10+500*i],bytes([i+1])*1000,0,n-1-i) for i in range(n)]
        def refuse(payload):
            prefix = raw(wal)
            p = subprocess.run(cmd,cwd=path.parent,input=payload,
                               env={},capture_output=True,timeout=10)
            self.assertEqual((p.returncode,p.stdout,p.stderr),(7,b"",b""))
            self.assertEqual(raw(wal),prefix)
        limit = 2**63-1
        groups = [
            # Expected frames of zero route an intervening DD write to stock.
            (1,48,invoices(48),49,10),
            (1,1,[(INVOICES[7],b"stock",0,0)],50,0),
            (1,5,[(INVOICES[5],b"",1,4),(INVOICES[7],b"",1,3),
                  (INVOICES[4],b"next",0,2),(INVOICES[5],b"last",0,0)],55,3),
            (2**53+7,20,change(1500),2**53+27,22),
            (1,62,dispersed(62),2**53+89,64),
            (1,1,[(keys[0],b"s"*3072,0,0)],2**53+90,0),
            (limit-20,20,change(1),limit,22),
        ]
        for initial,sequence in ((1,groups[:3]),(55,groups[3:])):
            large = initial == 55
            with closing(sqlite3.connect(stock,isolation_level=None)) as ref, \
                 closing(sqlite3.connect(path,isolation_level=None)) as db, \
                 closing(sqlite3.connect(path)) as old:
                old.execute("BEGIN")
                before = shape(old)
                print("base bytes",path.stat().st_size,before,flush=True)
                for hint,n,ops,floor,frames in sequence:
                    payload = batch(hint,n,ops)
                    if n == 62:
                        refuse(batch(1,63,dispersed(63)))
                        self.compare(db,ref)
                        short,complete = self.interrupt(root,path,cmd,payload,db)
                        self.recover(root,path,short,ref)
                    expected = self.stock_batch(stock,ref,payload,len(ops))
                    self.assertEqual(expected,field(result([(floor,)],1)))
                    if not frames:
                        self.assertEqual(self.stock_batch(path,db,payload,len(ops)),expected)
                    else:
                        prefix = raw(wal)
                        peak = profiled_write(self,cmd,path,payload,expected)
                        self.assertLess(peak,16*1024)
                        log = raw(wal)
                        self.assertTrue(log.startswith(prefix))
                        if n == 62:
                            self.assertEqual(log,complete)
                            self.assertTrue(log.startswith(short))
                            self.recover(root,path,complete,ref)
                            print("populated ENOSPC and fsync EIO recovered on stock and DD",flush=True)
                        suffix = log[len(prefix) or 32:]
                        end = [struct.unpack_from(">II",suffix,j) for j in range(0,len(suffix),STEP)]
                        self.assertEqual(len(suffix),STEP*len(set(x for x,y in end)))
                        self.assertTrue(all(y==0 for _,y in end[:-1]))
                        self.assertEqual(end[-1],(1,db.execute("PRAGMA page_count").fetchone()[0]))
                        self.assertEqual(len(end),frames)
                        branches = sum(suffix[j+24]==5 for j in range(0,len(suffix),STEP))
                        if large:
                            self.assertEqual(branches,0)
                        print("populated reserved",n,"effective",len(ops),"frames",len(end),
                              "floor",floor,"peak KiB",peak,"table branches",branches,flush=True)
                    self.assertEqual(old.execute(FLOOR).fetchone(),(initial,))
                    self.assertEqual(old.execute("SELECT count(*) FROM worker_kv").fetchone(),
                                     (34048 if large else 34000,))
                    self.compare(db,ref)
                if not large:
                    self.assertTrue(all(shape(db)[k]>v for k,v in before.items()))
                else:
                    # SQLite may promote overflowing arithmetic to REAL.
                    # DD needs an exact signed integer, so reject before publication.
                    refuse(batch(1,1,invoices(1)))
                old.rollback()
                run(root,"checkpoint","x")
                self.assertEqual(wal.stat().st_size,0)
            self.assertEqual(path.stat().st_size,141029376)
            self.assertEqual(int(run(root,"init","x").split()[-1]),limit if large else 55)
            with closing(sqlite3.connect(stock)) as ref, closing(sqlite3.connect(path)) as db:
                self.compare(db,ref)
