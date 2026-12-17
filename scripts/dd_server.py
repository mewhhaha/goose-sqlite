"""Check the actual DD server's residual SQL imports after opt-in binding."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import dd_link as link


def stage(tree, linux, raw):
    shutil.copytree(link.ROOT/"sqlite", tree/"sqlite", dirs_exist_ok=True)
    shutil.copy2(link.ROOT/"sqlite.goose", tree)
    shutil.copytree(linux/"src/linux", tree/"linux")
    link.bind_guest(raw, tree/"sqlite/host.goose")


def check(wasm):
    section, _, types = link.check(wasm, {})
    stream = section(2)
    notify = []
    for _ in range(link.unsigned(stream)):
        namespace, name = link.vector(stream), link.vector(stream)
        if stream.read(1) != b"\0":
            raise ValueError("unexpected import kind")
        typ = types[link.unsigned(stream)]
        if name in (b"dd_address",b"dd_copy_in",b"dd_copy_out"):
            raise ValueError("memory primitive still imported")
        if name == b"dd_notify":
            notify.append((namespace,typ))
    if notify != [(b"env",(b"",b""))]:
        raise ValueError("reassess native DD completion boundary")
    print("Full DD memory64: 22 SQL bindings, zero residual SQL imports. Native launch unverified.")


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
    linked = work/"linked.wasm"
    link.intrinsics(wasm,linked)
    check(linked)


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
    # Insert the same lowering between goosew and the actual Linux
    # linker in the temporary archive only. Keep all host flags and limits.
    source = (linux/"build.py").read_text()
    anchor = "        wtime.link_linux_host("
    if source.count(anchor) != 1:
        raise ValueError("Linux linker hook changed")
    driver = linux/"bind_dd.py"
    driver.write_text(source.replace(anchor, """        import dd_link
        raw = wasm.with_suffix(".raw.wasm")
        wasm.rename(raw)
        dd_link.intrinsics(raw,wasm)
"""+anchor))
    p = subprocess.run([sys.executable,"-B",driver,"--large-host",tree/"dd_server.goose"],
                       cwd=linux, capture_output=True,timeout=300,
                       env=dict(os.environ,BUILD_OUT=str(products),GOOSE_OPT=opt,GOOSEW_DAEMON="0",
                                PYTHONPATH=str(link.ROOT/"scripts")))
    wasm = products/"dd_server.wasm"
    marker = b'"env"::"dd_notify" (FuncType { params: [], results: [] }) is not supported'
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
