"""HTTPS's exact oversized deployment, stock DD versus the staged DD server."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from http.client import RemoteDisconnected
import select
import shutil
from hashlib import sha256
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory

import live_registered as live
import test_event as ev
from test_handoff import stock


HTTPS = "bd0a340167ffc76c9d51b53e12c6bd4bc18a96f8"


def fixture(checkout):
    raw = subprocess.check_output(["git","-C",checkout,"show",HTTPS+":tests/dd/deployed.mjs"])
    assert sha256(raw).hexdigest() == "4df1a7a7ed1d0df54ebf5af5c389f7af1c9c5ae5eb1c670fe0177c0cb6139c0d"

    def deployment(version):
        source = "const VERSION = "+json.dumps(version)+";\n"+raw.decode()
        return dict(name="fixture",source=source,
                    config=dict(public=True,bindings=[],cache=dict(enabled=False),egress_allow_hosts=["fixture.test:8443"]),
                    temporary=False,assets=[],server_modules=[])

    first, oversized = deployment("first"), deployment("second")
    oversized["source"] += "\n//"+"x"*4096
    assert [len(d["source"].encode()) for d in (first,oversized)] == [1510,5610]
    return first, oversized


def inspect(path, history, active):
    assert path.is_file()
    with closing(sqlite3.connect(path)) as db:
        assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
        assert db.execute("PRAGMA page_size").fetchone() == (4096,)
        rows = db.execute("SELECT rowid,* FROM deployments ORDER BY rowid").fetchall()
        pointers = db.execute("SELECT rowid,* FROM active_deployments").fetchall()
        assert len(rows) == len(history)
        for i,(key,command) in enumerate(history.items()):
            stamp = rows[i][8]
            assert type(stamp) is int and stamp > 0
            config = json.dumps(command["config"],separators=(",",":"))
            assert rows[i] == (i+1,key,"fixture",command["source"],config,"[]","[]",None,stamp,0,None)
        assert len(pointers) == 1 and pointers[0][:3] == (1,"fixture",active)
        pages = db.execute("SELECT pageno,payload FROM dbstat WHERE name='deployments' AND pagetype='overflow'").fetchall()
        assert pages == ([(9,4092)] if len(history) == 2 else [])
        return rows,pointers


def check(candidate, stock_dd, checkout):
    first, oversized = fixture(checkout)
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        with stock(stock_dd,root,public_ready=True) as (port,path,post):
            one = post("/v1/deploy",first)["deployment_id"]
            assert ev.read(port,"version") == b'"first"'
            two = post("/v1/deploy",oversized)["deployment_id"]
            assert one != two and ev.read(port,"version") == b'"second"'
        history = {one:first,two:oversized}
        inspect(path,history,two)
        with stock(stock_dd,root,public_ready=True) as (port,path,post):
            assert ev.read(port,"version") == b'"second"'
            assert post("/v1/admin/rollback",dict(worker="fixture",deployment_id=one))["deployment_id"] == one
            assert ev.read(port,"version") == b'"first"'
        inspect(path,history,one)
        print("PASS pinned stock DD serves 5610 bytes, overflow page 9, restart, rollback and integrity",flush=True)

    with TemporaryDirectory() as tmp:
        root = Path(tmp)/"data"
        root.mkdir()
        path = root/"control.db"
        with live.launch(candidate,root) as (port,post,_):
            one = post("/v1/deploy",first)["deployment_id"]
            assert ev.read(port,"version") == b'"first"'
            with closing(sqlite3.connect(path,isolation_level=None)) as reader:
                reader.execute("BEGIN")
                current = "SELECT deployment_id FROM active_deployments"
                assert reader.execute(current).fetchall() == [(one,)]
                two = post("/v1/deploy",oversized)["deployment_id"]
                history = {one:first,two:oversized}
                assert one != two and ev.read(port,"version") == b'"second"'
                assert reader.execute(current).fetchall() == [(one,)]
                assert reader.execute("SELECT source FROM deployments").fetchall() == [(first["source"],)]
                inspect(path,history,two)
                post("/v1/admin/checkpoint",{},reject=(503,"checkpoint failed"))
                reader.rollback()
                assert reader.execute(current).fetchall() == [(two,)]
            assert post("/v1/admin/checkpoint",{})["checkpoint"]["control"] is True
            assert path.stat().st_size == 9*4096
            before = inspect(path,history,two)
            over = dict(oversized,source=oversized["source"]+"x"*(12289-5610))
            post("/v1/deploy",over,reject=(503,"failed to persist deployment"))
            assert ev.read(port,"version") == b'"second"'
            assert inspect(path,history,two) == before
        for version,target,expected in (("second",one,"first"),("first",two,"second")):
            with live.launch(candidate,root,restored_js=True) as (port,post,_):
                assert ev.read(port,"version") == json.dumps(version).encode()
                assert post("/v1/admin/rollback",dict(worker="fixture",deployment_id=target))["deployment_id"] == target
                assert ev.read(port,"version") == json.dumps(expected).encode()
            inspect(path,history,target)
        live.stock(root,two,{one:first["source"],two:oversized["source"]})
        print("PASS native DD serves 5610 bytes across a stock reader, checkpoint, bound rejection and two cold rollbacks",flush=True)
        # Hand the actual directory to stock. Only the backup destination
        # changes journal mode for the offline scan.
        backup = Path(tmp)/"backup.db"
        with stock(stock_dd,Path(tmp),public_ready=True) as (port,path,post):
            assert ev.read(port,"version") == b'"second"'
            assert post("/v1/admin/rollback",dict(worker="fixture",deployment_id=one))["deployment_id"] == one
            assert ev.read(port,"version") == b'"first"'
            assert post("/v1/admin/rollback",dict(worker="fixture",deployment_id=two))["deployment_id"] == two
            assert ev.read(port,"version") == b'"second"'
            with closing(sqlite3.connect(path)) as db, closing(sqlite3.connect(backup)) as dest:
                db.backup(dest)
                assert dest.execute("PRAGMA journal_mode=DELETE").fetchone() == ("delete",)
                assert db.execute("PRAGMA journal_mode").fetchone() == ("wal",)
        rows,_ = inspect(backup,{one:first,two:oversized},two)
        reader = Path(__file__).resolve().parents[1]/"out/reader"
        scan = subprocess.run([reader,"rows","deployments"],input=backup.read_bytes(),
                              capture_output=True,check=True,timeout=10)
        assert [json.loads(line) for line in scan.stdout.splitlines()] == [
            dict(rowid=r[0],values=list(r[1:])) for r in rows]
        print("PASS stock DD takes over candidate files and offline Goose decodes both deployments",flush=True)

    # Insert into the same worker. The history PK, table, overflow,
    # active pointer and page one form a single five-frame transaction.
    for cut in ("wal-header2","wal-frame2","wal-header4","wal-frame4","wal-synced0",
                "wal-entry4","wal-half48","wal-copy48","wal-half0","wal-copy0",
                "db-page1","db-page9","db-dbsync0","db-half48","db-counters0",
                "db-half0","db-truncated0"):
        interrupted(candidate,first,oversized,cut)


class ServerKilled(Exception):
    pass


def interrupted(candidate,first,oversized,cut):
    checkpoint = cut.startswith("db-")
    committed = cut not in ("wal-header2","wal-frame2","wal-header4")
    with TemporaryDirectory() as tmp, ThreadPoolExecutor(1) as worker:
        root = Path(tmp)/"data"
        root.mkdir()
        path = root/"control.db"
        try:
            with live.launch(candidate,root,cut=cut) as (port,post,proc):
                one = post("/v1/deploy",first)["deployment_id"]
                assert ev.read(port,"version") == b'"first"'
                if checkpoint:
                    acknowledged = post("/v1/deploy",oversized)["deployment_id"]
                    assert ev.read(port,"version") == b'"second"'
                    request = worker.submit(post,"/v1/admin/checkpoint",{})
                else:
                    request = worker.submit(post,"/v1/deploy",oversized)
                assert select.select([proc.stdout],[],[],10)[0],cut
                assert proc.stdout.readline() == b"cut\n",cut
                ev.drain_group(proc)
                assert proc.returncode == -9
                raise ServerKilled
        except ServerKilled:
            try:
                request.result(timeout=5)
            except (RemoteDisconnected,ConnectionResetError):
                pass
            else:
                raise AssertionError(("unexpected HTTP acknowledgement",cut))

        # Keep the interrupted SHM for the native restart. Ask stock to
        # rebuild independently from the surviving file pair without SHM.
        cold = Path(tmp)/"cold.db"
        shutil.copyfile(path,cold)
        shutil.copyfile(root/"control.db-wal",Path(tmp)/"cold.db-wal")
        with closing(sqlite3.connect(cold)) as db:
            ids = db.execute("SELECT deployment_id FROM deployments ORDER BY rowid").fetchall()
            assert len(ids) == 1+int(committed) and ids[0] == (one,), (cut,ids)
            active = ids[-1][0]
            if checkpoint:
                assert active == acknowledged
        history = {one:first}
        if committed:
            history[active] = oversized
        expected = inspect(cold,history,active)
        with live.launch(candidate,root,restored_js=True) as (port,post,_):
            assert ev.read(port,"version") == (b'"second"' if committed else b'"first"'),cut
            assert inspect(path,history,active) == expected
            assert post("/v1/admin/checkpoint",{})["checkpoint"]["control"] is True
            assert post("/v1/admin/rollback",dict(worker="fixture",deployment_id=one))["deployment_id"] == one
            assert ev.read(port,"version") == b'"first"'
        inspect(path,history,one)
        print("PASS native DD interrupted",cut,"visible",len(history),flush=True)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 4:
        raise SystemExit("require candidate ELF, pinned stock DD, HTTPS history and assertions")
    check(*map(Path,sys.argv[1:]))
    Path(__file__).with_name("overflow-verified").touch(exist_ok=False)
