"""Strict private integration. The server and SQLite are independent oracles."""
from contextlib import closing
import json
from pathlib import Path
import select
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory

import live_dd  # pinned goose-linux handoff, from scripts/dd-restart.sh
from dd_deploy import arguments, RESTORE
from dd_oracle import result
from dd_sql import CMD
from wal_append import raw


def interrupt(path):
    with subprocess.Popen([*CMD,"disposable-cut",path.name,"half48"],cwd=path.parent,
            stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as proc:
        try:
            assert select.select([proc.stderr],[],[],10)[0]
            assert proc.stderr.readline() == b"ready\n"
        finally:
            proc.kill()
            assert proc.communicate(timeout=5) == (b"",b"")
        assert proc.returncode == -9


def verify(oracle,root):
    # Linux validates the oracle hash again and starts stock DD on loopback
    # with a fresh data directory and random private API token each time.
    with live_dd.stock(oracle,root,public_ready=True) as (port,path,post):
        one = live_dd.deploy(post,"one")
        two = live_dd.deploy(post,"two")
        assert live_dd.ev.read(port,"ok") == b"two"

    def run(op,key="",source=""):
        p = subprocess.run(arguments(path,op,key,"fixture",source),cwd=path.parent,
                           capture_output=True,timeout=10,env={})
        assert (p.returncode,p.stderr)==(0,b""),p
        return p.stdout

    def assert_current(db,key):
        assert db.execute("SELECT worker_name,deployment_id FROM active_deployments").fetchall()==[("fixture",key)]
        assert run("restore")==result(db.execute(RESTORE).fetchall(),9)
        detail = json.loads(run("get",key))["deployment"]
        assert detail["active"] and detail["deployment_id"]==key
        assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]

    wal = Path(str(path)+"-wal")
    with closing(sqlite3.connect(path,isolation_level=None)) as db:
        # Explicitly provision a live WAL as in the Linux L40 fixture.
        db.execute("UPDATE active_deployments SET updated_at_ms=updated_at_ms+1")
        before = raw(path),raw(wal)
        assert_current(db,two)
        assert run("save",two,"duplicate")==b"0\n"
        assert before==(raw(path),raw(wal))
        assert run("save","candidate",live_dd.source("three"))==b"1\n"
        assert_current(db,"candidate")
        interrupt(path)
        assert_current(db,"candidate")
        assert run("checkpoint")==b"0\n"
        assert raw(wal)==b""
        assert_current(db,"candidate")

    with live_dd.stock(oracle,root,public_ready=True) as (port,_,post):
        assert live_dd.ev.read(port,"ok")==b"three"
        live_dd.rollback(post,two)
        assert live_dd.ev.read(port,"ok")==b"two"

    with closing(sqlite3.connect(path,isolation_level=None)) as db:
        db.execute("UPDATE active_deployments SET updated_at_ms=updated_at_ms+1")
        assert_current(db,two)
        assert run("rollback",one)==b"1\n"
        assert_current(db,one)
        assert run("checkpoint")==b"0\n"
        assert raw(wal)==b""
        assert db.execute("SELECT count(*) FROM deployments").fetchone()==(3,)

    with live_dd.stock(oracle,root,public_ready=True) as (port,_,_):
        assert live_dd.ev.read(port,"ok")==b"one"
    print("Loopback /ok served stock two, Goose three after interrupted reset, stock two and Goose one")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    with TemporaryDirectory() as tmp:
        verify(Path(sys.argv[1]).resolve(),Path(tmp))
