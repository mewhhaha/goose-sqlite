"""Use the actual pinned DD admin handlers against identical stock controls."""
from contextlib import closing, contextmanager
from pathlib import Path
import shutil
import sqlite3
import sys
from tempfile import TemporaryDirectory
import time

from live_registered import launch
from read_cost import call
from test_handoff import stock

LIST = "/v1/admin/deployments"
REMOVE = "/v1/admin/undeploy"
ROLLBACK = "/v1/admin/rollback"


def snapshot(path):
    with closing(sqlite3.connect(path)) as db:
        assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
        # Rollback timestamps are assigned by the two running servers.
        return (db.execute("SELECT rowid,* FROM deployments ORDER BY rowid").fetchall(),
                db.execute("SELECT worker_name,deployment_id FROM active_deployments ORDER BY 1").fetchall())


@contextmanager
def running(root,oracle,server):
    if server is None:
        with stock(oracle,root) as (port,_,post):
            yield port,post
    else:
        with launch(server,root/"data") as (port,post,_):
            yield port,post


def exercise(root,oracle,server,history,old,new):
    path = root/"data/control.db"
    trace = []
    with running(root,oracle,server) as (port,post):
        # Trigger the normal event loop. Require the expired pointer to
        # disappear on disk, even though routing hides it immediately.
        assert call(port,"version")==(200,b"new")
        end = time.monotonic()+3
        while snapshot(path)!=(history,[("w",new)]):
            if time.monotonic()>=end:
                raise AssertionError("expired pointer still persisted or history changed")
            time.sleep(.02)
        trace.append(post(LIST,None))
        trace.append(post(LIST+"?worker=w",None))
        assert len(trace[0]["deployments"])==3 and len(trace[1]["deployments"])==2
        assert [d["deployment_id"] for d in trace[0]["deployments"] if d["active"]]==[new]
        with closing(sqlite3.connect(path)) as pin:
            pin.execute("BEGIN")
            query = "SELECT deployment_id FROM active_deployments"
            assert pin.execute(query).fetchall()==[(new,)]
            for _ in range(2):
                trace.append(post(REMOVE,dict(worker="w")))
                assert trace[-1]==dict(ok=True,worker="w")
            assert pin.execute(query).fetchall()==[(new,)]
            assert snapshot(path)==(history,[])
            pin.rollback()
            assert pin.execute(query).fetchall()==[]
        assert call(port,"version")[0]==404
        trace.append(post(LIST,None))
        assert not any(d["active"] for d in trace[-1]["deployments"])
    with running(root,oracle,server) as (port,post):
        assert call(port,"version")[0]==404
        trace.append(post(ROLLBACK,dict(worker="w",deployment_id=old)))
        assert trace[-1]["deployment_id"]==old
        assert call(port,"version")==(200,b"old")
        trace.append(post(LIST+"?worker=w",None))
        assert [d["deployment_id"] for d in trace[-1]["deployments"] if d["active"]]==[old]
    assert snapshot(path)==(history,[("w",old)])
    with stock(oracle,root) as (port,_,post):
        assert call(port,"version")==(200,b"old")
        trace.append(post(LIST,None))
    assert snapshot(path)==(history,[("w",old)])
    return trace


def verify(oracle,server):
    if not __debug__ or sqlite3.sqlite_version!="3.46.1":
        raise SystemExit("requires assertions and pinned stock SQLite")
    with TemporaryDirectory() as folder:
        root = Path(folder)
        with stock(oracle,root) as (_,path,post):
            def deploy(name,value):
                src = 'export default {fetch(){return new Response("'+value+'");}};'
                return post("/v1/deploy",dict(name=name,source=src,assets=[],server_modules=[],
                    config=dict(runtime="scriptw",public=True,bindings=[]),temporary=name!="w"))["deployment_id"]
            old,new = deploy("w","old"),deploy("w","new")
            temp = deploy("temp","expired")
        # Move the disposable deadline before startup, leaving the DD
        # clock, restore logic, event loop and storage callers untouched.
        with closing(sqlite3.connect(path,isolation_level=None)) as db:
            assert db.execute("UPDATE deployments SET expires_at_ms=1 WHERE deployment_id=? AND temporary=1",
                              (temp,)).rowcount==1
            assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)
        history,active = snapshot(path)
        assert active==[("temp",temp),("w",new)]
        other = root/"candidate"
        shutil.copytree(path.parent,other/"data")
        reference = exercise(root,oracle,None,history,old,new)
        assert exercise(other,oracle,server,history,old,new)==reference
        print("PASS ordinary DD expiry, lists, pinned undeploy, restart, rollback and stock reopen",flush=True)


if __name__=="__main__":
    verify(*map(Path,sys.argv[1:]))
