"""L43 route activation after Goose first creation. No stock or backup seeding."""
from contextlib import closing
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory

import generation
import live_dd
import test_persistent
import test_routes
from native_audit import compile_and_audit

from dd_deploy import RESTORE, result
from dd_provision import SETTINGS
from dd_restart import control, interrupt


def select(ev,src):
    return generation.install(test_routes.build(src,native=True,committed=True),committed=True)


def compose(server,oracle,root):
    data = root/"data"
    data.mkdir()
    path = data/"control.db"

    def publish(host,key):
        frame = control(path,"restore")
        with closing(sqlite3.connect(path)) as stock:
            rows = stock.execute(RESTORE).fetchall()
            assert len(rows)==1 and rows[0][:3]==("fixture",key,live_dd.source(key))
            assert frame == result(rows,9)
            assert stock.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
        pid = test_persistent.stage(host,key.encode(),frame)
        host.ready(pid)
        return pid

    assert not list(data.iterdir())
    assert control(path,"start-save","one",live_dd.source("one"))==b"1\n"
    with closing(sqlite3.connect(path,isolation_level=None)) as reader:
        with TemporaryDirectory() as empty, live_dd.server(server,Path(empty)) as host:
            active = publish(host,"one")
            host.activate(active)
            assert live_dd.ev.read(host.port,"ok")==b"one"
            reader.execute("BEGIN")
            assert reader.execute(RESTORE).fetchone()[1]=="one"
            assert control(path,"save","two",live_dd.source("two"))==b"1\n"
            assert control(path,"checkpoint")==b"-2\n"
            pending = publish(host,"two")
            live_dd.exchange(host,b"one",b"two",pending)
            host.joined(pending)
            assert reader.execute(RESTORE).fetchone()[1]=="one"
            reader.rollback()
            assert not list(Path(empty).iterdir())
        interrupt(path)
        # Stock's live connection recovers the torn shared header.
        assert reader.execute(RESTORE).fetchone()[1]=="two"
        with TemporaryDirectory() as empty, live_dd.server(server,Path(empty)) as host:
            host.activate(publish(host,"two"))
            assert live_dd.ev.read(host.port,"ok")==b"two"
            assert not list(Path(empty).iterdir())
        assert control(path,"checkpoint")==b"0\n"
    with live_dd.stock(oracle,root,public_ready=True) as (port,_,_):
        assert live_dd.ev.read(port,"ok")==b"two"
    assert control(path,"init")==SETTINGS
    assert control(path,"rollback","one")==b"1\n"
    with TemporaryDirectory() as empty, live_dd.server(server,Path(empty)) as host:
        host.activate(publish(host,"one"))
        assert live_dd.ev.read(host.port,"ok")==b"one"
        assert not list(Path(empty).iterdir())
    print("L43 native loop served initial, replaced, recovered and rolled-back Goose-created routes")


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    with TemporaryDirectory() as tmp, TemporaryDirectory() as data:
        server = compile_and_audit(Path(tmp),event=True,event_stage=select)
        compose(server,Path(sys.argv[1]).resolve(),Path(data))
