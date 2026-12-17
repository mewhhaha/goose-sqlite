"""Install the persistent callback gate in an unpacked L58 integration."""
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
    gate = root/"full_dd_native.py"
    # Retain L58's successful full-link, ELF and authenticated HTTP
    # rollback requirements. Feed the very same audited image to D33.
    marker = "                http_registration.exercise_js(work,server)"
    change(gate, marker, marker+'''
        assert persist and args.require_rollback and not exercise and not missing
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


''')


if __name__ == "__main__":
    configure(Path(sys.argv[1]))
