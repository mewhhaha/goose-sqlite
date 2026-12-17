"""Select this checkout in a disposable Linux L55 registration build."""
from pathlib import Path
import sys
import shutil

ROOT = Path(__file__).resolve().parents[1]


def stage(integration):
    source = integration/"sql_registration.py"
    text = source.read_text()
    start = text.index('OWNER = "')
    end = text.index("    # The sibling owns SQL",start)
    source.write_text(text[:start]+'''OWNER = "local worktree"


def build(work, checkout, src):
    for name in ("sqlite","vendor/dd-abi"):
        shutil.copytree(checkout/name,work/name)
    for name in ("sqlite.goose","tests/dd/sql_trace.goose","tests/dd/points.goose","tests/dd/cache.goose",
                 "scripts/dd_relocate.py","scripts/dd_link.py","scripts/dd_observer.py",
                 "scripts/dd_cache_stage.py","scripts/dd_registered.py","scripts/dd_batch_stage.py","tests/dd/dispatch.goose",
                 "tests/dd/native_lanes.goose","tests/dd/group_source.py","tests/dd/candidate.goose",
                 "tests/dd/group_trace.goose","tests/dd/mutations.goose","tests/dd/callbacks.goose","scripts/reference.sh"):
        (work/name).parent.mkdir(exist_ok=True,parents=True)
        shutil.copy2(checkout/name,work/name)
    # Follow Linux L50's policy for the staged inventory test.
    fixture = work/"tests/dd/sql_trace.goose"
    body = fixture.read_text()
    startup = body[body.index("fn startup("):body.index("fn main()")]
    entry = '    if argv.len >= 3 && argv[1] == "disposable-storage" { startup(argv[..]); return; }'
    if body.count(entry)!=1 or startup.count("ddsql::allow_")!=4 or body.count("ddsql::allow_")!=12:
        raise ValueError("review startup grants")
    if startup.count("ddsql::executor_shard =")!=2 or body.count("ddsql::executor_shard")!=2:
        raise ValueError("review executor scope")
    body = body.replace(startup,"").replace(entry,"")
    for grant,count in (("allow_writes = true;",4),("allow_checkpoints = true;",3),
                        ('allow_control_init = op == "init" || op == "start-save";',1)):
        marker = "ddsql::"+grant
        if body.count(marker)!=count:
            raise ValueError("review owner grants")
        body = body.replace(marker,"")
    if "ddsql::allow_" in body:
        raise ValueError("unexpected grant")
    fixture.write_text(body)
    for pkg in ("877b00bd5ab6a3792fdffebd4aeebe0b8178df3c21f0e06f6a3c5186f7a799d9",
                "0a459adaffd901109f7811ab65f58e7a957b4907d05539cf3d1184efdcde0468"):
        (work/"toolchain").mkdir(exist_ok=True)
        if (checkout/"toolchain"/pkg).is_file():
            shutil.copy2(checkout/"toolchain"/pkg,work/"toolchain"/pkg)
'''+text[end:])


def extend(integration):
    # Only the separate probe receives a disposable-write entry point.
    build = integration/"native_build.py"
    marker = '        w.build_linux_host(goosew, flags("probe.wasm", 4194304)'
    text = build.read_text()
    if text.count(marker)!=1:
        raise ValueError("review registered probe build")
    build.write_text(text.replace(marker,'''        import dd_registered
        entry = tree/"src/guest/registered_guest.goose"
        from dd_batch_stage import dispatch
        sockets = ROOT/"integration/shard_sockets.goose" if (server/"codecs").is_dir() else None
        entry.write_text(dispatch(dd_registered.lanes(entry.read_text(),storage),server,sockets))
'''+marker))
    shutil.copy2(ROOT/"tests/dd_lanes.py",integration)
    shutil.copy2(ROOT/"tests/dd_dispatch.py",integration)
    gate = integration/"full_dd_native.py"
    text = gate.read_text()
    start = text.index('        subprocess.run(["bash","-ec",')
    end = text.index('        print("::warning::',start)
    if text[start:end].count("/test,stage,tree")!=1:
        raise ValueError("review registered KV test")
    checks = "".join(text[start:end].replace("/test,stage,tree",f'/"{name}",stage,tree')
                     for name in ("dd_lanes.py","dd_dispatch.py"))
    checks += """        subprocess.run(["bash","-ec",'source scripts/reference.sh && /usr/bin/python3 -B "$@"',
                        "gate",os.environ["DD_STOCK_TEST"],stage/"probe.elf"],cwd=work,
                       env=dict(os.environ,PYTHONPATH=str(dd.ROOT/"integration"),
                                DD_SOCKET_TEST=str(int(codecs is not None))),check=True,timeout=180)
"""
    gate.write_text(text[:end]+checks+text[end:])


def lanes(program,storage):
    import dd_link
    marker = "    let fd = tcp::completion_fd();"
    if program.count(marker)!=1:
        raise ValueError("review DD native lane entry")
    helpers = [dd_link.kv_worker(storage)]
    return program.replace(marker,marker+"""
    var argv = args();
    if argv.len == 2 { exercise_lanes(fd,argv[1]); return; }""")+"\n"+"\n".join(helpers)+(
        ROOT/"tests/dd/native_lanes.goose").read_text()


if __name__=="__main__":
    stage(Path(sys.argv[1]))
    extend(Path(sys.argv[1]))
