"""Check the actual DD server's residual SQL imports after opt-in binding."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import dd_link as link

UNBOUND = {"dd_db_checkpoint", "sql_memory_pending", "sql_memory_pinned",
           "sql_memory_try_pin", "sql_memory_unpin"}


def stage(tree, linux, raw):
    shutil.copytree(link.ROOT/"sqlite", tree/"sqlite", dirs_exist_ok=True)
    shutil.copy2(link.ROOT/"sqlite.goose", tree)
    shutil.copytree(linux/"src/linux", tree/"linux")
    link.bind_guest(raw, tree/"sqlite/host.goose")


def check(wasm):
    link.check(wasm, {name: link.CATALOG_TYPES[name] for name in UNBOUND})
    print("::warning::BLOCKED full DD after 17 SQL bindings", sorted(UNBOUND))


def direct(work, prepared, goosew, opt):
    # prepare-scriptw uses links into DD. Dereference into a private copy
    # before installing the owner, leaving the real consumer intact.
    tree = work/"server"
    shutil.copytree(prepared, tree)
    stage(tree, link.ROOT/"vendor/goose-linux", link.ROOT/"out/dd-sql.unlinked.wasm")
    wasm = work/"dd_server.wasm"
    subprocess.run([goosew,tree/"dd_server.goose","--target","wasm-direct",
                    "--wasm-memory64","--wasm-max-pages","1048576",opt,"-o",wasm],
                   check=True,timeout=180)
    check(wasm)


def launch(work, linux, opt):
    # Linux L37 with this revision of the owner. Use its pinned large
    # host linker and verify the failure separately from the raw server.
    sys.path.insert(0,str(linux/"integration"))
    import full_dd
    tree = full_dd.sources(work)
    link.build(tree,opt,work/"dd-sql")
    stage(tree,linux,work/"dd-sql.unlinked.wasm")
    products = work/"products"
    products.mkdir()
    for path in (linux/"build").glob("*.tar.gz"):
        (products/path.name).symlink_to(path)
    p = subprocess.run([linux/"build.py","--large-host",tree/"dd_server.goose"],
                       cwd=linux, capture_output=True,timeout=300,
                       env=dict(os.environ,BUILD_OUT=str(products),GOOSE_OPT=opt,GOOSEW_DAEMON="0"))
    wasm = products/"dd_server.wasm"
    marker = b'"env"::"dd_db_checkpoint" (FuncType { params: [I64], results: [I64] }) is not supported'
    if not wasm.exists() or not p.returncode or (products/"dd_server.elf").exists() or marker not in p.stderr:
        raise SystemExit(f"full server link changed {p.stderr[-1600:]!r}")
    check(wasm)
    print("::warning::BLOCKED native DD",opt,marker.decode())


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        if sys.argv[1] == "--linux":
            launch(Path(tmp), Path(sys.argv[2]).resolve(), sys.argv[3])
        else:
            direct(Path(tmp), *sys.argv[1:])
