"""HTTPS's exact oversized deployment, stock DD versus the staged DD server."""
from contextlib import closing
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
            history = {one:first}
            before = inspect(path,history,one)
            post("/v1/deploy",oversized,reject=(503,"failed to persist deployment"))
            assert ev.read(port,"version") == b'"first"'
            assert inspect(path,history,one) == before
        with live.launch(candidate,root,restored_js=True) as (port,_,_):
            assert ev.read(port,"version") == b'"first"'
        assert inspect(path,history,one) == before
        live.stock(root,one,{one:first["source"]})
        # Revert the actual rejected candidate directory to stock. Only
        # the backup destination switches to DELETE for the offline scan.
        backup = Path(tmp)/"backup.db"
        with stock(stock_dd,Path(tmp),public_ready=True) as (port,path,post):
            assert ev.read(port,"version") == b'"first"'
            two = post("/v1/deploy",oversized)["deployment_id"]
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
        print("PASS stock DD takes over rejected files and offline Goose decodes both deployments",flush=True)
        print("BLOCKED candidate returns 503 for 5610 bytes. First deployment intact live and cold",flush=True)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 4:
        raise SystemExit("require candidate ELF, pinned stock DD, HTTPS history and assertions")
    check(*map(Path,sys.argv[1:]))
    Path(__file__).with_name("overflow-blocked").touch(exist_ok=False)
    raise SystemExit(2)
