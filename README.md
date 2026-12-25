# goose-sqlite

A pure-Goose library for scanning offline SQLite 3 images and creating new images with fixed schemas. The library uses the Goose standard library and has no SQLite binding. The CLI compiles through WebAssembly to a standalone Linux executable.

DD cache and KV have a separate [bounded WAL page window](SPEC.md#dd-page-window). The [capacity tests](SPEC.md#live-capacity-envelope) exercise populated cache growth past 128 MiB and sparse page reads and writes beyond 4 GiB. The image editor retains a 128-page cap and different overflow, index and transaction coverage. See the [ordinary native DD gate](SPEC.md#ordinary-native-dd-gate) for the pinned four-provider deployment test.

The CLI remains offline. A separate Linux test driver performs in-place rollback-mode KV, Memory and cache transactions on disposable fixtures. The separate WAL example validates frozen file pairs. A test encoder emits a transaction suffix for independent stock recovery on disposable copies. On disposable fixtures, the Linux test reader uses the database alone after complete backfill. Otherwise it shares or allocates a reader mark in the existing stock WAL index. It opens the database and WAL read-only. A separate Linux fixture writer can cross two WAL-index boundaries while appending a KV transaction, including a table or index split, to a clean, stock-owned WAL under the [bounded publication contract](PAGER.md#live-wal-write-and-checkpoint-plan). A first-owner recovery path rebuilds a missing or stale shared index of up to three 32 KiB regions under exclusive locks, including after interruption of the first transaction. Both the exclusive and reader-limited PASSIVE checkpoint paths can extend an existing shard to 128 pages and resume an interrupted extension. An explicit sole-owner reset can truncate an already backfilled WAL after checking every page and syncing both files. With a live owner, Goose can start a new generation in the existing zero-length WAL. General SQL execution, database shrink, general recovery, concurrent reset and creation of missing WAL files remain unsupported. Use disposable fixtures or consistent offline snapshots only. Never point it at a live database or rely on it for production data.

See [SPEC.md](SPEC.md) for the compatibility matrix and the pinned verification harness. Run `./scripts/check.sh fast` or `./scripts/check.sh release` on Debian 13 x86-64 (standard `transparent_hugepage/enabled` of `madvise` or `never`; hosts set to `[always]` require `PR_SET_THP_DISABLE=1` so 2 MiB anonymous THP rounding does not inflate `VmHWM` past the 16 MiB `dd_survivor` ceiling). Both require binutils and strace for the Linux fault tests and include a separate stock DD reference, differential rollback KV, Memory and cache traces and benchmarks. The DD replacement gate is blocked.

A separate [opt-in memory64 DD owner](SPEC.md#opt-in-dd-memory64-owner) runs DD’s open pragmas, prepared version floor and Memory metadata lookup on disposable WAL shards. Its [bound KV write gate](SPEC.md#bound-dd-kv-writes) exercises the synchronous DD worker branch through stock-compatible WAL commit and rollback. The [persistent DD observer](SPEC.md#dd-observer-and-invalidation) invalidates Scriptw’s KV cache after local or external commits and suppresses hits during pending writes. The serialized executor covers all 22 host imports. Memory point pins and ordered wakeups run on one executor. An opt-in [reader-aware TRUNCATE](SPEC.md#dd-owner-checkpoint) uses the existing pager. Opt-in [first open](SPEC.md#dd-control-provisioning) creates the control catalog or finishes an exact stock schema prefix. The [storage gate](SPEC.md#dd-cache-and-shard-provisioning) runs DD’s initializer, provisions cache and opens all 32 shards lazily under one disposable data root. The [cache gate](SPEC.md#prepared-dd-cache-operations) runs DD’s cache lookup, expiry, put and delete on a bounded WAL cache. An expired lookup can delete a racing refresh under the pinned DD caller. The [control transaction](SPEC.md#dd-control-publication-and-restart) atomically publishes deployment history and active pointers in a DD control WAL with eight fixed roots and up to 128 total pages. The [stock DD restart gate](SPEC.md#stock-dd-loopback-restart) checks HTTP KV routing, cache rebuild and public responses across deployment and rollback. The same command activates committed frames in Linux’s isolated native DD event loop and checks guest reset and request isolation. The [registered Linux guest probe](SPEC.md#registered-native-dd-storage) exercises native reset and suspended KV reads. [Native KV write tests](SPEC.md#suspended-native-kv-writes) cover generation turnover, cancellation, teardown and lost acknowledgements on one serialized shard. The [four-worker dispatcher](SPEC.md#four-worker-sql-dispatcher) exercises ordered writes, Memory point cancellation, automatic worker-loss detection and [snapshot reconciliation](SPEC.md#reconciliation-on-restart) in disposable shards. The [grouped Memory gate](SPEC.md#grouped-memory-writes-on-native-workers) compares staged DD callbacks, command replay and atomic outbox rows with stock SQLite across worker loss. The [compiled Memory gate](SPEC.md#compiled-scriptw-memory-callbacks) runs two actual Scriptw atomic updates through the shared worker queue and checks HTTP resets, worker loss and saved results on cold reopen. The [L59 composed gate](SPEC.md#admitted-persistent-dd-executable) binds all providers and tests authenticated warm deployment and rollback, public KV and Memory requests, external stock writes, restart and signed callback admission in the same native executable. The [oversized deployment differential](SPEC.md#oversized-deployment-differential) checks the 5610-byte JS fixture, pinned stock readers, 17 interrupted publication and checkpoint schedules per profile, rollback and stock DD takeover. Deployment sources are capped at 12288 UTF-8 bytes with a 16384-byte encoded history limit. History growth is append-only. L55 remains a separate negative control. See [Linux handoff v1](LINUX_ABI.md). Production restart supervision, general WAL reset and full transactional SQL remain blocked.

## Integrated DD runtime

[DD at `2ee9304`](DD_INTEGRATED.md) initializes a native shard in one
durable transaction. In release, launch through the first KV reply
took 383 ms at the native median and 632 ms on DD's standalone
manifest. The request alone after readiness took 11.66 and 24.16 ms.
A separate `cc7f68f` SQLite build improved later single writes
from 3.33 to 2.20 ms. Native still led at 0.71 ms.

[Replay the matched profiles](benchmarks/dd-2ee9304/README.md).
The older comparisons below use a different DD build and schema
startup sequence. They cannot establish current DD performance.

## Historical DD results at ca6dff2

The [runtime target](RUNTIME.md) is to beat stock SQLite on matched
storage operations and stock native DD on real requests. The
[paired results](RUNTIME_RESULTS.md) keep each stock win visible.
At `21bf9ab`, release Goose won warm KV lists at 0, 1 and 33 frames
and both cold and warm Scriptw points. Stock won cold KV lists,
default JS snapshots, the bound KV upsert and TRUNCATE. The
short-cell experiment remains outside ordinary builds.

[The writer at `89e67aa`](WRITE_RUNTIME.md) cut isolated release KV
latency from 3.76 to **2.09 ms** at p50 and from 4.31 to **2.42 ms**
at p95. Stock SQLite still led at 0.70 and 1.40 ms. Pinned-WAL
single-write tails and TRUNCATE did not improve consistently.
These storage timings include a durable commit and a separate
revision read through the reply. HTTP timings are measured separately.

### Earlier DD read measurements

**Stock DD won cold in this comparison.** [Direct shard schema checks](SHARD_STARTUP.md)
at `b1a7b82` cut release median startup schema work from 9.29 to
4.71 ms on 32 closed stock shards. With no retained WAL the first
HTTP list improved from 88.27 to **75.78 ms** against stock's
65.09 ms. The warm median was **4.42 ms** versus 9.35 ms for stock.
The cold median improvement held in 18 of 20 release repeat pairs.
Fast zero-frame and release one-frame repeat cold p95 still regressed.
Both profiles retain the original full WAL directory for ordinary calls.

The [zero-frame sidecar study](SIDECARS.md) kept `f729acc` behavior.
With fresh sidecars, the ordinary release build took 76.59 ms at
first p50 versus 58.77 ms for stock. Warm p50 was 4.49 versus
9.03 ms. Reusing filenames left 96 required syncs per cold list
and did not improve latency consistently across both profiles.

### Earlier experiments

The [mapped WAL lookup](MAPPED_LOOKUP.md) at `a3d5210` reduced
private lookup work from 3.12 to 1.86 ms on the first 33-frame list.
**Stock DD won cold in this comparison.** Release first p50 / p95 was
67.86 / 78.53 ms versus stock's 43.63 / 123.98 ms in 12 starts.
Warm p50 / p95 was **6.85 / 9.42 ms** versus 8.93 / 10.94 ms.
The fast build lost ground to the previous Goose build at 33 frames.
Short WALs keep their original index. Cold p95 still rose at zero
and one frame in both profiles in the 20-pair repeat. This build
remains experimental.

The [all-length comparison](LOOKUP_COSTS.md) at `ac15047` found
lower private lookup costs with identical read counts. Short-WAL
first p95 rose in all four repeat cells, motivating the guard above.

The [ordinary shard-open results](SHARD_WORDS.md) at `b93fcd4`
show a faster first list, with **stock DD still ahead cold**.
On 100,000 keys and 33 retained frames per shard, release cold
p50 / p95 improved from 76.54 / 106.01 to 69.19 / 90.36 ms.
Stock took 36.01 / 71.96 ms. Warm p50 / p95 was **6.96 / 8.78 ms**
against stock’s 8.79 / 11.37 ms. At one frame the 20-pair release
retest improved both medians, but cold p95 rose from 66.68 to
83.62 ms. All validation and reader lifetimes remain in place.

The [first-shard metadata comparison](SHARD_IDENTITY.md) reduced
a 33-frame release cold list from 85.23 to 73.38 ms against the
[earlier opt-in unit](SHARD_OPEN.md). Ordinary Goose took 75.25 ms,
stock DD 41.19 ms. Ordinary Goose still used less first-request CPU
at one frame and slightly less at 33. Reader retention remains opt-in.

The [matched DD server comparison](PERFORMANCE.md) runs the same
requests on stock DD and two registered Goose builds. The [readiness
matrix](READINESS.md) covers all 62 pinned runtime SQL literals,
including prefix continuation and [raw Memory transactions](SPEC.md#dd-raw-memory-transactions).
The six [deploy-token statements](SPEC.md#deploy-token-storage) have staged storage tests. HTTP policy and replacement remain unverified.

On the ordinary 100,000-key list after `k090000`, with stock readers
retaining 33 WAL frames per shard, release **warm p50 / p95 was
7.35 / 10.49 ms** against stock DD’s 8.85 / 11.31. Goose led stock
in all four warm medians and three trial p95s. The previous provider
was faster warm in the pooled run. The new provider improved first
response time in all four paired trials against that provider, but
**first response remains slower than stock overall**. First requests
took 71.61–77.41 ms versus 36.28–76.27 on stock.

Release HTTP warm p50 / p95 in ms. List scope is off.

| Request | Previous 61de324 | Candidate 7951dc8 | Stock DD |
|---|---:|---:|---:|
| Late list, 33 frames | 7.01 / 8.51 | 7.35 / 10.49 | 8.85 / 11.31 |
| Late list, 1 frame | 5.41 / 8.44 | 5.18 / 5.94 | 8.88 / 19.06 |
| Late list, checkpointed with no retained reader | 4.60 / 5.30 | 4.90 / 9.23 | 8.67 / 9.28 |
| Default JS, 1,000-field Memory snapshot, 33 frames | 11.64 / 14.64 | 10.18 / 14.27 | 4.11 / 4.97 |
| Scriptw Memory point, 33 frames | 1.09 / 1.29 | 1.09 / 1.27 | 7.05 / 9.69 |

The 33-frame list still validates 5,711,664 WAL bytes. The JS snapshot
gap remains open. The point comparison includes different guest runtimes.
[Raw samples](benchmarks/dd-reads) retain the first request and all warm
observations, including outliers. [Reproduction and measurements](PERFORMANCE.md)
cover scope, byte counts, profile differences and the earlier checkpoint.

## Try it

On Linux x86-64, use Bash, curl, tar, sha256sum and a recent glibc (tested on Debian 13). The script fetches and verifies the pinned releases of [goosew v2026.6-25](https://github.com/mewhhaha/goose-to-wasm/releases/tag/v2026.6-25) and [wtime-aot v0.18.52](https://github.com/mewhhaha/wtime/releases/tag/v0.18.52). Set `GOOSEW` and `WTIME_AOT` to local executables to skip downloads. Stock `sqlite3` and Python 3 are for fixture generation and verification.

```sh
./build.sh
python3 tests/test.py

tmp=$(mktemp -d)
sqlite3 -bail "$tmp/shard.db" < tests/fixture.sql
sqlite3 -readonly "$tmp/shard.db" 'PRAGMA integrity_check'
out/goose-sqlite schema < "$tmp/shard.db"
out/goose-sqlite rows state_floor < "$tmp/shard.db"
out/goose-sqlite rows worker_kv < "$tmp/shard.db" | wc -l
out/example < "$tmp/shard.db"
```

The check prints `ok`, the KV scan yields 4,001 records, and the embedded example prints `4001`. Each scan accepts the image on stdin and writes one JSON object per line. The state floor record is

```json
{"rowid":1,"values":[null,4001]}
```

The separate rowid is the signed table key. SQLite stores a NULL placeholder for its `INTEGER PRIMARY KEY` alias. Schema records use the SQLite column order `type, name, tbl_name, rootpage, sql`. Table names must match the schema spelling exactly. Blobs use uppercase hex, for example `{"blob":"00FF"}`. Use a JSON reader that preserves 64-bit integers. Check exit status before accepting any output, since a scan can encounter an error after emitting earlier records.

## Create a fresh image

`create` accepts zero or more triples of signed decimal ID, UTF-8 label and even-length hexadecimal blob. Supply IDs in strictly increasing order. This command uses one schema

```sql
CREATE TABLE entries(id INTEGER PRIMARY KEY, label TEXT NOT NULL, data BLOB NOT NULL)
```

Use an unused path in a fresh directory. The command only emits binary stdout. Shell redirection can truncate a destination before the program starts, so this example also enables Bash noclobber.

```sh
tmp=$(mktemp -d)
(set -C; out/goose-sqlite create -7 "雪" 00ff 42 "second" "" > "$tmp/new.db")
sqlite3 -readonly "$tmp/new.db" 'PRAGMA integrity_check; SELECT id,label,hex(data) FROM entries ORDER BY id'
out/goose-sqlite rows entries < "$tmp/new.db"
```

The expected result is `ok`, then `-7|雪|00FF` and `42|second|`. Page one contains the schema and page two remains the table root. Small images fit in two 4096-byte pages. Larger inputs allocate leaves, interior levels and overflow pages up to the 128 MiB image limit. Records above 4061 bytes use overflow chains. The library accepts records of at most 16 MiB including the header. Command-line argument limits are smaller. Invalid input or insufficient space produces a nonzero exit and no image bytes. Command arguments cannot contain NULs and are visible to other processes on some systems. Use the library for binary or private inputs. Check the destination length and integrity before use since a failed redirect or interrupted pipe can leave incomplete data.

### Initialize a disposable DD shard

`out/goose-sqlite create-shard` takes no arguments and writes a fresh 49,152-byte image on stdout. Use the same fresh-path and noclobber precautions. It initializes DD's six state tables, five empty primary-key index roots and `state_floor(1,0)`. To call this from Goose, add `import sqlite.dd;` and call `sqlite::create_shard(out)` with an empty builder.

The pinned DD reference harness compares every schema row, then runs DD's synchronous storage operations using stock SQLite on the generated image. Stock SQLite owns the live file, index maintenance, WAL handling and restart behavior in this test. This initializer does not replace a running DD database.

### Stage a single KV change offline

The command below runs entirely on a synthetic image. It prepares a changed snapshot on stdout. It never opens an existing database file.

```sh
out/goose-sqlite create-shard |
  out/goose-sqlite stage-kv image 0 w b k raw 00ff |
  out/goose-sqlite rows worker_kv
```

The arguments after `image` are the expected state floor, worker, binding, key, encoding and hexadecimal value. Omit both encoding and value to stage a DD tombstone. The caller selects the correct shard. [Mutable overflow](SPEC.md#mutable-overflow-and-reuse) supports cache bodies and KV values up to 12288 bytes within a 128-page file. The [cache index](PAGER.md#cache-index-and-capacity-plan) can grow through multiple interior levels, merge and collapse back into its root. Tombstones and evictions return space to SQLite’s freelist. A successful operation increments the floor once, preserves an existing rowid or inserts a new composite primary key, and updates the generation. The floor precondition detects a mismatched snapshot only. It cannot serialize concurrent writers.

Only use complete, independently integrity-checked disposable snapshots with the bounded [DD layout](SPEC.md#journaled-kv-growth). The separate Linux fixture driver tests publication, locking and recovery within its narrow scope. The test-only `stage-kv journal` variant exports preimages for the same operation. The separate replay example verifies the reverse direction with a stock-generated journal on disposable copies. See the [pager design](PAGER.md) for pairing constraints and fault tests.

## Embed in Goose

Put [sqlite.goose](sqlite.goose) and the [sqlite directory](sqlite) under the entry file's directory. [example.goose](example.goose) is a complete consumer compiled and exercised by the test suite.

1. `import sqlite;` and call `let db, err = sqlite::open(image);` with a `const u8[:]`. Keep that image alive and immutable throughout the scan. Empty error strings mean success.
2. Initialize `var cursor = sqlite::Cursor { db: db, .. };` and `var row = sqlite::Row {};`. Start or reset the cursor with `sqlite::schema(cursor)` or `sqlite::table(cursor, name)`. Check the returned error.
3. Call `let found, why = sqlite::next(cursor, row);` until `found` is false. A nonempty `why` signals failure. Stop on errors.
4. Read `row.rowid` and inspect each `v.kind` in `row.values`. Use `v.integer`, `v.real` or `sqlite::bytes(row, v)` for text and blobs. Copy any bytes needed after advancing the cursor. The reader reuses the current row and tracks visited pages per scan.

To build a fresh database, pass a slice of `sqlite::Entry` values to `sqlite::create(entries, out)`. Each entry has an `i64` id and borrowed byte slices for label and raw data. The output must be an empty `u8[>..]` builder. Errors leave it unchanged. This initializer performs no file operations.

## Reader compatibility boundary

- SQLite schema format 4, UTF-8, rollback-journal header versions 1/1, valid in-header page count and matching change counters. Page sizes 512 through 65,536, including the 1 sentinel. Page one includes the database header.
- Table interior and leaf b-trees, signed 1–9 byte rowid varints, overflow chains and record serial types for NULL, all integer widths, finite binary64, valid UTF-8 text and blobs. Records appear in rowid order. Schema scans list indexes, views and triggers too.
- Values reflect storage. There is no affinity conversion, SQL expression evaluation, expansion of omitted trailing defaults, or automatic substitution of rowid aliases. Index trees, `WITHOUT ROWID` tables, virtual tables and views cannot be scanned as ordinary tables.
- Current limits are 128 MiB per image, 16 MiB per payload, 32 tree levels and 32,767 values per record. These are implementation limits. The reader checks bounds, page reuse and record structure. It does not validate every SQLite invariant or inspect sidecar files. A hot rollback journal cannot be detected from the supplied image alone.

## Verification and next steps

`tests/test.py` creates fresh images through the stock SQLite shell (tested with 3.46.1), requires `PRAGMA integrity_check` to return `ok`, then compares schema and row data with the compiled Goose CLI. The tests include all eight page sizes, all supported serial types, 64-bit endpoints, a schema that spans pages, a 150-column record, overflow boundaries, a synthetic DD shard and deliberate corruption. Writer tests require stock SQLite to return `ok` and match the exact schema, ordered values, storage types and blob bytes. They also rebuild a stock fixture from its scanned rows, modify a disposable Goose image with SQLite and scan the result in Goose. Run `./build.sh --debug && python3 tests/test.py` for Goose's additional runtime checks.

The design follows the [SQLite file format](https://sqlite.org/fileformat2.html) and takes inspiration from [Turso](https://github.com/tursodatabase/turso)'s independent implementation. Future work has separate acceptance criteria.

1. **Interoperable writes.** Connect the fresh writer’s tree and overflow encoders to rollback-safe page allocation and index maintenance.
2. **Durability and concurrency.** Extend bounded freelist reuse to larger extents and deeper trees. Follow the [live WAL plan](PAGER.md#live-wal-write-and-checkpoint-plan) for stock-visible commits, recovery and two-way checkpoint coordination. Inject interruptions around writes, syncs and checkpoints. Require coherent pre- or post-commit state and a clean SQLite integrity check after restart.
3. **DD behavior.** Differentially test a scratch implementation against [DD storage](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose). Cover 32-shard routing, persisted version floors, monotonic conditional KV writes, tombstones, transactional memory conflicts, idempotent command replay and ordered outbox effects. Include restart, contention and rollback tests before considering integration.
