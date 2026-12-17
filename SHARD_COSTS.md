# Ordinary DD cold list costs

**Stock DD still wins the cold median in all six comparisons.**
In release with 33 retained frames per shard, the first list fell
from 75.02 to 73.13 ms. Stock took 43.60 ms. Goose won eight of
12 pairs against its predecessor and none against stock. First p95
rose from 82.60 to 122.54 ms. The slow request is included. The
separate CPU trial cannot explain the cause of that wall sample.

First-request CPU fell in all 18 release pairs across the three WAL
conditions. At 33 frames the median fell from 73.69 to 66.14 ms
and the first process group footprint dropped about 3 MiB. In fast,
first wall medians also improved in all three conditions. Fast CPU
was less consistent, including a 129.47 ms one-frame outlier.

## Cold and warm requests

The first two numbers in each timing column are the first request
p50 and p95 in ms across fresh processes. The last two are warm
p50 and p95. See the [release](benchmarks/dd-reads/8d62601-release.dat)
and [fast](benchmarks/dd-reads/8d62601-fast.dat) raw samples.

| Profile | Frames | Provider | HTTP wall, first then warm | Group CPU, first then warm | First PSS MiB |
|---|---:|---|---|---|---:|
| release | 33 | stock | 43.603 / 66.480 / 9.088 / 11.821 | 46.765 / 57.285 / 9.218 / 12.140 | 40.5 |
| release | 33 | 4c71271 | 75.015 / 82.597 / 7.475 / 9.926 | 73.691 / 81.960 / 7.728 / 10.147 | 30.9 |
| release | 33 | 8d62601 | 73.128 / 122.542 / 7.586 / 10.395 | 66.144 / 71.657 / 7.832 / 10.193 | 27.9 |
| release | 1 | stock | 42.383 / 88.233 / 9.169 / 11.745 | 39.081 / 74.107 / 8.944 / 11.894 | 40.6 |
| release | 1 | 4c71271 | 57.138 / 73.207 / 5.324 / 6.688 | 54.253 / 71.007 / 5.365 / 6.918 | 30.9 |
| release | 1 | 8d62601 | 52.289 / 57.391 / 5.401 / 7.064 | 47.758 / 50.009 / 5.515 / 7.565 | 27.9 |
| release | 0 | stock | 60.333 / 152.480 / 9.294 / 12.008 | 54.348 / 72.218 / 9.016 / 10.705 | 40.9 |
| release | 0 | 4c71271 | 84.884 / 94.430 / 4.584 / 5.375 | 69.068 / 78.727 / 4.493 / 5.851 | 31.6 |
| release | 0 | 8d62601 | 83.001 / 91.320 / 4.610 / 5.843 | 62.847 / 66.531 / 4.541 / 5.659 | 28.6 |
| fast | 33 | stock | 51.285 / 82.578 / 8.880 / 10.950 | 38.814 / 51.229 / 9.096 / 11.376 | 40.4 |
| fast | 33 | 4c71271 | 80.544 / 90.807 / 7.694 / 10.400 | 84.059 / 87.797 / 8.204 / 10.938 | 29.4 |
| fast | 33 | 8d62601 | 77.061 / 84.667 / 7.698 / 9.079 | 76.745 / 82.114 / 8.158 / 11.593 | 26.5 |
| fast | 1 | stock | 47.649 / 115.269 / 9.078 / 12.844 | 53.032 / 97.941 / 9.257 / 12.639 | 40.4 |
| fast | 1 | 4c71271 | 63.191 / 87.223 / 5.610 / 6.978 | 60.064 / 68.656 / 5.751 / 8.310 | 29.3 |
| fast | 1 | 8d62601 | 59.215 / 74.291 / 5.718 / 7.477 | 59.352 / 129.467 / 5.783 / 7.311 | 26.5 |
| fast | 0 | stock | 63.400 / 99.943 / 9.245 / 12.003 | 44.400 / 66.773 / 9.260 / 12.015 | 40.9 |
| fast | 0 | 4c71271 | 93.588 / 128.098 / 5.025 / 7.421 | 78.468 / 111.536 / 5.309 / 6.943 | 30.0 |
| fast | 0 | 8d62601 | 87.938 / 98.858 / 4.935 / 6.039 | 71.023 / 85.881 / 5.126 / 6.554 | 27.2 |

## Short-WAL retest

One-frame warm medians increased slightly in both builds. A separate
[release](benchmarks/dd-reads/8d62601-short-release.dat) and
[fast](benchmarks/dd-reads/8d62601-short-fast.dat) test repeated the
identical list with 20 fresh pairs for zero and one frame. It alternates
both WAL order and which Goose binary runs first. This comparison
retains the stock seed and stock integrity checks. Timing covers
the two Goose binaries only. Keep the primary results above separate.

| Profile | Frames | First median before / after | Warm median before / after | Warm p95 before / after |
|---|---:|---|---|---|
| release | 1 | 60.212 / 52.650 | 5.383 / 5.424 | 7.850 / 6.916 |
| release | 0 | 90.187 / 88.528 | 4.573 / 4.625 | 5.815 / 5.795 |
| fast | 1 | 62.403 / 60.966 | 5.652 / 5.747 | 7.551 / 8.352 |
| fast | 0 | 95.640 / 90.299 | 5.062 / 4.988 | 6.535 / 6.182 |

The one-frame first list won 17 of 20 release pairs and 13 of 20
fast pairs. The small warm penalty repeated, so this checkpoint
does not satisfy the warm non-regression goal.

## Where the savings came from

The [release storage timer](benchmarks/dd-reads/8d62601-storage.dat)
runs the same first late list in DD without HTTP or guest work.
Four alternating pairs measure elapsed ms with 33 retained frames.
Columns are separate medians, so they need not sum to the total.

| Revision | Total | Slots | Attach | Prepare | Other open | WAL prefix | Catalog | MAX page acquisition | Remaining MAX walk | List rows | Guards | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4c71271 | 81.155 | 4.695 | 2.383 | 5.621 | 0.871 | 24.594 | 6.716 | 3.883 | 14.330 | 2.678 | 6.492 | 7.789 |
| 8d62601 | 78.141 | 1.610 | 2.154 | 5.107 | 0.723 | 26.044 | 6.364 | 4.151 | 14.288 | 2.562 | 6.680 | 8.207 |

Allocation saved 3.09 ms across the 32 shard slots. Revision traversal
was effectively flat. The page timer includes fetching pages, mapping
ranges and consulting cached branches. Mapped page faults may occur
later during traversal. Treat these numbers as elapsed time in the
two code paths. The 96 MAX operations still inspect every revision.

The ordinary first list still validates 426 windows. It checks 12
per shard at startup plus 42 on the list. At 33 frames, 2,226,992
bytes of WAL pread and 55,836,672 bytes of WAL mappings cover
55.37 MiB of logical WAL traffic. Base pread adds 3 MiB. At one frame
the WAL drops to 1,899,824 bytes and no WAL maps. At zero, base pread
is 4,063,232 bytes. These counts exclude base mappings and describe
logical work with the OS cache available. They cannot establish
physical I/O. Both SQL builds did the same reads.

Stock DD read 21,769,344 base bytes and only 131,072 WAL bytes at
both one and 33 frames. Stock can locate visible pages through its
WAL index. Our independent prefix validation is expensive on a long
WAL. Even eliminating the measured 18 ms of MAX work alone would
leave a substantial gap on this workload. The next step is to measure
the cost of constructing the private frame lookup separately from
checksum work during each validation. Keep per-statement visibility,
checksum coverage and the original lock lifetime. Do not retain frame
evidence across unlock or turn the longer reader experiment on.

## What changed

* [51f361b](https://github.com/mewhhaha/goose-sqlite/commit/51f361b6f23f2531cfdd766057c593f727988638)
  allocates a bounded transaction arena on the first write, migration or
  activation. A read-only shard no longer touches that allocation. Work
  moves to the first write when a connection needs it. The limit stays
  at 34 owners. The reverse-order ownership test covers rollback,
  commit, stale tickets and close.
* [8d62601](https://github.com/mewhhaha/goose-sqlite/commit/8d62601d3f75c81b1bba1dbef679a79d9b0ea6ed)
  opens an existing state directory directly with O_NOFOLLOW and
  O_DIRECTORY. Creation requires ENOENT. Parent sync still runs.
  Each attachment compares all three pairs of descriptors using three
  fresh stat records. The path and WAL checks keep their previous
  scope.
* The revision scanner compares every record header and length.
  SQLite serial types 8 and 9 encode 0 and 1 entirely in the header.
  When both revision and deletion are literals, check this row's text
  directly at the validated offsets. Non-ASCII text goes through
  individual UTF-8 field checks. Variable-width integers always use
  this row's bytes. There is no persistent revision summary.

All three versions run the stock DD request sequence. No extra reader
mark spans two statements. Stock can publish a different revision
between floor and MAX or between two MAX statements. The
[retained mark experiment](SHARD_IDENTITY.md) stays opt-in.
[Bootstrap tests](tests/dd_bootstrap.py) exercise path replacement,
stock rollback, checkpoint, reset, malformed WAL and error cleanup.
[Revision tests](tests/dd_window.py) include a pinned older reader,
width changes, invalid text, map failures and overflow.

## Measurement contract

Use the [ordinary DD server gate](SPEC.md#ordinary-native-dd-gate)
with Linux `1d0d203a643abe5cec465d19d623fd67ed24c137`, codecs
`eda743b860182a4c4433940cc51680aa1b00bca0` and HTTPS
`5e8e85621f8328757f691698e4cc4079d33e3c1e`. The control is
`4c7127135403798895d977941f8895771c30d966`. Both SQL revisions
include the cursor and interrupted Memory recovery changes.
Use the same stock DD executable throughout. The [release](benchmarks/dd-reads/8d62601-release.dat)
and [fast](benchmarks/dd-reads/8d62601-fast.dat) rows begin with the
three full SHA-256 digests. Both Goose servers use direct goosew and
wtime-aot x64. Stock SQLite 3.46.1 independently checks integrity.

Each trial uses a new process and disposable copy of the same stock
100,000-key seed. Fetch ten live values after `k090000`. The first
request follows health with no preparatory list. The OS page cache
remains available. All 32 shards end at floor 34. Zero means TRUNCATE
and closed stock handles. At one and 33 frames a stock reader pins
the first revision in each shard. Every server follows the same
[route alternation](SHARD_OPEN.md). Scopes are off.

Run all six orders then reverse the order of the blocks for 12 first
requests and 372 warm samples per cell. Run all six orders separately
for schedstat CPU and memory. Sum stable threads in the process group,
rejecting churn. PSS is a snapshot after the first response. The
[raw row definitions](SHARD_OPEN.md#reproduce) include RSS, private
bytes in KiB and scheduler delay. P95 uses nearest rank, so first p95
is the largest observation. Treat tail and small warm differences as
descriptive. A third pass checks logical pread and WAL mapping counts
without timing. The checker requires both Goose versions to match
exactly on every I/O counter.

## Reproduce

From a full clone with the [native prerequisites](SPEC.md#ordinary-native-dd-gate)
and stock DD, run the timing jobs sequentially. The ordinary script
builds the two registered servers and verifies conformance before the
HTTP comparison. For this recording, the timing run used the same
executables saved from those builds, verified by hash, after all
builds and conformance work completed.

```bash
set -euo pipefail
./scripts/check.sh fast
./scripts/check.sh release
DD_LIST_PHASES=open scripts/dd-read-phases.sh "$linux" "$stock_dd" > phases.log
grep -E '^(provider|[a-f0-9]{40} )' phases.log > run-storage.dat
for p in release fast; do
    DD_MATCHED_READS=open scripts/dd-ordinary.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "$p.log"
    grep '^BOOT ' "$p.log" > "run-$p.dat"
    grep '^SHORT ' "$p.log" > "short-$p.dat"
    /usr/bin/python3 -B tests/dd_short_wal.py "short-$p.dat"
done
/usr/bin/python3 -B tests/dd_boot_report.py run-{storage,release,fast}.dat
```

## Verification limits

Both clean archive builds at `8d62601` passed 407 tests across 36
suites each with goosew v2026.6-2 direct and wtime-aot v0.14.0 x64.
The separate current-DD cursor and encoded-value checks passed.
All 62 pinned SQL shapes were recognized and the staged memory64
server registered 22 imports. The ordinary candidate also passed
prefix callbacks, 134,000-key restarts, stock reopen, cancellation,
pinned readers and two stock WAL resets in both profiles. The previous
server ran the core link and runtime probes and the matched reads.
The additional stock conformance suite ran on the candidate.

The 540,000-byte Memory control remains over the supported limit.
Static recognition does not prove general SQL support. General WAL
recovery, production supervision, physical-device durability and
cutover remain open. The replacement command exits 2. Hosted Actions
remain separate under the billing restriction.
