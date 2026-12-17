# Cold DD lists and reader ownership

See the [follow-up measurements](SHARD_IDENTITY.md) for the consolidated checks.

**Keep ordinary DD on 7951dc8 with list scope off.** The staged shard
unit removed 320 redundant WAL scans. Median first response still rose
from 73.31 to 81.04 ms in release with 33 frames. Stock took 41.25 ms.
The path checks required by the longer reader lifetime consumed the
saving. This experiment changes no DD defaults.

## What stock permits

DD ca6dff2 drains and finishes each SQL statement independently.
A stock writer committed between the floor and the first MAX in our
fixture. The observer saw **33, 79, 81, 82**. A transaction already open
on another stock connection still saw **33, 3, 4, 5**. DD takes the
maximum. Wrapping all queries in BEGIN would lose that distinction.

The [opt-in call site](scripts/dd_shard_unit.py) brackets the seven
schema/seed calls and four revision queries only on existing large
shards. It runs synchronously before publishing the handle and floor.
Every statement checks the current publication. A change discards
the evidence and requires a new pin and checksum scan. A proof never
crosses a release. All 96 MAX scans still run. DD's existing public
list, guest, cursor and result projection remain unchanged.

The [stock and direct tests](tests/dd_bootstrap.py) reproduce that
interleaving, an older reader, writer rollback, PASSIVE, TRUNCATE,
reset, stale same-size generations, truncation, damaged old frames,
wrong tokens, cancellation, premature close and an unlock error.
A retained reader **can delay TRUNCATE** between completed statements.
The caller also rejects a partial revision sequence that stock DD
can treat as best effort. These differences require an explicit
decision before integration. See [visibility and limits](SPEC.md#first-shard-open-visibility).

## Measurements

In each time column the four values are **first p50 / first p95 /
warm p50 / warm p95** in ms. There are six fresh server processes per
provider and WAL length, then 31 warm requests per process. First p95
is the maximum of just six observations. Warm percentiles pool 186
requests. CPU and memory are from a separate run in the same six
provider permutations. PSS is the median process-group footprint after
the first response in MiB.

| Build | WAL frames | Provider | HTTP wall | Group CPU | PSS |
|---|---:|---|---|---|---:|
| release | 33 | stock | 41.247 / 63.364 / 9.273 / 12.660 | 44.341 / 94.949 / 9.123 / 12.845 | 40.4 |
| release | 33 | baseline | 73.312 / 129.705 / 7.380 / 9.456 | 69.713 / 73.747 / 7.465 / 9.160 | 31.1 |
| release | 33 | unit | 81.043 / 86.507 / 7.470 / 9.798 | 77.334 / 87.643 / 7.566 / 9.548 | 31.2 |
| release | 1 | stock | 52.007 / 61.802 / 9.193 / 10.674 | 42.351 / 71.487 / 9.298 / 12.271 | 40.5 |
| release | 1 | baseline | 59.360 / 88.452 / 5.251 / 6.158 | 54.121 / 69.648 / 5.522 / 7.884 | 31.1 |
| release | 1 | unit | 73.679 / 119.691 / 5.430 / 6.673 | 79.294 / 133.438 / 5.602 / 8.142 | 31.2 |
| release | 0 | stock | 59.223 / 93.990 / 9.203 / 11.386 | 50.256 / 91.463 / 9.102 / 11.332 | 40.9 |
| release | 0 | baseline | 88.172 / 135.952 / 4.619 / 6.492 | 66.732 / 86.109 / 4.551 / 5.538 | 31.8 |
| release | 0 | unit | 85.567 / 134.465 / 4.666 / 6.012 | 66.682 / 89.914 / 4.662 / 6.097 | 31.7 |
| fast | 33 | stock | 41.185 / 66.677 / 8.896 / 11.444 | 40.654 / 66.776 / 8.822 / 12.589 | 40.4 |
| fast | 33 | baseline | 83.453 / 91.660 / 7.937 / 9.935 | 76.207 / 129.062 / 8.137 / 11.819 | 29.7 |
| fast | 33 | unit | 84.283 / 139.094 / 7.616 / 11.400 | 82.695 / 96.954 / 7.749 / 10.889 | 29.6 |
| fast | 1 | stock | 36.558 / 60.453 / 8.929 / 13.363 | 51.437 / 109.048 / 9.838 / 12.699 | 40.5 |
| fast | 1 | baseline | 61.503 / 66.075 / 5.642 / 9.344 | 62.177 / 68.368 / 5.950 / 8.284 | 29.7 |
| fast | 1 | unit | 79.964 / 82.296 / 5.698 / 8.818 | 83.209 / 90.099 / 5.927 / 8.244 | 29.7 |
| fast | 0 | stock | 57.984 / 105.640 / 9.166 / 11.931 | 48.624 / 78.201 / 9.319 / 13.155 | 40.9 |
| fast | 0 | baseline | 97.697 / 108.479 / 4.940 / 6.325 | 74.281 / 76.487 / 5.082 / 6.974 | 30.4 |
| fast | 0 | unit | 91.074 / 107.146 / 4.983 / 7.932 | 72.694 / 78.801 / 5.126 / 6.775 | 30.3 |

The [release](benchmarks/dd-reads/72a0683-release.dat) and
[fast](benchmarks/dd-reads/72a0683-fast.dat) logs retain every sample.
An earlier [fast series](benchmarks/dd-reads/72a0683-overlap-fast.dat)
overlapped a separate profiling build at startup. We retained it for
audit and repeated the entire fast comparison in isolation. CPU is
the change in schedstat runtime across stable threads in the process
group. The diagnostic rejects task churn. Memory records sum RSS,
PSS and private clean plus dirty KiB at health, first and last.
RSS counts shared pages repeatedly across 14 Goose processes versus
one stock process. These are snapshots, not peak allocation measurements.

All providers use a fresh copy of the same 100,000-key stock seed with
ten live values after k090000. Zero frames means a completed TRUNCATE
with all stock handles closed. At one or 33 frames a stock reader holds
the first revision on each shard. Every case ends at floor 34. Each
server passes health before timing. The OS cache is available. There
is no pre-open or preparatory list. Between the first request and the
31 timed alternations the same second route runs once on every server.
The harness checks HTTP results and stock integrity on disposable data.

## Where the time went

The [direct storage timers](benchmarks/dd-reads/72a0683-storage.dat)
cover four alternating release pairs on 33 frames with no guest or HTTP.
Each row below is the median of per-process totals in ms. Nested clocks
overlap. Do not sum the columns.

| Provider | All storage | Opening 32 handles including slot setup | Shard prefix scans | MAX | Extra path checks | Restore including evidence |
|---|---:|---:|---:|---:|---:|---:|
| baseline | 75.94 | 13.62 | 21.80 | 15.82 | 0.00 | 0.00 |
| unit | 76.78 | 13.62 | 4.19 | 15.47 | 18.06 | 6.43 |

The independent one-shard syscall trace counted 77 shared-memory
lock calls ordinarily and 46 in the unit at one and 33 frames. The
mark acquisitions and full scans fell from 12 to 2 per shard. The
separate journal pragma still runs. The 42 list statements take
independent pins. At zero frames both made 52 lock calls and took
12 marks. Above the 256-frame proof budget, the 257-frame fixture
still made all 12 scans.

For the first 33-frame HTTP request, both Goose builds read 3,145,728
base bytes by pread. Ordinary WAL preads plus mapped lengths were
2,226,992 + 55,836,672 bytes. Staged WAL traffic was 793,904 +
13,893,632 bytes. Stock read 21,769,344 base and 131,072 WAL bytes by
pread. These logical ranges exclude base mappings and device cache
effects. The extra verified seed read costs one page per shard.
Four warm requests used exactly the same Goose ranges in both builds.

The unit rechecks journal absence and the database, WAL and SHM names
320 times. This cost 18.06 ms against 17.62 ms saved in prefix scans
alone. Restoring the directory and checking its evidence cost another
6.43 ms. A [scratch diagnostic](benchmarks/dd-reads/72a0683-scratch.dat)
combined regular-file and identity checks into one raw fstat per
descriptor and used guarded header copies only under WRITE and CKPT.
Path time fell to 13.67 ms. The variant won two of four direct pairs.
It was discarded without server or fault qualification. There is no
new production path or host import.

## Reproduce

Use the [pinned native prerequisites](LINUX_ABI.md#retained-list-first-response-and-tail),
goosew v2026.6-2 direct memory64, wtime-aot v0.14.0 x64, stock SQLite
3.46.1, and the stock DD binary whose SHA-256 starts with 38ab9ebc.
Each raw file records all three exact executable hashes. The control
is 7951dc83b8bf7b4ebf55a0f2392c7f5987250f7f. The staged build is
72a06836c68ebdfa9e72e37510ee2e126e6e0c62. The comparison restores the
unmodified Linux runner before building the ordinary control.

```bash
./scripts/check.sh fast
./scripts/check.sh release
DD_LIST_PHASES=bootstrap scripts/dd-read-phases.sh "$linux" "$stock_dd" > phases.log
for p in release fast; do
    DD_MATCHED_READS=bootstrap scripts/dd-ordinary.sh "$p" "$linux" "$codecs" "$https" "$stock_dd" > "$p.log"
    grep '^BOOT ' "$p.log" > "run-$p.dat"
done
/usr/bin/python3 -B tests/dd_boot_report.py run-{release,fast}.dat
```

In the storage file, SHARD rows contain revision, trial, shard,
statement pins, full scans, MAX count and six nanosecond totals for
prefix scan, MAX, names, restore, same-pin evidence and confirmation.
Other rows follow the file header. BOOT rows use frames, trial and
provider after the row type. Wall times are in ns. CPU rows add request
index, wall, runtime, runqueue ns, minor and major faults, stable,
added and lost tasks. Memory rows add sampling point, process count
and the three footprints. I/O rows give base pread, WAL pread and WAL
mapping count/byte pairs for the first request and four warm requests.

Both clean direct workflows passed 403 tests in 36 suites. Both
registered builds passed the composed checks including restart, mixed
stock writes, scope cancellation and two WAL resets. The 62-shape
inventory and 22 bindings are bounded coverage. The existing 540,000-byte
snapshot refusal remains visible. The replacement command still exits 2.
Supervised production scheduling, general recovery and physical device
durability remain separate gates.
