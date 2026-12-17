# Matched DD read costs

The [consolidated metadata trial](SHARD_IDENTITY.md) compares four
servers and splits descriptor checks into open, fstat and close.
The initial reader unit still requires a staged DD call site.

See the [first-shard follow-up](SHARD_OPEN.md) for the 7951dc8
control, stock and staged read unit across checkpointed, one-frame
and 33-frame WALs. It includes fresh-process response time, group CPU,
memory and per-shard validation counts. Ordinary policy is unchanged.

## Retained list follow-up

Use the [ordinary gate requirements](SPEC.md#ordinary-native-dd-gate)
and [exact provider pins](LINUX_ABI.md#retained-list-first-response-and-tail).
The baseline is 61de324. The final SQLite provider is 7951dc8, including
all six deploy-token storage operations. It loans each live statement
one bounded result block. Opening 32 shards no longer allocates 32 ×
3,075 field descriptors. A single outstanding statement uses one block.
A distinct statement ticket owns each block until finish or close.
The plan fixes its projected column count once at prepare. Each column
access still validates its owner, state, range and any byte lengths.
The pager bulk-initializes revision scan buffers, decodes two-byte
varints directly and avoids copying field metadata during MAX.
Short WALs and pread fallback use the same word checksum as mapped
reads. Each fresh mark still verifies every frame. The pager retains
the same lock, checkpoint and durability requirements.

### Final ordinary list

Both profiles beat stock on pooled warm p50 and p95. **First response
is still slower overall**. In release, the revised owner beat the earlier
Goose build on all four first responses, but that earlier build won the
warm medians. We kept 7951dc8 for the cold result, the restored snapshot
performance, and the six additional deploy-token statements. The trials
do not support a general tail guarantee.

In this table each cell is **first / warm p50 / warm p95** in ms. The
same 100,000-key fixture, 32 pinned 33-frame WALs, k090000 cursor,
ten live values and ordinary policy apply throughout. Raw trial IDs
are zero-based. See [release](benchmarks/dd-reads/7951dc8-release.txt)
and [fast](benchmarks/dd-reads/7951dc8-fast.txt) for all requests.

| Profile and trial | Stock DD | Earlier 61de324 | Revised 7951dc8 |
|---|---:|---:|---:|
| release 1 | 43.953 / 10.149 / 15.439 | 72.748 / 7.094 / 8.264 | 71.608 / 7.327 / 7.939 |
| release 2 | 39.375 / 8.913 / 9.521 | 74.820 / 7.145 / 9.673 | 73.835 / 7.561 / 12.824 |
| release 3 | 36.276 / 8.661 / 9.803 | 204.954 / 6.814 / 7.999 | 77.407 / 7.202 / 7.692 |
| release 4 | 76.272 / 8.670 / 9.428 | 100.820 / 7.000 / 8.506 | 75.945 / 7.341 / 8.242 |
| fast 1 | 39.485 / 8.903 / 10.539 | 83.483 / 7.236 / 16.162 | 78.590 / 7.488 / 8.500 |
| fast 2 | 35.468 / 9.036 / 11.464 | 82.630 / 8.179 / 24.942 | 89.388 / 7.441 / 8.301 |
| fast 3 | 35.683 / 8.422 / 8.853 | 90.355 / 8.931 / 12.210 | 86.838 / 8.109 / 8.878 |
| fast 4 | 66.516 / 8.842 / 9.967 | 81.213 / 7.140 / 7.946 | 76.411 / 7.778 / 8.951 |

Pooled warm p50 / p95 across 124 requests per provider, in ms.

| Profile | Stock DD | Earlier 61de324 | Revised 7951dc8 |
|---|---:|---:|---:|
| Release | 8.852 / 11.314 | 7.005 / 8.511 | 7.348 / 10.492 |
| Fast | 8.689 / 10.539 | 7.471 / 13.554 | 7.675 / 8.835 |

The [release controls](README.md#dd-read-measurements) include the
checkpointed list. Its warm p95 rose to 9.229 ms from 5.301 at 61de324,
close to stock's 9.282. In fast, one frame took 5.602 / 8.216 ms and
zero frames took 5.006 / 6.654 versus stock's 8.886 / 9.525 and
9.051 / 9.838. The 33-frame fast Scriptw point measured 1.117 / 1.366
and default snapshot 13.394 / 18.986 against 6.885 / 19.392 and
4.555 / 7.205 on stock. Runtime differences apply to the cross-server
comparison. Linux owns guest construction profiling.

### Evidence and limits

The [release CPU diagnostic](benchmarks/dd-reads/7951dc8-profile.dat)
ran every provider order twice. Median first HTTP / server CPU in ms
was 82.825 / 79.175 before, 75.206 / 71.282 after, and 41.984 / 41.582
for stock. Median minor faults fell from 3,907.5 to 3,095 per first call.
The revised provider had a median of zero measured runqueue delay at
first use. The remaining difference is largely server CPU time.

Across 372 warm diagnostic calls per provider the revised p50 / p95
was 7.805 / 11.690 versus 7.808 / 10.209 before and 9.385 / 11.870
on stock. The 19 slowest revised calls had median wall / summed CPU
of 13.775 / 13.409 ms versus 13.162 / 12.579 for stock. The slowest
revised request took 58.097 ms with 51.722 ms summed CPU and 7.504 ms
aggregate runqueue delay. Scheduling alone cannot explain the common
slow case. There were no endpoint task changes. These are separate
runs and cannot identify the cause of individual historical spikes.

In the [storage-only release probe](benchmarks/dd-reads/7951dc8-storage.dat)
the largest remaining first-call costs were the repeated WAL prefix
scans and DD's MAX queries. They accounted for about 40 ms across the
32 shards. Keeping validation scoped to the current mark prevents
amortizing that work across independently opened statements.

| First list component, median ms | 61de324 | 7951dc8 |
|---|---:|---:|
| Total storage and JSON | 90.412 | 76.503 |
| Connection slots | 9.855 | 6.758 |
| Other open work | 11.455 | 8.793 |
| WAL validation and prefix setup | 26.115 | 24.223 |
| Catalog | 6.481 | 5.953 |
| Revision maxima | 19.912 | 16.110 |
| Other rows | 2.498 | 2.452 |
| Other window work | 6.580 | 6.147 |
| Remaining DD work | 6.838 | 6.968 |

Warm storage p50 / p95 was 6.195 / 9.468 ms versus 6.499 / 11.058
before. The revised prefix median increased from 2.377 ms across
all warm calls to 5.067 in the slowest seven. Row work increased from
1.678 to 2.271. Prefix processing is the largest measured contributor
to this storage tail. This probe includes data transfer, checksum,
private index construction and extent checks in that timer. It does
not isolate those costs or measure guest execution.

An additional [control probe](benchmarks/dd-reads/7951dc8-phases.tsv)
checked the complete 212,025-byte snapshot and 174-byte point output.
At 33 frames, the median snapshot time fell from 4.100 to 3.336 ms.
Its query time outside the window fell from 1.372 to 0.696 ms. The
point took 0.126 ms versus 0.125 before. The ordinary list median in
this shorter, 31-sample warm probe was 6.728 versus 5.909 ms before.
That reversal and the HTTP trial differences are why we do not claim
a repeatable warm improvement over the prior Goose provider.

The first ordinary list on both Goose builds validates 426 complete
prefixes. At 33 frames this covers 57,932,592 bytes plus 32 floor-page
reads. Independent traces show 2,226,992 WAL pread bytes and 55,836,672
mapped WAL bytes. The 42 prefixes per subsequent warm call account for
5,711,664 bytes, in addition to 917,504 base pread bytes. Stock showed
131,072 WAL pread bytes and 21,769,344 base pread bytes on first use
and zero of either in the traced warm calls. The counters cover the
shard files and are logical transfers. Base revision mappings are
outside those pread totals. A shorter path cannot assume that a floor
or an unchanged file size certifies a subsequent mark.

Both clean local runs used goosew v2026.6-2 direct memory64 and
wtime-aot v0.14.0 x64 for DD, plus SQLite 3.46.1 as the independent
oracle. Each passed 394 tests in 35 suites and recognized 62 pinned
literal shapes. Each ordinary four-provider server passed stock reopen,
integrity, cancellation, deployment and reset freshness checks. Raw logs
pin the exact benchmark ELF hashes. The 61de324 binaries match their
previously published digests. Hosted Actions remain billing-blocked.
The replacement command exits 2. A fixture pass does not establish
production supervision, general WAL reset or device durability.

### Intermediate projection experiment

We kept the [release](benchmarks/dd-reads/fb86ea6-release.txt) and
[fast](benchmarks/dd-reads/fb86ea6-fast.txt) runs at fb86ea6. This
version grew a global field array per materialized column. Release list
p50 / p95 was 7.274 / 11.282 ms versus 8.869 / 10.852 for stock.
First responses included 208.432 ms. One trial included two warm
requests above 70 ms. Neither was dropped. The separate
[task diagnostic](benchmarks/dd-reads/fb86ea6-profile.dat) found
median first server CPU of 69.361 ms versus 78.442 before and 44.806
on stock. Its [storage probe](benchmarks/dd-reads/fb86ea6-storage.dat)
found a 4.433 ms first slot allocation cost versus 5.979 before.

The [control probe](benchmarks/dd-reads/fb86ea6-phases.tsv) also
measured a regression in the 212,025-byte Memory snapshot. With 33
frames, the median bound query work outside the window rose from
1.313 to 2.210 ms. Direct storage time rose from 3.982 to 5.152 ms.
Reverting only to fixed arrays in a statement pool left a 2.343 ms
outside-window cost in a development probe. The column ABI was
recomputing the projected width for every type, size and copy call.
Keeping it on the statement reduced that cost to 0.689 ms in the next
probe. The pool avoids per-field growth while keeping the cold allocation
benefit. These development probes motivated the final paired rerun.
For the intermediate version use `DD_MATCHED_READS=arena`,
`DD_LIST_PHASES=arena` and `DD_LIST_PHASES=arena-controls`.

### Reproduction

Run sequentially on a quiet machine. A first request follows the same
health check on every fresh process. It includes lazy shard opens.
This is a first application request with the OS page cache available.
Each provider gets a new copy of the same stock-generated data. Readers
hold the same early revision while writers publish the same visible floor.
WAL salts may differ. The ordinary and scoped lists are separate series.
Stock responses, contents, integrity and per-request I/O have independent
checks. The scheduler and storage diagnostics run separately from the
uninstrumented HTTP comparison.

```bash
DD_MATCHED_READS=tail scripts/dd-ordinary.sh release "$linux" "$codecs" "$https" "$stock_dd" > release.log
DD_MATCHED_READS=tail scripts/dd-ordinary.sh fast "$linux" "$codecs" "$https" "$stock_dd" > fast.log
DD_LIST_PHASES=1 scripts/dd-read-phases.sh "$linux" "$stock_dd" > storage.log
DD_LIST_PHASES=controls scripts/dd-read-phases.sh "$linux" "$stock_dd" > controls.log
/usr/bin/python3 -B tests/dd_read_report.py release.log fast.log
grep -E '^(Profile binary|provider trial index|((stock|baseline|candidate) [0-9]+ [0-9]+ ))' release.log > tasks.log
/usr/bin/python3 -B tests/dd_list_report.py release.log tasks.log storage.log
```

The [task diagnostic](tests/dd_list_tasks.py) reads Linux schedstat and
fault counters for the disposable process group immediately outside each
HTTP interval. The report requires 12 fresh processes per provider (each order twice),
all tasks stable at interval endpoints, matched executable hashes and all
32 samples per trial. CPU and runqueue deltas sum across tasks and can
overlap. A thread still running at sample time may have pending accounting.
The warm tail comprises observations at or above nearest-rank p95.
Its component medians describe those slow requests, not the p95 itself.

The [storage probe](tests/dd_list_phases.py) starts with unopened shards
in a separate direct release executable. It times DD's actual list through
JSON assembly without HTTP or JS. It checks 170 DD query calls and 426
prefix scans on first use, then 42 of each, and enforces byte-identical
payloads and the expected live values. Times in the raw diagnostics are
nanoseconds. The first-call slots and remaining open times exclude later
statement work. The window timer splits full prefix validation, catalog
checks, MAX scans, remaining row operations and residual guard work.
The final residual includes DD calls outside the window. Each sample
sums to its elapsed time. Independent medians need not add. Do not
subtract these measurements from the HTTP trials.

## Earlier ordinary late list at 61de324

Release 61de324 won the warm median against both stock DD and the
previous Goose build in all four paired 33-frame trials. Its pooled p95
was 16.256 ms versus stock’s 13.715 ms. Stock was faster on every first
response. These loopback measurements do not establish a production
latency bound. The [README](README.md#dd-read-measurements) includes
the one-frame, checkpointed and Memory comparisons.

Each entry is **first / warm p50 / warm p95** in ms. All rows use the
same 100,000 keys, `k090000` cursor, ten live values and unmodified
ordinary request policy. Each of 32 WALs has 33 committed frames.

| Release trial | Stock DD | Before 26f7194 | After 61de324 |
|---|---:|---:|---:|
| 1 | 42.176 / 10.554 / 15.852 | 131.443 / 12.465 / 14.659 | 81.053 / 8.791 / 41.993 |
| 2 | 49.602 / 9.994 / 12.254 | 127.295 / 12.966 / 17.594 | 83.016 / 8.021 / 13.402 |
| 3 | 69.092 / 8.970 / 9.579 | 123.378 / 12.420 / 14.491 | 84.646 / 7.865 / 9.544 |
| 4 | 80.261 / 11.283 / 13.505 | 141.445 / 14.386 / 20.240 | 133.029 / 10.350 / 16.256 |

The fast profile also won all four warm medians. Its p95 was below
stock in each trial. Across its 124 ordinary warm requests per provider,
fast measured 8.816 / 10.920 ms at p50 / p95, versus stock’s
9.694 / 14.226 and the previous build’s 15.584 / 22.244. Fast first
responses took 87.533–105.827 ms versus 42.445–67.617 on stock. The default JS snapshot remained slower than stock
in both profiles. Linux owns the host and guest timing split in the
[handoff](LINUX_ABI.md#memory64-mapped-checksum-handoff).
The original stock guest runtime differs. Do not attribute the full
cross-server gap to SQLite.

### What changed

A separate release probe timed the ordinary 33-frame DD storage call
without HTTP or JS execution. The previous prefix median was 6.10 ms.
A word-load prototype measured 2.83 ms over 31 samples, motivating
[5919390](https://github.com/mewhhaha/goose-sqlite/commit/59193900a663ee2f61410c07d7853e53c7c335c9).
That intermediate build beat stock in only one of four release list
medians, so the [first series](benchmarks/dd-reads/5919390-release.txt)
is retained separately. The probe included no cross-mark validation
reuse. Its timings cannot be subtracted from the HTTP samples.

[61de324](https://github.com/mewhhaha/goose-sqlite/commit/61de324ca4b111727ff335e993e2d7828b74c340)
copies both 48-byte WAL-index headers in order under shared WRITE and
CKPT guards. It keeps the barrier, equality, geometry, checksum, reader
mark and backfill tests. Racing header reads keep the scalar acquire
path. Each fresh pin still validates every committed frame. Mapped
batches borrow the 64 KiB clean-page cache before any tags are valid.
The serial decoder handles short codes directly and the statement
owner clears only addressable bindings. The same list reads 224 base
pages, makes 126 WAL preads, and maps 42 ranges that do not overlap preads
within their respective statement scans. All 5,711,664 WAL bytes
are validated every ordinary request.

### Reproduce the 61de324 pair

Use the [ordinary gate prerequisites](SPEC.md#ordinary-native-dd-gate)
and full private histories for the pinned providers. Run from current
main. The optional paired mode selects the two measured revisions.
Omit the variable for ordinary conformance at HEAD.

```bash
DD_MATCHED_READS=1 ./scripts/dd-ordinary.sh release "$linux" "$codecs" "$https" "$stock_dd" > release.log
DD_MATCHED_READS=1 ./scripts/dd-ordinary.sh fast "$linux" "$codecs" "$https" "$stock_dd" > fast.log
/usr/bin/python3 -B tests/dd_read_report.py release.log fast.log
/usr/bin/python3 -B tests/dd_read_report.py benchmarks/dd-reads/*.txt
```

[Raw logs](benchmarks/dd-reads) retain every sample, executable digest,
quantile and separate I/O trace. `SAMPLES_NS` records trial, mode, frames,
provider, policy, first response and 31 warm timings in order. Trial
numbers start at zero. `MATCH` is first, p50 and p95 in ms. The report
recomputes each quantile and checks the full trial matrix before pooling
warm samples by provider, fixture and policy. The four 33-frame list
trials supply 124 warm samples per provider and policy. Other series
have 62. No warm sample was trimmed. The provider order reverses between
adjacent trials. The two Goose providers each run an additional scoped
list independently of the ordinary list. None of its timings enter the
ordinary results.

The [driver](tests/dd_matched.py) uses Linux L80 with the provider pins
below. Measurements used the exact retained binaries from the ordinary
gate after conformance, checked against its SHA-256 output. The baseline
was built at 0b59d9e. The only differences through 26f7194 are README,
handoff and measurement files. The stock DD server makes the dataset.
Fresh copies per process preserve the DB contents. For one and 33 frames
a stock reader retains the first WAL version while the stock writer ends
at floor 34. For zero frames the writer sets floor 34, runs TRUNCATE,
closes before server launch, and retains no reader. Verify WAL length,
stock integrity, exact HTTP responses and the independent transfer counts.
The scoped and ordinary results must remain separate.

## Earlier comparison from 1ec79bb to 0b59d9e

The [Linux L80 comparison](https://github.com/mewhhaha/goose-linux/blob/e177d27417be170d6c86bb04757c4f31502a9fa3/README.md)
identified a late list and a default JS Memory snapshot as slow paths.
To measure this SQLite change, hold the DD guest, registered host, flags
and scope policy fixed. Compare [1ec79bb](https://github.com/mewhhaha/goose-sqlite/commit/1ec79bb56eccd326f0fd57bc6206bdc3ad8aeb26)
with [0b59d9e](https://github.com/mewhhaha/goose-sqlite/commit/0b59d9ec11bb390b5074ac09f254c8b7a99b222d).
Run the separate stock server alongside them. Its Scriptw guest runs
with `DD_SCRIPTW_NATIVE=0`. Cross-server differences include the runtime
and scheduler as well as database work.

### Reproduce

Use the [ordinary native gate](SPEC.md#ordinary-native-dd-gate) prerequisites
and full private provider histories. The working tree must contain the
measured SQLite commit and the local checkout must have both revisions.
The helper uses the pinned siblings from its script. It never updates
their checkouts. In a clean checkout at 0b59d9e run

```bash
DD_MATCHED_READS=1 ./scripts/dd-ordinary.sh release "$linux" "$codecs" "$https" "$stock_dd"
DD_MATCHED_READS=1 ./scripts/dd-ordinary.sh fast "$linux" "$codecs" "$https" "$stock_dd"
```

The [paired driver](tests/dd_matched.py) uses the Linux
[read_cost.py fixture](https://github.com/mewhhaha/goose-linux/blob/1d0d203a643abe5cec465d19d623fd67ed24c137/integration/read_cost.py).
It copies the same stock-generated dataset per run, pins stock readers,
checks HTTP status and content, checks both reader revisions, then runs
stock integrity_check. Each trial warms both routes and measures 31
requests without tracing. Trial two reverses execution order. Stock DD
runs once per trial per fixture. Only the registered list has a separate
opt-in scoped variant. Use the same scope on both SQLite revisions.

### Warm HTTP latency

Each cell gives **p50/p95 in milliseconds** for trial one and trial two.
The [raw table](DD_READS.tsv) also records first requests. The one-frame
control keeps a reader pinned. The 33-frame case has 32 additional stock
floor updates per shard. Neither measures a database without a WAL.
The runs used separate retained builds of the same pinned executables,
after compilation finished. Shared-host timing varies.

| Profile | Request | Frames | Baseline | Candidate | Stock DD |
|---|---|---:|---:|---:|---:|
| release | KV list | 1 | 11.11/13.06 · 10.97/12.04 | 6.33/7.54 · 6.04/7.53 | 8.68/9.36 · 8.97/9.71 |
| release | KV list | 33 | 23.47/48.82 · 23.37/37.02 | 12.03/13.20 · 12.72/30.72 | 8.81/13.29 · 9.60/14.70 |
| release | KV list scoped | 1 | 11.38/12.53 · 12.05/15.36 | 6.96/9.03 · 6.76/7.12 | — |
| release | KV list scoped | 33 | 20.20/23.89 · 23.04/25.14 | 12.13/32.74 · 12.43/15.31 | — |
| release | JS snapshot | 1 | 11.79/15.39 · 11.89/15.60 | 12.53/26.88 · 11.44/15.62 | 4.41/5.52 · 4.37/5.71 |
| release | JS snapshot | 33 | 13.08/15.68 · 12.95/29.82 | 12.61/14.46 · 10.76/14.41 | 4.20/6.02 · 4.06/4.72 |
| release | Scriptw point | 1 | 1.15/1.37 · 1.19/1.31 | 1.12/1.82 · 1.06/1.21 | 7.61/13.81 · 7.42/27.85 |
| release | Scriptw point | 33 | 1.59/2.22 · 1.56/1.72 | 1.35/2.60 · 1.37/1.70 | 7.83/14.10 · 8.66/14.72 |
| fast | KV list | 1 | 12.05/14.65 · 13.61/15.88 | 6.58/7.54 · 7.17/17.66 | 9.31/11.24 · 9.37/12.24 |
| fast | KV list | 33 | 24.42/25.63 · 26.06/29.20 | 14.47/40.86 · 14.76/20.48 | 8.94/11.01 · 8.71/9.11 |
| fast | KV list scoped | 1 | 12.83/15.49 · 12.83/14.54 | 8.00/21.46 · 7.69/8.73 | — |
| fast | KV list scoped | 33 | 23.17/24.69 · 25.53/61.20 | 16.46/46.42 · 15.28/22.63 | — |
| fast | JS snapshot | 1 | 17.71/36.78 · 16.91/25.14 | 17.86/28.42 · 12.98/18.76 | 5.22/8.46 · 4.28/5.70 |
| fast | JS snapshot | 33 | 17.74/28.41 · 14.17/19.79 | 14.28/18.03 · 12.74/18.76 | 4.08/4.86 · 4.49/15.54 |
| fast | Scriptw point | 1 | 1.34/1.88 · 1.21/1.48 | 1.26/1.72 · 1.26/1.62 | 7.59/9.98 · 7.20/13.71 |
| fast | Scriptw point | 33 | 1.50/2.17 · 1.56/2.07 | 1.26/1.58 · 1.37/1.72 | 7.72/11.41 · 7.34/7.82 |

### Remaining costs

In release, ordinary list medians improved in both trials at both WAL
lengths. With 33 frames, first responses still took 124–126 ms against
36–58 ms on stock. Candidate list p95 varied from 13.2 to 30.7 ms.
The scoped variant did not consistently improve the tail. Keep scope
opt-in. The one-frame default snapshot regressed in one trial, including
p95 of 26.88 ms against 15.39 ms on the baseline. Neither profile
establishes a general speed guarantee. In fast mode, for example, the
ordinary 33-frame list p95 increased in trial one from 25.63 to 40.86 ms
and decreased in trial two from 29.20 to 20.48 ms.

A separate instrumented release run timed the original DD storage calls,
excluding HTTP and the JS executor. With 33 frames the list window median
fell from 26.14 to 9.80 ms, including a prefix-scan median of 20.79 to
6.40 ms. For default JS the storage call including JSON formatting took
4.62 ms on the candidate, including 2.57 ms in the window and 2.38 ms
for row lookup and projection inside that window. The probe ran during
other verification. Do not subtract these samples from HTTP measurements.

Keep validation on each fresh mark. Next measure DD snapshot serialization,
transfer and guest decoding separately from SQLite projection. A point
lookup alone cannot satisfy the default JS snapshot contract.

### Linux integration and byte accounting

The list returns ten live values after `k090000` among 100,000 keys
across 32 shards. Memory alternates the last two keys in a 1,000-field
entity. Default JS loads a complete snapshot. Scriptw uses a point read.
The cursor reuses only validated slots of a shared path inside a single
statement. A reverse rowid jump starts over. Buffer initialization copies
immutable zeros. It retains no page contents from a prior query.

For **0b59d9ec11bb390b5074ac09f254c8b7a99b222d** use Linux
`1d0d203a643abe5cec465d19d623fd67ed24c137`, codecs
`eda743b860182a4c4433940cc51680aa1b00bca0` and HTTPS
`5e8e85621f8328757f691698e4cc4079d33e3c1e`. The DD pin is
`ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae`. Stock server SHA-256
is `38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179`.
Both candidates use goosew direct memory64 followed by wtime-aot x64.

Linux's original pread-only accounting misses committed WAL ranges served
through read-only mappings. Include `mmap` in the independent trace and
report the count and extent of successful WAL mappings separately.
[trace_reads](tests/dd_matched.py) verifies both the pread and mapping
totals. For the ordinary 33-frame list each of 42 statements reads 4,920
WAL bytes via pread and maps 131,072 bytes starting at file offset 4,096.
The two ranges do not overlap. In total the pager makes 126 WAL preads
and 42 mappings instead of 1,554 WAL preads. Both paths still verify
5,711,664 WAL bytes. The scoped list validates 4,352,064 bytes in both
builds. Each list reads 917,504 base bytes. These numbers describe logical
traffic in these fixtures. They do not measure physical device reads.

A held reader mark and shared checkpoint guard protect each mapping.
On allocation failure use ordinary reads, preserving salt, checksum,
generation and extent validation. [dd-ranges](tests/dd_ranges.py) covers
mapped corruption and ENOMEM. Uncoordinated truncation or device faults
can cause a mapped access to fault. [Replacement is blocked](READINESS.md).

## Storage phase probe

After a direct release build, run
`./scripts/dd-read-phases.sh "$linux" "$stock_dd"`.
The [probe](tests/dd_read_phases.py) instruments isolated copies at the
same before and after pins. It uses the same L80 data generator and
pinned stock readers. Check the statement count and timer nesting on each measured call.
Verify the final response for each workload. The list and snapshot bodies must be identical across
calls and match the independent fixture. The point alternates two keys.
Counters reset after startup and exclude HTTP and guest execution.
The [sample table](benchmarks/dd-reads/61de324-phases.tsv) includes both
policies, the two retained WAL sizes and the body lengths. Other local
verification ran during this diagnostic. Use the uninstrumented series
above for request timings.

Each row reports the median of 31 calls after one warmup. The prefix
includes all frame checksums, complete input transfers, directory and
window initialization. The row timer includes index and table reads, decoding,
and projection. Other window covers guards, admission, mapping and
cleanup inside the page window. Other query is the rest of DD's bound
query, including parameters, statement lifecycle and result framing.
Decode measures DD's SQL result decoder. Other DD includes JSON
formatting, merging and any explicit scope. Residuals are calculated
per call. Independent medians need not add to the total.

For 33 retained frames, the ordinary list prefix median fell from 6.39
to 3.56 ms. The 1,000-field snapshot produced 212,025 bytes of DD JSON.
Its candidate medians were 2.83 ms in row lookup and projection,
1.81 ms in the rest of the bound query outside the window and 0.09 ms
in DD result decoding. Investigate SQL framing and projection separately
from Linux's guest transfer. Do not subtract these probe times from the
HTTP measurements.
