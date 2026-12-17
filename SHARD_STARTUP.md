# First DD list after stock SQLite closes

**The release build improved cold latency with no retained WAL.
Stock DD still led the cold median.** The new build beat the
pre-lookup Goose control in 10 of 12 primary starts and 18 of 20
repeat starts. In the repeat the median fell from 80.43 to 74.98 ms,
and p95 fell from 101.74 to 92.41 ms. The median saving calculated
within each pair was 5.69 ms.

The [implementation](https://github.com/mewhhaha/goose-sqlite/commit/b1a7b822d60dc2595454b65e293a7acd774091c8)
eliminates temporary reference databases during schema comparison.
It keeps the stock lock protocol and all syncs. The short-WAL goal
remains open. With one frame, release repeat p95 increased from
58.75 to 75.72 ms despite a lower median. Release warm p95 also rose
at one frame. No change to DD's deployment or default storage is
recommended.

## Matched HTTP results

List ten values after `k090000` in 100,000 keys on 32 shards. Every
provider starts with the same stock seed at final floor 34. Zero means
TRUNCATE and close. At one and 33 frames a stock reader pins the first
revision on every shard. Fresh processes receive health only before
the first list. OS cache remains available. Check every response,
old-reader visibility and stock integrity on each copy.

In the [release](benchmarks/dd-reads/b1a7b82-release.dat) and
[fast](benchmarks/dd-reads/b1a7b82-fast.dat) data, `baseline` is
[49ee0bf](https://github.com/mewhhaha/goose-sqlite/commit/49ee0bf243a5e6a03477c6629fd8f677055c97a0)
and `lookup` denotes the new catalog build. Both use full directories.
The three executable SHA-256 values head each file.

Time columns in ms are first p50 / p95 then warm p50 / p95.
Primary wall measurements have 12 fresh processes and 372 warm calls
per cell. First p95 is the maximum. Separately measure process-group
CPU on 24 starts at zero and one frame and six starts at 33, with
31 warm calls after each. PSS is summed proportional set size after
first response, reported at the median. All traced base and WAL
reads and WAL mapping counts and bytes matched between Goose builds.

| Profile | Frames | Provider | HTTP, first then warm | Group CPU, first then warm | First PSS MiB |
|---|---:|---|---|---|---:|
| release | 33 | stock | 35.872 / 82.492 / 8.815 / 11.811 | 62.374 / 85.089 / 9.143 / 11.845 | 40.4 |
| release | 33 | 49ee0bf | 66.573 / 99.235 / 6.854 / 9.699 | 66.305 / 87.169 / 7.684 / 10.789 | 28.1 |
| release | 33 | b1a7b82 | 66.563 / 126.933 / 6.911 / 8.345 | 64.090 / 74.360 / 7.577 / 9.419 | 27.9 |
| release | 1 | stock | 46.960 / 70.817 / 9.045 / 12.765 | 49.171 / 77.094 / 9.372 / 12.051 | 40.4 |
| release | 1 | 49ee0bf | 49.594 / 55.005 / 5.160 / 6.481 | 51.117 / 60.522 / 5.461 / 7.490 | 28.1 |
| release | 1 | b1a7b82 | 48.196 / 53.481 / 5.139 / 6.784 | 47.084 / 57.667 / 5.578 / 7.517 | 27.9 |
| release | 0 | stock | 65.089 / 83.422 / 9.355 / 12.209 | 49.238 / 110.186 / 9.271 / 11.412 | 40.9 |
| release | 0 | 49ee0bf | 88.273 / 146.705 / 4.505 / 5.410 | 66.292 / 77.902 / 4.795 / 6.478 | 28.8 |
| release | 0 | b1a7b82 | 75.784 / 120.252 / 4.416 / 5.544 | 58.394 / 63.951 / 4.715 / 6.389 | 28.5 |
| fast | 33 | stock | 41.603 / 67.527 / 9.154 / 12.438 | 52.750 / 64.792 / 9.099 / 13.088 | 40.4 |
| fast | 33 | 49ee0bf | 79.906 / 123.182 / 7.766 / 10.737 | 73.462 / 77.637 / 7.792 / 10.840 | 26.5 |
| fast | 33 | b1a7b82 | 76.166 / 83.002 / 7.723 / 10.202 | 73.058 / 86.775 / 7.959 / 10.390 | 26.7 |
| fast | 1 | stock | 43.034 / 110.371 / 8.991 / 10.801 | 41.430 / 74.050 / 9.122 / 11.497 | 40.4 |
| fast | 1 | 49ee0bf | 57.835 / 81.201 / 5.387 / 6.417 | 55.198 / 59.638 / 5.609 / 7.094 | 26.5 |
| fast | 1 | b1a7b82 | 55.485 / 70.004 / 5.473 / 6.400 | 53.896 / 65.389 / 5.711 / 8.389 | 26.7 |
| fast | 0 | stock | 62.503 / 103.134 / 9.172 / 12.666 | 48.364 / 71.486 / 9.258 / 11.780 | 40.9 |
| fast | 0 | 49ee0bf | 89.422 / 114.488 / 5.038 / 7.278 | 71.986 / 82.841 / 5.077 / 6.821 | 27.2 |
| fast | 0 | b1a7b82 | 79.602 / 202.841 / 4.998 / 6.995 | 67.055 / 83.078 / 5.152 / 7.546 | 27.3 |

On release at zero frames the median CPU dropped 7.90 ms and first
PSS fell 0.3 MiB. The fast cold median dropped 9.82 ms but p95 rose
to 202.84 ms. At 33 frames the release first median barely moved and
p95 rose 27.70 ms, while warm p95 improved. All six primary warm
medians beat stock. None of the cold medians did.

## Repeat comparisons

Alternate provider order on 20 fresh pairs of the two Goose builds
per WAL length. Within each short run also alternate zero and one
frame. The stock executable supplies the seed and stock SQLite checks
each copy. First p95 is the second highest of 20 samples. Warm
percentiles use all 620 warm calls per cell. The `open` tag denotes
the new catalog build. These are independent samples from the three
provider run. The 33-frame repeats ran after both primary profiles.

Raw samples cover [release short](benchmarks/dd-reads/b1a7b82-short-release.dat),
[fast short](benchmarks/dd-reads/b1a7b82-short-fast.dat),
[release 33](benchmarks/dd-reads/b1a7b82-retained-release.dat)
and [fast 33](benchmarks/dd-reads/b1a7b82-retained-fast.dat).

| Profile | Frames | 49ee0bf first and warm ms | b1a7b82 first and warm ms | First wins vs control |
|---|---:|---|---|---:|
| release | 1 | 52.842 / 58.751 / 5.110 / 6.753 | 49.292 / 75.724 / 5.172 / 7.131 | 14 / 20 |
| release | 0 | 80.433 / 101.739 / 4.448 / 6.112 | 74.978 / 92.408 / 4.563 / 5.737 | 18 / 20 |
| release | 33 | 71.279 / 98.974 / 7.688 / 11.043 | 69.285 / 85.802 / 7.520 / 11.522 | 11 / 20 |
| fast | 1 | 59.895 / 80.871 / 5.713 / 8.027 | 59.677 / 70.242 / 5.695 / 7.877 | 10 / 20 |
| fast | 0 | 92.477 / 104.402 / 4.877 / 6.205 | 83.725 / 114.885 / 4.988 / 6.808 | 16 / 20 |
| fast | 33 | 82.513 / 105.074 / 8.149 / 12.130 | 75.645 / 87.706 / 8.220 / 11.740 | 13 / 20 |

Both zero-frame repeats reduced first medians. Release p95 improved,
while fast p95 rose 10.48 ms. The zero-frame warm medians increased
by about 0.11 ms in both profiles. At one frame the release primary
cold p95 improvement reversed in the repeat. The fast one-frame
repeat was close on both medians and its p95 improved. These results
do not establish short-WAL non-regression.

At 33 frames both cold medians and cold p95 improved in the repeat.
Release won only 11 of 20 cold pairs and its warm p95 edged higher.
The primary 126.93 ms release cold tail did not repeat.

## CPU on slow HTTP calls

Take elapsed / group CPU / run queue delay in ms on each individual
diagnostic request. Columns show medians for all 24 first requests
and the two requests at or above that provider's elapsed p95. CPU and
queue times may overlap across threads. This diagnostic cannot explain
an outlier in the separate primary wall run.

| Profile | Frames | Build | Call | All requests | Elapsed tail |
|---|---:|---|---|---|---|
| release | 1 | 49ee0bf | first | 54.79 / 51.12 / 0.01 | 65.03 / 60.71 / 2.04 |
| release | 1 | b1a7b82 | first | 50.71 / 47.08 / 0.01 | 67.44 / 63.05 / 0.12 |
| release | 0 | 49ee0bf | first | 87.14 / 66.29 / 0.05 | 117.22 / 85.67 / 5.02 |
| release | 0 | b1a7b82 | first | 79.09 / 58.39 / 0.02 | 93.77 / 62.21 / 0.75 |
| fast | 1 | 49ee0bf | first | 59.13 / 55.20 / 0.00 | 68.74 / 64.33 / 0.02 |
| fast | 1 | b1a7b82 | first | 57.51 / 53.90 / 0.00 | 77.49 / 69.23 / 0.25 |
| fast | 0 | 49ee0bf | first | 89.34 / 71.99 / 0.01 | 104.42 / 84.70 / 0.02 |
| fast | 0 | b1a7b82 | first | 85.78 / 67.05 / 0.02 | 164.66 / 79.81 / 0.09 |

At zero frames the slowest release candidate first request in the
diagnostic took 99.92 ms with 61.91 ms CPU, 0.03 ms of queue delay
and no major faults. At one frame the slowest took 73.27 ms with
68.44 ms CPU, 0.21 ms delay and no major faults. Group counters do
not assign the remaining elapsed time to a syscall. The storage
probe below measures sync and file creation on its own calls.

Fast primary trial 5 at zero frames took 202.84 ms. In a different
process, fast diagnostic trial 12 took 206.54 ms with 70.20 ms CPU,
0.02 ms run queue delay and no major faults. This leaves substantial
elapsed time outside CPU execution. Attributing the stall to a specific
sync would need a syscall trace on that same request.

## What happens when stock closes the last connection

Start with a disposable, checkpointed fixture at floor 34 and no WAL
or SHM sidecars. All 32 populated shards exceed 128 pages. The
[probe](tests/dd_open_stages.py) instruments staged sources and checks
the first list and all 31 subsequent calls. It requires 426 complete
statement windows on the first request and 42 on each warm request.
The clocks are absent from the ordinary server.

1. [Prepare the catalog](sqlite/live_bootstrap.goose). Enter the state
   directory and sync its parent. Open the database and probe for the
   WAL. Take the exclusive database lock, check identities, inspect
   sidecars and admit the current base. Create the missing WAL
   exclusively. Sync the WAL and containing directory before close.
2. [Attach](sqlite/sql_owner.goose). Try an existing owner under
   database SHARED. On missing SHM unwind and [recover as first
   owner](sqlite/live_recover.goose) with fresh descriptor, journal
   and lock checks. Create SHM, take exclusive DMS and recovery locks,
   read and validate the current base again, grow and map SHM, rebuild
   and verify the index and downgrade DMS.
3. Execute independent statements under fresh reader marks, including
   three MAX operations on each shard. No statement borrows another
   statement's WAL validation. Schema hits still require current
   geometry and byte equality with the full saved leaf.

Both builds must perform the same operations within preparation and
attachment. The counters below are per shard. The harness checks every
request against these counts multiplied by 32.

| Stage | Open attempts excluding creates | Creates | Descriptor stats | Lock operations | Page reads | SHM growth writes | Syncs | Closes | Shared operations |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Preparation | 9 | 1 | 9 | 2 | 3 | 0 | 3 | 5 | 0 |
| Attachment | 6 | 1 | 14 | 12 | 3 | 8 | 0 | 1 | 97 |

Lock operations include probes, acquisition, downgrade and release.
Shared operations include loads and publication, as well as mapping.
The initial preopened directory, slot work and statement locks lie
outside these two measured stages.

## What changed

The [initial comparison](benchmarks/dd-reads/ea83a6c-startup.dat)
measured 19.83 ms in 96 syncs at the median on `ea83a6c`. Slot
selection and setup cost 1.49 ms. Private buffer initialization in
both admission windows cost 0.27 ms. The two catalog checks per shard
spent 4.70 ms, including 2.80 ms constructing and opening temporary
reference databases. The reader also repeated that construction on
a schema miss during statement execution.

The [new reader](sqlite/leaf.goose) walks the current sqlite_schema
leaf and compares every rowid and payload to the [writer's record
encoder](sqlite/create.goose) and [shared root definitions](sqlite/dd.goose).
It avoids creating a 49,152-byte database and parsing a second cursor
for each check. It does not cache validation across opens. The genuine
creation path still builds every root. No sync, external lock, metadata
check, revision scan or on-disk structure changed. Ordinary DD uses
the full WAL directory. The [compact lookup](MAPPED_LOOKUP.md) remains
available in the explicit differential and historical builds.

## Reading the startup probe

The [final probe](benchmarks/dd-reads/b1a7b82-startup.dat) alternates
20 fresh pairs on identical stock copies. Group each build by total
preparation plus attachment. Lower means the ten quickest opens and
slow means the four slowest. Each value is the median time per shard
in microseconds across the group's requests. Host operations are
nested in the call stages. Schema includes a page read. Publication
includes SHM growth, mapping, verification and downgrade. Scratch
measures initializing both the clean page buffer and the private index.
The components overlap and cannot all be added.

| Build | Group | Both stages | Prepare | Attach | Sync | Create | Open | Stat | Lock | Scratch | Schema | Publish |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 49ee0bf | lower | 1334.8 | 904.1 | 437.6 | 599.1 | 116.9 | 59.8 | 100.2 | 8.3 | 8.2 | 147.8 | 194.8 |
| 49ee0bf | all | 1577.6 | 999.7 | 554.9 | 658.5 | 392.7 | 60.8 | 101.3 | 8.5 | 8.7 | 149.5 | 195.4 |
| 49ee0bf | slow | 2047.9 | 1235.8 | 734.0 | 718.5 | 417.9 | 81.9 | 111.6 | 9.6 | 38.5 | 201.4 | 267.2 |
| b1a7b82 | lower | 1198.2 | 811.2 | 384.9 | 599.1 | 109.6 | 58.7 | 100.4 | 8.0 | 8.1 | 52.8 | 195.2 |
| b1a7b82 | all | 1473.7 | 970.8 | 505.1 | 624.2 | 389.0 | 59.1 | 99.8 | 8.2 | 8.2 | 52.4 | 195.2 |
| b1a7b82 | slow | 2105.2 | 1371.0 | 720.9 | 723.2 | 624.1 | 101.5 | 118.5 | 10.8 | 20.5 | 73.8 | 233.2 |

Across the full request the median preparation and attachment cost
fell from 50.48 to 47.16 ms. Schema checks during those stages fell
from 4.79 to 1.68 ms. Including statement validation, total schema
work on the same calls fell from 9.29 to 4.71 ms. Median buffer
initialization stayed below 0.3 ms and the 96 syncs still took
19.97 ms. The candidate's slow group spent 19.97 ms creating
sidecars versus 3.51 ms in its lower group. Sync took 23.14 versus
19.17 ms. The slow group's overall open time was slightly worse than
the corresponding control group (67.37 vs 65.53 ms). These are
separate storage-probe runs, so they cannot explain any individual
HTTP outlier. Neither version retains evidence after unlock.

The initial baseline probe and final probe have different filesystem
timings. Only compare providers within each run. The pre-lookup
control predates the separate cache capacity change. The HTTP
comparison includes that intervening work, while these stage timers
isolate the schema savings.

## Next test

Cold median remains above stock at all three WAL lengths. A fresh
zero-frame database pays for both sidecars and the full first-owner
protocol. The next diagnostic should pair slow HTTP opens with their
own file creation and sync durations, without changing the timed
primary server. Separate the parent, WAL and containing-directory
syncs and retain the same call counts. At one and 33 frames, isolate
the remaining MAX walk on the same requests. Do not reuse evidence
after release or combine independently visible statements. A stock
writer may commit between them.

## Reproduction and scope

Start with a full private clone and the [ordinary server prerequisites](SPEC.md#ordinary-native-dd-gate).
Use the stock server with SHA-256
`38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179`.
The [comparison script](scripts/dd-ordinary.sh) pins Linux
`1d0d203`, codecs `eda743b` and HTTPS `5e8e856`. The staged DD source
is `ca6dff2`. All runs use the ordinary DD entry point without a
retained shard unit. The historical baseline and the new server ran
the native conformance checks. For this recording the comparison
reused their exact binaries after verifying each SHA-256 and waiting
for all workflows to finish. Clean workflows used separate archives
of the tested SQLite commit.

```bash
set -euo pipefail
./scripts/check.sh fast
./scripts/check.sh release
for mode in startup catalog; do
    DD_LIST_PHASES="$mode" ./scripts/dd-read-phases.sh "$linux" "$stock_dd" > "$mode.log"
    grep -E '^(build trial|[0-9a-f]{40} )' "$mode.log" > "$mode.dat"
    /usr/bin/python3 -B tests/dd_open_stages.py "$mode.dat"
done
for p in release fast; do
    DD_MATCHED_READS=catalog ./scripts/dd-ordinary.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "$p.log"
    grep '^BOOT ' "$p.log" > "run-$p.dat"
    grep '^SHORT ' "$p.log" > "short-$p.dat"
    grep '^RETAINED ' "$p.log" > "retained-$p.dat"
    /usr/bin/python3 -B tests/dd_short_wal.py "retained-$p.dat"
    /usr/bin/python3 -B tests/dd_short_wal.py "short-$p.dat"
done
/usr/bin/python3 -B tests/dd_boot_report.py run-{release,fast}.dat
```

[Gate coverage](SPEC.md#direct-shard-catalog-comparison) includes
stock-created DDL and 22 separate mutations of the eleven rowids and
payloads. A supported assertion trigger passes. An unrelated trigger
and stock-valid ALTER fail closed. Stock integrity and reopen checks
pass. The earlier cache expansion had made the shared extent validator
accept a 65th frame by default. [28374ad](https://github.com/mewhhaha/goose-sqlite/commit/28374ad303ac4ee97345d4286fecb9280f2bc315)
requires explicit cache selection for its larger budget. Tests now
check 64, 65, 160 and 161 frames, including byte-short buffers.

Both clean direct goosew to wtime-aot x64 workflows passed 414 tests
in 36 suites each at `b1a7b82`, using stock SQLite 3.46.1 as oracle.
The [inventory](READINESS.md) still recognizes all 62 pinned runtime SQL
shapes. The registered memory64 servers bind 22 imports and pass
ordinary rollback, external stock commit, pinned-reader and two-reset
freshness cases in both profiles. This does not certify general SQL
or unmodified standalone linkage. The separate Memory projection
remains bounded. A 540,000-byte projection returned 500 for Goose
and 200 for stock. The replacement gate still exits 2. Production
supervision, physical durability and general recovery remain open.
These are local runs only. Hosted Actions billing remains blocked.
