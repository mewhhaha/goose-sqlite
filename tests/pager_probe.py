"""Check the pinned standalone ABI. A missing capability remains BLOCKED."""
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
GOOSE = ROOT / "toolchain/goose-to-wasm-v2026.6-2-linux-x64/bin/goosew"
AOT = ROOT / "toolchain/wtime/wtime-aot"


def build(work, body):
    (work / "probe.goose").write_text(body)
    subprocess.run([GOOSE, "probe.goose", "--target", "wasm-direct", "-O2", "-o", "probe.wasm"],
                   cwd=work, check=True, timeout=20)
    return subprocess.run([AOT, "probe.wasm", "--backend", "x64", "-o", "probe"],
                          capture_output=True, cwd=work, timeout=20)


with TemporaryDirectory() as temp:
    work = Path(temp)
    control = build(work, """
import os;
fn main() {
    var buf: u8[>..] = [];
    var nonce: u8[4] = [0; 4];
    if !random_bytes(nonce[..]) || !write_file("test", "before")
        || !write_file_atomic("test", "after") || !read_file("test", buf)
        || buf[..] != "after" { abort("control failed"); }
}
""")
    control.check_returncode()
    subprocess.run(["./probe", "--allow-files", ".", "--"], cwd=work, check=True, timeout=5)
    print("PASS · direct AOT whole-file control, replacement and entropy")
    probes = {
        "gs_os_read_file_range": """
import os;
fn main() { var data: u8[>..] = []; print(read_file("test", 0, 1, data)); }
"""
    }
    # These names are a proposed interface, not advertised runtime functions.
    for name, signature, call in [
        ("lock_range", "handle: i64, offset: i64, count: i64, mode: i64", "-1, 0, 1, 0"),
        ("sync", "handle: i64", "-1"),
        ("write_at", "handle: i64, offset: i64, data: const u8[:]", '-1, 0, "a"'),
        ("truncate", "handle: i64, size: i64", "-1, 0"),
    ]:
        symbol = "gs_os_" + name
        probes[symbol] = (f'extern fn probe({signature}) -> i64 = "{symbol}";\n'
                          f'fn main() {{ print(probe({call})); }}')
    for symbol, source in probes.items():
        result = build(work, source)
        expected = f'standalone executable import "env"::"{symbol}"'.encode()
        if result.returncode != 4 or expected not in result.stderr:
            raise SystemExit(f"Capability changed, reassess {symbol}: {result.stderr!r}")
        print("BLOCKED ·", result.stderr.decode().strip())
