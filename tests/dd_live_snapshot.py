"""Linux L74 signed server and stock DD's actual default JS + Scriptw fixtures."""
from contextlib import ExitStack, closing
from hashlib import sha256
import json
from pathlib import Path
import shutil
import sqlite3
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace

import full_dd_native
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


if __name__=="__main__":
    if not __debug__ or sqlite3.sqlite_version!="3.46.1":
        raise SystemExit("requires assertions and pinned stock SQLite")
    root,revision,codecs,https,stock,option=sys.argv[1:]
    args=SimpleNamespace(checkout=Path(root),codecs=Path(codecs),https=Path(https),
                         sockets=False,callbacks=False,exercise_js=False,deployment=True,persist=True)
    work=Path.cwd()
    print("NOT RUN Linux historical read-cost comparison or extended transport")
    assert revision != full_dd_native.INDEXED
    if option:
        assert option=="--stage-replies" and stock
        import dd_reply_transport
        import live_registered
        register=live_registered.watch_sql
        def staged(tree):
            register(tree)
            dd_reply_transport.install(tree)
        live_registered.watch_sql=staged
        print("STAGED bounded JS answer transport in disposable DD, separate from ordinary host")
    full_dd_native.check(args,revision,work)
    if stock:
        check(Path(stock),work/revision)
    else:
        print("NOT RUN paired Memory contract. Supply the pinned stock DD executable.")
