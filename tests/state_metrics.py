"""Measure a cold direct-AOT DD build and synchronous rollback fixture workloads."""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import statistics
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

import dd_oracle

ROOT = dd_oracle.ROOT
EXE = ROOT / "out/state-candidate"
BUILD = ROOT / "toolchain/linux"
source, profile = sys.argv[1:]
opt = {"fast": "-O0", "release": "-O2"}[profile]


def measure(cmd, **kwargs):
    start = time.perf_counter_ns()
    subprocess.run(cmd, check=True, timeout=90, stdout=subprocess.DEVNULL, **kwargs)
    return (time.perf_counter_ns() - start) / 1e6


def summary(values):
    return {"median_ms": round(statistics.median(values), 3), "runs": len(values)}


headers = subprocess.check_output(["readelf", "-l", EXE], env=dict(os.environ, LC_ALL="C"))
if b"INTERP" in headers or b"DYNAMIC" in headers or b"LOAD" not in headers:
    raise SystemExit("Expected a standalone native candidate")

cold = []
for _ in range(3):
    # The upstream builder rechecks its SHA-256 pins before extraction.
    with TemporaryDirectory() as out:
        for archive in BUILD.glob("*.tar.gz"):
            (Path(out) / archive.name).symlink_to(archive)
        cold.append(measure([sys.executable, ROOT / "vendor/goose-linux/build.py", source],
                            env=dict(os.environ, BUILD_OUT=out, GOOSE_OPT=opt)))

reference = dd_oracle.StockContract()
try:
    reference.setUp()
    with TemporaryDirectory() as directory:
        path = Path(directory) / reference.path.name
        with closing(sqlite3.connect(path)) as db:
            reference.db.backup(db)
            if db.execute("PRAGMA journal_mode=DELETE").fetchone() != ("delete",):
                raise SystemExit("Expected DELETE backup")
        base = path.read_bytes()
        if len(base) != 49152:
            raise SystemExit("Expected a twelve-page state shard")
        metrics = dict(cold_build=summary(cold), elf_bytes=EXE.stat().st_size,
                       wasm_bytes=(BUILD / "state_candidate.wasm").stat().st_size)
        for op in ("put", "memory"):
            times = []
            for _ in range(11):
                with path.open("wb") as f:
                    f.write(base)
                    f.flush()
                    os.fsync(f.fileno())
                times.append(measure([EXE, "--allow-files", ".", "--", op], cwd=directory))
                if path.with_suffix(".db-journal").exists():
                    raise SystemExit("Unfinalized benchmark transaction")
                with closing(sqlite3.connect(path)) as db:
                    if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
                        raise SystemExit("Benchmark integrity failure")
                    if db.execute("SELECT version FROM state_floor").fetchall() != [(5,)]:
                        raise SystemExit("Expected floor 5")
                    if op == "put":
                        if db.execute("SELECT value,version FROM worker_kv").fetchall() != [(b"winner",5)]:
                            raise SystemExit("Missing KV write")
                    elif db.execute("SELECT payload_blob FROM memory_outbox WHERE revision=5 ORDER BY ordinal").fetchall() != [(b"x",),(b"y",)]:
                        raise SystemExit("Missing Memory effects")
            metrics[op] = summary(times)
finally:
    reference.doCleanups()

(ROOT / f"out/state-metrics-{profile}.json").write_text(json.dumps(metrics, indent=2) + "\n")
