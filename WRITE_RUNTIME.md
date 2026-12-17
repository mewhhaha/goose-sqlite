# DD KV commit cost at 89e67aa

Historical DD `ca6dff2` fixture. See [the integrated DD baseline](DD_INTEGRATED.md) for current startup and single-write measurements.

The release **isolated** write fell from **3.756 to 2.093 ms** at p50
and from **4.312 to 2.421 ms** at p95. The repeat fell from 3.854 to
1.995 ms at p50. Both builds also improved repeated single commits
starting from an empty WAL. **Stock won every storage cell** in both
recordings. No write result measures HTTP or service startup.

[The writer](PAGER.md#writer-lookup-transfers) previously crossed the
Linux provider boundary 16,316 times to clear and read back 8,158 words.
With WRITE, zero published frames and WAL readers excluded, it now
makes four ordered transfers, verifying all bytes. When appending to
a one-region WAL it compares all 32,632 stable bytes in one read
instead of 8,158 atomic loads. Live entries, both header copies and
PASSIVE checkpoints still use their original atomic operations.
Generation salts, frame order, read marks, file checks, revision
validation and durability barriers are unchanged.

## Wall time

Each cell shows p50/p95 in ms over 24 transactions, followed by
another independent run of 24 in the last three columns. Every group
is one eight-key commit, with one acknowledgment. TRUNCATE is timed
separately. The [decision rule](RUNTIME.md#decision-rule) applies to
each run. Require both to claim a repeatable gain over the prior build.

| Profile | Keys | Case | Stock | Before | New | Stock repeat | Before repeat | New repeat | Gain vs before in both |
|---|---:|---|---:|---:|---:|---:|---:|---:|---|
| release | 1 | fresh | 0.700/1.402 | 3.756/4.312 | 2.093/2.421 | 0.697/3.118 | 3.854/5.835 | 1.995/4.873 | yes |
| release | 1 | TRUNCATE | 0.557/1.079 | 1.670/1.977 | 1.783/2.165 | 0.540/3.054 | 1.760/4.036 | 1.672/3.301 | open |
| release | 1 | repeat | 0.400/0.654 | 2.946/3.568 | 2.105/2.541 | 0.435/0.763 | 3.006/3.562 | 1.998/2.411 | yes |
| release | 1 | pinned | 0.537/0.854 | 3.305/3.571 | 2.288/2.654 | 0.477/0.808 | 3.101/3.660 | 2.393/4.355 | open |
| release | 8 | fresh | 0.833/1.096 | 4.426/4.952 | 2.671/3.475 | 0.776/1.447 | 4.283/5.023 | 2.883/3.482 | yes |
| release | 8 | TRUNCATE | 0.679/0.978 | 1.747/2.043 | 1.711/2.169 | 0.647/0.859 | 1.584/2.225 | 1.762/2.148 | open |
| release | 8 | pinned | 0.639/0.923 | 4.134/4.476 | 3.461/3.775 | 0.541/2.163 | 4.072/9.283 | 3.029/6.561 | yes |
| fast | 1 | fresh | 0.621/1.078 | 4.212/4.495 | 2.359/3.169 | 0.770/1.257 | 4.067/5.214 | 2.321/2.697 | yes |
| fast | 1 | TRUNCATE | 0.536/0.725 | 1.750/1.982 | 1.748/2.369 | 0.586/0.729 | 1.706/1.860 | 1.658/2.064 | open |
| fast | 1 | repeat | 0.518/1.344 | 3.450/4.624 | 2.461/2.689 | 0.563/1.471 | 3.438/5.887 | 2.503/2.835 | yes |
| fast | 1 | pinned | 0.521/0.922 | 3.982/4.754 | 2.810/3.085 | 0.519/0.887 | 3.773/4.245 | 2.894/4.486 | open |
| fast | 8 | fresh | 0.663/0.888 | 5.102/6.018 | 3.483/4.280 | 0.758/1.773 | 5.003/5.576 | 3.223/5.606 | open |
| fast | 8 | TRUNCATE | 0.535/0.676 | 1.923/2.260 | 1.920/2.333 | 0.607/1.012 | 1.713/2.435 | 1.787/3.709 | open |
| fast | 8 | pinned | 0.550/0.768 | 5.016/5.800 | 3.987/4.783 | 0.594/0.832 | 4.817/5.299 | 3.752/4.302 | yes |

Pinned single-write medians improved but p95 lost in the repeat for
both profiles. The release p95 request at trial 13 took 4.355 ms and
used 3.951 ms of worker CPU. It started at 72 frames. A separate sync
trace cannot establish what happened in that request. The fast fresh
group also missed the repeat p95 requirement. Neither checkpoint
workload showed a repeatable improvement.

## What remains

The table uses the first release recording. CPU is worker process
p50/p95 in ms through the reply. Peak is maximum worker VmHWM in
KiB. Each triple is stock / before / new, except for CPU where each
provider has a column. Driver overhead is included. In particular,
stock runs in Python, so these are process footprints.

| Keys | WAL | Stock CPU | Before CPU | New CPU | Peak KiB | Traced sync p50 ms |
|---:|---|---:|---:|---:|---:|---:|
| 1 | fresh | 0.196/0.578 | 3.158/3.742 | 1.442/1.680 | 24716 / 7376 / 7380 | 0.530 / 0.796 / 0.694 |
| 1 | repeat | 0.149/0.379 | 2.557/3.134 | 1.722/2.017 | 24748 / 7376 / 7444 | 0.397 / 0.435 / 0.486 |
| 1 | pinned | 0.165/0.498 | 2.885/3.123 | 1.926/2.204 | 24776 / 7312 / 7316 | 0.406 / 0.501 / 0.402 |
| 8 | fresh | 0.239/0.391 | 3.812/4.224 | 2.157/2.880 | 24760 / 7472 / 7480 | 0.701 / 0.847 / 0.696 |
| 8 | pinned | 0.218/0.430 | 3.752/4.085 | 3.018/3.315 | 24736 / 7472 / 7480 | 0.355 / 0.447 / 0.442 |

Separate direct-AOT probes give median elapsed ms per commit. The first
pair times clearing and readback for fresh writes or matching for
appends. The remaining columns refer to the new worker. Prefix includes
setup and validation across the command. Checksums are part of prefix.
The revision scan includes all three revision-bearing tables. Sync
covers the actual Linux sync calls in publication. Do not add medians
or subtract timings collected in different runs.

| Keys | WAL | Lookup before → new | Revisions | Prefix | Of which checksums | Sync |
|---:|---|---:|---:|---:|---:|---:|
| 1 | fresh | 1.811 → 0.091 | 0.672 | 0.056 | 0.003 | 0.503 |
| 1 | repeat | 1.072 → 0.059 | 0.661 | 0.430 | 0.128 | 0.396 |
| 1 | pinned | 0.924 → 0.059 | 0.653 | 0.676 | 0.244 | 0.376 |
| 8 | fresh | 1.794 → 0.091 | 0.691 | 0.068 | 0.003 | 0.778 |
| 8 | pinned | 1.003 → 0.061 | 0.668 | 0.826 | 0.297 | 0.435 |

The remaining fresh cost includes a **0.672 ms revision scan** on
5,201 rows. The scoped writer rejects a persisted revision above the
reserved starting floor. Stock SQL does not run that extra audit.
A stock writer can raise a key revision without raising the floor.
Successful open, unchanged floor, a filename or an old WAL stamp cannot
prove that a new transaction may skip validation. A future maintained
maximum needs a way to cover external commits, checkpoint and generation
turnover, or must fall back to scanning. An index or trigger installed
in DD would change the schema contract. This change introduces neither.

With 33 initial frames and further writes the prefix check costs about
as much as the scan. There are two independent validations on the
nonempty path, including the floor read after commit. The writer's
evidence expires before that read. The next bounded experiment should
compare the existing word checksum reader on the **full** private
writer directory with the current byte reader, including opposite
endianness and a failed map. Keep both complete validations and require
a repeatable pinned tail gain without regressing fresh commits.

## Reproduction

Use Linux x86-64, strace, the pinned [toolchain and DD](RUNTIME.md)
and stock SQLite 3.46.1 from [reference.sh](scripts/reference.sh).
Before is `10ff0cb83368f10fc5d9d9c8375d8898ecc96726`, new is
`89e67aa13aa830deaae2b1298bb93a5a7d5c8a53`. Use the checkout
containing this report with the same provider files. Keep local
history for the before build. Each run rechecks the DDL digest and
all six worker digests from [the driver](tests/write_runtime.py).
The plain workers match the conformance binaries byte for byte.
Only the disposable DD guest gains a [nearby command and separate
phase probes](tests/write_probe.py). No consumer changes are required.

```sh
./scripts/write-runtime.sh fast > fast.dat
./scripts/write-runtime.sh release > release.dat
/usr/bin/python3 -B tests/write_report.py release.dat fast.dat
cd benchmarks/dd-writes
/usr/bin/python3 -B ../../tests/write_report.py release-repeat.dat fast-repeat.dat
```

The [recordings](benchmarks/dd-writes) include every sample. The
repeat used the same verified binaries in reverse profile order
on fresh copies. [Scoring](tests/write_report.py) expects both
profiles, exact order, frame progression, phase counts and completion.
Exit 2 indicates the stock target remains open. Incomplete recordings
fail separately. Keep the broader [runtime gate](RUNTIME.md) separate.

* Start persistent workers on identical stock copies, read floor once
  on each, then use all six orders twice per block for two blocks.
  No warm-up writes. Use DD's bound BEGIN IMMEDIATE, reserve one or
  eight revisions, UPSERT, read floor, commit and independently read
  floor before replying. Match WAL, FULL synchronization and foreign
  keys. Stock uses the same SQL directly. Single updates key `k`.
  Nearby writes keys `k005192` through `k005199` in order with the
  same six-byte value. Verify revision, every changed typed row and
  pinned visibility on stock. Compare all 5,201 rowids and values
  after stock TRUNCATE and reopen. Require integrity before and after.
* Fresh starts each transaction with zero frames. Repeat begins at
  zero and appends without checkpoints. Pinned holds a stock reader
  on frame one, starting the worker at 33 committed stock frames.
  Single commits append three frames on Goose and two on stock.
  Nearby commits append five then four on Goose and two on stock.
  The logical work matches while the retained byte counts diverge.
  A nonempty WAL uses 32 header bytes plus 4,120 bytes per frame.
* Each row gives phase, operation, WAL case, trial, command, provider,
  prior frames and resulting frames. Wall rows append elapsed and CPU
  ns and peak KiB. Probe rows append clear, match, revision, prefix
  and checksum ns, prefix count, sync ns and sync count. Sync rows
  append individual syscall durations in ns from separate strace runs.
  Trace targets and ordering are checked before emitting durations.
  Both Goose builds sync WAL header, directory and WAL frames on
  each fresh generation. An append syncs the WAL once. The stock
  VFS synced its directory on the worker's first WAL sync only,
  including on a pre-existing pinned generation. Stock also synced
  both header and frames on each new generation. No sync was omitted
  to equalize call counts.

## Local verification

Clean `./scripts/check.sh fast` and `./scripts/check.sh release` builds
each passed 415 tests in 36 suites. These include stock file, lock,
checkpoint, WAL publication, recovery, integrity and the new
three-region lookup edge checks. The pinned DD source inventory
recognized all 62 SQL shapes. Standalone DD still requires host
binding. In each profile the [ordinary composed
gate](SPEC.md#ordinary-native-dd-gate) ran at the new provider commit
with the [pinned sibling revisions and stock server](RUNTIME.md#references-and-starting-point).

```sh
./scripts/dd-ordinary.sh fast "$linux" "$codecs" "$https" "$stock_dd"
./scripts/dd-ordinary.sh release "$linux" "$codecs" "$https" "$stock_dd"
```

Both runs exited 0 with all 22 SQL imports bound. They checked 12 KV
lost replies with stock versions and restart, Memory receipts,
deployment rollback, stock reopen, the populated 134,000-key fixture
and fresh HTTP results across stock resets. These are conformance
checks. The historical read-cost comparison and extended transport
were omitted by that gate. The known 540,000-byte Memory projection
returned 500 on Goose and 200 on stock. The full replacement command
still exits 2. Operational supervision, general recovery and physical
power-loss durability are unverified. These are local results only.
Hosted Actions remained billing-blocked.
