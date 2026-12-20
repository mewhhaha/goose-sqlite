#!/usr/bin/env python3
"""Rotated benchmark of goose-sqlite (out/dd-sql) vs native C stock SQLite 3.46.1."""
import argparse
from contextlib import closing, ExitStack
import os
from pathlib import Path
import shutil
import sqlite3
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
ORACLE_LIB = ROOT / "toolchain/oracle/usr/lib/x86_64-linux-gnu"


def build_stock(work):
    exe = work / "stock_sqlite"
    so = ORACLE_LIB / "libsqlite3.so.0"
    if not so.exists():
        raise SystemExit(f"Pinned SQLite 3.46.1 oracle missing at {so}; run scripts/dd.sh first")
    cmd = [
        "gcc", "-O2", "-march=native", str(ROOT / "tests/stock_sqlite.c"),
        str(so), f"-Wl,-rpath,{ORACLE_LIB}", "-o", str(exe),
    ]
    subprocess.run(cmd, check=True)
    return exe


def db_snapshot(db):
    floor_rows = db.execute("SELECT singleton, version FROM state_floor ORDER BY singleton").fetchall()
    assert len(floor_rows) == 1 and floor_rows[0][0] == 1, f"unexpected state_floor rows: {floor_rows}"
    return (
        floor_rows,
        db.execute("SELECT rowid, worker, binding, key, value, encoding, deleted, version FROM worker_kv ORDER BY rowid").fetchall(),
    )


def make_seed(path, ddl):
    with closing(sqlite3.connect(path, isolation_level=None)) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.executescript(ddl.read_text())
        db.execute("BEGIN")
        db.executemany(
            "INSERT INTO worker_kv VALUES('w','b',?,zeroblob(151),'text',0,1)",
            [(f"k{i:06d}",) for i in range(5200)],
        )
        db.execute("INSERT INTO worker_kv VALUES('w','b','k',x'616263','text',0,1)")
        db.executemany(
            "INSERT INTO memory_state VALUES('w','b','e',?,zeroblob(120),'text',0,1)",
            [(f"m{i:04d}",) for i in range(1000)],
        )
        db.execute("INSERT INTO memory_meta VALUES('w','b','e',1,1)")
        db.execute("UPDATE state_floor SET version=1")
        db.commit()
        assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone() == (0, 0, 0)
    assert path.stat().st_size > 128 * 4096


def send_cmd(proc, cmd):
    t0 = time.perf_counter_ns()
    proc.stdin.write(cmd.encode() + b"\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    assert line, f"{cmd} EOF (stderr={proc.stderr.read()})"
    if cmd == "fetch":
        n = int(line.strip())
        data = proc.stdout.read(n) if n > 0 else b""
        t1 = time.perf_counter_ns()
        return t1 - t0, data
    t1 = time.perf_counter_ns()
    return t1 - t0, int(line.strip())


def prepare_arm(folder, seed, wal_frames, stack):
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / "shard-12.db"
    shutil.copyfile(seed, path)
    db = stack.enter_context(closing(sqlite3.connect(path, isolation_level=None)))
    assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone() == (0, 0, 0)
    pin = None
    if wal_frames > 0:
        pin = stack.enter_context(closing(sqlite3.connect(path, isolation_level=None)))
        for i in range(wal_frames):
            db.execute("UPDATE state_floor SET version=version+1")
            if i == 0:
                pin.execute("BEGIN")
                assert pin.execute("SELECT version FROM state_floor WHERE singleton=1").fetchall() == [(2,)]
    return path, db, pin


def spawn(arm, exe, folder, path, stack):
    cmd = [str(exe), path.name] if arm == "stock" else [
        str(exe), "--allow-files", ".", "--", "disposable-checkpoint", path.name,
    ]
    p = stack.enter_context(
        subprocess.Popen(cmd, cwd=folder, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    )
    stack.callback(lambda c=p: c.kill() if c.poll() is None else None)
    return p


def bench_read(name, cmd, wal_frames, trials, seed, stock_exe, goose_exe):
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp)
        procs = {}
        for arm, exe in (("stock", stock_exe), ("goose", goose_exe)):
            folder = root / arm
            path, db, _ = prepare_arm(folder, seed, wal_frames, stack)
            p = spawn(arm, exe, folder, path, stack)
            _, f0 = send_cmd(p, "floor")
            assert f0 == 1 + wal_frames
            procs[arm] = (p, db)
        st, gt = [], []
        for turn in range(-3, trials):
            order = ("stock", "goose") if turn % 2 == 0 else ("goose", "stock")
            vals = {}
            for arm in order:
                ns, val = send_cmd(procs[arm][0], cmd)
                vals[arm] = val
                if turn >= 0:
                    (st if arm == "stock" else gt).append(ns)
            assert vals["stock"] == vals["goose"], f"{name} mismatch: {vals}"
        return st, gt


def bench_write(name, mode, trials, seed, stock_exe, goose_exe):
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp)
        init_frames = 33 if mode == "pinned" else 0
        procs = {}
        for arm, exe in (("stock", stock_exe), ("goose", goose_exe)):
            folder = root / arm
            path, db, _ = prepare_arm(folder, seed, init_frames, stack)
            p = spawn(arm, exe, folder, path, stack)
            _, f0 = send_cmd(p, "floor")
            assert f0 == 1 + init_frames
            procs[arm] = (p, db, path)
        st, gt = [], []
        expected = 1 + init_frames
        for turn in range(-2, trials):
            expected += 1
            order = ("stock", "goose") if turn % 2 == 0 else ("goose", "stock")
            for arm in order:
                p, db, _ = procs[arm]
                ns, val = send_cmd(p, "one")
                assert val == expected, f"{name} {arm} got {val} != {expected}"
                if turn >= 0:
                    (st if arm == "stock" else gt).append(ns)
                if mode == "fresh":
                    _, rc = send_cmd(p, "checkpoint")
                    assert rc == 0
        for arm in ("stock", "goose"):
            assert procs[arm][1].execute("PRAGMA integrity_check").fetchall() == [("ok",)]
        assert db_snapshot(procs["stock"][1]) == db_snapshot(procs["goose"][1]), f"{name} snapshot mismatch"
        return st, gt


def bench_checkpoint(trials, seed, stock_exe, goose_exe):
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp)
        procs = {}
        for arm, exe in (("stock", stock_exe), ("goose", goose_exe)):
            folder = root / arm
            path, db, _ = prepare_arm(folder, seed, 0, stack)
            p = spawn(arm, exe, folder, path, stack)
            _, f0 = send_cmd(p, "floor")
            assert f0 == 1, f"checkpoint init {arm} got {f0}"
            procs[arm] = (p, db)
        st, gt = [], []
        expected = 1
        for turn in range(-1, trials):
            for _ in range(16):
                expected += 1
                for arm in ("stock", "goose"):
                    _, val = send_cmd(procs[arm][0], "one")
                    assert val == expected, f"checkpoint setup {arm} got {val} != {expected}"
            order = ("stock", "goose") if turn % 2 == 0 else ("goose", "stock")
            for arm in order:
                ns, rc = send_cmd(procs[arm][0], "checkpoint")
                assert rc == 0
                if turn >= 0:
                    (st if arm == "stock" else gt).append(ns)
        for arm in ("stock", "goose"):
            assert procs[arm][1].execute("PRAGMA integrity_check").fetchall() == [("ok",)]
        assert db_snapshot(procs["stock"][1]) == db_snapshot(procs["goose"][1]), "checkpoint snapshot mismatch"
        return st, gt


def main():
    if not __debug__:
        raise SystemExit("assertions required (do not run with python -O)")
    ap = argparse.ArgumentParser()
    ap.add_argument("--trials", type=int, default=25)
    ap.add_argument("--write-trials", type=int, default=15)
    ap.add_argument("--goose", default=str(ROOT / "out/dd-sql"))
    args = ap.parse_args()
    ddl = ROOT / "out/dd-state_shard.sql"
    assert ddl.exists() and Path(args.goose).exists(), "Run scripts/dd.sh first"

    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        stock_exe = build_stock(work)
        seed = work / "seed.db"
        make_seed(seed, ddl)

        cases = [
            ("floor_0w", lambda: bench_read("floor_0w", "floor", 0, args.trials, seed, stock_exe, args.goose)),
            ("floor_33w", lambda: bench_read("floor_33w", "floor", 33, args.trials, seed, stock_exe, args.goose)),
            ("kv_point_0w", lambda: bench_read("kv_point_0w", "fetch", 0, args.trials, seed, stock_exe, args.goose)),
            ("kv_point_33w", lambda: bench_read("kv_point_33w", "fetch", 33, args.trials, seed, stock_exe, args.goose)),
            ("revisions_0w", lambda: bench_read("revisions_0w", "revisions", 0, args.trials, seed, stock_exe, args.goose)),
            ("revisions_33w", lambda: bench_read("revisions_33w", "revisions", 33, args.trials, seed, stock_exe, args.goose)),
            ("kv_write_fresh", lambda: bench_write("kv_write_fresh", "fresh", args.write_trials, seed, stock_exe, args.goose)),
            ("kv_write_repeat", lambda: bench_write("kv_write_repeat", "repeat", args.write_trials, seed, stock_exe, args.goose)),
            ("kv_write_pinned", lambda: bench_write("kv_write_pinned", "pinned", args.write_trials, seed, stock_exe, args.goose)),
            ("checkpoint_16tx", lambda: bench_checkpoint(min(10, args.write_trials), seed, stock_exe, args.goose)),
        ]

        print("=== goose-sqlite (out/dd-sql) vs Native C Stock SQLite 3.46.1 ===")
        print(f"{'Case':<20} {'Stock p50':>10} {'Goose p50':>10} {'Goose p95':>10} {'Ratio':>8} {'Verdict':>7}")
        wins = 0
        for name, fn in cases:
            st, gt = fn()
            sp50 = statistics.median(st) / 1e6
            gp50 = statistics.median(gt) / 1e6
            gp95 = sorted(gt)[min(len(gt) - 1, int(len(gt) * 0.95))] / 1e6
            ratio = gp50 / sp50
            verdict = "WIN" if gp50 <= sp50 else "SLOWER"
            if verdict == "WIN":
                wins += 1
            print(f"{name:<20} {sp50:8.3f}ms {gp50:8.3f}ms {gp95:8.3f}ms {ratio:7.2f}x {verdict:>7}")
        print(f"Summary: {wins}/{len(cases)} beating native C stock SQLite 3.46.1")


if __name__ == "__main__":
    main()
