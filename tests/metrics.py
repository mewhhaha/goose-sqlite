"""Measure process-inclusive wall time. No compiler cache or resident daemon."""
from pathlib import Path
import json
import platform
import statistics
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

ROOT = Path(__file__).resolve().parents[1]
GOOSE = ROOT / "toolchain/goose-to-wasm-v2026.6-25-linux-x64/bin/goosew"
AOT = ROOT / "toolchain/wtime/wtime-aot"
profile = sys.argv[1]
flags = ["-O0", "--debug"] if profile == "fast" else ["-O2"]


def timed(argv, data=b""):
    start = time.perf_counter_ns()
    proc = subprocess.run(argv, input=data, check=True, capture_output=True, timeout=30)
    return (time.perf_counter_ns() - start) / 1e6, proc.stdout


def summary(values):
    return {"median_ms": round(statistics.median(values), 3), "runs": len(values)}


with TemporaryDirectory() as directory:
    root = Path(directory)
    goose, aot, scan, create = [], [], [], []
    for n in range(5):
        wasm, exe = root / f"{n}.wasm", root / f"{n}.elf"
        elapsed, _ = timed([GOOSE, ROOT / "main.goose", "--target", "wasm-direct",
                            "--wasm-memory64", "--wasm-fixed-regions", "--wasm-max-pages", "65536", "--no-daemon", "--cache-dir", root / f"cache{n}", *flags, "-o", wasm])
        goose.append(elapsed)
        elapsed, _ = timed([AOT, wasm, "--backend", "x64", "-o", exe])
        aot.append(elapsed)
    _, _ = timed(["sqlite3", "-batch", "-bail", "-init", "/dev/null", root / "image.db"],
                 (ROOT / "tests/fixture.sql").read_bytes())
    image = (root / "image.db").read_bytes()
    args = [arg for n in range(100) for arg in [str(n), "label", "00ff"]]
    for _ in range(11):
        elapsed, rows = timed([exe, "rows", "worker_kv"], image)
        if rows.count(b"\n") != 4001:
            raise SystemExit("Incomplete scan")
        scan.append(elapsed)
        elapsed, result = timed([exe, "create", *args])
        if len(result) != 8192:
            raise SystemExit("Incomplete output")
        create.append(elapsed)
    metrics = dict(profile=profile, platform=platform.platform(), wasm_bytes=wasm.stat().st_size,
                   elf_bytes=exe.stat().st_size, fixture_bytes=len(image), jsonl_bytes=len(rows),
                   goosew_cold=summary(goose), aot_cold=summary(aot),
                   scan_4001=summary(scan), create_100=summary(create))
    metrics["dd_rollback"] = json.loads((ROOT / f"out/state-metrics-{profile}.json").read_text())
    metrics["dd_cache"] = json.loads(subprocess.check_output([sys.executable,"-B",ROOT/"tests/capacity_metrics.py"],timeout=60))
    print(json.dumps(metrics, indent=2))
    (ROOT / f"out/metrics-{profile}.json").write_text(json.dumps(metrics, indent=2) + "\n")
