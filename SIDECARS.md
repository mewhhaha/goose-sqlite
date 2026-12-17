# Cold DD lists with no WAL frames

**Keep f729acc.** Stock DD led the cold median with both fresh and
existing sidecars. In the primary release run on fresh copies, the
filename experiment took 72.58 ms against 76.59 ms before and 58.77 ms
for stock. Its first CPU median moved by only 0.27 ms. Both Goose
binaries still served warm lists in about half the stock median time.
The patch stays in the benchmark directory only.

## Matched first and warm requests

All runs use the ordinary staged DD server. Stock DD seeds the database.
The fixture loader uses stock SQLite to populate 100,000 keys across
32 shards using DD's routing. Each process gets a new copy.
On every shard stock SQLite publishes floor 34 and checkpoints with
TRUNCATE. Fresh means SQLite closes and both WAL and SHM names are
absent. Existing means a stock reader stays open on the same revision
with a zero-byte WAL and 32 KiB SHM. The latter also has a live owner,
so subtracting the rows would combine creation, synchronization,
ownership and attachment work.

Only health precedes the first HTTP list. The OS file cache remains
available. Require the exact ten results after `k090000`. Preserve the
pinned harness's second untimed request after the first list, then time
31 warm calls. Verify the existing reader's snapshot, sizes and inodes,
and run stock SQLite 3.46.1 integrity checks on every copy in both cases.

Each cell has 24 independent starts and 744 warm calls. CPU comes from
12 separate starts with 372 warm calls, using task schedstat deltas over
the DD process group with no tasks joining or leaving. PSS is the median
group proportional set size after the first response. Times are first
p50 / p95 then warm p50 / p95, in ms. Median uses the middle pair for
even samples. Cold p95 is the second slowest HTTP start and the maximum
CPU sample. Stock uses the same binary in both profiles.

| Profile | Sidecars | Provider | HTTP | Group CPU | PSS MiB |
|---|---|---|---|---|---:|
| release | fresh | stock | 58.766 / 104.158 / 9.031 / 11.140 | 47.655 / 150.895 / 9.148 / 11.433 | 40.99 |
| release | fresh | before | 76.587 / 131.500 / 4.488 / 5.729 | 58.672 / 96.171 / 4.568 / 5.996 | 28.51 |
| release | fresh | candidate | 72.578 / 77.127 / 4.441 / 5.459 | 58.401 / 70.354 / 4.633 / 6.155 | 28.59 |
| release | existing | stock | 38.296 / 74.562 / 9.083 / 11.730 | 41.255 / 54.039 / 9.139 / 11.919 | 40.43 |
| release | existing | before | 43.401 / 52.853 / 4.463 / 5.912 | 39.204 / 47.069 / 4.683 / 6.252 | 27.94 |
| release | existing | candidate | 42.326 / 47.812 / 4.477 / 6.011 | 41.528 / 77.016 / 4.711 / 6.172 | 27.99 |
| fast | fresh | stock | 63.784 / 88.883 / 9.368 / 11.799 | 49.573 / 81.967 / 9.411 / 12.210 | 40.92 |
| fast | fresh | before | 86.086 / 111.458 / 5.027 / 6.917 | 67.604 / 77.199 / 5.314 / 8.058 | 27.24 |
| fast | fresh | candidate | 85.144 / 99.071 / 4.956 / 7.314 | 69.022 / 109.399 / 5.250 / 7.499 | 27.32 |
| fast | existing | stock | 41.869 / 70.984 / 9.675 / 14.165 | 46.607 / 68.806 / 9.311 / 12.314 | 40.45 |
| fast | existing | before | 52.625 / 59.679 / 5.059 / 7.684 | 46.927 / 58.207 / 5.064 / 6.781 | 26.65 |
| fast | existing | candidate | 53.083 / 56.997 / 5.066 / 6.959 | 46.203 / 54.837 / 5.036 / 7.339 | 26.72 |

## Reversed repeat

Start from a new stock seed. Reverse provider order and the order of
the two sidecar states within every trial. Keep the same 24 starts per
cell and 31 warm calls per start. Wins count pairs where the candidate
beat the before build on first HTTP latency. No CPU or tracing here.

| Profile | Sidecars | Stock HTTP | Before HTTP | Candidate HTTP | Wins of 24 |
|---|---|---|---|---|---:|
| release | fresh | 64.585 / 98.259 / 9.158 / 11.843 | 74.751 / 101.632 / 4.532 / 5.565 | 76.673 / 86.475 / 4.593 / 6.046 | 10 |
| release | existing | 41.405 / 68.402 / 9.323 / 12.367 | 44.605 / 68.510 / 4.705 / 6.824 | 44.594 / 50.627 / 4.594 / 5.989 | 13 |
| fast | fresh | 59.927 / 90.048 / 9.355 / 12.201 | 83.274 / 106.065 / 4.920 / 6.337 | 85.768 / 109.725 / 5.032 / 7.218 | 9 |
| fast | existing | 39.631 / 67.744 / 9.075 / 11.765 | 51.150 / 61.307 / 5.025 / 7.369 | 51.659 / 66.334 / 5.058 / 6.563 | 12 |

The primary fresh first-request results favored the experiment in
19 of 24 release pairs and 16 of 24 fast pairs. Reversing order cut
those counts to 10 and 9. The release cold p95 did improve in both
runs, but the repeat cold median rose by 1.92 ms and warm p95 rose
from 5.565 to 6.046 ms. Fast repeat fresh cold p95 rose by 3.66 ms.
Existing sidecars showed no consistent median saving either. With
only 24 starts per cell and a variable filesystem, the observed tail
improvement does not establish a repeatable overall benefit.

## Discovery, creation and sync time

The driver separately traces six first requests per cell with
`strace -ff -yy -T`. It checks each shard's complete open and sync
sequence and records each syscall duration. No filtered call appeared
in the four measured warm requests. Discovery below includes failed
WAL and SHM probes only. Successful opens of existing files and
creation are separate. The table omits database, directory and
rollback journal opens, which remain checked in the raw sequence.

* On fresh sidecars each Goose build made 192 missing probes, 32 WAL
  reopens and 64 exclusive creates. It synced the data root after
  entering the state directory on each shard. Under the catalog lock
  it created and synced the WAL, then synced the state directory.
  SHM creation followed during first-owner attachment.
* With a live owner, each Goose build opened 64 existing WALs and 32
  existing SHMs across the 32 shards and retained the 32 parent
  syncs. A peer could have created the state directory. Earlier name
  checks also cannot stand in for rechecking under the proper lock.
* Stock used one WAL and one SHM open with O_CREAT per shard. Starting
  state determines whether that creates a file. There was no fsync or
  fdatasync in the filtered stock request interval. This observation
  says nothing about stock's write or checkpoint guarantees.

Values are median per-request totals in ms across all 32 shards.
Parent, WAL and state are sync durations. All sync is the median of
each request's sum. Last column is sync time on the slowest traced
first request. Syscall time includes scheduling and tracing effects,
so it cannot isolate device wait or explain an individual untraced tail.

| Profile | Sidecars | Provider | Miss | WAL open | SHM open | WAL create | SHM create | Parent | WAL | State | All sync | Slowest request sync |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| release | fresh | stock | 0.00 | 0.00 | 0.00 | 6.99 | 14.17 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 |
| release | fresh | before | 3.45 | 0.62 | 0.00 | 6.11 | 4.56 | 11.37 | 11.63 | 6.55 | 29.65 | 34.44 |
| release | fresh | candidate | 3.38 | 0.56 | 0.00 | 6.05 | 4.56 | 11.94 | 11.97 | 6.35 | 30.05 | 31.66 |
| release | existing | stock | 0.00 | 0.62 | 6.77 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 |
| release | existing | before | 0.00 | 1.28 | 0.61 | 0.00 | 0.00 | 5.63 | 0.00 | 0.00 | 5.63 | 4.94 |
| release | existing | candidate | 0.00 | 1.30 | 0.65 | 0.00 | 0.00 | 5.34 | 0.00 | 0.00 | 5.34 | 5.36 |
| fast | fresh | stock | 0.00 | 0.00 | 0.00 | 5.45 | 15.91 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 |
| fast | fresh | before | 3.29 | 0.57 | 0.00 | 5.89 | 4.43 | 10.30 | 12.07 | 6.18 | 29.39 | 29.51 |
| fast | fresh | candidate | 3.40 | 0.69 | 0.00 | 5.90 | 4.76 | 9.71 | 10.96 | 5.58 | 26.74 | 31.14 |
| fast | existing | stock | 0.00 | 0.62 | 6.66 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 |
| fast | existing | before | 0.00 | 1.27 | 0.65 | 0.00 | 0.00 | 4.28 | 0.00 | 0.00 | 4.28 | 6.32 |
| fast | existing | candidate | 0.00 | 1.33 | 0.63 | 0.00 | 0.00 | 5.49 | 0.00 | 0.00 | 5.49 | 7.60 |

On the release before build, the 96 required syncs took 29.65 ms
under tracing, against 10.67 ms for all 64 creates and 3.45 ms for
all 192 missing probes. The slowest traced
first request took 396.41 ms, including 34.44 ms in sync and 20.35 ms
in creation. On fast the corresponding create total rose from a median
10.33 ms to 26.45 ms on the slowest trace while sync changed by only
0.12 ms. File creation can vary independently of the required syncs.

An [earlier in-process probe](SHARD_STARTUP.md#reading-the-startup-probe)
measured 19.97 ms for those same 96 syncs on the corresponding
instrumented release build in a separate run. Comparing the two methods reinforces why the trace
totals cannot be subtracted from HTTP times. Changing a filename buffer
cannot remove those waits. Skipping probes would change what the
caller observes if a peer changes a name between checks.

## Replay

Use the [ordinary build prerequisites](SPEC.md#ordinary-native-dd-gate),
a full clone, Debian 13 x86-64, Node v24.22.3 and strace. The
[script](scripts/dd-sidecars.sh) pins Linux `1d0d203`, codecs
`eda743b`, HTTPS `5e8e856` and their direct goosew and wtime-aot
tools. DD is `ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae`. The
[stock executable](SPEC.md#stock-dd-loopback-restart) and the two
native Goose executables must match the SHA-256 values at the head
of each data file. The before build is
`f729acc78dec2901a3393ba53cc2dd1637f927a5`. The [filename experiment](benchmarks/dd-reads/sidecar-names.patch)
applies only to that tree in a temporary clone, yielding tree
`8886a106b19ab42415441c2580a10557b2f7ac68`. It reuses the checked WAL
name at creation and replaces just the suffix in bounded temporary
storage during attachment. It changes no file operation or lock.
Both servers use the ordinary full WAL directory with no retained scope.

The recording reused the same verified binaries for the reversed
repeat. The commands below rebuild them and check the same hashes.

```bash
set -euo pipefail
for p in release fast; do
    ./scripts/dd-sidecars.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "$p.log"
    grep '^SIDE ' "$p.log" > "$p.dat"
    /usr/bin/python3 -B tests/dd_sidecars.py "$p.dat"
done
for p in fast release; do
    DD_SIDECAR_REPEAT=1 ./scripts/dd-sidecars.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "repeat-$p.log"
    grep '^SIDE ' "repeat-$p.log" > "repeat-$p.dat"
    /usr/bin/python3 -B tests/dd_sidecars.py "repeat-$p.dat"
done
```

Replay the checked [release](benchmarks/dd-reads/f729acc-sidecars-release.dat),
[fast](benchmarks/dd-reads/f729acc-sidecars-fast.dat),
[repeat release](benchmarks/dd-reads/f729acc-sidecars-repeat-release.dat)
and [repeat fast](benchmarks/dd-reads/f729acc-sidecars-repeat-fast.dat)
rows without building.

```bash
/usr/bin/python3 -B tests/dd_sidecars.py --archive
```

Each row begins with phase, trial, setup and provider after `SIDE`.
Wall values are elapsed ns. CPU rows start with KiB of PSS followed
by triples of elapsed, group CPU and run queue delay in ns. Trace rows
start with elapsed ns and then microseconds in [checked syscall order](tests/dd_sidecars.py)
for each successive shard. These local, disposable read comparisons
cover zero frames only. Retained WAL, generic recovery, physical
durability and DD replacement remain separate gates.
