"""Two compiled Scriptw Memory callbacks and one real four-worker DD queue."""
from contextlib import ExitStack, closing
import json
from pathlib import Path
import select
import socket
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import time

import dd_oracle as oracle
from dd_dispatch import expect, kill_worker, children
import test_event as ev
from test_shard_sockets import request, response, drop
from wal_append import raw

REPLIES = b"reply 0 11\nreply 1 21\njoined\n"


def line(p, tag):
    assert select.select([p.stdout], [], [], 15)[0], tag
    data = p.stdout.readline(4096)
    assert data.startswith(tag) and data.endswith(b"\n"), (tag, data)
    return data[len(tag):-1]


def proposals(p):
    intents = []
    saved = []
    for key, n in (("first", 11), ("second", 21)):
        wire = line(p, b"intent ")
        value = json.dumps({"$dd": 1, "o": [], "r": n}, separators=(",", ":"))
        obj = json.loads(wire)
        assert obj == {"ops": [{"op": "put", "k": "count", "v": value, "e": "v1"}],
                       "actions": [], "outbox": [{"kind": "counter", "payload": value}],
                       "idem_key": key, "idem_result": value}
        intents.append(wire)
        saved.append(obj["idem_result"])
    return intents, saved


def standalone(elf, path, mode, *values):
    return subprocess.Popen([elf, "--allow-files", ".", "--", "callback", mode, *values],
                            cwd=path.parent, env={}, start_new_session=True, stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)


def exchange(elf, path, cut, ref, db, before, snap, launch):
    with ExitStack() as stack, ev.adopt_orphans(), launch(elf, path, "start") as p:
        try:
            port = int(line(p, b"port "))
            peers = [request(stack, port, name) for name in ("first", "second")]
            intents, saved = proposals(p)
            # Feed the actual serialized commands into DD's independent SQL implementation.
            ref.run_consumer("guest-group", *intents)
            assert ref.group == (6, 2, oracle.replies(b"{}", b"{}")), ref.group
            after = snap(ref.db)
            assert len(after["memory_commands"]) == 3 and len(after["memory_outbox"]) == 4
            assert [r[-2:] for r in after["memory_commands"][1:]] == [
                (saved[0].encode(), 5), (saved[1].encode(), 6)]
            db.execute("BEGIN")
            for stage in ("writing", "frame", "synced", "published"):
                expect(p, stage.encode())
                # Four storage workers, one native core and two encoding workers.
                assert len(children(p)) == 7, children(p)
                assert snap(db) == before
                with closing(sqlite3.connect(path, timeout=0)) as observer:
                    assert snap(observer) == (after if stage == "published" else before)
                if stage == "published" and cut == "half-close":
                    peers[0].shutdown(socket.SHUT_WR)
                    expect(p, b"half-close")
                if stage == "published" and cut in ("disconnect", "published", "both"):
                    drop(p, peers[0], 0)
                    if cut == "both":
                        drop(p, peers[1], 1)
                if cut == stage:
                    kill_worker(p, path, elf)
                    break
                p.stdin.write(b"go\n")
            else:
                out, err = p.communicate(timeout=10)
                expected = (b"discard 0\n" if cut in ("disconnect", "both") else b"sent 0\n")
                expected += (b"discard 1\n" if cut == "both" else b"sent 1\n") + b"joined\n"
                assert (p.returncode, out, err) == (0, expected, b""), (p.returncode, out, err)
            for i, peer in enumerate(peers):
                if peer.fileno() < 0:
                    continue
                if cut in ("complete", "half-close", "disconnect"):
                    response(peer, str(11+i*10).encode())
                assert peer.recv(1) == b""
        finally:
            reaped = ev.drain_group(p)
        assert reaped == 0
        db.execute("COMMIT")
        return after, saved


def restart(elf, path, saved, expected, launch):
    wal = path.with_suffix(".db-wal")
    old = (raw(path), raw(wal))
    with ev.adopt_orphans(), launch(elf, path, "restart", *saved) as p:
        try:
            out, err = p.communicate(timeout=15)
            assert (p.returncode, out, err) == (0, expected, b""), (p.returncode, out, err, expected)
        finally:
            reaped = ev.drain_group(p)
        assert reaped == 0
    assert old == (raw(path), raw(wal))


def legacy_replay(ref, path, saved, floor=6):
    # Stock DD is the first opener of this copy. Retain the stock control
    # and cache, replace only the disposable state image after closing it.
    for conn in ref.handles.values():
        conn.close()
    ref.handles.clear()
    assert not ref.path.with_suffix(".db-shm").exists()
    ref.path.write_bytes(raw(path))
    ref.path.with_suffix(".db-wal").write_bytes(raw(path.with_suffix(".db-wal")))
    ref.run_consumer("guest-replay")
    frames = [json.dumps({"replay": value}, separators=(",", ":")).encode() for value in saved]
    assert ref.group == (floor, 0, oracle.replies(*frames)), ref.group


def intermittent(elf, path, saved, after, snap, launch, ref):
    # This copy has lost its writer and its supervisor after publication.
    # Race an unrelated stock writer before the first recovery request.
    target = path.parent/"external"/path.name
    target.parent.mkdir()
    target.write_bytes(raw(path))
    target.with_suffix(".db-wal").write_bytes(raw(path.with_suffix(".db-wal")))
    with closing(sqlite3.connect(target, isolation_level=None)) as stock:
        assert snap(stock) == after
        for rev in (7, 8):
            stock.execute("BEGIN IMMEDIATE")
            assert stock.execute("UPDATE state_floor SET version=? WHERE version=?", (rev, rev-1)).rowcount == 1
            if rev == 7:
                assert stock.execute("UPDATE worker_kv SET value=?,version=7 WHERE worker='w' AND key='k'",
                                     (b"stock",)).rowcount == 1
            else:
                assert stock.execute("UPDATE memory_state SET value=?,version=8 WHERE binding='M' AND entity_key='73'",
                                     (b"99",)).rowcount == 1
                assert stock.execute("UPDATE memory_meta SET max_version=8 WHERE binding='M' AND entity_key='73'").rowcount == 1
            restart(elf, target, saved, b"unavailable\n", launch)
            stock.commit()
            current = snap(stock)
            for table in ("memory_outbox", "memory_commands"):
                assert current[table] == after[table]
            restart(elf, target, saved, REPLIES, launch)
            assert snap(stock) == current
        legacy_replay(ref, target, saved, floor=8)
        assert snap(ref.db) == current
        stock.execute("UPDATE memory_commands SET result_blob=x'30' WHERE idempotency_key='second'")
        restart(elf, target, saved, b"diverged\n", launch)
        assert snap(stock)["memory_outbox"] == after["memory_outbox"]
    print("PASS intervening stock writers, retained replies and divergent evidence", flush=True)


def check(elf, cut, snapshot, launch=standalone):
    ref = oracle.StockContract()
    try:
        ref.setUp()
        start = time.time_ns() // 1_000_000
        def snap(db):
            return snapshot(db, start)

        for i, key in enumerate(("73", "86")):
            assert oracle.route(b"w", b"M", key.encode()) == ref.shard == 12
            ref.db.execute("INSERT INTO memory_meta VALUES ('w','M',?,?,1)", (key, 4-i))
            ref.db.execute("INSERT INTO memory_state VALUES ('w','M',?,'count',?,'v1',0,?)",
                           (key, str(10+i*10).encode(), 4-i))
        before = snap(ref.db)
        for conn in ref.handles.values():
            conn.close()
        ref.handles.clear()
        with TemporaryDirectory() as tmp:
            path = Path(tmp)/ref.path.name
            path.write_bytes(raw(ref.path))
            wal = path.with_suffix(".db-wal")
            with closing(sqlite3.connect(path, isolation_level=None)) as db:
                db.executescript("BEGIN; UPDATE state_floor SET version=3; UPDATE state_floor SET version=4; COMMIT;")
                prior = raw(wal)
                after, saved = exchange(elf, path, cut, ref, db, before, snap, launch)
                if cut == "writing":
                    assert raw(wal) == prior
                live = before if cut in ("writing", "frame", "synced") else after
                durable = before if cut in ("writing", "frame") else after
                assert snap(db) == live
                # Independent first openers. Never carry a live wal-index into either copy.
                stock = path.with_name("cold.db")
                fresh = path.parent/"restart"/path.name
                fresh.parent.mkdir()
                for dst in (stock, fresh):
                    dst.write_bytes(raw(path))
                    dst.with_suffix(".db-wal").write_bytes(raw(wal))
                restart(elf, path, saved, b"unavailable\n" if cut in ("frame", "synced") else
                        b"prior\n" if cut == "writing" else REPLIES, launch)
                restart(elf, fresh, saved, b"unavailable\n" if cut == "frame" else
                        b"prior\n" if cut == "writing" else REPLIES, launch)
                if durable == after:
                    legacy_replay(ref, path, saved)
                    assert snap(ref.db) == after
                for dst in (stock, fresh):
                    with closing(sqlite3.connect(dst)) as recovered:
                        assert snap(recovered) == durable
                if cut == "published":
                    intermittent(elf, path, saved, after, snap, launch, ref)
                if cut == "disconnect":
                    restart(elf, path, saved[::-1], b"diverged\n", launch)
                    restart(elf, path, saved, REPLIES, launch)
                assert snap(db) == live
            with closing(sqlite3.connect(path)) as reopened:
                assert snap(reopened) == live
    finally:
        ref.doCleanups()
    print("PASS compiled Scriptw Memory", cut, flush=True)


def run(elf, snapshot, launch=standalone):
    for cut in ("complete", "half-close", "disconnect", "both", "writing", "frame", "synced", "published"):
        check(elf, cut, snapshot, launch)
