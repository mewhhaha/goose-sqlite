# Ordinary DD read lookup

**Less index work, with stock DD still faster on the first list.**
In release at 33 retained frames per shard, first p50 / p95 went
from 73.56 / 84.11 to 70.82 / 76.23 ms. Stock DD took 40.84 /
77.07 ms. The candidate won eight of twelve pairs against the
previous Goose server. Its warm p50 / p95 was 7.66 / 10.70 ms,
against 9.50 / 13.28 for stock.

One-frame release first median improved from 53.92 to 51.70 ms,
but first p95 rose from 67.42 to 73.45 ms. With no retained WAL the
first median barely moved, from 84.97 to 85.13 ms. Process-group PSS
changed little. This work saves private scratch space within each
window. It does not remove any WAL transfers or checksum work.

## Matched server results

Time columns show first p50 / p95 then warm p50 / p95 in ms.
Primary HTTP and diagnostic CPU results come from separate runs.
Memory is the process group's median proportional set size after
the first request. The [release](benchmarks/dd-reads/ac15047-release.dat)
and [fast](benchmarks/dd-reads/ac15047-fast.dat) rows retain all samples.

| Profile | Frames | Provider | HTTP wall, first then warm | Group CPU, first then warm | First PSS MiB |
|---|---:|---|---|---|---:|
| release | 33 | stock | 40.835 / 77.071 / 9.500 / 13.284 | 48.154 / 65.249 / 8.911 / 10.193 | 40.5 |
| release | 33 | 49ee0bf | 73.559 / 84.106 / 7.796 / 10.956 | 64.353 / 68.291 / 7.479 / 9.498 | 28.1 |
| release | 33 | ac15047 | 70.820 / 76.226 / 7.657 / 10.701 | 63.801 / 119.934 / 7.376 / 9.378 | 28.0 |
| release | 1 | stock | 42.594 / 174.236 / 9.634 / 13.225 | 41.628 / 68.864 / 9.069 / 12.283 | 40.4 |
| release | 1 | 49ee0bf | 53.915 / 67.417 / 5.421 / 8.508 | 47.801 / 54.840 / 5.263 / 7.001 | 28.1 |
| release | 1 | ac15047 | 51.705 / 73.454 / 5.276 / 7.675 | 47.504 / 58.823 / 5.171 / 6.904 | 28.0 |
| release | 0 | stock | 61.932 / 83.933 / 9.382 / 11.231 | 53.114 / 66.606 / 9.275 / 13.066 | 40.9 |
| release | 0 | 49ee0bf | 84.969 / 142.306 / 4.437 / 5.891 | 64.249 / 75.177 / 4.682 / 7.245 | 28.8 |
| release | 0 | ac15047 | 85.130 / 96.449 / 4.431 / 5.376 | 66.992 / 85.159 / 4.626 / 7.408 | 28.7 |
| fast | 33 | stock | 37.605 / 118.159 / 9.041 / 11.753 | 39.850 / 67.720 / 8.961 / 14.061 | 40.4 |
| fast | 33 | 49ee0bf | 78.220 / 99.280 / 7.723 / 10.513 | 74.804 / 78.841 / 7.855 / 9.412 | 26.5 |
| fast | 33 | ac15047 | 76.568 / 88.182 / 7.395 / 9.863 | 70.395 / 76.596 / 7.766 / 11.830 | 26.6 |
| fast | 1 | stock | 38.136 / 79.312 / 8.867 / 10.275 | 44.372 / 65.760 / 8.864 / 10.897 | 40.4 |
| fast | 1 | 49ee0bf | 56.481 / 107.972 / 5.436 / 6.395 | 53.175 / 59.281 / 5.414 / 7.421 | 26.5 |
| fast | 1 | ac15047 | 54.500 / 59.582 / 5.261 / 6.862 | 53.300 / 60.871 / 5.426 / 6.817 | 26.6 |
| fast | 0 | stock | 63.292 / 76.551 / 9.065 / 10.738 | 56.667 / 92.404 / 9.048 / 11.057 | 40.9 |
| fast | 0 | 49ee0bf | 92.684 / 156.792 / 4.730 / 5.613 | 73.800 / 85.957 / 4.860 / 6.384 | 27.2 |
| fast | 0 | ac15047 | 90.021 / 106.116 / 4.874 / 7.149 | 72.339 / 82.280 / 4.719 / 6.131 | 27.2 |

The fast profile also improved the 33-frame first and warm medians.
At one frame it improved first latency in 11 of 12 pairs, but warm
p95 increased from 6.40 to 6.86 ms. Without retained WAL the fast
warm median and p95 both increased, to 4.87 and 7.15 ms. The
corresponding fast diagnostic showed lower warm CPU instead. Small
samples and changes of run order matter here.

## Short-WAL tails on the same requests

Each triple is elapsed / CPU / run queue delay in ms. Take the
component medians over all diagnostic requests, then over requests at
or above the diagnostic elapsed p95. For each provider this selects
two of 24 first requests and 38 of 744 warm requests. Never pair
independently collected HTTP and scheduler samples. CPU and queue
delay sum over stable tasks, may overlap, and need not add to wall
time. The statistics below isolate the two Goose builds. Stock
diagnostics and individual request numbers are in the raw rows.

| Profile | Frames | SQL | Request | All | Elapsed tail |
|---|---:|---|---|---|---|
| release | 1 | 49ee0bf | first | 51.69 / 47.80 / 0.00 | 63.82 / 59.79 / 0.00 |
| release | 1 | 49ee0bf | warm | 5.47 / 5.26 / 0.00 | 8.44 / 7.80 / 0.00 |
| release | 1 | ac15047 | first | 51.81 / 47.50 / 0.00 | 67.27 / 60.24 / 4.19 |
| release | 1 | ac15047 | warm | 5.39 / 5.17 / 0.00 | 8.73 / 8.47 / 0.00 |
| release | 0 | 49ee0bf | first | 85.86 / 64.25 / 0.01 | 111.54 / 73.91 / 0.12 |
| release | 0 | 49ee0bf | warm | 4.90 / 4.68 / 0.00 | 9.38 / 8.99 / 0.00 |
| release | 0 | ac15047 | first | 88.04 / 66.99 / 0.03 | 120.89 / 88.05 / 0.49 |
| release | 0 | ac15047 | warm | 4.85 / 4.63 / 0.00 | 9.57 / 8.75 / 0.00 |
| fast | 1 | 49ee0bf | first | 56.77 / 53.17 / 0.01 | 67.11 / 61.33 / 0.09 |
| fast | 1 | 49ee0bf | warm | 5.60 / 5.41 / 0.00 | 8.57 / 8.24 / 0.00 |
| fast | 1 | ac15047 | first | 56.55 / 53.30 / 0.01 | 65.51 / 60.47 / 0.02 |
| fast | 1 | ac15047 | warm | 5.60 / 5.43 / 0.00 | 7.79 / 7.45 / 0.00 |
| fast | 0 | 49ee0bf | first | 94.48 / 73.80 / 0.04 | 127.92 / 92.05 / 0.15 |
| fast | 0 | 49ee0bf | warm | 5.05 / 4.86 / 0.00 | 7.66 / 7.08 / 0.00 |
| fast | 0 | ac15047 | first | 90.42 / 72.34 / 0.01 | 111.39 / 85.64 / 0.24 |
| fast | 0 | ac15047 | warm | 4.89 / 4.72 / 0.00 | 7.12 / 6.82 / 0.00 |

The slowest one-frame release candidate start in the diagnostic
was trial 20. It took 71.53 ms with 61.66 ms CPU and 8.35 ms of
scheduler delay. Trial 5 took 63.02 ms with 58.82 ms CPU and 0.04 ms
delay. Neither incurred a major fault. Both used more CPU than the
47.50 ms median, while scheduler delay contributed mainly to the
first. The 33-frame CPU outlier in release, trial 1, took 138.15 ms
elapsed with 119.93 ms CPU and 17.31 ms delay. These samples help
explain the variability in the diagnostic. They do not identify
the cause of a specific slow request in the uninstrumented run.

## Short-WAL repeat

A separate [release](benchmarks/dd-reads/ac15047-short-release.dat)
and [fast](benchmarks/dd-reads/ac15047-short-fast.dat) run alternated
both provider order and WAL condition across 20 fresh pairs of the
two Goose servers. The stock seed, old reader and integrity checks
are unchanged. Each timing column shows first p50 / p95 then warm
p50 / p95 in ms, using 20 and 620 observations respectively.

| Profile | Frames | 49ee0bf | ac15047 |
|---|---:|---|---|
| release | 1 | 48.850 / 52.713 / 5.029 / 6.285 | 50.448 / 66.708 / 5.056 / 7.032 |
| release | 0 | 84.587 / 135.590 / 4.440 / 5.594 | 84.680 / 163.161 / 4.322 / 5.848 |
| fast | 1 | 58.138 / 61.362 / 5.482 / 6.614 | 57.325 / 67.092 / 5.468 / 7.114 |
| fast | 0 | 89.782 / 104.444 / 4.782 / 6.218 | 90.878 / 112.405 / 4.780 / 5.752 |

The fast checkpointed warm p95 increase did not repeat. The one-frame
release first p95 regression did repeat, and its median reversed
direction. In the repeat, first p95 increased in all four cells.
This prototype does not establish short-WAL non-regression. First
p95 in a 20-run cell is its second-highest observation.

## What the storage probe measured

Elapsed ms at the median of each component. The prefix includes
lookup, rolling checksum, frame transfer and validation overhead.
Lookup includes private directory allocation, pair insertion, pair
storage and final reduction. The frame transfer timer covers the
mapped copy or pread of the frame batches. Page I/O covers individual
4 KiB page fills from the base or WAL after validation. It excludes
mapped revision ranges. MAX includes locating, mapping and traversing
revision pages and can overlap page I/O. Do not add these columns.

| Frames | SQL | Request | Prefix | Lookup | Checksum | Frame transfer | Page I/O | MAX | Clock pair |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| 33 | 49ee0bf | first | 34.1593 | 3.2807 | 10.4879 | 9.1611 | 3.9885 | 19.0676 | 1.4743 |
| 33 | 49ee0bf | warm | 3.8453 | 0.4257 | 1.1115 | 1.0869 | 1.0931 | 0.0000 | 0.2483 |
| 33 | ac15047 | first | 29.5467 | 1.8837 | 10.1964 | 8.0787 | 3.7877 | 17.3731 | 1.4407 |
| 33 | ac15047 | warm | 3.0296 | 0.1792 | 0.9691 | 0.9401 | 1.0106 | 0.0000 | 0.1341 |
| 1 | 49ee0bf | first | 10.6586 | 0.6553 | 0.3396 | 3.5651 | 3.6362 | 17.6412 | 0.0500 |
| 1 | 49ee0bf | warm | 0.9680 | 0.0633 | 0.0316 | 0.3436 | 0.9585 | 0.0000 | 0.0043 |
| 1 | ac15047 | first | 9.5089 | 0.2243 | 0.3129 | 3.5009 | 3.5828 | 17.1160 | 0.0419 |
| 1 | ac15047 | warm | 0.9293 | 0.0210 | 0.0301 | 0.3455 | 0.9895 | 0.0000 | 0.0041 |
| 0 | 49ee0bf | first | 3.4672 | 0.4362 | 0.0000 | 0.0000 | 3.7667 | 17.8361 | 0.0000 |
| 0 | 49ee0bf | warm | 0.3114 | 0.0364 | 0.0000 | 0.0000 | 0.9784 | 0.0000 | 0.0000 |
| 0 | ac15047 | first | 3.0016 | 0.0582 | 0.0000 | 0.0000 | 3.5777 | 17.6375 | 0.0000 |
| 0 | ac15047 | warm | 0.2813 | 0.0058 | 0.0000 | 0.0000 | 0.9970 | 0.0000 | 0.0000 |

The clock-pair column sums one empty adjacent clock interval per
frame in each request. Lookup and checksum include timer overhead.
The 33-frame first request validates 14,058 frames, so that overhead
is material. Raw numbers above are unadjusted. The comparison shows
a smaller private lookup. It cannot attribute the whole change in
elapsed time to lookup. Neither path skips frames. The 33-frame first
request on each Goose build reads or maps 55.37 MiB of WAL data.

At one frame the slowest candidate first list in the storage probe
took 73.49 ms. That same call spent 36.29 ms in MAX versus 17.12 ms
at the median. Of that 36.29 ms, revision page acquisition took
16.61 ms. Its private lookup took only 0.23 ms. The next slowest
first list, 72.43 ms, spent 16.15 ms preparing files. These are
different paths to a slow start. No linkage between these individual
samples and the ordinary server's tail is assumed.

## What changed

[ac15047](https://github.com/mewhhaha/goose-sqlite/commit/ac15047c98fdc3693814cd568d420e1efd9f605b)
is compared with the untouched [49ee0bf](https://github.com/mewhhaha/goose-sqlite/commit/49ee0bf243a5e6a03477c6629fd8f677055c97a0)
control. Both use the same [native DD configuration](SPEC.md#ordinary-native-dd-gate).
There is no DD source change or retained-reader policy change.

An ordinary query already needs the last absolute frame for each
page. It now builds just that map, keeping 136 private bytes to
reconstruct and validate the stock index header. The old path also
initialized 32,768 to 98,304 bytes of region storage per scan and
inserted each frame into a stock hash table that the query never read.
This saves 32,632 to 98,168 logical buffer bytes per window. It does
not imply an equivalent PSS reduction. Both paths still reserve up
to 12,254 eight-byte pairs, or 98,032 bytes, plus page buffers.

Validate each frame before recording it. If two adjacent frames
update the same page, only the second can be the latest. Dropping
the earlier pair keeps its checksum contribution and its commit
checks. If page numbers never decrease, the resulting map is already
sorted and unique. Otherwise run the existing sort and reduction.
Recheck the committed extent and header before the first page read.
See [invariants](SPEC.md#ordinary-dd-read-lookup) and the [stock WAL
differential](tests/dd_ranges.py). The shared index, recovery,
publication and retained-directory paths continue to use full regions.
No mapping or validation evidence crosses an unlock.

## Method and reproduction

Use the [same stock seed and siblings](SHARD_COSTS.md#measurement-contract)
for all three providers. Fetch 10 values after `k090000` in 100,000
keys across 32 shards. TRUNCATE and close stock handles for zero,
or pin the first revision in each shard at one and 33 frames. Every
case ends at floor 34. Each fresh process starts with health only.
There is no priming list. OS cache remains available. DD responses,
old reader visibility and stock integrity are checked on each copy.

The [release](benchmarks/dd-reads/ac15047-release.dat) and
[fast](benchmarks/dd-reads/ac15047-fast.dat) files start with all
three executable hashes. The ordinary runs time 12 fresh starts and
372 warm calls per cell in balanced provider order. Separately record
elapsed time, group CPU, run queue delay, faults and memory for the
same requests. Reject task churn. There are 24 diagnostic starts and
744 warm samples per cell at zero and one frame, six and 186 at 33.
Primary cold p95 is the maximum of a small sample. Do not use it as
a bound. PSS is the sum after first response, not a peak. A separate
trace requires identical base pread, WAL pread and WAL map counts
and byte totals for both Goose providers.

The [instrumented release run](benchmarks/dd-reads/ac15047-storage.dat)
uses six alternating pairs at each WAL length and 32 calls per process.
It times DD's actual list through JSON construction without the guest
or server. Each call checks 426 windows at first use or 42 when warm.
Recovery and sidecar setup during open are excluded from statement
timers. The timer verifies every output and frame count. Time to
populate page buffers overlaps the query stages. No diagnostic clocks
run inside the ordinary HTTP servers.

From a full clone with the pinned prerequisites, run serially.
For this recording, both revisions ran the ordinary server conformance
suite with the stock argument. The timing scripts used the saved
executables after verifying their hashes against those runs and waiting
for all compile and test jobs to finish.

```bash
set -euo pipefail
./scripts/check.sh fast
./scripts/check.sh release
DD_LIST_PHASES=lookup ./scripts/dd-read-phases.sh "$linux" "$stock_dd" > phases.log
grep -E '^(version frames|[a-f0-9]{40} )' phases.log > run-storage.dat
for p in release fast; do
    DD_MATCHED_READS=lookup ./scripts/dd-ordinary.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "$p.log"
    grep '^BOOT ' "$p.log" > "run-$p.dat"
    grep '^SHORT ' "$p.log" > "short-$p.dat"
    /usr/bin/python3 -B tests/dd_short_wal.py "short-$p.dat"
done
/usr/bin/python3 -B tests/dd_boot_report.py run-{storage,release,fast}.dat
```

## Verification and limits

Both clean archive workflows at `ac15047` passed 412 tests in 36 suites
each with direct goosew v2026.6-2 and wtime-aot v0.14.0 x64. The
independent oracle is stock SQLite 3.46.1. All 62 pinned SQL shapes
were recognized and the composed memory64 servers bound all 22
imports. The current cursor and encoded-value checks passed. Both
revisions in both profiles passed the ordinary DD checks including
restart, pinned readers, stock reopen, cancellation and fresh reads
across two stock WAL resets.

The separate Memory snapshot control has the same limit on both
revisions. 470,000 projected bytes returned 200, including the
941,025-byte JSON response. At 540,000 projected bytes and 571,025
JSON bytes stock returned 200 and both Goose builds returned 500.
This is outside the read lookup change. The replacement command
still exits 2. General recovery, physical durability, production
supervision and cutover remain open. No hosted Actions claim.
