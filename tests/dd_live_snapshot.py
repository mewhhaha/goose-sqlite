"""Linux L80 signed server and stock DD's actual default JS + Scriptw fixtures."""
from contextlib import ExitStack, closing
from hashlib import sha256
import json
from pathlib import Path
import shutil
import sqlite3
import sys
import time
from tempfile import TemporaryDirectory
from types import SimpleNamespace

import full_dd_native
import live_registered
import read_freshness
import test_snapshot_transfer as transfer
import memory_contract as contract
from memory_contract import io


def reply(mode,port,number):
    status,body = io.call(port,"read")
    assert status==200,(mode,status,body[:180])
    value = io.value(number).decode()
    if mode=="compact":
        assert body==value.encode(),body[:180]
        return
    prefix = [dict(key=f"k{i:04d}",value=io.value(i).decode()) for i in (999,998)]
    expected = [[value,value,None,None,prefix,[],1000],True,True,True,io.value(999).decode()]
    assert json.loads(body)==expected,body[:180]


def revise(db,port,mode):
    with closing(sqlite3.connect(db)) as old, closing(sqlite3.connect(db)) as writer:
        old.execute("BEGIN")
        args = ("w","M","73")
        before = old.execute(contract.QUERY,args).fetchall()
        assert before[0]==(None,1,None) and before[-1]==("k1000",io.encoded(1000),"v1")
        with writer:
            writer.execute("UPDATE state_floor SET version=35")
            writer.execute("UPDATE memory_meta SET max_version=35 WHERE worker=? AND binding=? AND entity_key=?",args)
            writer.execute("UPDATE memory_state SET version=35,value=? WHERE worker=? AND binding=? AND entity_key=? AND item_key='k1000'",
                           (io.encoded(777),*args))
        reply(mode,port,777)
        assert old.execute(contract.QUERY,args).fetchall()==before


def check(stock,server):
    assert sha256(stock.read_bytes()).hexdigest()==io.STOCK
    for mode in ("compact","default"):
        with TemporaryDirectory() as root:
            base = Path(root)
            shard = contract.fixture(base,stock,mode)
            assert shard.stat().st_size==(69 if mode=="compact" else 230)*4096
            for reference,exe in ((True,stock),(False,server)):
                with TemporaryDirectory() as copy:
                    data = Path(copy)/"data"
                    shutil.copytree(base/"data",data)
                    db = data/"state"/shard.name
                    for restart in range(2):
                        with ExitStack() as servers, ExitStack() as readers:
                            if restart==0:
                                readers.enter_context(io.pinned(db,33))
                            port = servers.enter_context(io.serve(exe,data,reference,None))
                            for _ in range(2):
                                reply(mode,port,1000 if restart==0 else 777)
                            if restart==0:
                                readers.close()
                                revise(db,port,mode)
                            assert io.call(port,"healthz")== (200,b'{"ok":true}')
                        with closing(sqlite3.connect(db)) as reopened:
                            assert reopened.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
                            rows = reopened.execute(contract.QUERY,("w","M","73")).fetchall()
                            assert len(rows)==1001 and rows[0]==(None,35,None) and rows[-1]==("k1000",io.encoded(777),"v1")
                        print("PASS",mode,"stock" if reference else "registered","restart",restart,"two reads and integrity")


def recycled_reads(oracle,server):
    """Use L80's compact point request against a long-lived stock WAL."""
    with TemporaryDirectory() as tmp:
        base=Path(tmp)
        io.prepare(base,oracle,"compact",1000)
        for label,exe in (("stock",oracle),("registered",server)):
            data=base/label
            shutil.copytree(base/"data",data)
            path=data/"state/shard-12.db"
            wal=path.with_suffix(".db-wal")
            times=[]
            with io.serve(exe,data,label=="stock",None) as port, \
                    closing(sqlite3.connect(path,isolation_level=None,timeout=1)) as db:
                assert io.call(port,"read")== (200,io.value(1000))
                db.execute("PRAGMA wal_autocheckpoint=0")
                assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
                for _ in range(33):
                    db.execute("UPDATE state_floor SET version=version+1")
                extent=32+33*4120
                inode=wal.stat().st_ino
                for version in range(35,55):
                    assert db.execute("PRAGMA wal_checkpoint(RESTART)").fetchone()[0]==0
                    salts=wal.read_bytes()[16:24]
                    db.execute("BEGIN IMMEDIATE")
                    db.execute("UPDATE state_floor SET version=?",(version,))
                    db.execute("UPDATE memory_meta SET max_version=?",(version,))
                    assert db.execute("UPDATE memory_state SET version=?,value=? WHERE item_key='k1000'",
                                      (version,io.encoded(version))).rowcount==1
                    db.commit()
                    assert wal.stat().st_ino==inode and wal.stat().st_size==extent
                    assert wal.read_bytes()[16:24]!=salts
                    start=time.monotonic_ns()
                    response=io.call(port,"read")
                    times.append(time.monotonic_ns()-start)
                    assert response==(200,io.value(version)),(label,version,response[0],response[1][:100])
                assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
                assert db.execute("PRAGMA integrity_check").fetchone()==("ok",)
            with io.serve(exe,data,label=="stock",None) as port:
                assert io.call(port,"read")== (200,io.value(54))
            times.sort()
            print("PASS",label,"20 HTTP reads immediately after stock recycle, bytes",extent,
                  "p50/p95 ns",times[9],times[18],"final 54 after restart")


if __name__=="__main__":
    if not __debug__ or sqlite3.sqlite_version!="3.46.1":
        raise SystemExit("requires assertions and pinned stock SQLite")
    root,revision,codecs,https,stock=sys.argv[1:]
    args=SimpleNamespace(checkout=Path(root),codecs=Path(codecs),https=Path(https),
                         sockets=False,callbacks=False,exercise_js=False,deployment=True,persist=True)
    work=Path.cwd()
    print("NOT RUN Linux historical read-cost comparison or extended transport")
    assert revision != full_dd_native.INDEXED
    # Use the host's normal L80 registrations with the current SQLite
    # commit. Keep its historical comparison pins and tests separate.
    register=live_registered.install
    def install(tree):
        register(tree)
        live_registered.install_snapshot(tree)
        io.install_scope(tree)
    live_registered.install=install
    full_dd_native.check(args,revision,work)
    if stock:
        oracle,server=Path(stock),work/revision
        check(oracle,server)
        contract.snapshot_limits(oracle,server)
        for case in (transfer.snapshots,transfer.cancel_list):
            with TemporaryDirectory() as tmp:
                case(oracle,server,Path(tmp))
        recycled_reads(oracle,server)
        read_freshness.verify(oracle,server)
        with TemporaryDirectory() as tmp:
            data=Path(tmp)
            files=io.prepare(data,oracle,"list",100000)
            for frames in (1,33):
                for label in ("stock","ordinary","scoped"):
                    reference=label=="stock"
                    scoped=label=="scoped"
                    exe=oracle if reference else server
                    status,counts,first=io.run(data,exe,reference,"list",100000,files,frames,True,4,scoped)
                    assert status==200
                    if not reference:
                        assert counts[1]==4*224*4096
                        scans=32 if scoped else 42
                        assert counts[3]==4*(scans*(32+4120*frames)+(42-scans)*32)
                    print("PASS v1",label,"HTTP",status,frames,"frames, 4 reads, base and WAL calls/bytes",counts,"first",first)
    else:
        print("NOT RUN Memory, scope and freshness contracts. Supply the pinned stock DD executable.")
