"""Use D33's verified admission supervisor for one composed DD ELF."""
from contextlib import contextmanager, ExitStack, closing
from hashlib import sha256
import os
from pathlib import Path
import sqlite3
import signal
import select
import socket
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

import live_registered as server
import dd_callbacks
from dd_mutations import snapshot
import test_event as ev
import test_shard_sockets as sockets
from dd_lanes import expect

from managed import RULE, issuer, sign
from native import build as compile_worker
from peer import listener
from reference import certificates
from restart import Policy, Supervisor, provision


class Session:
    def __init__(self, stack, binary, grant, key, floor, observed, guard, *, directory):
        self.guard = guard
        dns, origin = [stack.enter_context(listener()) for _ in range(2)]
        fds = []
        for _ in range(16):
            fd = os.eventfd(0, os.EFD_CLOEXEC | os.EFD_NONBLOCK)
            stack.callback(os.close, fd)
            fds.append(fd)
        fds.append(guard.stdout.fileno())
        # Only disposable SQLite images are in the writable root. No
        # policy store, issuer key, outbound credentials or source tree.
        cmd = [binary, "--allow-files", ".", "--", grant, str(dns.getsockname()[1]),
               key, str(origin.getsockname()[1]), "2500", str(observed),
               "goose-managed", "dd-storage-v1", *map(str, fds)]
        self.proc = stack.enter_context(subprocess.Popen(
            cmd, env={}, cwd=directory, pass_fds=fds, stdin=subprocess.PIPE, bufsize=0,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True))
        stack.callback(ev.drain_group, self.proc)

    def advance(self, epoch, blob):
        assert self.guard.poll() is None
        self.proc.stdin.write(struct.pack("<q", epoch) + sha256(blob).digest())
        expect(self.proc, b"admitted")

    def stop(self):
        assert self.proc.poll() is not None


class Launch:
    def __init__(self, stack, root, writer, binary):
        certificates(root)
        key, public = issuer(root, "sign.key")
        self.policy = Policy(10, public, sign(key, (root/"ca.pem").read_bytes(), 10, table=[(7, RULE)]))
        services = provision(stack, root, self.policy)
        self.host = Supervisor(stack, root, writer, binary, services,
                               controller=lambda *a, **kw: Session(*a, directory=self.directory, **kw))
        self.calls = 0

    def revoked(self, directory):
        self.directory = directory
        assert self.host.activate(self.policy)
        guard = self.host.guard
        p = self.host.running.proc
        try:
            guard.stdin.close()
            assert guard.wait(timeout=5) == 0
            out, err = p.communicate(input=b"start\n", timeout=5)
            assert (p.returncode, out, err) == (0, b"", b"")
            assert not list(directory.iterdir())
        finally:
            ev.drain_group(p)
            self.host.drain()

    @contextmanager
    def open(self, elf, path, mode, *values):
        assert elf == self.host.managed and self.host.running is None
        self.directory = path.parent
        assert self.host.activate(self.policy)
        self.calls += 1
        ctrl = self.host.running
        p = ctrl.proc
        try:
            assert os.path.samefile(f"/proc/{p.pid}/exe", elf)
            p.stdin.write(("\n".join([mode, *values])+"\n").encode())
            yield p
            assert ctrl.guard.poll() is None
        finally:
            try:
                reaped = ev.drain_group(p)
            finally:
                self.host.drain()
            assert reaped == 0

    @contextmanager
    def generation(self, elf, root, mode):
        with ev.adopt_orphans(), self.open(elf, root/"shard-00.db", mode) as proc:
            port = dd_callbacks.line(proc, b"")
            assert port.strip().isdigit()
            yield proc, int(port)


def rollback_rejections(binary):
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        source = "export default {fetch(){return new Response('active');}}"
        with server.launch(binary,root) as (port,post,proc):
            active = post("/v1/deploy", dict(name="fixture", source=source, assets=[], server_modules=[],
                           config=dict(runtime="scriptw", public=True, bindings=[]), temporary=False))["deployment_id"]
            assert ev.read(port, "ok") == b"active"
        # Seed inactive, expired history with stock. Only DD ever changes
        # the active pointer, including in the positive L59 rollback test.
        with closing(sqlite3.connect(root/"control.db", isolation_level=None)) as db:
            db.execute("""INSERT INTO deployments SELECT 'expired',worker_name,source,config_json,assets_json,
                          server_modules_json,asset_headers,created_at_ms,1,1 FROM deployments""")
        with server.launch(binary,root) as (port,post,proc):
            for key, worker in (("missing","fixture"), (active,"other")):
                post("/v1/admin/rollback", dict(worker=worker, deployment_id=key),
                     reject=(404,"deployment not found"))
            post("/v1/admin/rollback", dict(worker="fixture", deployment_id="expired"),
                 reject=(409,"expired temporary deployment cannot be rolled back"))
            assert ev.read(port, "ok") == b"active"
        server.stock(root, active, {active:source, "expired":source})
        print("PASS missing, cross-worker and expired rollback rejected", flush=True)


class Retired(Exception):
    """Skip the normal graceful shutdown after a verified host failure."""


def retire(binary,proc,victim):
    children = set(server.children(proc))
    assert str(victim) in proc.sql_workers and str(victim) in children
    fd = os.pidfd_open(int(victim))
    try:
        assert os.path.samefile(f"/proc/{victim}/exe",binary)
        assert str(victim) in server.children(proc)
        signal.pidfd_send_signal(fd,signal.SIGKILL)
    finally:
        os.close(fd)
    assert proc.wait(timeout=5) == 1, "unexpected host status"
    assert proc.communicate(timeout=3) == (b"",b"Host: host failure\n")
    assert not any(Path("/proc",pid).exists() for pid in children)


def drain_loss(binary,source,bindings):
    """Lose the active SQL worker while a replacement waits for drain."""
    from concurrent.futures import ThreadPoolExecutor
    from dd_dispatch import owners
    from http.client import RemoteDisconnected
    from test_dd import until

    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        path = root/"state/shard-00.db"
        deploy = dict(name="fixture",source=source,assets=[],server_modules=[],
                      config=dict(runtime="scriptw",public=True,bindings=bindings),temporary=False)
        try:
            with server.launch(binary,root) as (port,post,proc):
                key = post("/v1/deploy",deploy)["deployment_id"]
                assert ev.read(port,"put") == b"put"
                with closing(sqlite3.connect(path,isolation_level=None)) as db:
                    db.execute("BEGIN IMMEDIATE")
                    saved = snapshot(db,0)
                    assert saved["state_floor"] == [(1,1,1)]
                    with ev.request(port,"put"), ThreadPoolExecutor(1) as pool:
                        until(lambda: owners(proc,path))
                        victim, = owners(proc,path)
                        change = pool.submit(post,"/v1/deploy",dict(deploy,source=source.replace("'first'","'second'")))
                        assert select.select([proc.stdout],[],[],5)[0]
                        assert proc.stdout.readline()==b"draining\n" and not change.done()
                        assert owners(proc,path) == [victim]
                        retire(binary,proc,victim)
                        try:
                            change.result(timeout=5)
                        except (ConnectionResetError,RemoteDisconnected):
                            pass
                        else:
                            raise AssertionError("unexpected deployment acknowledgement")
                    db.execute("ROLLBACK")
                    assert snapshot(db,0) == saved
                raise Retired
        except Retired:
            pass
        with server.launch(binary,root) as (port,_,proc):
            assert ev.read(port,"version") == b"first"
            assert ev.read(port,"get") == b"written"
        with closing(sqlite3.connect(path)) as db:
            assert snapshot(db,0) == saved
        server.stock(root,key,{key:source})
        print("PASS bound KV contention, worker death during deployment drain and original route on restart",flush=True)


def lost_receipt(binary, source, bindings, result):
    """Lose the HTTP reply and an idle SQL worker after a real commit."""
    import time

    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        path = root/"state/shard-01.db"
        try:
            with server.launch(binary,root) as (port,post,proc):
                key = post("/v1/deploy",dict(name="fixture",source=source,assets=[],server_modules=[],
                           config=dict(runtime="scriptw",public=True,bindings=bindings),temporary=False))["deployment_id"]
                assert ev.read(port,"put") == b"put"
                start = time.time_ns()//1_000_000
                with ev.request(port,"counter") as client:
                    # Wait for a readable response and discard it. Receipt
                    # loss is observed by the client, never inferred by DD.
                    assert select.select([client],[],[],10)[0]
                    assert client.recv(1,socket.MSG_PEEK) == b"H"
                    client.setsockopt(socket.SOL_SOCKET,socket.SO_LINGER,struct.pack("ii",1,0))
                with closing(sqlite3.connect(path)) as db:
                    saved = snapshot(db,start)
                    assert saved["memory_commands"] == [(1,"fixture","M","20","once",result,1)]
                    assert len(saved["memory_outbox"]) == 1
                # No requests or artificial wakeups after worker death.
                retire(binary,proc,min(proc.sql_workers))
                raise Retired
        except Retired:
            pass
        with server.launch(binary,root) as (port,_,proc):
            assert ev.read(port,"counter") == b"11"
            assert ev.read(port,"get") == b"written"
        with closing(sqlite3.connect(path)) as db:
            assert snapshot(db,start) == saved
        server.stock(root,key,{key:source})
        print("PASS deployed unread reply, reset, idle SQL death, pool retirement and cold retry",flush=True)


def deployed(binary):
    """No barrier or alternate entry. Deploy through the authenticated server."""
    from dd_oracle import route
    import time

    source = """export default { async fetch(req, env) {
      if (req.url.endsWith('/version')) return new Response('first');
      if (req.url.endsWith('/put')) {
        await env.KV.put('hello', 'written');
        return new Response('put');
      }
      if (req.url.endsWith('/get')) return new Response(await env.KV.get('hello'));
      const result = await env.M.get('20').atomic(tx => {
        const n = (tx.get('count') || 10) + 1;
        tx.put('count', n);
        tx.emit('counter', n);
        return n;
      }, {idempotencyKey:'once'});
      return new Response(String(result));
    }}"""
    bindings = [dict(type="kv",binding="KV"),dict(type="memory",binding="M")]
    assert route(b"fixture",b"KV",b"hello") == 0 and route(b"fixture",b"M",b"20") == 1
    result = b'{"$dd":1,"o":[],"r":11}'
    changed = b'{"$dd":1,"o":[],"r":41}'
    drain_loss(binary,source,bindings)
    lost_receipt(binary,source,bindings,result)
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        paths = [root/"state"/f"shard-{i:02d}.db" for i in range(2)]
        with server.launch(binary,root) as (port,post,proc):
            key = post("/v1/deploy",dict(name="fixture",source=source,assets=[],server_modules=[],
                       config=dict(runtime="scriptw",public=True,bindings=bindings),temporary=False))["deployment_id"]
            assert ev.read(port,"put") == b"put"
            assert ev.read(port,"get") == b"written"
            start = time.time_ns()//1_000_000
            assert ev.read(port,"counter") == b"11"
            assert ev.read(port,"counter") == b"11"
            assert set((root/"state").glob("*.db")) == set(paths)
            assert not list(root.glob("shard-*.db"))
            after = []
            for i,path in enumerate(paths):
                with closing(sqlite3.connect(path,isolation_level=None)) as db:
                    db.execute("BEGIN IMMEDIATE")
                    first = snapshot(db,start)
                    assert first["state_floor"] == [(1,1,1)]
                    if i == 0:
                        assert first["worker_kv"] == [(1,"fixture","KV","hello",b"written","text",0,1)]
                        assert not any(rows for name,rows in first.items() if name.startswith("memory_"))
                        db.execute("UPDATE worker_kv SET value=?,version=2",(b"external",))
                    else:
                        prefix = (1,"fixture","M","20")
                        assert not first["worker_kv"]
                        assert first["memory_state"] == [(*prefix,"count",result,"v1",0,1)]
                        assert first["memory_meta"] == [(*prefix,1,1)]
                        assert first["memory_commands"] == [(*prefix,"once",result,1)]
                        effect, = first["memory_outbox"]
                        assert effect[:-1] == (*prefix,"1:0",1,0,"counter",result,"pending",0)
                        assert type(effect[-1]) is int and start <= effect[-1] <= time.time_ns()//1_000_000
                        db.execute("UPDATE memory_state SET value=?,version=2",(changed,))
                        db.execute("UPDATE memory_meta SET max_version=2")
                    db.execute("UPDATE state_floor SET version=2")
                    db.execute("COMMIT")
                    after.append(snapshot(db,start))
            assert ev.read(port,"get") == b"external"
            assert ev.read(port,"counter") == b"11"
            # A new guest generation must read the same durable receipts
            # through fresh owner tokens. Keep the SQL pool across rotation.
            assert ev.read(port,"version") == b"first"
            initial, = server.executors(proc)
            replacement = source.replace("'first'", "'second'")
            next_key = post("/v1/deploy",dict(name="fixture",source=replacement,assets=[],server_modules=[],
                            config=dict(runtime="scriptw",public=True,bindings=bindings),temporary=False))["deployment_id"]
            assert next_key != key and not server.executors(proc)
            assert ev.read(port,"version") == b"second"
            assert ev.read(port,"get") == b"external"
            assert ev.read(port,"counter") == b"11"
            current, = server.executors(proc)
            assert current != initial
            assert post("/v1/admin/rollback",dict(worker="fixture",deployment_id=key))["deployment_id"] == key
            assert not server.executors(proc)
            assert ev.read(port,"version") == b"first"
            assert ev.read(port,"counter") == b"11"
            restored, = server.executors(proc)
            assert restored not in (initial,current)
        with server.launch(binary,root) as (port,_,proc):
            assert ev.read(port,"version") == b"first"
            assert ev.read(port,"get") == b"external"
            assert ev.read(port,"counter") == b"11"
        for path,expected in zip(paths,after):
            with closing(sqlite3.connect(path)) as db:
                assert snapshot(db,start) == expected
        server.stock(root,key,{key:source,next_key:replacement})
        print("PASS deployed KV and Memory, external commits, warm rotation, rollback, restart and exact outbox replay protection",flush=True)


def exercise(binary, writer, src):
    rollback_rejections(binary)
    deployed(binary)
    with TemporaryDirectory() as tmp, ExitStack() as stack:
        launch = Launch(stack, Path(tmp), writer, binary)
        assert not launch.host.confirm(launch.policy, candidate=launch.policy.blob[:-1])
        print("PASS signed admission refuses truncated policy", flush=True)
        with TemporaryDirectory() as denied:
            launch.revoked(Path(denied))
        print("PASS revoked generation refused before storage admission", flush=True)
        dd_callbacks.run(binary, snapshot, launch.open)
        for mode in ("normal", "before", "after", "lost", "lost-point", "lost-after"):
            with TemporaryDirectory() as root:
                sockets.scenario(binary, src, Path(root), mode, launch.generation)
        assert launch.calls == 43, launch.calls
        print("PASS admitted executable", sha256(binary.read_bytes()).hexdigest(), launch.calls, flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 4 or not __debug__:
        raise SystemExit("require server, profile, pinned server sources and assertions")
    exercise(Path(sys.argv[1]), compile_worker(sys.argv[2],"admission"), Path(sys.argv[3]))
