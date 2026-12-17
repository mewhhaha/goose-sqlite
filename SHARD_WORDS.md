# DD first-list results after the catalog change

**Cold latency improved. Stock DD is still faster cold.** At 33
retained frames per shard, release first p50 / p95 went from
76.54 / 106.01 to 69.19 / 90.36 ms. Stock DD took 36.01 / 71.96 ms.
The candidate beat its predecessor in nine of 12 fresh starts.
Release warm p50 / p95 improved from 7.18 / 9.23 to 6.96 / 8.78 ms
against stock's 8.79 / 11.37 ms.

First release CPU at 33 frames fell from 70.93 to 64.18 ms at the
median. First PSS fell from 30.9 to 28.1 MiB. One CPU sample reached
165.68 ms, with 0.084 ms of recorded scheduler delay and no major
fault. The cause is unresolved. The CPU runs are separate from HTTP
timings. All observations are included.

## What changed since the first pass

The [initial run](SHARD_COSTS.md) found lower cold medians and a
small increase in one-frame warm medians. That release saved about
3 ms allocating connection slots by deferring writer storage. It
also reduced repeated directory and descriptor operations. Comparing
the same revision record header shortened the path for literal 0
and 1 versions. Traversal time changed little in the initial timer.

[b93fcd4](https://github.com/mewhhaha/goose-sqlite/commit/b93fcd40bdbc5d16be0dd9a2d2162c6e3da7760d)
also compares the complete schema leaf in aligned words. Two 2,000-byte
spans overlap by four bytes to cover every byte of the 3,996-byte leaf.
The memory64 owner reuses private checksum scratch after validation.
A mismatch still requires parsing the catalog. The range test changes
each byte separately and rejects short buffers before running the
rolling checksum oracle with the same scratch. No new host import,
reader lifetime change or cross-statement WAL proof is involved.

The comparison uses the original `4c7127135403798895d977941f8895771c30d966`
server and the cumulative change, which also includes `1163af1` for
compact Memory tree growth. These end-to-end deltas cover the combined
build. Do not assign their full magnitude to the schema change.

## Matched DD timings

The [measurement contract](SHARD_COSTS.md#measurement-contract)
and sibling pins are unchanged. Each row represents a late 10-value
list over 100,000 keys and 32 shards. Cold starts after health. Each
timing column shows first p50 / p95 then warm p50 / p95 in ms.
There are 12 fresh starts and 372 warm requests per wall cell,
six starts and 186 warm requests per CPU cell. The first p95 is
the largest observation in each small sample. PSS covers the process
group after the first request. The [release](benchmarks/dd-reads/b93fcd4-release.dat)
and [fast](benchmarks/dd-reads/b93fcd4-fast.dat) rows include exact
executable hashes, scheduler counters, memory and I/O.

| Profile | Frames | Provider | HTTP wall, first then warm | Group CPU, first then warm | First PSS MiB |
|---|---:|---|---|---|---:|
| release | 33 | stock | 36.006 / 71.962 / 8.787 / 11.373 | 39.537 / 57.062 / 8.910 / 11.126 | 40.4 |
| release | 33 | 4c71271 | 76.543 / 106.011 / 7.179 / 9.227 | 70.929 / 87.416 / 7.443 / 9.447 | 30.9 |
| release | 33 | b93fcd4 | 69.189 / 90.365 / 6.964 / 8.780 | 64.177 / 165.677 / 7.207 / 8.611 | 28.1 |
| release | 1 | stock | 41.905 / 63.927 / 8.932 / 12.064 | 43.597 / 79.947 / 8.978 / 11.086 | 40.4 |
| release | 1 | 4c71271 | 56.611 / 73.011 / 5.188 / 6.517 | 53.717 / 60.373 / 5.380 / 7.023 | 30.9 |
| release | 1 | b93fcd4 | 49.933 / 56.166 / 5.111 / 6.768 | 45.593 / 54.366 / 4.980 / 5.875 | 28.1 |
| release | 0 | stock | 62.488 / 70.469 / 9.141 / 12.409 | 57.162 / 78.354 / 9.170 / 12.373 | 40.9 |
| release | 0 | 4c71271 | 90.898 / 113.789 / 4.522 / 5.669 | 74.931 / 124.759 / 4.627 / 6.390 | 31.6 |
| release | 0 | b93fcd4 | 82.412 / 100.471 / 4.420 / 5.536 | 62.162 / 113.208 / 4.736 / 7.495 | 28.8 |
| fast | 33 | stock | 39.139 / 80.251 / 8.938 / 12.196 | 43.032 / 58.207 / 9.141 / 13.327 | 40.4 |
| fast | 33 | 4c71271 | 79.976 / 104.255 / 7.514 / 11.179 | 80.041 / 135.434 / 8.358 / 11.348 | 29.4 |
| fast | 33 | b93fcd4 | 75.818 / 84.940 / 7.302 / 9.053 | 79.496 / 127.661 / 8.074 / 9.906 | 26.3 |
| fast | 1 | stock | 39.701 / 57.136 / 9.096 / 11.689 | 50.188 / 66.963 / 9.008 / 12.343 | 40.5 |
| fast | 1 | 4c71271 | 63.613 / 74.031 / 5.703 / 7.319 | 59.911 / 63.361 / 5.600 / 7.281 | 29.4 |
| fast | 1 | b93fcd4 | 59.118 / 70.977 / 5.615 / 7.226 | 56.055 / 59.880 / 5.500 / 6.604 | 26.3 |
| fast | 0 | stock | 60.562 / 110.677 / 8.866 / 11.251 | 52.725 / 63.874 / 9.193 / 11.373 | 40.9 |
| fast | 0 | 4c71271 | 89.080 / 97.723 / 4.877 / 6.467 | 72.988 / 73.744 / 5.246 / 7.007 | 30.0 |
| fast | 0 | b93fcd4 | 87.126 / 171.667 / 4.721 / 5.640 | 67.292 / 75.574 / 4.895 / 6.372 | 27.0 |

Across both profiles and all three WAL conditions, both cold and warm
medians improved against the control. Stock won every cold median,
Goose every warm median. Tail results vary. Fast had a 171.67 ms
first response after TRUNCATE. The release one-frame warm p95 rose
from 6.52 to 6.77 ms in this run.

## Short-WAL retest

The [release](benchmarks/dd-reads/b93fcd4-short-release.dat) and
[fast](benchmarks/dd-reads/b93fcd4-short-fast.dat) checks use 20
additional pairs of the two Goose servers, balanced by WAL setting
and provider order. Each server gets a fresh copy of the stock
seed. Stock integrity checks run on the copies. All values are
wall p50 / p95 in ms, with 20 first and 620 warm samples per cell.

| Profile | Frames | First control | First candidate | Warm control | Warm candidate |
|---|---:|---|---|---|---|
| release | 1 | 56.969 / 66.677 | 49.308 / 83.621 | 5.222 / 6.707 | 5.064 / 6.289 |
| release | 0 | 94.832 / 118.452 | 88.415 / 107.448 | 4.606 / 6.507 | 4.436 / 5.627 |
| fast | 1 | 63.264 / 74.243 | 59.369 / 77.200 | 5.692 / 8.230 | 5.458 / 6.958 |
| fast | 0 | 99.368 / 117.146 | 90.900 / 184.412 | 4.960 / 6.978 | 4.831 / 6.595 |

One-frame first responses improved in 18 of 20 release pairs and 13
of 20 fast pairs. Warm medians improved in 19 and 16 pairs respectively.
The pooled warm p95 improved in all four retest cells. The first
p95 worsened in three. The two slowest one-frame release starts
took 90.47 and 83.62 ms. A blanket short-WAL non-regression claim
would be premature. The next tail investigation needs correlated
first-request phase, CPU and scheduler timing on the same requests.

## Storage costs

The [ordinary release timer](benchmarks/dd-reads/b93fcd4-storage.dat)
runs the first real DD list without HTTP or guest work. Values are
separate elapsed medians across four alternating pairs in ms. Page
faults may occur while touching a mapped page during traversal.

| Revision | Total | Slots | Attach | Prepare | Other open | WAL prefix | Catalog | MAX page acquisition | Remaining MAX walk | List rows | Guards | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 4c71271 | 83.464 | 4.626 | 2.349 | 5.870 | 0.777 | 24.687 | 6.227 | 3.635 | 14.470 | 2.482 | 6.523 | 7.598 |
| b93fcd4 | 74.423 | 1.524 | 1.954 | 4.945 | 0.728 | 24.061 | 5.008 | 4.464 | 13.726 | 2.484 | 6.194 | 7.762 |

Slot setup saved 3.10 ms. The MAX walk fell by 0.74 ms while page
acquisition rose by 0.83 ms. There is no clear overall MAX win.
Across 124 subsequent calls per build, warm catalog work fell from
0.415 to 0.271 ms and warm total storage time from 6.172 to 6.053 ms.

The two Goose servers perform the same base preads, WAL preads and
WAL mappings. At 33 frames, stock preads 128 KiB from the WALs on
the first request. Goose reads or maps 55.37 MiB across 426 separate
validations. There are 12 startup validations per shard, including
the three independent MAX queries, and 42 validations for the list.
The [logical counts](SHARD_COSTS.md#where-the-savings-came-from)
exclude base mappings and do not measure disk traffic. At one frame
WAL traffic falls to 1,899,824 bytes. Without retained WAL, DD
also pays for sidecar setup.

The highest measured remaining cost at 33 frames is complete prefix
validation. A useful next experiment is to separate the private
WAL-index construction time from checksum and page transfer in
ordinary reads. The read-only path needs the latest page mapping,
while publication and recovery also need a stock-compatible index.
Prove lookup equivalence and corruption rejection across region
boundaries before removing any construction work. Stock may commit
between DD's floor and MAX statements. Keep independent visibility
and retain no proof across unlock.

## Reproduce

Use the [ordinary DD prerequisites](SPEC.md#ordinary-native-dd-gate).
The staged checkouts and data are disposable. The full command rebuilds
both revisions. For the recorded runs we used the binaries saved by
the conformance runs, verified each SHA-256, then timed them serially
after all builds finished. The control was identical in both rounds.

```bash
set -euo pipefail
./scripts/check.sh fast
./scripts/check.sh release
DD_LIST_PHASES=words scripts/dd-read-phases.sh "$linux" "$stock_dd" > phases.log
grep -E '^(provider|[a-f0-9]{40} )' phases.log > run-storage.dat
for p in release fast; do
    DD_MATCHED_READS=words scripts/dd-ordinary.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "$p.log"
    grep '^BOOT ' "$p.log" > "run-$p.dat"
    grep '^SHORT ' "$p.log" > "short-$p.dat"
    /usr/bin/python3 -B tests/dd_short_wal.py "short-$p.dat"
done
/usr/bin/python3 -B tests/dd_boot_report.py run-{storage,release,fast}.dat
```

Both clean workflows passed 409 tests across 36 suites each using
direct goosew v2026.6-2 and wtime-aot v0.14.0 x64. Stock SQLite
3.46.1 independently verified the files. Both builds also passed
the current cursor and encoded-value checks. All 62 pinned literals
were recognized and the memory64 server bound 22 imports. The ordinary
composed checks passed deployment, rollback, cancellation, pinned
readers, two stock WAL resets, fresh reads and restart. The 540,000-byte
Memory snapshot still returned HTTP 500 where stock returned 200.
General recovery, physical durability, production supervision and
cutover remain open. The replacement command exits 2. No hosted
Actions result is claimed under the billing restriction.
