"""Install the persistent callback gate in an unpacked L59 integration."""
from pathlib import Path
import sys

from dd_registered import stage


def change(path, old, new):
    source = path.read_text()
    if source.count(old) != 1:
        raise ValueError(f"registration drift in {path.name}: {old[:70]}")
    path.write_text(source.replace(old, new))


def configure(root):
    stage(root)
    change(root/"sql_registration.py", '"scripts/reference.sh"):', '''"scripts/reference.sh",
                 "scripts/dd_persistence.py","tests/dd/admitted.goose"):''')
    marker = "        full_guest.install(tree, server)"
    change(root/"native_build.py", marker, marker+"""
        import dd_persistence
        dd_persistence.install(tree,server)""")
    # Keep the Linux HTTP requests, pidfd cuts, response and storage
    # assertions intact. Supply the real admission launcher for every ELF.
    change(root/"test_shard_sockets.py", "def scenario(elf, src, root, mode):",
           "def scenario(elf, src, root, mode, generation):")
    live = root/"live_registered.py"
    # L59 checks the lifetime of the Scriptw core and two encoders. Keep
    # that exact check, independently accounting for the four SQL workers
    # created before the listeners and before any guest or encoder.
    change(live, "def launch(elf, root):", "def launch(elf, root, *, restored_js=False, cut=None):")
    change(live, "stdin=subprocess.DEVNULL,stdout=", "stdin=subprocess.PIPE if cut else subprocess.DEVNULL,stdout=")
    change(live,"            assert select.select([p.stderr],[],[],15)[0]",r"""            if cut:
                p.stdin.write(cut.encode()+b"\n")
            assert select.select([p.stderr],[],[],15)[0]""")
    change(live, "            def post(path,obj):", """            startup = set(children(p))
            # Restoring a default-runtime JS worker also starts one JS
            # process. Never mistake it for an identifiable SQL worker.
            assert len(startup) == 4 + int(restored_js), startup
            if not restored_js:
                p.sql_workers = startup
            def post(path,obj,*,reject=None):
                if reject:
                    import http.client
                    import json
                    with closing(http.client.HTTPConnection("127.0.0.1",private,timeout=20)) as c:
                        c.request("POST",path,json.dumps(obj).encode(),
                                  {"Authorization":"Bearer "+token,"Content-Type":"application/json"})
                        response = c.getresponse()
                        error = json.loads(response.read())
                        assert (response.status,error["error"]) == reject,error
                        return""")
    change(live, "def workers(proc):", '''def executors(proc):
    ids = set(children(proc))
    assert proc.sql_workers <= ids
    for pid in proc.sql_workers:
        files = Path("/proc")/pid/"fd"
        assert not any(str(f.readlink()).startswith("socket:") for f in files.iterdir()),pid
    return ids - proc.sql_workers


def workers(proc):''')
    change(live, "    ids = set(children(proc))\n    assert len(ids) == 3,",
           "    ids = executors(proc)\n    assert len(ids) == 3,")
    change(live, "    encoders = set(children(proc))", "    encoders = executors(proc)")
    gate = root/"full_dd_native.py"
    # Retain L59's successful full-link, ELF and authenticated HTTP
    # rollback requirements. Feed the very same audited image to D33.
    marker = "                http_registration.exercise_js(work,server)"
    change(gate, marker, marker+'''
        assert persist and not exercise and not missing
        binary = server
        # Only the managed policy admission and watchdog use D33's tools.
        # The DD server and its SQLite owner use the audited Linux build.
        provider = work/"outbound"
        subprocess.run(["sh","scripts/toolchain.sh"],cwd=provider,check=True,timeout=150)
        bins = provider/"build/tools"
        env = dict(os.environ,
                   PATH=os.pathsep.join([str(bins/"goose-to-wasm-v2026.6-5-linux-x64/bin"),
                                         str(bins),os.environ["PATH"]]),
                   PYTHONPATH=os.pathsep.join([str(provider/"tests/dd"),str(dd.ROOT/"integration")]))
        profile = {"-O0":"fast","-O2":"release"}[env["GOOSE_OPT"]]
        test = Path(env["DD_STOCK_TEST"]).with_name("dd_admitted.py")
        subprocess.run(["bash","-ec",'source scripts/reference.sh && /usr/bin/python3 -uB "$@"',
                        "gate",test,binary,profile,tree],cwd=work,env=env,check=True,timeout=420)
        if "DD_OVERFLOW_STOCK" in env:
            test = test.with_name("dd_overflow.py")
            outcome = subprocess.run(["bash","-ec",'source scripts/reference.sh && /usr/bin/python3 -uB "$@"',
                        "overflow",test,binary,env["DD_OVERFLOW_STOCK"],env["DD_OVERFLOW_HTTPS"]],
                        cwd=work,env=env,timeout=120)
            if outcome.returncode != 0 or not (test.parent/"overflow-verified").is_file():
                raise RuntimeError(("review overflow compatibility",outcome.returncode))


''')


if __name__ == "__main__":
    configure(Path(sys.argv[1]))
