"""Linux L80 signed server and stock DD's actual default JS + Scriptw fixtures."""
from contextlib import ExitStack, closing
from hashlib import sha256
import json
import os
import dd_cold
import dd_admin
import dd_matched
import dd_prefix_live
import re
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



def populated_io(root,relative,first,expected,label,exe):
    """Trace a separate clone so tracing never contributes to HTTP latency."""
    data = root/(label+"-io")
    trace = root/(label+"-trace")
    trace.mkdir()
    shutil.copytree(root/"data",data)
    path = data/relative
    def transfers(before):
        # Mapping length describes virtual ranges, including possible
        # overlap. Do not add mapped bytes to the pread transfer count.
        mapped = []
        for log,end in io.offsets(trace).items():
            for line in log.read_bytes()[before.get(log,0):end].splitlines():
                if not line.startswith(b"mmap(") or b"/state/shard-" not in line or b".db>" not in line:
                    continue
                if b" = -1 " in line:
                    raise AssertionError(line)
                match = re.match(rb'mmap\([^,]+, (\d+), PROT_READ, MAP_SHARED, ',line)
                assert match,line
                mapped.append(int(match[1]))
        return io.io_counts(trace,before),[len(mapped),sum(mapped),max(mapped,default=0)]
    def sample(phase,value):
        before = io.offsets(trace)
        status,body = io.call(port,"read")
        expected[0]["value"] = value*3072
        assert status==200 and json.loads(body)==expected,(phase,status,body[:120])
        counts,maps = transfers(before)
        print("IO populated",label,phase,"base calls/bytes WAL calls/bytes",counts,
              "DB mapping count/extent/largest",maps,flush=True)
        if label=="registered":
            if phase=="first":
                assert maps[0]>0 and maps[2]<=1048576
            else:
                assert maps[0]==0
        return counts
    with io.serve(exe,data,label=="stock",trace) as port:
        print("IO populated",label,"through-health base calls/bytes WAL calls/bytes",
              transfers({}),flush=True)
        cold = sample("first","A")
        warm = sample("warm","A")
        with closing(sqlite3.connect(path,isolation_level=None)) as writer:
            # Leave the floor unchanged. Neither it nor the database file
            # header identifies this WAL revision.
            writer.execute("PRAGMA wal_autocheckpoint=0")
            assert writer.execute("UPDATE worker_kv SET value=?,version=97 WHERE key=?",
                                  (b"C"*3072,first)).rowcount==1
            changed = sample("stock-append","C")
            assert writer.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
            sample("backfilled","C")
            assert writer.execute("UPDATE worker_kv SET value=?,version=98 WHERE key=?",
                                  (b"D"*3072,first)).rowcount==1
            sample("recycled","D")
            if label=="registered":
                assert 0<cold[1]<64*1024*1024 and 0<warm[1]<2*1024*1024
                assert changed[3]>=4152
    with closing(sqlite3.connect(path)) as db:
        assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
        assert db.execute("SELECT MAX(version) FROM worker_kv").fetchone()==(98,)
        assert db.execute("SELECT version FROM state_floor").fetchone()==(1,)


def populated_list(oracle,server):
    """Same late cursor and routed large shard for stock and registered DD."""
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        io.prepare(root,oracle,"list",100000)
        first = "k090001"
        bucket = io.shard(first)
        relative = Path("state")/f"shard-{bucket:02d}.db"
        original = root/"data"/relative
        def background():
            remaining = 34000
            for i in range(2000000):
                key = f"a{i:07d}"
                if io.shard(key)==bucket:
                    yield ("w","STORE",key,key.encode().ljust(3072,b"x"),"text",0,1)
                    remaining -= 1
                    if not remaining:
                        return
            raise AssertionError("insufficient routed keys")
        with closing(sqlite3.connect(original)) as db, db:
            db.executemany("INSERT INTO worker_kv VALUES(?,?,?,?,?,?,?)",background())
            # Append the first result at the new end so lookup really has
            # to seek a large rowid tree. Do not reset the first revision.
            assert db.execute("DELETE FROM worker_kv WHERE key=?",(first,)).rowcount==1
            db.execute("INSERT INTO worker_kv VALUES('w','STORE',?,?,'text',0,1)",(first,b"A"*3072))
            rows, = db.execute("SELECT count(*) FROM worker_kv").fetchone()
            assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
        size = original.stat().st_size
        assert size>128*1024*1024
        expected = [dict(key=f"k{i:06d}",value=io.value(i%1000).decode())
                    for i in range(90001,90020) if i%101!=99][:10]
        assert expected[0]["key"]==first
        if os.getenv("DD_COLD_PHASES")=="1":
            expected[0]["value"]="A"*3072
            dd_cold.phases(io,root,server,expected)
        for label,exe in (("stock",oracle),("registered",server)):
            data = root/label
            shutil.copytree(root/"data",data)
            path = data/relative
            for restart in (0,1):
                expected[0]["value"] = ("B" if restart else "A")*3072
                def request():
                    start = time.perf_counter_ns()
                    status,body = io.call(port,"read")
                    elapsed = time.perf_counter_ns()-start
                    assert status==200 and json.loads(body)==expected,(label,status,body[:120])
                    return elapsed
                start = time.perf_counter_ns()
                with io.serve(exe,data,label=="stock",None) as port:
                    startup = time.perf_counter_ns()-start
                    cold = request()
                    times = sorted(request() for _ in range(20))
                    if not restart:
                        with closing(sqlite3.connect(path)) as old, closing(sqlite3.connect(path)) as writer:
                            old.execute("BEGIN")
                            get = "SELECT value,version FROM worker_kv WHERE key=?"
                            assert old.execute(get,(first,)).fetchone()==(b"A"*3072,1)
                            with writer:
                                writer.execute("UPDATE state_floor SET version=2")
                                assert writer.execute("UPDATE worker_kv SET value=?,version=2 WHERE key=?",
                                                      (b"B"*3072,first)).rowcount==1
                            expected[0]["value"] = "B"*3072
                            request()
                            assert old.execute(get,(first,)).fetchone()==(b"A"*3072,1)
                with closing(sqlite3.connect(path)) as db:
                    assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
                    assert db.execute("SELECT count(*) FROM worker_kv").fetchone()==(rows,)
                    assert db.execute("SELECT version FROM state_floor").fetchone()==(2,)
                print("PASS populated",label,"restart",restart,"134000 KV keys, shard",bucket,
                      "rows",rows,"bytes",size,"first/warm p50/p95 ns",cold,times[9],times[18],"through-health ns",startup,flush=True)
            populated_io(root,relative,first,expected,label,exe)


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
        if os.getenv("DD_SHARD_UNIT")=="1":
            sys.path.insert(0,str(Path(root)/"scripts"))
            from dd_shard_unit import install as install_shard_unit
            install_shard_unit(tree)
            print("TEST ONLY staged DD first-shard unit",revision,flush=True)
        if os.getenv('DD_COLD_PHASES')=='1': dd_cold.install(tree)
    live_registered.install=install
    full_dd_native.check(args,revision,work)
    if stock:
        oracle,server=Path(stock),work/revision
        dd_admin.verify(oracle,server)
        dd_prefix_live.verify(oracle,server)
        populated_list(oracle,server)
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
                    status,counts,first=dd_matched.trace_reads(data,exe,reference,"list",100000,files,frames,scoped=scoped)
                    assert status==200
                    if not reference:
                        assert counts[1]==4*224*4096
                        scans=32 if scoped else 42
                        maps = 4*scans if frames==33 else 0
                        assert counts[4:]==[maps,maps*131072],counts
                        assert counts[3]+counts[5]==4*(scans*(32+4120*frames)+(42-scans)*32),counts
                    print("PASS v1",label,"HTTP",status,frames,"frames, 4 reads, base pread, WAL pread and WAL mmap calls/bytes",counts,"first",first)
    else:
        print("NOT RUN admin lifecycle, Memory, scope and freshness contracts. Supply the pinned stock DD executable.")
