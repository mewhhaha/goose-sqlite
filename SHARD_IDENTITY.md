# DD first-open metadata costs

**Keep ordinary DD on its existing policy.** Consolidation saved time
against the earlier opt-in unit. At 33 frames in release, median first
response went from 85.23 to 73.38 ms. Median CPU went from 78.51 to
72.07 ms. Ordinary Goose used 75.25 ms wall and 71.60 ms CPU, with
a lower first p95 of 80.81 versus 82.59 ms. The difference against
ordinary is too small and inconsistent to justify a longer reader
lifetime. The stock median was 41.19 ms.

For one retained frame, ordinary first CPU was 53.81 ms against
65.05 ms consolidated. Database-only readers do not retain this
proof. Do not attribute a zero-frame difference to metadata consolidation.
The 33-frame release first footprint was 31.0 MiB PSS consolidated,
31.1 MiB ordinary and 40.5 MiB stock. This result includes both the
guest and the host.

In fast, consolidated first response at 33 frames was 78.59 ms
against 87.15 ms with the earlier unit and 86.62 ms ordinary.
Consolidation improved the first response over the earlier unit in
seven of eight pairs in **each** profile. Against ordinary it won
five of eight release and six of eight fast pairs. At one frame it
again cost more CPU than ordinary. These results apply to this fixed
local workload. They do not support changing the caller's visibility
or checkpoint semantics.

## Scope and safety

At [b6ade73](SHARD_OPEN.md), path checks consumed the saving from
retaining a reader mark. The [new opt-in unit](sqlite/sql_owner.goose)
consolidates metadata **within one recheck**. Each statement reopens
the database, WAL and SHM under the original directory and checks for
a journal. Each newly opened descriptor and its live peer supplies one
stat record. Verify type, device and inode, then use the live database
size and WAL length and timestamps from that same check. Discard the
samples before releasing WRITE. There is no pathname cache. A rename
or a replacement with identical bytes cannot pass on old evidence.

Each recheck still holds shared WRITE and CKPT and the original reader
mark. It rereads the WAL header, mark, backfill, attempted backfill and
both index headers, with a barrier and checksum verification. The
locked confirmation uses the pager's guarded bulk header reads.
A publication miss discards the prefix and independently repins.
Identity, I/O and unlock errors fail closed. The unit retains the
same TRUNCATE delay and stricter handling of partial floor results as
the [first experiment](SPEC.md#first-shard-open-visibility).

The [direct fault suite](tests/dd_bootstrap.py) stops DD between
statements and substitutes each live name with a byte-for-byte copy,
symlink, FIFO or unreadable hard link. It tests unlink and a newly
present journal. The trace verifies all ten rechecks per shard and
injects EIO at each of four opens, six fstats and three closes in the
last one. Stock TRUNCATE must succeed before the DD process exits.
The suite also exercises competing stock revisions, an older reader,
rollback, checkpoint/reset, obsolete damaged frames, truncation and
a same-length stale WAL.

## 33 retained frames

The release [diagnostic](benchmarks/dd-reads/c2ad3d4-storage.dat)
times the real first list in DD's storage code. Four alternating pairs
run without the guest. Each entry is the median of per-process totals
in ms. The 320 rechecks cover ten hits in each of 32 shards. They retain
1,280 opens and 960 closes. The fstat count falls from 3,520 to 1,920.
Both versions still perform 64 full startup scans, 42 list scans and
96 MAX queries.

| Provider | Query | Open and slots | Prefix | Catalog | MAX | Recheck | Name opens | fstat | Close | Other recheck |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 72a0683 | 85.384 | 15.029 | 7.893 | 6.411 | 17.194 | 28.514 | 5.142 | 16.376 | 0.831 | 6.102 |
| c2ad3d4 | 74.478 | 13.051 | 6.892 | 6.069 | 16.669 | 19.942 | 5.809 | 8.777 | 0.668 | 4.479 |

Consolidation saved 7.60 ms in stat calls and 8.57 ms in the
whole recheck. At 19.94 ms, the remaining rechecks are still
comparable with all three revision scans on all 32 shards (16.67 ms)
and opening their handles (13.05 ms). The checksum scan itself
takes 6.89 ms over the entire first list. Neither skipping a MAX nor
memoizing a path between statements is justified. For a host experiment,
the 1,920 live and peer observations and the name opens account for
about 14.6 ms combined. A single new call would still need fresh
identity checks, read permissions, regular-file checks, safe path
resolution, close handling and the current error behavior. Benchmark
those costs before proposing an ABI change.

The clocks around provider calls add overhead. The recheck column
includes open, fstat and close. The storage column includes all of them.
Medians do not add exactly. These measurements diagnose the causes
of changes. The public HTTP timings below use uninstrumented binaries.

## Matched HTTP requests

The controls are pinned stock DD, ordinary Goose 7951dc8 and
the earlier opt-in unit 72a0683. The consolidated unit is c2ad3d4.
Each case starts a fresh server on a disposable copy of the same
100,000-key seed, returns ten live values after k090000 and checks
stock integrity. At zero frames the stock writer checkpoints and
closes. At one and 33, a stock reader on every shard pins the first
revision while stock writes through floor 34. No list or shard open
is issued to prime a provider. The first request follows health.
The OS page cache remains available.

Use **first p50 / first p95 / warm p50 / warm p95** in ms for both
time columns. PSS is the median process-group proportional footprint
in MiB after the first request. The primary 33-frame series uses eight
process starts per provider and 248 warm requests. The two other cases
use four starts and 124 warm requests each. Orders balance position
and preceding provider. First p95 is the maximum in these small sets.
A separate matched run records CPU and memory at the same request
boundaries. Linux schedstat deltas span all stable tasks. Task churn
fails the diagnostic. RSS, PSS and private KiB at health, first and
last response are snapshots. Summed RSS can count shared pages
multiple times across the 14 Goose processes.

| Build | Frames | Provider | Wall | Group CPU | PSS |
|---|---:|---|---|---|---:|
| release | 33 | stock | 41.187 / 69.885 / 9.375 / 12.933 | 42.119 / 49.626 / 9.451 / 16.976 | 40.5 |
| release | 33 | ordinary | 75.245 / 80.810 / 7.702 / 12.180 | 71.595 / 82.341 / 7.634 / 9.820 | 31.1 |
| release | 33 | original unit | 85.233 / 176.262 / 7.680 / 11.902 | 78.507 / 84.696 / 7.974 / 9.511 | 31.2 |
| release | 33 | consolidated | 73.378 / 82.589 / 8.010 / 11.053 | 72.066 / 76.101 / 7.665 / 10.470 | 31.0 |
| release | 1 | stock | 44.250 / 74.173 / 9.108 / 11.014 | 55.984 / 83.333 / 9.800 / 14.235 | 40.5 |
| release | 1 | ordinary | 59.455 / 84.653 / 5.293 / 8.365 | 53.812 / 56.109 / 5.873 / 8.346 | 31.1 |
| release | 1 | original unit | 78.589 / 79.436 / 5.410 / 6.551 | 71.546 / 76.201 / 5.731 / 8.359 | 31.2 |
| release | 1 | consolidated | 62.772 / 67.250 / 5.153 / 6.549 | 65.046 / 72.765 / 5.469 / 7.073 | 31.0 |
| release | 0 | stock | 87.995 / 98.147 / 9.026 / 10.846 | 56.503 / 96.988 / 9.897 / 12.704 | 41.0 |
| release | 0 | ordinary | 89.397 / 92.237 / 4.632 / 5.755 | 79.629 / 118.384 / 4.972 / 6.494 | 31.8 |
| release | 0 | original unit | 87.370 / 90.251 / 4.672 / 5.642 | 81.866 / 162.138 / 5.266 / 9.146 | 31.7 |
| release | 0 | consolidated | 87.150 / 103.549 / 4.681 / 6.090 | 74.622 / 83.579 / 5.079 / 7.404 | 31.7 |
| fast | 33 | stock | 44.588 / 111.127 / 9.251 / 11.789 | 44.404 / 152.150 / 9.385 / 12.410 | 40.5 |
| fast | 33 | ordinary | 86.623 / 99.444 / 8.414 / 11.788 | 80.764 / 96.241 / 8.464 / 11.778 | 29.7 |
| fast | 33 | original unit | 87.147 / 107.239 / 8.164 / 10.495 | 82.240 / 105.894 / 8.590 / 12.971 | 29.6 |
| fast | 33 | consolidated | 78.591 / 88.784 / 8.100 / 10.523 | 72.345 / 85.465 / 8.327 / 12.001 | 29.5 |
| fast | 1 | stock | 44.088 / 72.142 / 9.165 / 11.419 | 44.728 / 62.795 / 9.591 / 13.985 | 40.4 |
| fast | 1 | ordinary | 62.503 / 75.812 / 5.844 / 6.947 | 58.315 / 82.706 / 5.968 / 9.840 | 29.7 |
| fast | 1 | original unit | 83.316 / 120.699 / 5.519 / 7.176 | 74.623 / 76.641 / 5.974 / 7.677 | 29.6 |
| fast | 1 | consolidated | 75.381 / 80.360 / 6.026 / 8.011 | 69.642 / 82.827 / 5.945 / 7.008 | 29.5 |
| fast | 0 | stock | 60.582 / 74.856 / 9.223 / 11.558 | 51.720 / 55.543 / 9.224 / 12.232 | 41.0 |
| fast | 0 | ordinary | 90.234 / 96.332 / 4.959 / 6.666 | 71.947 / 82.798 / 5.088 / 7.365 | 30.4 |
| fast | 0 | original unit | 88.207 / 88.654 / 5.092 / 7.142 | 69.356 / 74.817 / 4.941 / 7.491 | 30.2 |
| fast | 0 | consolidated | 89.705 / 109.828 / 4.934 / 6.740 | 77.429 / 92.086 / 5.344 / 9.389 | 30.1 |

Both units must issue the same pread and mapping ranges on every
case. At 33 frames the first list used 3,145,728 base pread bytes and
14,687,536 WAL pread plus mapped bytes in either unit, versus 58,063,664
logical WAL bytes in ordinary Goose. These counts exclude base mappings
and kernel/device cache effects. Warm checks are outside the startup
unit. Warm differences cannot establish a benefit from metadata reuse.

## Reproduction

Use the [fixed Linux, codec and HTTP pins](LINUX_ABI.md#retained-list-first-response-and-tail).
The [host handoff](LINUX_ABI.md#first-open-metadata-comparison)
describes the exact operations. The two scripts pin the SQL revisions
and the adapter. Each [release](benchmarks/dd-reads/c2ad3d4-release.dat)
and [fast](benchmarks/dd-reads/c2ad3d4-fast.dat) log begins with
all four executable SHA-256 hashes. For the recorded comparison
the harness used the verified control binaries and checked both
new server hashes against the staged conformance runs.

Run as an unprivileged Linux x64 user with the pinned direct toolchain
and stock DD from the [native gate](SPEC.md#ordinary-native-dd-gate).
Use a separate process for each build and run sequentially.

```bash
set -euo pipefail
./scripts/check.sh fast
./scripts/check.sh release
DD_LIST_PHASES=identity scripts/dd-read-phases.sh "$linux" "$stock_dd" > identity.log
grep -E '^(provider|SHARD|[a-f0-9]{40} )' identity.log > run-storage.dat
for p in release fast; do
    DD_MATCHED_READS=identity scripts/dd-ordinary.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "$p.log"
    grep '^BOOT ' "$p.log" > "run-$p.dat"
done
/usr/bin/python3 -B tests/dd_boot_report.py run-{storage,release,fast}.dat
```

The [original row layout](SHARD_OPEN.md#reproduce) applies to BOOT
records. SHARD fields append time in ns and count for open, stat and
close, then elapsed ns across the whole recheck. For c2ad3d4 the
restore timer covers only map reconstruction. The evidence timer
covers the final size, stamp and header comparison. For 72a0683
restore includes evidence. Use the whole-check column across versions.

The clean fast and release workflows ran 405 tests across 36 suites
each with goosew v2026.6-2 direct memory64 and wtime-aot v0.14.0 x64.
Stock SQLite 3.46.1 supplied the independent oracle. Both staged
servers passed conformance, including Scriptw prefix callbacks,
cancellation, interruption, mixed revisions, two stock resets and
restart. All 62 pinned runtime literals were recognized and all 22
imports registered. This does not establish arbitrary SQL support.
The default Memory snapshot limit still rejects the 540,000-byte
control. The replacement gate exits 2. General WAL recovery, production
supervision, real device durability and cutover remain open. Hosted
CI was unavailable under the existing billing restriction.
