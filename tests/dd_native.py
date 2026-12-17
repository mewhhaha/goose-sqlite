"""L43 route activation after Goose first creation. No stock or backup seeding."""
from contextlib import closing
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory, TemporaryFile

import generation
import live_dd
import test_persistent
import test_routes
from native_audit import compile_and_audit

from dd_deploy import RESTORE, result
from dd_provision import SETTINGS
from dd_restart import control, interrupt


def source(key):
    marker = "export default {async fetch(req) {"
    original = live_dd.source(key)
    assert original.count(marker)==1
    return original.replace(marker,"""const state = {v:0};
    export default {async fetch(req) {
      if (req.url.endsWith("/reset")) {
        const bytes = new Uint8Array(2097152);
        if (bytes[2097151] !== 0 || state.v !== 0) return new Response("leak");
        bytes[2097151] = 77;
        state.v = 42;
        return new Response(String(bytes[2097151]+state.v));
      }""")


def compose(server,oracle,root,core):
    data = root/"data"
    data.mkdir()
    path = data/"control.db"

    def publish(host,key):
        frame = control(path,"restore")
        with closing(sqlite3.connect(path)) as stock:
            rows = stock.execute(RESTORE).fetchall()
            assert len(rows)==1 and rows[0][:3]==("fixture",key,source(key))
            assert frame == result(rows,9)
            assert stock.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
        pid = test_persistent.stage(host,key.encode(),frame)
        host.ready(pid)
        return pid

    assert not list(data.iterdir())
    assert control(path,"start-save","one",source("one"))==b"1\n"
    with closing(sqlite3.connect(path,isolation_level=None)) as reader:
        with TemporaryDirectory() as empty, live_dd.server(server,Path(empty)) as host:
            active = publish(host,"one")
            host.activate(active)
            live_dd.sample(host,active,1 if core else 2)
            assert live_dd.ev.read(host.port,"ok")==b"one"
            reader.execute("BEGIN")
            assert reader.execute(RESTORE).fetchone()[1]=="one"
            assert control(path,"save","two",source("two"))==b"1\n"
            assert control(path,"checkpoint")==b"-2\n"
            pending = publish(host,"two")
            live_dd.exchange(host,b"one",b"two",pending)
            host.joined(pending)
            live_dd.sample(host,pending,1 if core else 2)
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
    with TemporaryDirectory() as empty, TemporaryFile() as log:
        with live_dd.server(server,Path(empty),probe=True,log=log) as host:
            host.activate(publish(host,"one"))
            assert live_dd.ev.read(host.port,"ok")==b"one"
            for _ in range(8):
                assert live_dd.ev.read(host.port,"reset")==b"119"
            assert not list(Path(empty).iterdir())
        log.seek(0)
        events = log.read().splitlines()
        # Validation has a separate short-lived guest. The L46 probe then
        # exercises 16 growth cycles before the serving lane opens.
        assert events.count(b"isolated-tail")==1, events
        boundary = events.index(b"isolated-tail")
        setup, lane = events[:boundary], events[boundary+1:]
        assert setup[:2]==[b"opened",b"closed"] and setup.count(b"restored")==15, setup
        assert events.count(b"opened")==events.count(b"closed")==2, events
        assert lane[0]==b"opened" and lane[-1]==b"closed", lane
        assert lane.count(b"restored")==9 and lane.count(b"stale-result")==18, lane
        print("L47 shared core" if core else "L46 lane owner","restored nine requests on the rolled-back deployment")
    print("L43 native loop served initial, replaced, recovered and rolled-back Goose-created routes")


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    for shared in (False,True):
        def select(ev,src):
            entry = test_routes.build(src,native=True,committed=True)
            return generation.install(entry,committed=True,core=shared)

        with TemporaryDirectory() as tmp, TemporaryDirectory() as data:
            server = compile_and_audit(Path(tmp),event=True,event_stage=select)
            compose(server,Path(sys.argv[1]).resolve(),Path(data),shared)
