#!/usr/bin/env python3
"""Build a trusted Goose entry point as direct Wasm, then a static Linux ELF."""

import argparse
import hashlib
import importlib.util
import os
import platform
import subprocess
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
OUT = Path(os.getenv("BUILD_OUT", ROOT / "build")).resolve()
OPT = os.getenv("GOOSE_OPT", "-O2")
GOOSE = "goose-to-wasm-v2026.6-2-linux-x64"
REV = "5349e35a9270489c0b3c622598d2223ea6611d55"
ARCHIVES = [
    (f"https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-2/{GOOSE}.tar.gz",
     "657e8b1a0c5cda9d3ee6511df7162bd46efd991dbfda9a17d563f0ebea4c1228"),
    ("https://github.com/mewhhaha/wtime/releases/download/v0.14.0/"
     "wtime-aot-v0.14.0-x86_64-unknown-linux-gnu.tar.gz",
     "a644f9a08e5052436e789c1bdd5c9bfed0be24699f2f9012e5482bda67516e44"),
    (f"https://codeload.github.com/mewhhaha/wtime/tar.gz/{REV}",
     "dd5d4e6ed1918a6ac9756e7cc4f4fdc09e69db8e9ce9284234b0aae1efe2cb94"),
]


def unpack(stage):
    # Cache only the archives. Check each one again before running any code.
    for url, sha in ARCHIVES:
        path = OUT / (sha + ".tar.gz")
        if not path.exists():
            temp = stage / "download"
            subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", temp, url], check=True)
            if hashlib.sha256(temp.read_bytes()).hexdigest() != sha:
                raise SystemExit(f"SHA256 mismatch for {url}")
            temp.replace(path)
        if hashlib.sha256(path.read_bytes()).hexdigest() != sha:
            raise SystemExit(f"Corrupt archive. Remove {path} and retry.")
        with tarfile.open(path) as archive:
            members = archive.getmembers()
            if REV in url:
                members = [m for m in members if m.name.startswith(
                    (f"wtime-{REV}/src/", f"wtime-{REV}/scripts/"))]
            archive.extractall(stage, members=members, filter="data")


def extend_runner(stage):
    """Attach a typed flock pointer binding to this disposable x64 linker only."""
    aot = stage / f"wtime-{REV}/src/aot"
    backend = aot / "x64_process.goose"
    text = backend.read_text()
    for marker, addition in [
        ('name == "wt_ctl" ||', ' name == "gl_ofd" ||'),
        ('else if name == "sys_fcntl" { process_syscall(a, 72, 3, 0); }',
         '\n    else if name == "sys_ofd_fcntl" { process_syscall(a, 72, 3, 4); }'),
    ]:
        if text.count(marker) != 1:
            raise SystemExit("unexpected private x64 process ABI")
        text = text.replace(marker, marker + addition)
    backend.write_text(text)
    with (aot / "support/runner.goose").open("ab") as runner:
        runner.write((ROOT / "support/ofd.goose").read_bytes())


def build(stage, sources, native_runner=False):
    extend_runner(stage)
    goosew = str(stage / GOOSE / "bin/goosew")
    bootstrap = str(stage / "wtime-aot")
    script = stage / f"wtime-{REV}/scripts/build.py"
    spec = importlib.util.spec_from_file_location("wtime_build", script)
    wtime = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(wtime)

    cache = OUT / "cache"
    cache.mkdir(exist_ok=True)
    if native_runner:
        sources = [Path("store_runner.goose")]
    for source in sources:
        wasm = OUT / (source.stem + ".wasm")
        elf = OUT / (source.stem + ".elf")
        pages = "8388608" if native_runner else "65536"
        flags = ["--target", "wasm-direct", "--wasm-memory64", "--wasm-max-pages",
                 pages, "--cache-dir", str(cache), OPT, "-o", str(wasm)]
        if native_runner:
            wtime.build_linux_host(goosew, flags, memory_views=True)
        else:
            subprocess.run([goosew, source.resolve(), *flags], check=True)
        # This upstream helper creates a temporary linker with runner.goose
        # embedded. The release compiler alone cannot resolve wt_socket etc.
        wtime.link_linux_host(goosew, bootstrap, wtime.tool_digest(bootstrap),
                              cache, OPT, wasm, elf, "x64")
        print(elf)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native-runner", action="store_true",
                        help="build the pinned Linux x64 wtime Store runner for trusted image tests")
    parser.add_argument("sources", nargs="*", type=Path)
    args = parser.parse_args()
    if args.native_runner and args.sources:
        parser.error("choose either a Store runner or application sources")
    if not args.sources and not args.native_runner:
        args.sources = [ROOT / "src/loopback.goose"]
    if OPT not in ("-O0", "-O2"):
        parser.error("GOOSE_OPT must be -O0 or -O2")
    if (platform.system(), platform.machine()) != ("Linux", "x86_64"):
        parser.error("this build requires Linux x86-64")
    if len({s.stem for s in args.sources}) != len(args.sources):
        parser.error("source basenames must be unique")
    OUT.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT) as directory:
        stage = Path(directory)
        unpack(stage)
        build(stage, args.sources, args.native_runner)


if __name__ == "__main__":
    main()
