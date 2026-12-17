# DD list latency with a mapped WAL lookup

**Stock DD still wins on cold median.** With 33 retained frames per
shard in release, the guarded reader took 67.86 ms on first use
against 43.63 ms for stock and 68.46 ms for the previous Goose build.
It beat the previous build in only six of twelve first-request pairs.
The warm median improved from 7.20 to 6.85 ms and beat stock's 8.93 ms
in all twelve per-process comparisons. The first-request CPU median
fell from 63.69 to 61.12 ms. First p95 increased from 76.67 to 78.53 ms.

The [all-length experiment](LOOKUP_COSTS.md) raised short-WAL cold
p95 in all four repeat cells. This version limits the smaller index to
ordinary reads with an established mapping, starting at eight frames.
Short WALs, mapping failures and retained directories keep the original
index. This guards the algorithm, with no guarantee on latency. Release
short-WAL first p95 still increased in both the primary and repeat runs.

## Ordinary server comparison

Each run lists ten values after `k090000` from the same 100,000-key,
32-shard stock seed at floor 34. Zero means TRUNCATE followed by
closing stock handles. One and 33 pin the first revision in each
shard. A fresh process gets health only before its first list.
Filesystem cache stays available. Provider order is balanced. Responses,
old snapshots and stock integrity are checked on each disposable copy.

Time columns in ms give first p50 / p95 then warm p50 / p95.
Primary HTTP cells have 12 fresh starts and 372 warm requests. First
p95 here is the maximum. Process-group CPU and memory are measured
in separate runs, with 24 fresh starts at zero and one frame and six
at 33. PSS is the median summed proportional set size after the first
request. The [release](benchmarks/dd-reads/a3d5210-release.dat) and
[fast](benchmarks/dd-reads/a3d5210-fast.dat) samples record `baseline`
for `49ee0bf` and `lookup` for `a3d5210`.

| Profile | Frames | Provider | HTTP, first then warm | Group CPU, first then warm | First PSS MiB |
|---|---:|---|---|---|---:|
| release | 33 | stock | 43.630 / 123.982 / 8.925 / 10.940 | 46.389 / 83.002 / 8.762 / 10.375 | 40.4 |
| release | 33 | 49ee0bf | 68.460 / 76.665 / 7.196 / 10.069 | 63.690 / 66.521 / 7.151 / 8.949 | 28.1 |
| release | 33 | a3d5210 | 67.859 / 78.531 / 6.847 / 9.423 | 61.123 / 70.699 / 6.967 / 8.176 | 28.0 |
| release | 1 | stock | 39.924 / 64.168 / 8.992 / 13.297 | 44.933 / 78.174 / 9.051 / 12.289 | 40.4 |
| release | 1 | 49ee0bf | 51.262 / 58.278 / 5.232 / 7.929 | 47.310 / 62.684 / 5.260 / 8.039 | 28.1 |
| release | 1 | a3d5210 | 49.849 / 63.990 / 5.120 / 7.121 | 48.657 / 61.655 / 5.261 / 6.748 | 28.0 |
| release | 0 | stock | 67.663 / 107.254 / 9.251 / 12.179 | 45.044 / 74.035 / 9.006 / 11.890 | 40.9 |
| release | 0 | 49ee0bf | 84.556 / 88.710 / 4.550 / 6.478 | 59.393 / 71.361 / 4.485 / 5.787 | 28.8 |
| release | 0 | a3d5210 | 88.912 / 106.301 / 4.594 / 6.038 | 61.474 / 67.787 / 4.486 / 5.867 | 28.7 |
| fast | 33 | stock | 42.860 / 68.669 / 9.546 / 16.045 | 44.246 / 65.056 / 9.126 / 10.781 | 40.4 |
| fast | 33 | 49ee0bf | 75.831 / 92.857 / 7.832 / 11.241 | 78.251 / 84.374 / 8.294 / 11.220 | 26.5 |
| fast | 33 | a3d5210 | 76.809 / 97.053 / 8.080 / 11.397 | 72.759 / 79.811 / 8.336 / 10.565 | 26.6 |
| fast | 1 | stock | 47.081 / 86.275 / 9.423 / 11.321 | 44.164 / 90.429 / 9.150 / 11.355 | 40.4 |
| fast | 1 | 49ee0bf | 61.954 / 74.968 / 5.853 / 7.444 | 57.389 / 60.891 / 5.680 / 7.513 | 26.5 |
| fast | 1 | a3d5210 | 60.176 / 70.016 / 5.996 / 9.076 | 55.482 / 63.965 / 5.756 / 7.734 | 26.6 |
| fast | 0 | stock | 64.059 / 101.310 / 9.249 / 10.896 | 48.189 / 88.106 / 9.218 / 11.770 | 40.9 |
| fast | 0 | 49ee0bf | 91.432 / 100.296 / 4.973 / 6.518 | 72.004 / 81.619 / 5.011 / 6.505 | 27.2 |
| fast | 0 | a3d5210 | 92.181 / 116.602 / 5.023 / 6.297 | 70.703 / 88.803 / 4.903 / 6.053 | 27.2 |

Fast used less median CPU at 33 frames on first use (78.25 to
72.76 ms) but its first and warm wall medians rose to 76.81 and
8.08 ms. First PSS stayed within 0.1 MiB of the prior Goose build
at the displayed precision. Both Goose profiles used less PSS than
stock and beat its warm median at all three lengths.

Both Goose builds had identical traced I/O in every cell. At 33
frames each first request made 768 base page reads, read 2,226,992
WAL bytes and mapped 55,836,672 WAL bytes over 426 windows. This
measures mapped extent and logical reads. Physical disk traffic
depends on OS caching.

## Where the first list spends time

The [release storage probe](benchmarks/dd-reads/a3d5210-storage.dat)
runs the actual DD list through JSON construction on six fresh pairs
per condition. These disposable instrumented executables exclude HTTP
and guest overhead. Each cell shows median ms. Open includes attaching
shards and preparing files. MAX includes fetching and walking revision
pages. Prefix includes private lookup construction, checksum, frame
transfer and the other validation checks. Page fill can overlap other
columns. The last column estimates timer overhead by summing one empty
clock interval per frame. All times are unadjusted.

| Frames | Build | Call | Open | MAX | Prefix | Lookup | Checksum | Frame transfer | Page fill | Empty tick |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 33 | 49ee0bf | first | 8.3440 | 17.1510 | 30.7657 | 3.1150 | 9.9907 | 7.9807 | 3.6282 | 1.4520 |
| 33 | 49ee0bf | warm | 0.0000 | 0.0000 | 3.3618 | 0.3459 | 1.0471 | 0.8739 | 0.9949 | 0.1689 |
| 33 | a3d5210 | first | 8.4435 | 16.6458 | 28.8220 | 1.8601 | 9.8770 | 7.7926 | 3.6303 | 1.4365 |
| 33 | a3d5210 | warm | 0.0000 | 0.0000 | 2.8740 | 0.1761 | 0.9436 | 0.8494 | 0.9881 | 0.1339 |
| 1 | 49ee0bf | first | 9.2040 | 17.2452 | 9.8426 | 0.6424 | 0.3138 | 3.5386 | 3.5534 | 0.0427 |
| 1 | 49ee0bf | warm | 0.0000 | 0.0000 | 0.9527 | 0.0613 | 0.0312 | 0.3386 | 0.9462 | 0.0047 |
| 1 | a3d5210 | first | 8.7048 | 17.2826 | 10.0596 | 0.6152 | 0.3306 | 3.7435 | 3.6607 | 0.0414 |
| 1 | a3d5210 | warm | 0.0000 | 0.0000 | 0.9119 | 0.0548 | 0.0295 | 0.3296 | 0.9507 | 0.0040 |
| 0 | 49ee0bf | first | 51.0494 | 16.5844 | 3.4144 | 0.4041 | 0.0000 | 0.0000 | 3.5145 | 0.0000 |
| 0 | 49ee0bf | warm | 0.0000 | 0.0000 | 0.3037 | 0.0367 | 0.0000 | 0.0000 | 0.9465 | 0.0000 |
| 0 | a3d5210 | first | 54.3155 | 17.2280 | 3.3138 | 0.4331 | 0.0000 | 0.0000 | 3.5356 | 0.0000 |
| 0 | a3d5210 | warm | 0.0000 | 0.0000 | 0.3090 | 0.0346 | 0.0000 | 0.0000 | 0.9492 | 0.0000 |

The mapped first request still validates 426 windows and 14,058
frames. The private lookup fell by 1.25 ms. The checksum alone cost
9.88 ms, and the MAX scans cost 16.65 ms. A warm call validates
42 windows and has no startup MAX scan. No reuse spans an unlock.

The slowest one-frame candidate start in this probe took 90.13 ms
(trial 5). On that call MAX took 27.43 ms, opening took 16.53 ms
and the entire prefix took 17.25 ms including 1.98 ms in lookup.
With no retained WAL the slowest start took 172.27 ms (trial 4).
Opening took 118.63 ms, including 74.91 ms preparing files and
35.21 ms attaching shards. Lookup took 1.51 ms. Both short paths
used the original full directory. These examples characterize this
probe only. The HTTP diagnostics below have their own request IDs.

## Short-WAL HTTP tails

Each triple gives elapsed / group CPU / run queue delay, in ms.
Take component medians first over all requests and then over only
the requests at or above the diagnostic elapsed p95. This selects
two of 24 first requests and 38 of 744 warm requests per cell.
CPU and scheduler time can overlap across threads. No primary wall
sample is paired with an independently collected diagnostic.

| Profile | Frames | Build | Call | All | Elapsed tail |
|---|---:|---|---|---|---|
| release | 1 | 49ee0bf | first | 50.80 / 47.31 / 0.00 | 68.36 / 63.95 / 0.96 |
| release | 1 | 49ee0bf | warm | 5.45 / 5.26 / 0.00 | 9.87 / 9.70 / 0.00 |
| release | 1 | a3d5210 | first | 52.11 / 48.66 / 0.00 | 88.90 / 81.22 / 0.06 |
| release | 1 | a3d5210 | warm | 5.46 / 5.26 / 0.00 | 8.15 / 7.57 / 0.00 |
| release | 0 | 49ee0bf | first | 74.67 / 59.39 / 0.02 | 92.96 / 74.27 / 0.80 |
| release | 0 | 49ee0bf | warm | 4.67 / 4.49 / 0.00 | 7.29 / 6.61 / 0.00 |
| release | 0 | a3d5210 | first | 77.53 / 61.47 / 0.02 | 87.32 / 68.40 / 0.02 |
| release | 0 | a3d5210 | warm | 4.68 / 4.49 / 0.00 | 6.87 / 6.84 / 0.00 |
| fast | 1 | 49ee0bf | first | 60.72 / 57.39 / 0.00 | 66.66 / 61.54 / 0.00 |
| fast | 1 | 49ee0bf | warm | 5.88 / 5.68 / 0.00 | 9.04 / 8.50 / 0.00 |
| fast | 1 | a3d5210 | first | 59.13 / 55.48 / 0.00 | 70.63 / 66.25 / 0.00 |
| fast | 1 | a3d5210 | warm | 5.95 / 5.76 / 0.00 | 9.69 / 9.26 / 0.00 |
| fast | 0 | 49ee0bf | first | 88.23 / 72.00 / 0.02 | 121.42 / 95.23 / 2.46 |
| fast | 0 | 49ee0bf | warm | 5.18 / 5.01 / 0.00 | 7.58 / 7.22 / 0.00 |
| fast | 0 | a3d5210 | first | 87.79 / 70.70 / 0.01 | 115.72 / 91.60 / 0.05 |
| fast | 0 | a3d5210 | warm | 5.08 / 4.90 / 0.00 | 6.94 / 6.60 / 0.00 |

The slowest one-frame release first request on the guarded server
(trial 5) took 110.85 ms with 100.79 ms CPU, 0.10 ms run queue delay
and no major page faults. The next slowest took 66.95 ms with 61.65 ms
CPU and 0.01 ms delay. These were CPU-heavy requests even on the full
directory path. Scheduler delay alone cannot explain this tail.

## Short-WAL repeat

The [release](benchmarks/dd-reads/a3d5210-short-release.dat) and
[fast](benchmarks/dd-reads/a3d5210-short-fast.dat) repeats alternate
the two Goose builds and WAL order across 20 fresh pairs per condition.
Stock provides the same seed and independent verification. Each cell
gives first p50 / p95 then warm p50 / p95 in ms from 20 cold and 620
warm calls. Here the label `open` denotes the guarded build.

| Profile | Frames | 49ee0bf | a3d5210 |
|---|---:|---|---|
| release | 1 | 50.720 / 58.379 / 5.161 / 6.542 | 52.452 / 63.646 / 5.136 / 6.373 |
| release | 0 | 86.004 / 97.898 / 4.543 / 6.427 | 86.706 / 103.465 / 4.526 / 5.572 |
| fast | 1 | 58.382 / 62.201 / 5.699 / 7.657 | 60.255 / 98.103 / 5.708 / 8.029 |
| fast | 0 | 95.372 / 128.669 / 4.920 / 6.384 | 97.665 / 136.013 / 5.102 / 7.624 |

Release cold medians moved up 1.73 ms at one frame and 0.70 ms
at zero in this repeat. Paired first-request wins were eight and
ten of 20 respectively. Warm p95 fell at both lengths.

Fast cold and warm medians and p95 increased at both short lengths
in the repeat. Its one-frame cold p95 rose from 62.20 to 98.10 ms,
reversing the primary comparison. Across the two profiles all four
short repeat cells had higher cold p95. The short-WAL non-regression
goal remains unmet. Keep the existing deployment and use this version
as an experimental comparison only.

## Next measurement

A faster directory alone cannot close the 24.23 ms release cold gap
at 33 frames. Split the remaining revision walk by page acquisition,
cell decoding and reduction without sharing evidence across statements.
For a closed stock seed with no retained WAL, the first priority is the
54.32 ms spent opening shards. Measure sidecar creation, WAL and
directory sync, attachment and first-owner recovery on the same calls
in [prepare_catalog](sqlite/live_bootstrap.goose) and
[attach](sqlite/sql_owner.goose). Keep stock interleavings, every
sync and independent MAX visibility as requirements. The [earlier
shard unit](SHARD_OPEN.md) remains outside the ordinary comparison.

## How to reproduce

Compare [49ee0bf](https://github.com/mewhhaha/goose-sqlite/commit/49ee0bf243a5e6a03477c6629fd8f677055c97a0)
with [a3d5210](https://github.com/mewhhaha/goose-sqlite/commit/a3d5210cbdfe34379e6bf662a6e49d72831fa40e)
on the [same staged DD and pinned stock server](SHARD_COSTS.md#measurement-contract).
The [script](scripts/dd-ordinary.sh) checks Linux `1d0d203`,
codecs `eda743b` and HTTPS `5e8e856`. Each raw HTTP file includes
the three server SHA-256 digests. Both Goose executables ran the
ordinary conformance suite before measurement. The timing runs reused
those exact files after verifying the digests. Neither server included
the optional shard unit or internal timing probes.

Use a full clone with the pinned tools. Run serially. The raw sample
validators require the profile suffix on each filename.

```bash
set -euo pipefail
./scripts/check.sh fast
./scripts/check.sh release
DD_LIST_PHASES=mapped ./scripts/dd-read-phases.sh "$linux" "$stock_dd" > phases.log
grep -E '^(version frames|[a-f0-9]{40} )' phases.log > run-storage.dat
for p in release fast; do
    DD_MATCHED_READS=mapped ./scripts/dd-ordinary.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "$p.log"
    grep '^BOOT ' "$p.log" > "run-$p.dat"
    grep '^SHORT ' "$p.log" > "short-$p.dat"
    /usr/bin/python3 -B tests/dd_short_wal.py "short-$p.dat"
done
/usr/bin/python3 -B tests/dd_boot_report.py run-{storage,release,fast}.dat
```

## Correctness and scope

The [reader contract](SPEC.md#ordinary-dd-read-lookup) still requires
the entire committed prefix, a valid generation and matching
reconstructed header, an intact extent and normal reader and
checkpoint locks. The mapped path uses 136 private header bytes plus
the existing bounded latest-frame vector. Absolute frame numbers
cross region boundaries. Consecutive duplicates keep the last
validated frame. A decrease in page number triggers the usual full
sort and reduction. Publication, writers, recovery and captured
directories still build the stock regions.

Both clean direct goosew to wtime-aot profiles passed 412 tests in
36 suites each at `a3d5210`. The [range oracle](tests/dd_ranges.py)
checked independent stock bytes through 12,254 frames, both shared
region boundaries, stale page damage, checkpoint and reset. The
seven-frame boundary and the injected eight-frame mapping failure
required byte-identical full directories. The static inventory still
recognizes [62 of 62 pinned SQL shapes](READINESS.md). Both native
profiles bound 22 imports and passed the ordinary DD tests including
stock reopen, pinned reader isolation and fresh reads after two stock
WAL resets. The stock reference used SQLite 3.46.1.

The separate Memory snapshot limit remains. At 470,000 projected
bytes both servers returned HTTP 200 even with 941,025 encoded bytes.
At 540,000 projected bytes (571,025 encoded), stock returned 200 and
both Goose profiles returned 500. The replacement check still exits
2. General reset and recovery, device durability, production supervision
and full cutover remain open. Local results only. Hosted Actions
remain blocked by billing.
