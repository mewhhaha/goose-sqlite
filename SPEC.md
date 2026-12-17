# SQLite interoperability contract

The release decision has two independent gates. **Offline images** permit disposable, complete snapshots and fresh output only. **DD replacement is blocked** until the same consumer traces run against a durable Goose candidate and stock SQLite, including failure paths. A successful reference trace establishes expected behavior only. No production data, migrations or default switches belong in these tests.

See the [pinned operation matrix](READINESS.md) for statement coverage and outstanding DD release gates.

## Authorities

- [SQLite file format §§1–3](https://sqlite.org/fileformat2.html) defines header validity, table and index b-trees, overflow and serial types. Compare physical records, including the NULL rowid alias. SQL affinity, defaults and views require a separate layer.
- [Transactions](https://sqlite.org/lang_transaction.html), [locking](https://sqlite.org/lockingv3.html), [atomic commit](https://sqlite.org/atomiccommit.html), [WAL](https://sqlite.org/wal.html) and [Online Backup](https://sqlite.org/backup.html) define the concurrency and recovery contract. A backup of a WAL database tests snapshot interoperability only.
- The consumer is [DD ca6dff2](https://github.com/mewhhaha/dd/tree/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae), specifically src/dd_storage.goose, src/dd_crypto.goose, src/sqlite/host.goose and host/native/sqlite.c. Target SQLite 3.46.1 as the independent oracle. Require goosew v2026.6-2 direct WebAssembly and wtime-aot v0.14.0 native x64. No C fallback.

## Gate A · offline images

Each positive case must produce identical ordered keys, storage classes and values with exact BLOB bytes, and stock SQLite must return exactly one `ok` from `PRAGMA integrity_check`. Reject invalid inputs through the documented entry point. A failed scan may emit a prefix. A rejected creation must emit zero bytes.

| Requirement | Executable evidence in tests/test.py | Status |
| --- | --- | --- |
| A1 · UTF-8 format 4, valid counters, rollback header 1/1, all page sizes, schema and rowid tree order | TestReader.test_page_sizes_and_wide_header, test_dd_and_all_serial_types | Supported |
| A2 · Signed keys, physical serial classes, overflow | test_dd_and_all_serial_types, test_overflow_boundaries | Supported for finite numbers and valid UTF-8 |
| A3 · Invalid headers, pointers, chains, serial codes, UTF-16, WAL and non-finite REALs | test_headers, test_record_errors, test_cycles_and_truncated_links, test_unsupported_images_and_values | Reject, no complete corruption audit |
| A4 · New fixed entries table, unique ascending keys, exact limits, all varint width transitions | TestWriter.test_capacity, test_interior_growth, test_write_overflow, test_writer_limits, test_invalid_arguments_emit_no_image, test_goose_to_sqlite_and_back | Fresh multi-level rowid trees |
| A5 · SQLite edits a scratch copy and Goose rescans. Goose also rebuilds stock records into a new image for SQLite | test_goose_to_sqlite_and_back, test_sqlite_to_goose_to_new_image | Supported for entries |
| A6 · Staged KV insert, overwrite and tombstone with PK consistency, stale-version and capacity rejection | TestPager.test_kv_index_and_floor, test_fragmented_index, test_stock_round_trip, test_rejected_changes | Offline only |
| A7 · SQLite rollback journal preimages for inserted and overwritten keys | TestPager.test_stock_hot_journal_recovery | Stock SQLite plays back staged interruptions, no live commit |
| A8 · Offline replay of stock-generated multi-segment rollback journals and malformed input rejection | TestPager.test_stock_spill_replay, test_bad_journal | Trusted bounded fixture pairs only |

Reader limits are 128 MiB per image, 16 MiB per record, 32 tree levels and 32,767 fields. The `create` command emits a fresh image of two or more 4096-byte pages and accepts only `entries(id INTEGER PRIMARY KEY, label TEXT NOT NULL, data BLOB NOT NULL)`. See [README](README.md) for invocation. Table records over 4061 bytes spill to overflow pages up to the reader’s 16 MiB record limit. The separate `create-shard` initializer emits 12 pages (49,152 bytes) with the exact initial DD state layout. The library accepts no destination file handle.

A6 accepts a known-good DD rollback snapshot of 12–128 pages with 4096-byte pages, no reserved tail or auto-vacuum, canonical schema payloads and one leaf per root except for the KV table and its primary index. The table must use positive rowids and the stock UTF-8 BINARY composite key representation. The caller handles routing. The input must pass stock integrity checking independently. The staging layer compares the old KV index with sorted table keys and rejects stale floors, non-increasing versions, unsupported overflow and invalid tree shapes. After validation the writer binary-searches the ordered composite keys. It preserves existing index cells and freeblocks when the gap fits the new cell, otherwise compacts a fragmented leaf. It does not audit all unrelated pages.

`import sqlite.kv;` provides `sqlite::stage_kv(tx, expected, op)` on a fresh `sqlite::ChangeSet { db: db, .. }`. Keep the base immutable for the lifetime of the change set. Only a complete preparation sets `ready`. `sqlite::snapshot(tx, out)` exports into an empty buffer. Drop the entire change set on failure. Each transaction owns a fresh change set. A live writer must acquire locks before reading and must never publish this buffer via a file rename.

## Gate B · DD storage

These are mandatory acceptance cases. **The combined replacement gate remains blocked.** The measured subsets are listed below. Record reference-only and blocked cases separately. Do not replace missing coverage with a green skip.

| ID | Required trace and result |
| --- | --- |
| B1 | Route length-prefixed worker, binding and key through DD's SHA-256 across 32 shards. Match all six tables (state_floor, worker_kv, memory_state, memory_meta, memory_commands, memory_outbox), five automatic PK indexes, their schema and contents. Verify fresh Goose shard creation and stock read, write, integrity and reopen. |
| B2 | With a live disposable WAL and uncheckpointed commit, back up through SQLite Online Backup. Switch the destination alone to DELETE. Verify latest committed rows through Goose and exclude uncommitted rows. Separately require isolation under live commits, checkpoints and WAL reset before adopting WAL. |
| B3 | Reserve monotonic versions inside BEGIN IMMEDIATE, preserve persisted floor across restart and contention. Apply newer KV versions, tombstone deletes and rollback a failed group. Reject stale Memory revisions. |
| B4 | Commit state, metadata, command result and ordered outbox effects together. Replay an idempotency key before checking a stale revision. Inject late failure and prove zero partial effects. Verify cache TTL expiry and unexpired data independently of state shards. |
| B5 | Competing writers must surface busy after bounded retries, without partial effects, and succeed after release. Match DD's 500 ms handler, eight attempts and bounded backoff. Check readers retain committed snapshots. |
| B6 | Interrupt before and after commit, then verify reopen and integrity. Fault-inject writes, sync, truncation, journal recovery and WAL checkpoints. Require whole pre- or post-commit state and survival of acknowledged durable commits. A process kill alone cannot prove power-loss behavior. |
| B7 | Run DD's actual opt-in storage path with no native SQLite dependency. Compare with the pinned stock baseline and revert to stock on the same disposable files. Verify operations, indexes and integrity after reopen. |

The unmodified DD storage benchmark reaches unsupported wtime-aot x64 import `env.sql_open`. Both profiles run [scripts/dd.sh](scripts/dd.sh) with direct Wasm in memory32 and memory64 modes before staging the synchronous fixture. Require a fresh nonempty module, linker exit 4, the exact function signature and no native output. The memory32 type is `(i64) → i64`. The memory64 type is `(i64,i64) → i64`, matching goose-linux's reported full-server blocker. A changed diagnosis or successful link stops this negative control for review. See [the DD integration sequence](PAGER.md#dd-linkage-after-growth). An oracle adapter must never become a shipped dependency or a substitute for B7.

### Opt-in DD memory64 owner

Run `./scripts/check.sh fast` and `./scripts/check.sh release`. After the builds, rerun the focused gate with `source scripts/reference.sh && /usr/bin/python3 -B tests/gate.py dd-sql`. [TestOwner](tests/dd_sql.py) generates disposable shards with the stock DD reference. Only the test runner invokes SQLite. The candidate Linux ELF uses direct memory64 Goose and the same Linux pager used by the other WAL gates. No DD repository edits, daemon, native SQLite linkage or change to the offline CLI.

[The static binding](scripts/dd_link.py) checks all 22 declarations against the [goose-linux inventory](vendor/dd-abi/README.md) at 70e3f7c. The first direct compilation includes the original DD host. Require its exact 22 reachable imports and match each exported provider signature. In a temporary second compile, generate forwarding functions only for those declarations. Keep DD's open pragmas, db_bind, db_run, db_rows, db_batch, exec, query and framed decoding bodies unchanged. Extract the first floor query in ensure_state_shard and the complete kv_params, memory_version, sql_batch_add and kv_batch_end functions. The rest of shard initialization is outside this gate. Goose must see the calls while planning simultaneous live arrays. A post-compile SQL redirect can exhaust the guest's data regions. Four memory primitives (byte and word addresses, copy in and out) are resolved at Wasm link time, using local.get and checked memory.copy. The [direct call relocator](scripts/dd_relocate.py) moves the four primitives to the start of the function section and remaps direct calls to imported functions. Preserve the indices of all existing definitions. Accept the pinned compiler’s memory64 shape only, with at most 128 imports, single-byte import call targets, integer constant globals and no start or element section. Reject indirect references, unexpected instructions and re-exported imports. Verify the provider types again, zero unresolved SQL imports and a static ELF. Addresses are transient within one trusted memory64 instance.

| Requirement | Required TestOwner evidence |
|---|---|
| ABI drift, including a memory32 slice, stops the build. No runtime shared library. Exercise nonterminal imports, unchanged constants and SIMD data, malformed call targets and re-export rejection | link, relocate |
| DD open on an existing stock WAL shard, WAL/FULL/foreign_keys settings and typed floor through 2^63−1. No database or WAL mutation | frames, cold |
| A single serialized executor owns up to 34 connections with one statement each. Require zero connection, write and projection slots before the first open and allocate one of each per new slot. This keeps the uninitialized SQL registry within the Linux worker startup capture limit. Check wrong owner and wrong kind, stale handle after reuse, second prepare, repeated finish/close, active close, mark and descriptor cleanup before exit | owners, capacity |
| A stepped row pins a committed revision across stock writes and PASSIVE. Fresh reads see the next commit. Exhaust all reader slots and preserve the caller's output prefix over eight attempts with a 500 ms wait budget each | pin, busy |
| Unsupported SQL, unusable paths, wrong schema, malformed parameters, bad column or copy size and invalid floor fail closed | reject, frames |
| DD memory_version on memory_meta with three copied key parameters. Compare source mutation, rebind, out-of-range index, NULL, integer text affinity, embedded NUL, empty text, blob mismatch and unbound reuse | bindings |
| Round-trip length-prefixed read frames through DD db_batch and sql_batch_next. Include hits, misses and reuse after truncated input | batch |
| Stop a real query at its reader lock syscall and advance the stock WAL before mark confirmation. Require revision 402 after retry. Release the WAL mark between checkpoint lock conflicts and restart from a fresh committed header. Fail closed on a checkpoint unlock I/O fault, invalidate the old connection and reopen with a fresh token | checkpoint, publish, unlock_fault |

Without provisioning or executor shard scope, [the owner](sqlite/sql_owner.goose) accepts only a single granted-directory leaf up to 247 bytes, an existing database and WAL, and a bounded DD state or control layout. It can rebuild SHM under first-owner exclusion. A live connection retains its descriptors and DMS lease through close. Outside a write transaction DONE or finish releases the reader slot. Step after DONE requires a fresh borrow. IDs are process-local, positive, monotonic and never wrap. Invalid handles fail with −1 or a no-op for void destructors. This gate accepts only the exact plans in `plan` up to 512 SQL bytes. It reads nonnegative integer versions and supports NULL, i64 and up to 256 bytes per text or blob parameter for the Memory key comparisons. Binary64, other statements, generic affinity, write pragmas that change file mode, path creation, independent worker instances and the full control database remain unsupported. Busy coverage here is specific to reader-slot and checkpoint lock conflicts during step. This is partial B7 evidence. Read batches frame independent statements. A failed batch can leave earlier frames in the caller’s buffer, so the caller must discard it. Full DD replacement remains blocked.

### DD control publication and restart

Both profiles run `source scripts/reference.sh && /usr/bin/python3 -B tests/gate.py dd-deploy` after the memory64 build. [The harness](tests/dd_deploy.py) extracts the three DDL strings from pinned DD and provisions a disposable stock WAL database. It stages DD's real `dd_db_open`, `init_control_schema`, `ctrl_save_deployment`, `ctrl_rollback`, `ctrl_get_deployment_json` and `ctrl_load_active_deployments` in the same executable as the other 22-call tests. Each command reopens through the owner. Only the disposable-control test opts in here.

| Test | Required evidence |
|---|---|
| settings | Compare WAL, FULL and foreign_keys with stock, reject unsupported toggles, mismatched DDL, shard reads, missing WAL and DELETE headers. Preserve database and WAL bytes. |
| publish | All ten history bindings, nullable expiry and headers, UTF-8 and empty source. Compare stock rows, rowids, indexed scans, timestamps, detail JSON and active pointers. Wrong worker and unknown ID must not roll back. Preserve unrelated tokens. |
| rollback_source | Compare rt_rollback’s exact deployment-ID lookup with stock. Require all nine fields in order for inactive, current and expired temporary deployments, nullable headers and expiry, UTF-8, embedded NUL and case-sensitive worker and deployment identities. A missing ID returns no rows. Require unchanged database and WAL bytes. |
| restore | Compare all nine typed columns, including missing and mismatched history, across external commits, TRUNCATE, new generation and Goose first-owner restart. |
| stock_overflow, bad_chain | Read and reactivate existing stock history across multi-page payloads, a root split and checkpoint. Reject root aliases, dangling links, cycles, wrong chain lengths and orphan pages before publication. |
| record_bound, mixed_growth | Use stock dbstat to isolate the 16384-byte record limit with a 12288-byte UTF-8 source. Reject one additional encoded byte without mutation. Alternate stock and Goose writes through a stock root split, checkpoint and new generation, validating every rowid, source and pointer. |
| growth, capacity | Compare pages 2, 3 and 9 against independently generated stock bytes for 1510 then 5610 source bytes. Hold an older stock snapshot. Append through the history root split and multiple overflow links, checkpoint, reopen, and prove the extent cap preserves all prior rows. |
| failure | Duplicate key, oversized source or unsupported indexed key preserve both files byte for byte. Refuse a trigger in the control catalog. |
| contention | Preserve a pinned stock reader. Return busy on blocked TRUNCATE, refuse a save under a competing stock writer and roll back a deployment after stock FULL. |
| listing, list_limit | Exercise both deployment lists through DD JSON and the exact stock SQL. Include ties above 2^53, empty and case-sensitive filters, nullable expiry, wrong-worker pointers, multiple history leaves, rollback and undeploy. Accept 341 projected rows, reject 342 without a partial response and allow a selective query. Reject a stock control freelist without writes. |
| withdraw | Use both pinned DD DELETE callers. Compare changed counts with the source SQL on a stock twin. Include busy, pinned readers, exact and NULL deadlines, a newer replacement, wrong worker, permanent deployment, no-op WAL bytes, overflow history and rollback after checkpoint. |
| withdraw_cuts | Delete two active pointers together. Interrupt each of three frame headers and payloads, sync and unlock. Inject ENOSPC and sync EIO. Compare recovery with stock without a shared index. No partial removal or history change. |
| interrupted, overflow_cuts | Calibrate a cold writer trace with zero, one and two spill pages. SIGKILL at every frame header and body write, log sync and post-publication unlock. Inject ENOSPC and EIO. Compare Goose recovery and independent stock reopen on separate copies. Both rows or neither may survive. An entire commit may be recoverable without an acknowledgment. |
| checkpoint_cuts | Repair partial page 9 from the WAL. Interrupt database page writes, sync, both torn index headers, counter reset and truncation. Restore through Goose and compare with stock including integrity. |

[The owner](sqlite/sql_control.goose) verifies existing WAL mode and the exact control schema with eight fixed 4096-byte root pages. Each CREATE IF NOT EXISTS verifies that catalog. Opening a missing WAL, changing mode and creating tables require the separate provisioning grant below. FULL uses the publisher's sync path. Foreign keys are enabled on this fixed schema without declared foreign keys. Deployment writes cover the paired insert and active UPSERT inside IMMEDIATE, standalone rollback activation and the two standalone active-pointer deletes. The [token statements](#deploy-token-storage) use the same standalone writer. Revalidate worker and ID under WRITE for activation and expiry. Expiry selects only a current temporary deployment with a non-NULL deadline at or before the bound time. Undeploy uses the worker key alone. Stage table and index changes together. A miss reports zero changes and writes no frames. Constraint and space errors can surface at COMMIT. No control and shard edits may share a loan. The deployments table admits inserts and reads with one interior level and exclusively owned overflow chains. Limits are 128 pages per control database, 12288 UTF-8 bytes per source, 16384 encoded bytes per history record, 4096 bytes per other text bind and 4061 bytes per active record. All other tables and indexes must fit a single leaf each. Refuse any history deletion, page reuse or index overflow. Projections are bounded to 2048 fields and 524288 text and blob bytes per statement. The serialized executor stores only projected bytes in a shared arena. TestCache.test_overlap keeps three statements live, closes the middle connection, finishes the oldest statement and requires intact binary data on the last statement plus stale-handle rejection. Restore scans active rows in rowid order. Both lists join the worker and active ID on one pinned view. Order by descending creation time and preserve the pinned stock rowid scan order on ties. The control catalog must have no freelist, including after external edits. Broader SQL, nested paths and unrestricted service adoption remain blocked.

### DD control provisioning

After either direct build, run `source scripts/reference.sh && /usr/bin/python3 -B tests/gate.py dd-provision`. Both CI profiles require [these tests](tests/dd_provision.py). The disposable-control commands `init` and `start-save` grant `allow_control_init` on top of writes and checkpoint permission, only for `control.db` in a dedicated preopened directory. All three grants default off.

Pinned [DD storage](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose#L178-L229) opens WAL with FULL and foreign keys enabled and issues three ordered CREATE TABLE IF NOT EXISTS statements. There is no ALTER or user_version upgrade script in that initializer. The explicit provisioning path completes those three definitions together. A new or DELETE database gets its catalog during managed open. A WAL prefix grows under WRITE on the first schema statement. The original three calls still verify the resulting catalog. Successful control initialization alone cannot establish DD readiness, which also depends on cache initialization.

| Test | Required evidence |
|---|---|
| new | Missing file, zero bytes, stock VACUUM and uninitialized WAL. Compare typed settings, exact sqlite_schema, empty result, save, checkpoint, stable inode and independent CLI integrity. Handle stock last-close WAL removal. |
| migration | Stock DELETE, cold WAL and live WAL with zero to three DD definitions. Preserve metadata, rowids, existing rows and token history. Advance the schema cookie once per missing table. Repeat initialization. |
| reject | Fail closed for mismatched columns, wrong order, extra indexes, unsupported page sizes, symlinks, orphan sidecars and truncated databases without matching recovery evidence. |
| compete, stock_start | Race six Goose processes on missing and blank WAL controls. Require every distinct deployment. Trace a real lock conflict on the database range or the shared WRITE and CKPT guard against stock's first uncommitted DDL in both journal modes and retain both writers. |
| pinned | Keep stock's old catalog visible until its read transaction ends. Refuse TRUNCATE until release. Commit through stock and compare restored rows. |
| creation_cuts | Kill at each journal and database write, seven syncs and unlink on creation and DELETE migration. Inject ENOSPC and EIO. Independent stock first open must see the original or final catalog at the journal decision point. Goose must restart from the same interrupted bytes. |
| torn | Simulate short database writes with an armed journal. Reject a damaged journal without modifying either file. |
| wal_cuts, first_generation | Restart interrupted catalog appends, including a partial generation header, old committed prefix, partial frame and full commit. Refuse a mismatched WAL tail. Independently reopen each interrupted pair with stock before retrying with Goose. |
| control_tail | On a verified complete control catalog, recover unfinished history inserts with or without earlier commits. Cover partial headers, partial bodies and valid uncommitted frames. Generic open must preserve all bytes. Require exclusive provisioning to restore the prior WAL prefix, permit another deployment and checkpoint, and survive SIGKILL or EIO at truncate and sync. Reject full-frame corruption, wrong salts and invalid partial page or size fields without trimming. |
| resize | Compare stock and Goose over partially backfilled catalog growth, including cuts within a page. Require byte-exact completion and the same deployment. |

Keep the database, journal, WAL and SHM in a private directory without aliases or external replacement. The [pager contract](PAGER.md#control-first-open) assumes local SQLite-compatible file locks. Unsupported versions and non-prefix catalogs require explicit migration. These tests cannot establish real power-loss safety, concurrent service cutover, arbitrary SQL, or full native startup.

### DD cache and shard provisioning

Both profiles require `source scripts/reference.sh && /usr/bin/python3 -B tests/gate.py dd-storage` after the direct build. The [trace](tests/dd/sql_trace.goose) runs the pinned [storage_init, ensure_state_shard and schema calls](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose#L178-L303), [SHA-256 router](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_crypto.goose#L278), KV batch and checkpoint aggregator. Its only granted directory is a fresh data root. `disposable-storage` opts into control, storage, write and checkpoint permissions together. Each permission defaults off. Only `cache.db` and `state/shard-00.db` through `state/shard-31.db` gain creation rights from the storage grant. The state directory opens lazily with O_DIRECTORY and O_NOFOLLOW.

The cold provisioning owner can discard an incomplete Memory append after validating the committed catalog and the suffix. The shared floor must come first, followed by the state or metadata root. Mixing KV and Memory roots, duplicate pages, mismatched salts or a complete frame with a bad checksum still blocks recovery. The live reset rules are unchanged. `test_memory_tail` checks stock page images cut during the append, a fresh write after recovery and preservation of rejected logs.

An opt-in executor can attach an existing, named state shard for one open. It receives the routed number before the open and drops it immediately afterwards. It does not create the directory or database, run migrations or gain a checkpointer. Require the matching floor, rejection after revocation, and failures on missing files, wrong indices, path traversal and symlinks to the directory or database. The base fixture still has its separate disposable leaf-file capability.

DD initializes control then cache. Each file has its own transaction. Shards open only on demand. A missing cache starts empty. A truncated or unrelated file must be left intact for explicit recovery. The schema contract consists of one cache CREATE or six shard CREATEs, with a singleton insert after the first shard CREATE. Finish an ordered prefix including an interrupted empty state_floor. There is no general ALTER or version rewrite. An existing valid singleton survives initialization. DD takes the maximum of its persisted floor, KV, Memory state and Memory metadata before reserving a new batch. Never advance from a hint below an existing revision.

| [Required tests](tests/dd_storage.py) | Independent evidence |
|---|---|
| routes, maxima | Match Python length-prefixed SHA-256 for all 32 shards. Keep all 34 owners open through aggregate checkpoint. Check exact BLOB, TEXT, revision and rowid values. Resume from the highest revision even when the stored floor lags. |
| prefixes, reject | Compare every stock shard initialization prefix in DELETE, cold WAL and live WAL with stock DDL. Preserve metadata and keys. Reject unsupported sources, bad singleton, traversal, invalid shard and directory links. |
| race | Six simultaneous new owners on the same shard. Require all keys and the six distinct revisions returned inside their commits. |
| creation, migration_wal, resize | Interrupt journal and database writes, sync, unlink and WAL writes on disposable fixtures. Recover the two-preimage journal after interrupted seeding. Compare stock reopen, integrity and byte-exact checkpoint completion from short base files. |
| rebuild | Preserve existing cache rows on restart. Retire a clean disposable cache, reopen and require empty cache with unchanged shard contents. |

The [shared pager](PAGER.md#control-first-open) starts with three cache pages and twelve shard pages and accepts bounded [mutable overflow](#mutable-overflow-and-reuse). Initializing an existing shard validates the supported primary indexes. Arbitrary SQL, multi-level cache table branches, live replacement of a cache file, native asynchronous shutdown and general reset remain outside this gate. These are serialized callers. They close their owned handles directly without dispatching workers. The independent rollback cache trace remains separate.

### Prepared DD cache operations

Both profiles require `source scripts/reference.sh && /usr/bin/python3 -B tests/gate.py dd-cache` after building. [The staging script](scripts/dd_cache_stage.py) selects the pinned DD JS bridge operations 8–10, packet codec and [storage functions](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose#L1078-L1130). Run them through the actual storage initializer, typed memory64 bindings and the same live WAL reader and writer as KV. Only the explicitly managed cache connection accepts those statements. Each mutation acquires WRITE, rechecks the current image, stages the existing table and primary index and publishes one commit. The prepared pages must match the image used by the frame encoder. No-op DELETE publishes nothing. An ambiguous I/O failure retires the owner.

| [TestCache](tests/dd_cache.py) | Required comparison |
| --- | --- |
| bridge, expiry | Compare all five selected columns in DD's binary result format with stock SQLite. Check rowid-preserving overwrite, header pairs, BLOB including empty and NUL, namespace isolation, missing DELETE, NULL, future and elapsed TTL. DD maps nonpositive input TTL to NULL on put. A stored integer expiry at or before the wall clock triggers cleanup on lookup. |
| race | Pause after an expired SELECT. A stock writer replaces the row. DD's unconditional DELETE can erase a fresh response. Compare that outcome with stock SQL. Separately try an explicit conditional DELETE in a staged caller only. The opt-in predicate `AND expires_at_ms <= ?` uses the original read time under WRITE. Require the exact refreshed BLOB and unchanged WAL for NULL and future replacements. A still-expired replacement must be deleted. Consumer adoption is pending. |
| revision, readers | Compare observer transitions with PRAGMA data_version across uncommitted, rolled-back and committed stock updates. Keep both stock and Goose readers pinned across replacement. Refuse stock TRUNCATE until release, then delete in a fresh WAL generation. |
| cancel, bounds | Cancel a registered statement before stepping, close with pending work, reject stale handles, wrong target and malformed bindings. Cross the local cell boundary at 4012/4013 bytes, check both sides of 12 KiB, accept a 512 KiB body and reject one additional byte. Check the example key boundary of 995 bytes and the 4096-byte text bind cap. Require unchanged WAL on rejection. Capacity depends on other columns, rows, record encoding and index occupancy. |
| large_recovery | Cross the compact extent with a 512 KiB response. Reopen without SHM before and after the boundary, with a torn page-one commit and with the full WAL. Check exact bytes and stock integrity. |
| interrupted | Trace six WAL writes on a three-page insert. Kill at each write and sync, inject ENOSPC on final payload and EIO on sync. Compare Goose recovery to a cold stock sibling and integrity_check. A complete frame may survive without a successful reply. |
| front, admission | Run the pinned HTTP parser, [front lookup, variant and store code](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_server.goose#L698-L924) and HTTP serializer with a supplied deployment ID and buffered worker response. Check GET and HEAD, repeated Vary fields, authorization, cookie and method bypass, namespace isolation, s-maxage precedence, expiry and non-shareable responses. |
| suspended | Stage the [DD JS request-key and completion branches](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_js_http.goose) with explicit suspension points. Disconnect by changing stream ID, drain the detached job, reuse its slot and inject a late result. No mutation or key leak is allowed. A valid delayed response can replace a concurrent fill while a pinned reader still sees that fill. |
| mixed | Seed 0xCA6DFF2 selects 240 stock and Goose actions across 18 possible keys, with a fresh process for every Goose call. After each action compare rowids, keys, status, headers, body bytes, vary and expiry against a separate stock-only database and run integrity_check. Require six stock TRUNCATE checkpoints. The bridge test checks the wall-clock update field separately. |

These deterministic tests supply requests and buffered completion events directly. They omit the transport, JS executor, streaming codec and native scheduler. The JS bridge reports a failed get as a miss. The raw SQL checks must also pass. No standalone cache store, automatic rewrite of DD's cleanup SQL, larger cache tree, asynchronous SQL dispatch or power-loss guarantee is included.

### DD observer and invalidation

Run `source scripts/reference.sh && /usr/bin/python3 -B tests/gate.py dd-observer` after either profile. [The trace](tests/dd_observer.py) drives the AOT candidate and a separate persistent, read-only SQLite 3.46.1 connection. All comparisons use the same disposable WAL shard. [The source extraction](scripts/dd_observer.py) keeps DD's memo_version, FetchJob and storage types, ready-shard lookup, pending-write registration, release before continuation and StorageToken grant. It isolates the KV branch, aborts on missing fixture setup and leaves native queue dispatch and script execution outside this gate.

[The auxiliary pager](sqlite/sql_observer.goose) opens distinct descriptors under the existing directory grant. Verify database, WAL and SHM identities against the original owner. Data handles are read-only. A writable shared mapping allows a SQLite reader mark. The owner retains the auxiliary DMS lease until close. Each sample makes one nonblocking pin attempt, confirms both header copies and releases the pin before changing the last accepted token. It never waits on a writer statement. A busy or invalid observation returns −1. An uncertain unlock disables hits through close.

Match [SQLite data_version](https://sqlite.org/pragma.html#pragma_data_version) on this bounded WAL path. The first valid sample starts at 2 on the pinned oracle. Compare versions only within the same observer lifetime. Compare the complete validated WAL-index header, including salts, end mark and commit checksums. Advance once per observed change, even when several commits occurred between observations. A data-only update with no floor bump must invalidate. A rollback or ordinary backfill without a changed publication must preserve the token. A generation reset may invalidate even with identical rows.

| Linux L27 function | Status and required behavior |
|---|---|
| sql_observer | Bound. Return the owner ID after lazy attachment. Reuse the reader until close, then reject the retired ID. |
| sql_version | Bound. A pending registration, unavailable reader mark or failed sampling returns −1 without consuming a transition. |
| sql_pending_write | Bound on the serialized executor. Register +1 before making a write visible and release −1 once before continuing, including cancellation. Underflow or overflow disables hits. |
| sql_memory_pending | Bound on the serialized owner. A separate word adds twice the registration delta before checking the local reader bit. |
| sql_memory_pinned | Bound. Test bit zero after registration and defer the callback while it is held. |
| sql_memory_try_pin | Bound. In one serialized operation change exactly zero to one, deny the pin when any work is queued. |
| sql_memory_unpin | Bound. The final owner subtracts one exactly once and notifies waiters if the old value exceeded one. Test transfer and cancellation. |
| dd_db_checkpoint | Bound for explicitly enabled state shards with checked reader exclusion. |

TestObserver requires persistent descriptor and mapping lifetime, external writes and resets, local commit suppression until both pending jobs drain, cancellation including delayed completion after reopen, independent owners within and across processes, a writer-side pinned statement, contention misses and a seeded 80-step schedule. A single serialized owner processes all events. Direct concurrent access to this process-local registry is unsupported. Native worker handoff must route to that owner with generation-checked IDs or provide verified shared synchronization. The full-server gate remains blocked.

TestLane takes the original scheduler's version sample before the bound SELECT of one non-deleted worker_kv value. Run the query through the same worker and pager, then pass the granted token to Scriptw's original KvRows, remember_kv and read_local_kv functions. Only the exact DD statement is eligible. The statement owns the BLOB through row consumption or finish, within a 4096-byte buffer and the stricter existing local record limit. The binary result must match an independent stock SELECT. A tombstone yields no row. No token may be granted on a failed lookup.

| Required TestLane evidence | Contract |
|---|---|
| stock, local | Match empty and binary values. Deny wrong binding boundaries, suppress queued writes and preserve reads after rollback. Invalidate on external and local publication, TRUNCATE and owner replacement. |
| capture | Race the pre-read sample with a stock commit. A stale or suppressed observation cannot authorize a hit. Reader contention forces a miss. |
| payload | Compare a 3840-byte value, tombstone it and fetch a 4097-byte stock overflow value. Reject 12289 bytes without partial output or a cache grant. |
| failed_release | Inject EIO at the auxiliary mark unlock. Disable cache hits until close, preserve primary reads and recover with a fresh owner. |

### DD Memory point ownership

The same dd-observer command requires [TestMemory](tests/dd_observer.py). [The trace](tests/dd/points.goose) drives DD's actual memory_point and memory_items get, memo lookup and save, Scriptw row reuse, follow-up validation, scheduler registration, memory_blocked, next_waiter, end_memory and release logic. The projection replaces VM errors with rejection, supplies typed job input, and uses Linux eventfd, poll and drain for dd_notify. The server itself remains unlaunched. Use [Linux 273df6a](https://github.com/mewhhaha/goose-linux/tree/273df6a36e2825b56a779662c2440322003c4df0/src/linux) wakeup, socket and poll modules over the existing runner.

| Test | Required outcome |
|---|---|
| point, race | Compare a two-column integer and nullable BLOB lookup with stock, including missing metadata, tombstones and binary values. Reject invalid binding boundaries, pending writes, reader contention, stale owners and commits between observation and lookup. |
| notify | A local pin blocks queued snapshots. A lane trap wakes through the actual eventfd once with waiters. Cancellation before local abort leaves it quiet. Serve remaining callbacks in arrival order. |
| transfer, revision | Validate the entity before transferring the lane revision. Register before unpin. An already-running scheduler needs no extra wake. Recheck the revision after the bound get and reject mixed replies. Release on error or cancellation. |
| counter | Compare 100 seeded register, pin, release and cancellation transitions with a separate state model. Invalid decrements and double releases block admission through close. |

The submission owner must call each release once. The ABI names a connection, so a caller cannot authenticate a lane using just this handle. Force all operations through the serialized scheduler. Invalidate scheduler memo tables before reassigning a shard to a different connection because observer versions are connection-local. Prefix listings, Memory writes through this owner and cross-instance or native threaded access remain unsupported.

### DD owner checkpoint

The checkpoint-enabled DD owner may race a stock first opener before SHM
initialization. If cold recovery returns Busy, drop partial leases and retry
attachment within one 500 ms delay budget. Preserve rejection, I/O error
and uncertain outcomes. An exhausted budget returns an open failure.
Require `dd-checkpoint` cases `attach_busy` (observe two exclusive DMS
conflicts before release, read the stock revision, checkpoint and reopen),
`attach_timeout` (sustained contention, unchanged files, successful new
owner) and `first_open` (48 overlapping stock and DD starts on fresh copies).
Keep the original seeded mixed reset sequence as a separate required test.

Run `source scripts/reference.sh && /usr/bin/python3 -B tests/gate.py dd-checkpoint` after either profile. [The original DD checkpoint caller](scripts/dd_observer.py) and direct handle calls use [the same owner](sqlite/sql_checkpoint.goose). DD maps success to 0, BUSY and LOCKED to −2, and other checkpoint failures to −1. The disposable checkpoint and control modes opt into writable base handles on top of the existing write capability. A database opened without these permissions stays ineligible.

Keep the primary and auxiliary shared DMS leases. Acquire WRITE, CKPT and RECOVER together, then all WAL-dependent slots. Exclude slot zero only while changing the base. On conflict drop every acquired lock before waiting, with a 500 ms budget. Unlike stock, a BUSY result does not backfill partially. Verify names, schema, frame checksums, exact physical length, index and durable base. [Live publication](sqlite/live_reset.goose) keeps lookup entries and iChange, rotates salts and publishes copy two, reset counters, then copy one under barriers. Truncate and sync before success. A checkpoint-enabled writer encountering a fully backfilled nonempty WAL releases its loan, rechecks the end under reset locks, resets the verified generation and acquires a fresh snapshot.

| TestCheckpoint evidence | Required behavior |
|---|---|
| truncate | Compare base bytes with stock TRUNCATE on an independent twin, repeat on an empty log, invalidate the observer, commit through DD again and reopen across stock writes and integrity checks. |
| busy, refusal | Deny live statements, loans, pins, queued jobs, WAL-dependent readers, unsupported files, missing grants and stale IDs. Preserve file bytes and retain both leases on busy. |
| dd | Run DD storage_checkpoint_json with a real shard. Require the shard reset and aggregate failure for unavailable control and cache databases. |
| faults, interrupt | Inject write, truncate and five sync failures, plus process kills during copy, synchronization and reset. Require stock reopen of all tables and indexes. |
| live_cuts, waiting_writer | Keep a stock connection open across eleven SIGKILL points, including paired-header interruption. Race a real stock UPDATE with the stopped process, kill the checkpointer during SQLite retry and compare stock integrity and rows. |
| mixed, reset_sequence | Compare stock and Goose writers over 30 seeded operations, idle connections, a pinned WAL snapshot, database-only pins through reset, FULL restart and the next commit. |

This gate requires initialized bounded state shards. It excludes initial creation through checkpoint, arbitrary layouts, incomplete physical tails, autonomous repair of a torn header with other owners still live, full-service JSON success and device power-loss claims.

### Bound DD KV writes

After either profile run `source scripts/reference.sh && /usr/bin/python3 -B tests/gate.py dd-write`. [TestBound](tests/dd_write.py) runs the opt-in `disposable-write` mode in a temporary directory. The CLI and ordinary DD open keep their read-only defaults. [The harness](scripts/dd_link.py) stages the pinned kv_batch_begin, kv_write_params, KV_UPSERT_SQL, kv_batch_end and stale benchmark sequence. It extracts the KV arm of sql_worker, excluding Memory dispatch and the queue. It uses DD's own BEGIN IMMEDIATE, db_batch, COMMIT, error rollback and output clearing. This tests a synchronous worker body only. No scheduler, worker thread or HTTP launch is implied.

[The writer](sqlite/sql_write.goose) opens the existing WAL for write and keeps the base read-only. It accepts an exact committed prefix or a zero-byte WAL. A nonempty fully backfilled WAL requires an external reset unless the owner also has a checkpoint grant. Hold WRITE, shared checkpoint guard and the reader mark across the entire loan. Compute the local floor from the protected snapshot. Collect typed parameters in owned storage until commit. Stage one ChangeSet through the shared pager and return output only after WAL sync, index publication and successful unlock. A failed or cancelled loan before publication discards all buffered rows. Retire the connection on uncertain publication. Recovery may observe a complete commit without a reply. Never retry such a batch automatically.

Accept one reservation of 1–256 positions, ordered bound upserts ending at remaining=0 and the final floor read. Limit SQL to 512 bytes, KV values to 12288 bytes, copied text fields to 4096 bytes each and all field bytes per transaction to 65536. Serialized rows and indexes must fit the [mutable overflow and tree limits](#mutable-overflow-and-reuse). The DD sequence supplies TEXT keys and encoding, BLOB values, integer deletion flags and integer revision offsets. A repeated version on the immediately preceding key changes zero rows, causing DD to roll back. Other out-of-order sequences are rejected. Arbitrary SQL, general transaction-local queries and scheduler cancellation are outside this gate.

| Required TestBound evidence | Contract |
|---|---|
| worker, growth | Exact DD framed reply, repeated key, tombstone, embedded NUL, table split, first commit after TRUNCATE, independent stock reopen and legacy edit |
| mixed, handoff | Stock and Goose readers retain snapshots. A second stock writer sees BUSY. A waiting Goose writer uses the committed stock floor |
| abort, invalid | Stale benchmark, cancellation by active close, wrong-owner commit or rollback, stale token, incomplete batch, invalid types, capacity and overflow leave no acknowledged effects |
| random | Deterministic interleaving with stock writes, coalesced positions and independent stock re-execution. Compare all six tables including rowids, PK lookup, recovered bytes and integrity after each transaction |
| bounds, cold_write, writer_busy | 256 revisions and 65536 copied bytes exactly, one byte too many, first-owner SHM recovery, bounded Goose-versus-Goose contention and retry after cancellation |

[TestInterruption](tests/dd_write.py) drives the same memory64 executable. Require the syscall trace to show eight frame writes, sync and a subsequent writer unlock on a four-page commit. Derive the unlock injection ordinal from the trace. `kill` interrupts on entry to each frame header or body write, sync and post-publication unlock. `fault` injects ENOSPC at the eight writes, a zero-length last write, and EIO at sync and unlock. Verify no success reply, expiry of the failed handle, release before process exit on reported errors, exact WAL prefix, a pinned stock reader, a new live reader and independent cold stock reopen. Check rowids, versions, index and integrity. A complete WAL commit can survive cold recovery while its unpublished revision remains invisible to live readers. The scheduler must treat loss of the owner as an uncertain outcome and reconcile before replay. A killed process and injected errors do not model volatile controller caches, actual power loss, torn sectors or directory durability.

Both CI profiles also run [the prepared full DD server check](scripts/dd_server.py) with pinned [Scriptw cb96273](https://github.com/mewhhaha/scriptw/tree/cb962733e4f40def15579b6a2e6d3d95ac45300f) and DD’s own prepare-scriptw script. Stage the same typed forwarders in a disposable copy. Require direct memory64 compilation, exact provider signatures, zero remaining SQL or memory helper imports and the typed dd_notify boundary. This check stops at Wasm. The executable owner and cache gates above use wtime-aot.

Run `./scripts/dd-launch.sh /path/to/goose-linux` with a private checkout containing [5a66fd2](https://github.com/mewhhaha/goose-linux/tree/5a66fd24474949f6e892d2d2bd07352cfe92c3c8) for the separate native link diagnostics. Archive only this revision, compare both L27 inventory files byte for byte and apply Linux's server platform installer and large-host registration hook to a staged server with pinned DD and Scriptw in both profiles.

| Full server diagnostic | Required failure, no ELF |
|---|---|
| L23 original source | All 22 signatures. First unresolved native import env.sql_open(i64,i64) → i64. |
| L44 platform and shared Linux completion | Require no SQL, memory helper, signal, exit or completion imports. Verify the exact fused math, guest interrupt and CPU pinning signatures against L42. First unresolved native import env.dd_guest_reset(i64,i64,i64,i64) → i64. |

A changed failure or a linked executable requires reassessment. These controls give no runtime credit for full-server launch, non-SQL host services or concurrent use of the serialized registry.

### Registered native DD storage

After the regular direct build, use private checkouts containing [Linux L55](https://github.com/mewhhaha/goose-linux/tree/45dcc259855d6fc68da6fc31ab369690bdf74000), [goose-https a8d46e9](https://github.com/mewhhaha/goose-https/tree/a8d46e9d831c6124d798c6377eb02ffaaefc8994) and [goose-codecs eebb064](https://github.com/mewhhaha/goose-codecs/tree/eebb064cd85299176fb1c410e9edee93063731c3). Run the diagnostic and the strict server check separately.

```sh
./scripts/dd-registered.sh /path/to/goose-linux --check-blocker /path/to/goose-codecs --https /path/to/goose-https
./scripts/dd-registered.sh /path/to/goose-linux /path/to/goose-codecs --https /path/to/goose-https
```

[The selector](scripts/dd_registered.py) supplies the local SQLite worktree to a temporary archive. Require the audited 22 memory64 signatures, stock SQLite source check, direct goosew wasm-direct and wtime-aot x64 compiler traces and ELF checks. The separate probe executable must pass both profiles in diagnostic mode. The command reports cold host and probe compile times separately for each profile, excluding SQL preparation and the stock oracle. Reproduce with the first command and compare its `registered cold builds` output. Default CI lacks these private inputs.

Require fragmented gzip encoding and trailer validation, 32 real Scriptw replies on two native lanes with a shared core and clean reset, rejection of a late module, real KV suspension, expiry, cancellation reply and lane reuse after an independent stock commit. Check typed SQL results, strict observer transition, stale observer refusal, child joins, TRUNCATE and stock integrity. The core receives neither an observer nor a database handle. Require the single-owner and four-worker tests below.

The strict command at these pins fails because the server lacks `evp_digest`, `evp_hmac`, `evp_gcm`, `evp_pbkdf2` and `evp_hkdf`. The diagnostic requires exactly those missing signatures and no full server executable. HTTPS registration is unarmed. No outbound request is exercised. Omitting HTTPS adds six unresolved HTTP functions. Omitting both paths in diagnostic mode runs a negative control with three additional unresolved encoder imports and explicitly skips encoder coverage. The earlier dd-launch control omits guest reset. [The independent D33 link](LINUX_ABI.md#separately-pinned-launcher-and-persistence-checks) selects newer WebCrypto registrations. Neither gate establishes full server readiness.

### Serialized batch ownership

`dd-write` requires TestBound.test_grouped in both profiles. Admit only a contiguous prefix in registration order on a shard, with the same operation kind. Memory point reads own an individual callback registration. Validate every stamp before assigning positions. Reject incomplete, stale, mixed and reordered requests or acknowledgements without partially releasing members. A queued cancellation withdraws its registration. After claim, cancellation suppresses only that lane's delivery and the whole group retains ownership until the transaction ends. Pending writes behind the group continue to suppress observer hits. Memory admission waits for a prior point pin, then excludes new pins until completion or cancellation. Verify both release paths, exact version visibility and unchanged stock bytes.

For grouped Memory acknowledgements, `lanes::finish_memory` validates the leader serial, generation, ordinal, total length and every little-endian frame boundary before releasing any member. Accept DD's rejected-command sentinel and require an empty buffer on confirmed rollback. Return all response endpoints together. TestBound.test_grouped rejects partial headers, partial payloads, trailing data, reordered leases, wrong tokens and duplicate completions. Keep observer suppression and pin exclusion until the complete receipt is validated or the generation is retired.

The dispatcher must map a logical shard to a process-local connection after fork. Keep the supervisor's observer, Memory grant counters and stamps local. Resolve an outcome before advancing the shard queue. Worker loss during a write requires retiring the affected generation and independent reconciliation before retry. The serialized inbox by itself does not launch any SQL worker.

### Suspended native KV writes

[The serialized inbox](sqlite/lane.goose) admits one outstanding operation per Scriptw lane on a supervisor-local connection. Only the owner may claim a single job, finish it and release registrations. A stamp includes the generation, lane and a nonrecycled serial. Stopping blocks admission and withdraws queued work. A claimed operation must drain. A lost connection or unknown outcome retires the owner and prohibits successful delivery. Do not retry a write on receipt loss.

Default CI requires TestBound.test_inbox in `dd-write` in both profiles. Exercise all eight slots and invalid bounds, a duplicate owner, wrong operation kind, stale and duplicate claims and completions, pending observer suppression, a busy drain, generation reuse and retirement, with unchanged stock WAL and a fresh connection. This test does not launch native workers.

The private [registered diagnostic](#registered-native-dd-storage) additionally requires [real suspended KV puts](tests/dd/native_lanes.goose). Compile actual JS through DD's Scriptw compiler, park on the KV operation and use Linux's registered reset, native core, completion descriptor and reply parser. After fork, open one existing stock WAL shard in the supervisor. The probe alone grants write access for that open. Capture the actual binding, key and value, use DD's parameter and batch functions and dispatch its KV worker branch on the serialized owner. The probe controls the queue and event order. This one-shard phase is separate from the [four-worker test](#four-worker-sql-dispatcher) below.

All four [stock comparisons](tests/dd_lanes.py) cancel a queued put, deliver a KV rejection, reuse the lane and retire two suspended lanes with queued batches. Join the old core and discard its templates before compiling the replacement. Both old envelopes must be inert even with the same lane in use. A stock reader pins revision 100. The only permitted mutation stores the new generation's bytes at revision 101. Check stock integrity on a cold copy of the database and WAL without SHM.

| Case | Proof required |
| --- | --- |
| handoff | Claim once, complete once and resume the correct guest to produce its HTTP success response. Reject a duplicate completion. |
| cut | Kill the owner and core after commit before delivery. Reap the orphan. Require a single visible update and no response. |
| drain | Stop after BEGIN IMMEDIATE and the mutation. Cancellation must leave the loan and pending marker intact. Require SQLITE_BUSY from a second writer, then commit and suppress delivery before shutdown. |
| sync | Inject EIO at WAL sync. Require failed dispatch, stale observer, no new admission and no success. A live stock reader still sees revision 100 after ending its transaction. A cold copy can recover 101. Reconcile independently before deciding whether a retry is safe. |

This immutable-generation test uses separate control points for cancellation and completion. It does not establish concurrent in-process SQL safety, asynchronous multi-shard scheduling, exactly-once network delivery, controller-cache persistence or device power-loss behavior. The replacement command remains blocked.

### Four-worker SQL dispatcher

The private [registered diagnostic](#registered-native-dd-storage) stages [DD's worker queue and scheduler branches](scripts/dd_batch_stage.py) with a [controlled supervisor](tests/dd/dispatch.goose). Preserve DD's worker startup, submit, poll, drain, notification, waiter ordering, adjacent write coalescing, revision reservation, transaction branch and Memory point lookup. Adapt the queued DB field to a logical shard, resolve a worker-local connection after fork and close it before delivery. Restrict the probe to one fixture deployment and four disposable WAL shards. Only the probe grants writes. Barriers control ordering around SQL and publication.

[The independent harness](tests/dd_dispatch.py) requires four different worker PIDs simultaneously holding the four shards, exact floors 100 through 103 and a separate native Scriptw core. Park three guest requests. Route both KV puts and the Memory point to shard zero. Claim the two puts in arrival order on lanes 1 then 0. Cancel the first after dispatch. Both positions remain reserved. Suppress observer hits until completion, reject duplicate receipts even after the next claim and require a competing stock writer to see SQLITE_BUSY. A pinned stock reader must keep revision 100 while a fresh reader sees committed data.

| Schedule | Required outcome |
| --- | --- |
| normal | Persist one coalesced value `last` at revision 102. Advance the observer once. Return the Memory point at version 91 and require SCRIPTW_RELEASE_READ before restoring pins and verifying the guest's HTTP body. |
| rollback | Reject malformed trailing input after the upsert. Roll back the revision floor and value to 100 and `previous`. Keep the observer unchanged. |
| cancel | Cancel the dispatched Memory read. Drain its result, discard the callback and restore the pin exactly once. Preserve the KV commit. |
| lost | Kill the worker inside the write transaction. Require host failure without a completion. Recover revision 100. |
| lost-after | Kill the worker after commit and before completion. Require the same host failure. Recover revision 102 without replay. |

For both loss schedules launch the **same** native mode as normal. Only the worker waits for the test barrier input. The harness signals its pidfd after checking child and ELF identity and leaves stdin open. The supervisor waits on the real completion descriptor. A 25 ms poll interval plus a 1 ms timed queue wait lets the Linux host check its children even when there is no completion. A healthy worker held for 120 ms must survive. Require host failure within four seconds after SIGKILL, no delivery and zero remaining children before cleanup. Inject late success and rejection tokens from the previous write on the real queue during a Memory read. Neither can release its registration or contaminate its result.

### Reconciliation on restart

After every schedule compare the database and WAL without SHM against stock. The harness launches a fresh process with the original prior and intended revisions, never the outcome. [The owner](sqlite/sql_owner.goose) checks one coalesced KV key, row version, exact bytes, encoding and shard floor under one reader mark. Require a stable observer across reconciliation and the four-worker guest lookup. After a post-commit kill independently change bytes, row version, encoding and floor in stock SQLite. Each mismatch must yield only `diverged` and leave the WAL byte-identical. Require stock TRUNCATE, reopen and integrity checks on all four files. Memory bytes and other shards must remain unchanged.

Default `dd-write` requires TestBound.test_reconcile in both profiles. Check missing, prior, published and superseded revisions with embedded NUL bytes, stale handles, pending writes and an outstanding statement. Refuse invalid evidence. A match identifies the current state only. It cannot attribute a write to a particular caller. Do not replay or acknowledge the original write on that basis.

The host retires the entire generation on detected child failure. The harness controls process restart. Per-worker replacement, durable intent ownership, hung-worker policy, arbitrary bindings, full HTTP dispatch, general SQL, unrestricted WAL reset and device power loss are unverified. Keep Gate B blocked.

### Opening an idempotent Memory callback

The memory64 owner accepts DD's exact saved-result lookup and the opening `memory_items` UNION ALL query. Return the saved result as a BLOB, including zero-length values. On a miss, read the revision and items from a single pinned snapshot. Return NULL and the revision first, falling back to zero for absent metadata. Sort live item keys by SQLite BINARY order. Return up to five pairs, preserving DD's fifth-item continuation sentinel and the NULL value for data over 4096 bytes. The mutable layout requires one leaf for each Memory table. General range scans and callback list pagination are outside this gate.

Both profiles require TestOwner.test_memory_open in `dd-sql`. Compare the complete binary row frames against stock, including missing entities, deleted items, binding isolation, unsorted insertion, Unicode, empty and embedded-NUL keys, truncation and binary command results. The WAL must remain byte-identical. This read gate alone does not exercise guest dispatch or delivery.

### Grouped Memory writes on native workers

Run the [registered diagnostic](#registered-native-dd-storage) after `./scripts/check.sh fast` or `./scripts/check.sh release`. The command rebuilds a separate [stock DD consumer](scripts/dd_stock.sh) at each optimization level. The [test](tests/dd_mutations.py) feeds SQL from the pinned DD `apply_memory_group` and `memory_step` to stock SQLite, including its BEGIN IMMEDIATE, SAVEPOINT, ROLLBACK TO, RELEASE and COMMIT statements. Use the same six-table state and [five-command trace](tests/dd/group_trace.goose) for the Goose worker.

* Enter at the ready-to-commit callback boundary on shard 12. Use DD's pending-commit predicate, adjacent grouping loop, ordering, positions, serialization, worker queue and completion descriptor. Validate 2–8 envelopes, at most 49,152 bytes per payload direction, key boundaries and every route before decoding. Only the probe enables writes. No connection, observer or local pin crosses fork.
* The [typed adapter](tests/dd/mutations.goose) uses [the same selected DD commit decoder](tests/dd/group_source.py) and typed page savepoints as the rollback gate. The [memory64 owner](sqlite/sql_write.goose) borrows its existing WAL writer, stages accepted commands over previous changes and publishes the entire page set once. A rejected child restores its floor. A replay can return the original result without reserving a version. A replay-only group must leave WAL bytes unchanged.
* Keep pins excluded and observer hits suppressed through completion. Cancel one lane after dispatch and another after SqlDone arrives. Drop their responses and socket actions while retaining their original positions, idempotency results and outbox effects. Release each registration once and reject duplicate acknowledgements. Rollback of the outer transaction must publish no result rows or actions.
* Compare all six tables including rowids, BLOBs, saved results, ordinals and effect IDs. Check the four new outbox timestamps against the execution interval. Require the stock group and the complete delivery to agree on floor 7, three fresh commands, one rejected item and one replay. A pinned stock reader sees floor 4 through commit. A second writer must report SQLITE_BUSY during the writer loan.

| Schedule | Live state | Independent restart from DB and WAL without SHM |
| --- | --- | --- |
| Complete or selectively canceled | Floor 7 | All three saved results at revisions 5–7 |
| Reject the outer group after staging | Floor 4, WAL unchanged | Prior state |
| Kill after staging before WAL write | Floor 4, WAL unchanged | Prior state |
| Kill after first frame | Floor 4, unresolved tail | Stock sees floor 4. Goose refuses attribution while the trailing frame remains |
| Kill after sync before publication | Floor 4, unresolved tail | Stock and Goose recover floor 7 |
| Kill after publication before completion | Floor 7 | All three saved results without resubmission |

Each interruption kills the actual worker via pidfd. Require automatic pool retirement, then inspect from fresh processes. A live owner can see an older index than first-owner recovery after sync. Neither a close-triggered checkpoint nor a retry is safe evidence of the original outcome. On isolated fixtures only, check the live stock close/reopen path separately from two cold copies taken before close.

The owner takes a shared WAL writer-byte lock while checking a single reader snapshot against the physical end of the WAL. A busy writer, extra frame, unsupported layout or invalid owner returns `Unavailable`. For commands require a known prior floor and an ordered set of fresh, distinct keys with exact BLOB results and consecutive revisions. A subsequent stock transaction may advance the floor beyond the last command. TestBound.test_commands requires `Retained` only if all original command keys, revisions and result BLOBs still match. This permits reading saved results. It says nothing about the latest entity state or delivery of effects. A partial, altered or missing command must diverge. A live writer or unpublished tail still yields `Unavailable`. Never replay the original group to resolve ambiguity. Default `dd-write` requires TestBound.test_commands for prior, busy, published, conflicting and missing command evidence. TestBound.test_grouped also checks rejection of mixed KV and Memory admissions.

### Compiled Scriptw Memory callbacks

With codecs enabled, both registered profiles also run [eight HTTP schedules](tests/dd_callbacks.py) through [two real JS fetch handlers](tests/dd/callbacks.goose). Use the [Linux L55 host adapter](https://github.com/mewhhaha/goose-linux/blob/45dcc259855d6fc68da6fc31ab369690bdf74000/integration/shard_sockets.goose) unchanged for request parsing, socket readiness, cancellation and compressed delivery. Start the Scriptw core, four SQL workers and two encoders before listening. Only the supervisor owns the accepted loopback connections. Without codecs, explicitly skip these eight schedules. The codec-free run cannot satisfy this requirement.

Both handlers call `env.M.get(...).atomic`. Route entities 73 and 86 independently to shard 12, read counts 10 and 20 through DD's Memory begin path, suspend on the resulting commits and group them in order. Check each generated put, idempotency key, serialized result and counter effect before proceeding. Supply those exact guest bytes to the separate [stock DD consumer](tests/dd/consumer.goose). Require its SQL transaction and the Goose page transaction to agree on all six tables, including rowids, typed BLOBs, effect IDs and ordering. Bound new effect timestamps by the observed run interval. Require stock `PRAGMA integrity_check` to return `ok` on live snapshots, independent cold images and reopen.

| Schedule | Required result |
| --- | --- |
| complete | HTTP 200, gzip chunks and trailer for each of 11 and 21. One group advances floor 4 to 6, with two commands and two effects added. |
| half-close | FIN after publication ends the request side. Deliver both complete replies. |
| disconnect, both | Reset one or both peers after publication. Observe cancellation before allowing SqlDone. Exclude pins and suppress observer hits until the receipt drains. Retire each reset guest, respond only to surviving peers and retain both committed effects. |
| writing | Kill the worker before WAL writes. No replies, unchanged bytes and prior evidence. |
| frame | Kill after the first frame. Refuse attribution on a trailing frame. Stock independently recovers the prior state. |
| synced | Kill after sync before publication. The surviving index exposes floor 4. Report unavailable there. Independent first owners recover floor 6. |
| published | Reset the first connection and kill the actual worker before completion. The pool exits, neither lane delivers and both saved results survive. |

Keep a stock reader pinned at floor 4 across each barrier. Take independent disposable database and WAL copies without SHM before the last live connection closes. The outside test controller retains the original proposal results. A fresh process checks both expected command keys, ordered revisions and saved values under one evidence snapshot. Reversed evidence must diverge. Only after positive attribution may read-only guest requests resume from DD's saved results. Check their response bodies and require database and WAL bytes to stay unchanged. Independently reopen a cold copy with the pinned DD SQL caller and stock SQLite, verify the two replay frames and compare all tables again. Never feed a lost commit back into the queue.

This is a staged single-shard probe with controlled admission and barriers. The HTTP routes, binding and prior floor are fixture inputs. The outside controller survives the child failures. General scheduling, loss of that controller, later intervening commits, mixed replay groups, external outbox delivery and exactly-once network delivery remain outside this gate. The [admitted executable](#admitted-persistent-dd-executable) also exercises intervening stock writers and the external supervisor. A conflicting result or an unresolved WAL tail must continue to block resubmission. General SQL, concurrent WAL reset, real device power loss and a production cutover rehearsal remain separate release requirements.

#### Local Linux x64 verification for this checkpoint

Use two clean source trees, one per profile. Set `GOOSEW_DAEMON=0` and point `XDG_CACHE_HOME` at a fresh directory for each. Only verified source and tool archives were reused. The registered diagnostic ran separately with the Linux, codec and HTTPS pins.

| Local check | Fast | Release |
| --- | ---: | ---: |
| `./scripts/check.sh` with the indicated profile | 263 passed | 263 passed |
| Registered four-worker KV and point schedules | 5 passed | 5 passed |
| Registered grouped Memory schedules | 7 passed | 7 passed |
| Compiled Scriptw Memory HTTP schedules | 8 passed | 8 passed |
| Registered cold build, seconds | 24.246 | 41.022 |

These are single-run integration build times on Linux 6.18.64 x86-64 with glibc 2.41. Runs overlapped other test work. The strict server command stopped on the five missing crypto imports at the first profile with exit 1. The replacement command returned 2. No hosted CI or production readiness credit.

### Admitted persistent DD executable

Run after the direct build with local private histories containing [Linux L59](https://github.com/mewhhaha/goose-linux/tree/2e6084b41c638944f69b9021bc09fec5c42e05e9), [codecs](https://github.com/mewhhaha/goose-codecs/tree/95ad733dc568297299f85fda188fe53e69a72ba6) and [HTTPS D33](https://github.com/mewhhaha/goose-https/tree/3042625254846eb3784cf3823b240fa482407457).

```sh
./scripts/dd-registered.sh /path/to/goose-linux --composed /path/to/goose-codecs --https /path/to/goose-https
```

The private command runs both profiles on Linux x86-64. Use the regular prerequisites, strace, OpenSSL CLI, Git, patch and read access to the pinned provider dependencies. The [selector](scripts/dd_composed.py) requires Linux's positive server link, static ELF and import audit. Keep the original --help and --persist tests. L59 requires successful rollback unconditionally. Run the [admitted callback suite](tests/dd_admitted.py) on that same native.elf, checking its device and inode via the live process. Linux uses goosew v2026.6-2 and wtime-aot v0.14.0. D33 builds its own admission and watchdog with verified goosew v2026.6-5 and wtime-aot v0.15.0. Both use wasm-direct and the x64 backend. The stock oracle is external.

* Require the actual authorized /v1/deploy and /v1/admin/rollback paths. Start with empty control and cache files in a disposable directory, check public serving across generations, roll back to the first ID, verify the first response again after restart and run stock cold checks. Require 404 on a missing ID or another worker’s ID and 409 on an expired temporary deployment. Each rejection must leave the active version intact.
* Retain Linux’s warm rotation tests during compressed responses. Observe an authenticated deployment waiting for the response to drain and a rollback waiting for a socket reset. Check that the Scriptw core retires, both encoders survive, and the restored route serves the original bytes. Record all four SQL child PIDs before the first deploy and check them independently at each transition. Require that no SQL worker owns a server socket.
* Require a bound Scriptw deployment through the authenticated server, without a test control stream. Start four SQL workers before provisioning control or accepting connections. Pass one-based logical shard addresses only. The service owns schema initialization. A worker opens the existing shard, executes a request and closes its own handle before acknowledgement. Validate Memory routing and convert isolated commits with DD's own add_memory_commit. Validate the single reply envelope before publication and use the same savepoint and WAL path as adjacent callbacks.
* Use the public route to put and read hello on shard 00, and to increment count and emit counter once on shard 01. Verify the typed command, revision, payload and single pending effect after two calls. While the server is live, use stock SQLite to commit an external value and change the Memory count to 41. Require the new KV value and the original saved result 11 before and after a warm deploy, then restore the first source through authenticated rollback and check restart. Require a new core at each generation with the original SQL workers. Compare all six tables including rowids and effect time and require integrity on both shards. Reopen control and cache independently.
* Require pool retirement in the ordinary deployed server under two independent faults. Use a stock BEGIN IMMEDIATE to hold shard 00. Identify the blocked KV executor by its open database descriptor, begin another authenticated deployment and wait for the drain signal. Kill that executor by pidfd while it still holds the shard handle. Reject a deployment acknowledgement, verify a nonzero host exit and no surviving children, then compare all six tables and the original active source after restart. Repeat on shard 01 after committing a Memory callback. Peek only the first HTTP byte, reset the socket without reading the result, verify the durable receipt from stock and kill one idle SQL process. Require host exit without another request, cold retry of the same key, and no extra command, state revision or outbox row.
* The [test-only storage entry](tests/dd/admitted.goose) uses D33's signed policy, admission receipt and live generation descriptor. Reject a truncated policy in the external supervisor. Revoke another watch after admission and require that no storage files appear. Only the harness obtains disposable write grants. Never ship this instrumented executable.
* Require all eight Memory schedules above and six Linux socket schedules. The latter cover real Scriptw KV puts and gets, a parallel Memory point, reset before or after publication, loss of the writer or point worker and a new process reading the original or committed version. The outside controller verifies 43 admitted process starts including recovery. No command is reissued on receipt loss.
* After losing a published Memory group, start stock SQLite on an independent copy. Let one write change an unrelated KV value at revision 7 and a second replace the entity count at revision 8. During each writer loan require unavailable evidence. Between writes require retained results of 11 and 21 even after the live count becomes 99. Compare both command rows, outbox, all six tables and integrity on stock DD reopen. A changed saved result must diverge. Neither the database nor WAL may change during a read-only retry.

The server and controlled callback paths share the executable, dispatcher and storage owner. The deployment route uses a separate authenticated loopback invocation of the same binary. Both exercise real worker loss. The signed schedules cut inside WAL publication. The ordinary route cuts before a write lock or after publication. The external test driver checks full pool retirement and starts the next server. The controlled schedules select explicit routes and barrier positions. They do not certify arbitrary deployments, continuous watch enforcement while an operation is running, recovery from losing the external supervisor, outbox delivery, exactly-once HTTP delivery or device durability. Keep replacement blocked.

### Oversized deployment differential

The [deployment gate](tests/dd_overflow.py) adds the pinned stock DD executable from the loopback restart test and the [HTTPS deployment fixture](https://github.com/mewhhaha/goose-https/blob/bd0a340167ffc76c9d51b53e12c6bd4bc18a96f8/tests/dd/deployed.py#L164-L170). The HTTPS checkout needs this additional commit for fixture bytes only. Keep D33 for the provider link. Require SQLite 3.46.1 with dbstat. From the repository root run

```sh
./scripts/dd-registered.sh /path/to/goose-linux --composed /path/to/goose-codecs --https /path/to/goose-https --stock-dd /path/to/stock/dd_server
```

* Use deployed.mjs with SHA256 `4df1a7a7ed1d0df54ebf5af5c389f7af1c9c5ae5eb1c670fe0177c0cb6139c0d`, the default JS runtime, public fixture, no bindings, cache disabled and fixture.test:8443 in the egress list. Prepend VERSION first or second. Append a newline, two slashes and 4096 x bytes to the second source. Require 1510 and 5610 UTF-8 bytes. Request only the local version endpoint.
* Through authenticated stock DD, require the second public version, an intact page 9 with 4092 overflow payload bytes, successful restart and rollback to the first ID. Verify the exact stored columns, both source strings, pointers and integrity with independent stock SQLite.
* Require the same responses, exact history and active rows, page 9 and integrity from the composed native executable. Hold a stock read transaction across the second deployment. Require the original snapshot to survive, a busy checkpoint to return HTTP 503, the next snapshot to see the new deployment and a subsequent successful checkpoint. A 12289-byte source must return HTTP 503 and preserve both rows and public version. Restart twice and roll back to each ID in turn.
* Hand the candidate directory to stock DD. Serve the second public version, then roll back to the first and back to the second. Back up the live WAL with SQLite Online Backup, switch only the destination to DELETE, and require the offline Goose reader to match both typed records.
* In the disposable test build only, a private stdin selector pauses the existing pager inside the authenticated deployment or checkpoint request. Kill the server group before an acknowledgment. Exercise 17 cuts per profile covering the overflow frame header and body, commit header and body, WAL sync, index entry, both halves and copies of index publication, page one and page nine backfill, database sync, torn reset headers, counters and truncation. Require the previous version before the complete commit frame and the second version thereafter on process death. A complete unsynced frame surviving SIGKILL says nothing about power loss.
* Compare a separate stock first-open copy without SHM to the candidate restart with interrupted SHM. Require identical history, active pointer, integrity, served version, checkpoint and authenticated rollback after every cut. The shared [pager](PAGER.md#deployment-overflow) handles restart. No request is replayed.
* Require a separate completion marker per profile. Any missing test, invalid tool, changed HTTP behavior or assertion failure fails this gate. The regular composed gate reports this differential as unrun without --stock-dd. Full DD replacement remains independently blocked.

### Stock DD loopback restart

Run `./scripts/dd-restart.sh /path/to/goose-linux /path/to/stock/dd_server` on Debian 13 x64 after the direct build. Use the same Linux checkout as the launch diagnostic. The [L26 stock build](https://github.com/mewhhaha/goose-linux/blob/5a66fd24474949f6e892d2d2bd07352cfe92c3c8/SPEC.md#l26--stock-dd-deployment-and-rollback-into-the-direct-restart-path) must match SHA256 `38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179`. Only the independent stock server uses its native dependencies. [The restart test](tests/dd_restart.py) uses temporary data, a fresh private token and Linux's stock loopback fixture. Both direct profiles must pass.

Before the rollback sequence, [four first-start cases](tests/dd_restart.py) give the stock DD process first independent access to a newly provisioned control, a stock blank WAL and a stock partial schema populated by Goose, and a creation interrupted after four page writes with an armed journal. Require stock HTTP deployment and public serving, stock shutdown, Goose reopening without manual WAL seeding, integrity and typed restore checks, and stock restart and serving. Preserve the pre-migration history.

1. Deploy one and two through stock DD's HTTP API and observe two at /ok. Recreate the WAL through Goose after the stock process exits. Require unchanged bytes after a duplicate ID.
2. Save candidate three through Goose. Kill a Goose checkpoint during the second header copy at offset 48. Keep a stock connection open, check the active ID and all nine typed columns, complete TRUNCATE and check integrity.
3. Restart stock DD and require three at /ok. Roll back to two over HTTP. Reopen the WAL with Goose, reactivate one, verify three retained histories, checkpoint and observe one after another stock restart.

[The stock service test](tests/dd_service.py) starts from a stock WAL shard with state_floor at 23. Goose finishes the remaining five tables, opens a new cache and writes a routed text KV value at revision 24. Use stock DD’s default worker runtime to read that value through HTTP, write revision 25 and populate caches.default. Verify the exact on-disk rows, integrity and retained cache hit after restart. Stop the service, checkpoint, verify absence of sidecars and retire the cache only in the disposable fixture. Require a cache miss after Goose rebuild and stock restart with identical KV state. Scriptw does not expose the same Cache API in this fixture. While stock DD is serving, read its actual Cache API key with Goose, replace it, expire it, verify stock cleanup and explicitly delete a second replacement. Require a stock front-cache HIT from an entry filled by the candidate, a candidate HIT from a stock entry and a stock HIT after restart. Only stock DD serves these cache requests over sockets.

The same command runs [the composed native loop](tests/dd_native.py) with the pinned Linux L43 selector and its independent [wtime b7bbde5](https://github.com/mewhhaha/wtime/tree/b7bbde582cb0343fb404662cf60cf46708744858) guest build. Require traced direct compilation and a static native host. Start from an empty data directory. Goose creates the catalog and saves one before any stock connection. Independently compare the nine-column frame with stock and forward it unchanged with its expected active ID to a fresh supervisor in an empty directory. Replace one with two across an outstanding HTTP request. A pinned stock reader must keep one and block checkpoint. After release, interrupt a checkpoint and recover with a live stock reader. Require two from a fresh native supervisor and stock service, then Goose rollback and one from another native supervisor.

Use [Linux L46](https://github.com/mewhhaha/goose-linux/blob/5a66fd24474949f6e892d2d2bd07352cfe92c3c8/SPEC.md#l46--native-guest-ownership-dirty-tails-and-request-isolation) for the rolled-back worker. Verify separate validation and serving handles, the native growth and reset probe, then nine snapshot restores in one serving lane. Eight requests each check a clean module global and the last byte of a fresh two MiB allocation before dirtying both. Repeat the whole sequence with [Linux L47](https://github.com/mewhhaha/goose-linux/blob/5a66fd24474949f6e892d2d2bd07352cfe92c3c8/SPEC.md#l47--multiplexed-native-turns-on-the-dd-core-inbox). Require two workers for L46 and one worker for L47 before and after route replacement, and verify socket ownership. The full launcher still needs destination-worker acquisition for late deployments and a validated storage borrow protocol. This registry cannot share local handles across executors.

The supervisor accepts one permanent public Scriptw route without bindings or assets. Python drives the processes and transfers owned frames. The SQL owner and the route supervisor have distinct address spaces. This tests the selected native HTTP loop and guest, leaving the full bound server, authenticated control, queue scheduling and lost-response reconciliation gated.

These private cross-repository tests are separate from the default CI job. The CI deployment suite tests the staged callers against stock SQLite. The restart oracle exercises actual HTTP and worker restore in stock DD. The native candidate server remains blocked. See [the L40 handoff](LINUX_ABI.md#control-handoff-for-linux-l40).

### DD reference harness

From a clean checkout on Debian 13 x86-64 with Bash, curl, tar, coreutils, dpkg-deb and the system Python 3, run `./build.sh && ./scripts/dd.sh`. The script verifies SHA-256 for the pinned DD source archive, Debian SQLite shell and library (3.46.1-7+deb13u2), then checks both SQLite source IDs. It first reproduces the unmodified DD AOT blocker and fails on unexpected compiler results.

In a temporary source copy the harness removes the asynchronous worker entry point and replaces the native database binding with [a test transport](tests/dd/transport.goose). It keeps DD's own opening pragmas and synchronous storage functions. The [consumer](tests/dd/consumer.goose) compiles through direct WebAssembly and wtime-aot. A separate Python process decodes DD's framed parameters, executes the issued statements against stock SQLite in temporary files and returns typed result frames. The transport is excluded from the shipped library. No DD checkout is changed.

| Reference test in [tests/dd_oracle.py](tests/dd_oracle.py) | Coverage and outstanding scope |
| --- | --- |
| test_dd_operations | B1/B3/B4 · one routing identity, persisted floor, KV put/delete/get, Memory stale revision, command replay, late rollback, ordered effects and cache TTL on stock. No asynchronous group coverage. |
| test_memory_group | B3/B4 · synchronous five-command group, savepoint rollback, replay and reopen. See the [group contract](#dd-memory-group-contract). |
| test_goose_shard_reopen | B1/B3/B7 · generate a new state shard in Goose, compare all schema rows against DD and check integrity. Execute the same stock-backed DD trace, close all connections, reopen, verify replay and advance the floor to 5. |
| test_stage_stock_shard | B1/B3 · stage a new key in a stock DD backup, check the index and exact bytes via SQLite, then have DD read those bytes and advance the persisted floor on stock SQLite. |
| test_backup_snapshot | B1/B2 · compares all six tables and the schema including five autoindexes through the Goose reader. A second connection holds an uncommitted change. Only the backup destination switches to DELETE. No direct WAL or index tree scans. |
| test_busy_rollback_and_retry | B5 · stock busy result with a competing connection, previous committed read and successful retry. DD retry scheduling remains unverified. |
| test_process_kill_and_legacy_reopen | B6 · kill an independent stock writer before/after commit and reopen in stock SQLite. No simulated device faults or candidate recovery. |

The rollback fixtures below and the bounded WAL owner tests above have separate scopes. B7 remains blocked.

## Reproduce both profiles

Run `./scripts/check.sh fast` and `./scripts/check.sh release` from a clean checkout. Both verify downloaded archives, build the reader, writer and embedding example, run Gate A and the separate stock reference trace, and measure the CLI. The fast profile uses -O0 with debug checks for the library CLI and example. Release uses -O2. Both use direct Wasm followed by native wtime-aot x64. The manifest in [tests/gate.py](tests/gate.py) fails on missing tests, skips and expected failures. A changed DD probe failure also stops the run.

The independent `./scripts/check.sh replacement` gate exits **2 (blocked)**. It must remain nonzero until a candidate exercises B1–B7. Never use the stock tests as a successful replacement result.

### CLI measurements

[tests/metrics.py](tests/metrics.py) records JSON in out/metrics-PROFILE.json. Each compiler stage runs five times with a new cache directory, new paths and no daemon. Cold refers to compiler caches. The OS file cache may be warm. No network or archive extraction is timed. Workloads include process startup, stdin and captured stdout, with medians over 11 runs. This sample is for Linux x86-64, glibc 2.41, one shared Cloud machine. It sets no performance threshold or cross-platform claim.

| Profile | goosew ms | wtime-aot ms | Scan 4,001 rows ms | Create 100 rows ms | Wasm / ELF bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fast | 40.601 | 28.309 | 7.217 | 0.374 | 158,295 / 383,224 |
| Release | 42.346 | 39.005 | 7.378 | 0.404 | 214,016 / 507,256 |

The scan uses the 588,288-byte test fixture and checks 4,001 output lines (782,826 bytes here). Creation uses 100 ascending keys, five-byte labels and two-byte blobs, producing 8,192 bytes. These figures include serialization and are independent of the DD reference process.

The [pager plan and direct backend probes](PAGER.md) define the host capability boundary for B5–B7. Both CI profiles check the blocker diagnostics.

## Coordinator test boundary

Both `scripts/check.sh` profiles run the transaction model separately, compiling the coordinator and test disk through direct memory64 Wasm and wtime-aot x64. [TestTransaction](tests/transaction_test.py) requires commit_and_busy, every_commit_cut and recovery_cuts. The harness injects 48 commit faults and 34 recovery faults. A stock SQLite connection independently reopens each visible and synchronized capture. This exercises the candidate's ordering and recovery logic. The Linux tests below cover a subset of B5/B6. See [the driver contract](PAGER.md#rollback-coordinator).

The separate [kernel lock oracle](tests/locks.py) holds Linux POSIX byte locks while independent stock SQLite processes try reads and BEGIN IMMEDIATE, and reverses roles for an existing reader. It verifies reserved-writer coexistence, pending-reader exclusion, busy and upgrade after release on a disposable rollback database. The byte ranges are PENDING at 0x40000000, RESERVED at the next byte and 510 SHARED bytes immediately after that. This baseline exercises the kernel and SQLite, not the Goose storage driver.


## Linux rollback candidate · partial B3, B5 and B6

Both profiles build [the same coordinator against goose-linux](PAGER.md#linux-rollback-fixtures) and require [TestLinuxIO](tests/linux_io.py). Run on Linux x86-64 with strace and child tracing enabled. No manual setup of database files is needed.

| Test | Required observation |
| --- | --- |
| commit, refusals | One fixed KV insert and floor update, stable inode, stale floor rejection, exact stock typed rows, integrity, stock update and Goose reread. Reject WAL/SHM sidecars, malformed recovery inputs and symlinks. |
| batch, batch_rollback | B3 single-shard groups reserve consecutive versions under the writer lock from the higher of persisted and cached floors. Compare two five-operation groups with a separate SQLite UPSERT transaction, including PK order, preserved rowids, a tombstone and repeated writes. A final oversized value, version exhaustion or process kill before commit must leave the entire original group visible. |
| stock_owners, goose_owners | Stock reader, RESERVED writer, active journal, PENDING and EXCLUSIVE interference in separate processes. No takeover of a live journal. Retry after release. |
| kill_reopen, interrupted_recovery | SIGKILL at ten commit boundaries from header publication to directory sync. Stock recovers the original bytes before unlink and retains the new bytes after unlink. A second Goose process resumes a killed recovery. |
| killed_stock_writer | Kill a stock CLI after a multi-segment spill. Goose alone recovers the original file before SQLite reopens and checks integrity. |
| kernel_faults | Inject fcntl EIO, pread64 EINTR, pwrite64 ENOSPC, unlinkat EIO and EIO at each of five fsync calls. Require no success acknowledgement and independently reopen. |

The low-level fixture driver uses immediate busy reporting. It does not implement automatic recovery of cold sidecars, general page reclamation, WAL or a production VFS. B7 stays blocked. A successful Linux test is scoped to these exact operations.

## Opt-in DD rollback KV differential · partial B1, B2, B3 and B7

Run `./scripts/check.sh fast` and `./scripts/check.sh release`. The focused invocation is `./build.sh && ./scripts/dd.sh -O2`. [CandidateContract.test_routed_group](tests/dd_candidate.py) is mandatory in a separate gate. The pinned DD consumer first creates a populated six-table shard in WAL mode via the stock transport. Online Backup makes an independent candidate copy and only the destination switches to DELETE. Both start with the same rows and schema.

The two binaries execute [one shared trace](tests/dd/state_trace.goose). The stock build uses DD's synchronous statements through the oracle. The direct memory64 candidate uses the pinned DD storage struct, crypto module and unmodified state_kv_put and state_kv_delete functions. The [test-only typed adapter](tests/dd/candidate.goose) replaces group storage and get, opens only existing shard-NN.db files in a granted directory, and commits through the Linux pager. No SQL strings or oracle transport are included in this build. The adapter copies queued fields, resolves the persisted version inside the writer lock and publishes the resulting floor to the caller only after a successful commit and release.

Require identical get, tombstone, replacement, grouped binary insert and repeated-key behavior. Compare all six tables with rowids, schema, counters, versions 8 and 9, integrity and inode continuity. Reopen the exact candidate database through stock DD in WAL mode. Verify the binary value, Memory replay, unchanged Memory tables and floor 10 after another stock write.

This is a test-only source integration with synchronous KV entry points on an existing shard. DD startup, async workers, automatic shard initialization, recovery of invalid pre-existing floors, and live WAL remain outside it. The unmodified build probe and the full replacement gate remain blocked.


[CandidateContract.test_all_shards](tests/dd_candidate.py) uses independent Python length framing and SHA-256 to select 32 Unicode keys. Two sets of worker and binding fields concatenate to the same bytes without framing. Both DD builds execute the same put and get for each target shard. Stock creates its own files from DD DDL. Goose creates its own empty images. Require all 32 names and all tables, rowids, schema, exact bytes, version 1 and integrity on every file. The candidate still requires precreated files.

[CandidateContract.test_reader_isolation](tests/dd_candidate.py) runs the candidate getter in separate processes during an uncommitted stock change under RESERVED, after commit and during EXCLUSIVE. It must return the prior value, then the new one, then fail without exposing data, and succeed again after release. This tests individual rollback-mode snapshots. A read transaction spanning multiple calls remains unsupported.


### DD contention and reservation · partial B5

The DD test adapter acquires RESERVED at group begin, copies inputs through finish and releases all locks on failure. A competing writer releases SHARED before waiting, then reopens and checks the persisted floor. Both PENDING and EXCLUSIVE acquisition share one upgrade budget. Once acquired, PENDING prevents incoming readers from starving the writer. Reads and initial writer acquisition have separate bounded waits from the upgrade. The low-level pager remains nonblocking by default.

- **test_pending_window** holds an arriving reader’s shared lock on the PENDING byte. Require a traced busy result and sleep before journal creation, then one successful put after release, with exact floor, value and integrity.
- **test_busy_schedule** traces a pinned stock CLI locked out of BEGIN IMMEDIATE with its 500 ms busy timeout. Compare the exact nanosleep requests from the candidate against eight copies of that independent sequence with 5, 10, 15, 20, 25, 30 and 35 ms between attempts per DD. Require no writes after exhaustion. Inject an actual fcntl EIO and require zero retry sleeps and unchanged bytes.
- **test_reserve_and_upgrade** holds a stock writer, waits for a candidate lock conflict, advances the persisted version to 20 and releases. While the candidate holds RESERVED a new stock writer must fail and a reader must see the previous committed value. Observe a blocked upgrade before releasing the reader, then require exactly revision 21 and passing integrity.
- **test_mixed_writers** starts four independent candidate writer streams and four stock SQLite streams at a barrier. Require 40 successful commits from initial floor 4, distinct stock reservations and the exact final floor, row version, winning value and stock integrity on reopen.

This is a comparison of requested sleep intervals on Linux. Scheduling, interrupted sleeps and OS latency can change elapsed time. The test does not cover WAL contention or asynchronous DD retry accounting.


### Synchronous Memory · partial B3, B4, B6 and B7

The test build additionally compiles DD's pinned state_mem_commit JSON parser, ASCII helper and wall clock. The typed storage adapter replaces state_mem_commit_nodes. [Memory](sqlite/memory.goose) and KV share the [table and PK leaf editor](sqlite/leaf.goose), the reserved floor, journal, lock protocol and sync barriers. All three- and four-text-column keys use BINARY order followed by the rowid. Item deletion removes the table and index entries. Existing metadata retains its owner epoch. New commands and effects are insert-only. One entity transaction uses one version. A matching command returns its saved result before checking the expected revision. Invalid effects after staging metadata and command changes must leave no persisted version, result, state or effect.

- **test_memory** runs the same trace through both builds on separate copies of the populated DD fixture. Verify a prior command replay, stale revision, invalid late effect, a successful delete and two puts, one command, two ordered effects and a repeat with a stale expected revision. Compare the schema and all six tables with rowids. Independently bound both engines' new next_attempt_at_ms values by the test's start and end times. Check all other columns exactly. Reopen in stock DD, advance to version 6 and check the saved command and integrity.
- **test_memory_cuts** verifies the syscall trace for one transaction changing pages 2, 5, 6, 7, 9, 10, 11, 12 and 1. Require one unlink and five syncs. Inject ENOSPC on each database page write individually. Kill at database sync and again at the final directory sync in separate processes. Before unlink, stock SQLite must recover byte-for-byte original contents. After unlink, require the complete new six-table state. The kernel remains running.

This covers synchronous commands on one precreated 12-page shard. It does not cover async workers, effect delivery or general SQL. The current per-table staging limit is 256 edits. Memory roots still require a single leaf.

| Gate | Evidence now | Still required for adoption |
| --- | --- | --- |
| B1 | 32 routed files, six tables and five PK indexes | Unrestricted startup, deeper rowid trees and index overflow |
| B2 | Online Backup to DELETE, frozen WAL and database-only pins and shared or allocated WAL marks, three-region append, bounded WAL growth, exclusive recovery, reader-aware PASSIVE and bounded live TRUNCATE | Larger logs, shrink and general reset |
| B3 | Reserved groups, command savepoints, monotonic floors, stale Memory checks | Async scheduling and restart repair of regressed floors |
| B4 | Atomic Memory, replay and separate cache TTL | Worker integration and effect delivery lifecycle |
| B5 | DELETE contention, timeouts and retries, read marks blocking reset and WAL writer exclusion | WAL retries, reset and worker behavior |
| B6 | Model cuts, bounded KV extension and truncation, Linux syscall failures, SIGKILL, bounded WAL recovery, interrupted growth backfill and stock reopen | General resizing, concurrent reset, torn sectors and device durability validation |
| B7 | Selected synchronous DD wrappers, rollback files and return to stock | Full opt-in DD integration and rollback rehearsals |

**test_repeated_recovery** starts a new candidate get or put after killing the nine-page Memory write at database sync. An injected EIO on recovery write three must preserve the original journal and leave no success output. A subsequent process must recover before returning the old value or committing the next KV version. SQLite opens only afterwards to compare all Memory tables and integrity. With a damaged journal checksum, require both entry points to fail without changing either file.

### DD rollback measurements

Both profiles require binutils readelf and [state_metrics.py](tests/state_metrics.py). Reject a dynamic loader or dynamic segment in the Linux state candidate. The dd_rollback field in the CI metrics report includes three fresh-cache runs of the complete goose-linux application builder. Unlike the CLI figures, the interval includes local archive verification, extraction and creation of the temporary x64 linker. Downloads are already cached. The KV and Memory figures are medians of 11 new processes each. Each starts from the same synchronized, populated DD backup. Time includes grant setup, open, lock acquisition, reads, journal, syncs, close and process exit. Fixture creation and subsequent stock integrity and result checks are outside the timed interval. Memory includes existing replay, stale rejection, a rejected late effect, one committed transaction and a second replay.

| Linux x86-64 sample | Cold build ms | KV put ms | Memory trace ms | Wasm / ELF bytes |
| --- | ---: | ---: | ---: | ---: |
| Fast | 1769.822 | 3.339 | 7.475 | 336,723 / 1,075,754 |
| Release | 2127.849 | 3.314 | 7.385 | 539,811 / 1,673,626 |

These shared-machine measurements do not establish sustained throughput, tail latency or performance on physical disks.

## WAL copy gate · partial B2

[SQLite file format §§4.1–4.6](https://sqlite.org/fileformat2.html#wal_file_format) defines the 32-byte header, 24-byte frame headers, both checksum word orders, salt generations and commit markers. [sqlite/wal.goose](sqlite/wal.goose) validates matching frozen copies, scans sequentially and resolves the last occurrence of each page through the final commit only. Uncommitted valid frames, incomplete trailing bytes and an old salt tail are excluded. The result retains WAL file-format bytes. A checksum mismatch within the current generation rejects the entire view. This strict behavior can reject a torn tail that stock recovery could discard.

The [WAL harness](tests/wal.py) runs in both profiles via `tests/gate.py wal-copy` after the DD builds. The separate executable reads database.copy and wal.copy in a dedicated temporary directory. Standard output contains the reconstructed bytes. Standard error reports counts of valid frames, frames through commit and ignored trailing bytes. Both inputs must be from one stable generation and must remain unchanged. A WAL contains no proof of its database's identity.

- **prefixes** uses stock databases at 512, 4096 and 65536 bytes per page. Compare last-commit and torn-frame prefixes against independent SQLite recovery.
- **reuse** forces a stock RESTART checkpoint and checks the new salt and exclusion of the previous generation.
- **opposite_endian** independently recomputes both checksum orders over a
  1 MiB stock BLOB containing every byte value and repeated all-one words.
  Compare the stock and Goose snapshots for a complete transaction and
  a missing final byte. Reject a changed high bit in the final frame.
  The shared checksum loop chooses byte positions once per input span
  and carries both sums locally modulo 2^32, without host word casts.
- **damage** rejects header and frame checksum failures, bad geometry and non-WAL inputs without output.
- **dd_spill** compares a populated DD database with one uncheckpointed page set and additional uncommitted frames forced by a stock writer. Require the same committed bytes before and during the spill and exact rows from the schema and six tables plus integrity after stock reopen.

Each file and result is capped at 128 MiB. Shrink and missing growth pages are unsupported. The main CLI and Linux rollback adapter still refuse WAL databases. Keep this gate separate from the Linux reader below.


## Cache TTL differential · partial B4, B6 and B7

Use the same test commands. [The cache](sqlite/cache.goose) is a separate DELETE database with 4096-byte pages, a cache_entries tree and a two-column text PK index with balanced leaf depth. It reuses the record editor, journal, locking and automatic recovery from state transactions. The client supplies a millisecond clock. A positive expiry at or before the clock is a miss. Nonpositive input stores NULL. Read-triggered cleanup rechecks expiry under RESERVED before deleting. The typed adapter implements the pinned consumer's cache operations and JSON response format. SQL expressions, negative status codes, index splits and deeper trees are outside this subset.

| Required candidate test | Evidence |
| --- | --- |
| test_cache | Start from a stock DD Online Backup of cache.db and compare the same synchronous put, get and delete trace on each engine. Check expired cleanup, a future expiry, null expiry, namespaces, binary values and exact JSON. Compare schema, rowids and every column, bounding each new update timestamp independently. Require integrity and a subsequent stock DD WAL reopen on the candidate file. |
| test_cache_cut | Kill the first cache write at database sync. The next candidate get must restore the original bytes and remove the journal before stock integrity checking. |
| test_cache_renewal | A stock writer replaces the expired bytes and clears the expiry while the candidate observes the old committed miss. Release the writer after observing contention. The conditional cleanup must preserve the renewed value. This race protection is a candidate invariant. |

These runs use precreated files. The cache and state transactions have no shared atomicity guarantee. They exercise a test-only opt-in source integration. The complete DD application, worker scheduling and WAL cutover remain blocked.

## Live WAL reader gate · partial B2 and B5

Both full profiles run `tests/gate.py wal-reader` after the DD and Linux builds. A separate [Linux snapshot driver](tests/linux/wal_read.goose) uses [the pinned host API](PAGER.md#host-coordination-for-live-wal) and a disposable stock DD shard. See [SQLite WAL-index layout and locks](https://sqlite.org/walformat.html). Only an active stock owner on Linux x86-64 with stable local paths, a 4096-byte-page database, an existing WAL file and a valid mapped stock index is eligible. Retain the owner during attachment. When nBackfill equals mxFrame, the reader must lock slot zero and use database bytes only. This includes a valid post-TRUNCATE or newly reopened empty log. Otherwise the default reader requires an exact existing mark. The explicit disposable-allocate test mode may assign one native 32-bit mark in the shared index. Database and WAL handles remain read-only. Refuse to initialize, repair or fall back to an older snapshot. The ordinary CLI and rollback adapter still reject WAL.

| Required test in [wal_live.py](tests/wal_live.py) | Independent result |
| --- | --- |
| test_dd_checkpoint | Pin DD revision 4, then run DD's stock-backed five-command group to revision 7. PASSIVE stops at the pinned frame and TRUNCATE is busy. Only then may Goose read any payload bytes. Require the old floor through the Goose cursor and compare schema, rowids, all six tables and integrity on a separate stock reopen. A fresh attachment sees revision 7. Release permits TRUNCATE. Read revision 7 directly from the database after TRUNCATE, then see revision 8 after reuse. |
| test_killed_reader | A live reader prevents stock truncation. SIGKILL must release its locks, allowing immediate stock truncation with the latest commit intact. |
| test_spill | A second stock connection spills uncommitted pages. The candidate must read only the committed prefix. |
| test_detached | On an isolated copy refuse an unowned index, torn or checksum-invalid header, absent mark in default mode and impossible backfill. A conflicting checkpoint lock, wrong salt or damaged frame must yield no image. |
| test_assign | Force slots 1–4 successively with stock read transactions. Require exactly one changed four-byte mark and intact database, WAL and neighboring index bytes. Verify exclusive acquisition, same-byte shared conversion and release using strace. Share with stock and another Goose reader. A fifth revision must return Busy without any changed bytes until an older reader releases. |
| test_allocated_checkpoint | Commit with an allocated Goose reader pinned. PASSIVE must stop at its selected frame and TRUNCATE must wait for release. Verify exact stock reopen and a second reset after SIGKILL releases an allocated pin. |
| test_assignment_faults | Inject fcntl EIO during assignment and during downgrade. Require refusal without output or retry and successful immediate stock TRUNCATE after cleanup. |
| test_assignment_race | Delay the exclusive lock with strace until a stock commit or TRUNCATE and new salt generation intervenes. Reject the old header without changing any bytes and require a fresh attachment to read the new snapshot. |
| test_database_only | After PASSIVE, RESTART, TRUNCATE and clean stock reopen, pin before the next stock commit. Prove a single shared lock on byte 123 and no WAL payload reads or writes via strace. Require the pinned rows despite log reuse, no backfill of newer pages, release, complete stock truncation and integrity. |
| test_zero_busy | Hold an independent exclusive byte 123. Both modes must return Busy without changing any file. After release, prove SIGKILL releases a real slot-zero pin so stock can finish checkpointing. |
| test_zero_race | Delay the shared slot-zero lock before acquisition. A stock commit or truncate and commit between header read and locking must cause refusal with no output. Require a fresh reader to observe the latest commit. |
| test_zero_damage | On isolated copies refuse a missing shared index, torn duplicate, impossible backfill, changed reserved mark, invalid attempted backfill and a database size inconsistent with the pinned page count. |

Both profiles trace the physical lock offsets. Carrying a loop counter across the host store in the initial fast build produced a wrong downgrade offset. The implementation derives the native address from the owned slot in a separate publication function. A matching row result alone cannot prove the exclusive lock was downgraded correctly.

This test covers stock publication and checkpointing with a Goose reader at controlled scheduling points. Live WAL as a DD backend remains blocked. Remaining gaps include general attach, automated contention retries, index maintenance beyond three regions, general writes, shrink, concurrent reset, worker scheduling and DD restart.

The [live write and checkpoint plan](PAGER.md#live-wal-write-and-checkpoint-plan) separates the bounded append gate below from autonomous recovery, checkpoints and adoption. The replacement gate must stay nonzero.

## DD Memory group contract

Use the pinned [DD group code](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose#L1349-L1382) and [SQLite savepoint semantics](https://sqlite.org/lang_savepoint.html). The [shared fixture](tests/dd/group_trace.goose) calls DD's add_memory_commit to pack the worker, key boundaries, expected revision and commit JSON. StockContract.test_memory_group runs unmodified apply_memory_group, memory_step, SQL savepoints and command handling against stock SQLite within BEGIN IMMEDIATE. It captures only committed replies. Compare the entire length-prefixed byte sequence, including a four-byte FFFFFFFF failure sentinel, and check stock reopen and integrity.

The fixture starts at revision 4. Item 1 stages repeated-entity state, command g1 and two effects at 5. Item 2 fails after staging state, metadata and command g2 when parsing a late invalid effect. Item 3 must reuse g2 and revision 6, remove the prior y and write x twice. Item 4 replays g1 despite a stale expectation, without republishing actions. Item 5 writes z at 7. Require three commits in the result counter, ordered replies, four new outbox rows and no leaked failure effects. A second group after reopen must replay g1 and reject a stale write, leaving the floor at 7. This reference alone does not admit the candidate.

**CandidateContract.test_group** uses the same pinned job envelope and DD command parser. [The build projection](tests/dd/group_source.py) retains the group loop, floor restoration, failure framing, replay and action serialization. It limits memory_step to the commit path, passes each command a transaction-local page view and replaces SQL savepoints with scoped child edits. No native SQLite binding is included. The test compares the complete replies with the stock result, then schema, every rowid and typed column in all six tables. New wall-clock timestamps must fall inside the run interval. Require exactly nine page writes, one generation change, one journal unlink and five syncs. A replay-only group must perform no writes. Finally reopen the same files in stock DD and compare replay results.

**CandidateContract.test_group_outer_failure** injects disk full during publication and I/O failure at database sync. Neither can expose replies, and stock recovery must reproduce every original byte. A process kill at the final directory sync after unlink must expose no replies but retain the whole committed group on the running kernel. Reopen with a stale expectation and recover the saved result without republishing actions.

Coverage is one level of DD command savepoints on a preexisting shard and a synchronous test adapter. There is no general SQL savepoint interface. The asynchronous queue, cancellation and socket delivery are outside this gate.

## Fresh table growth

The CLI and embedding examples use direct memory64 and a 65536-page Wasm maximum, matching the Linux pager. The previous default address-space configuration exhausted a data region on the 273-leaf case. The CLI benchmark uses the same compiler settings. The Linux command-line argument limit can be smaller than the library's 128 MiB image limit.

[The fresh bulk writer](sqlite/create.goose) keeps root page two stable and packs sorted local cells left to right. A table branch uses header type 5, the maximum signed rowid in each left subtree as its separator and a final right-child page number. With four bytes per child pointer, up to nine bytes per separator and two bytes per cell offset, 4096-byte interior pages safely hold 273 children. Distribute children over consecutive parents at each level.

TestWriter.test_interior_growth requires stock dbstat, point lookups, exact scans, integrity and stock mutation followed by a Goose rescan for 2, 273 and 274 leaves, including negative separators and both signed endpoints. A late duplicate must emit no partial image. Rollback growth has a separate bound below.

### Capacity and swap limits

* Both direct profiles run TestCache.test_capacity with a 360-key, 79-page independent SQLite cache, a pinned reader, DD rewrites, checkpoint, restart and stock integrity. TestCache.test_deep repeats the same 360-key operations against a wider, stock-built three-level primary index. TestDeployment.test_capacity requires more than 32 active workers and over 400000 bytes restored through the actual statement projection. The Linux gate kills the writer with a published journal above 160000 bytes on a 76-page stock shard. TestLinuxIO.test_large_journal requires both recovery engines to restore identical bytes before a new commit.
* [Cache measurements](tests/capacity_metrics.py) use seed 7890 and seven delete and refill cycles with DD checkpoints. Record child peak RSS on Linux, process-inclusive medians and physical bytes in the normal metrics JSON. This includes startup and excludes SQL verification time. No production throughput or memory guarantee follows from the sample.
* [Capacity plan](PAGER.md#lifting-the-extent-limit) tracks the remaining resource constraints. The compact adapter is limited to 128 ordinary 4096-byte pages. Cache and KV can continue in the page window described below. Exact schemas, fixed roots, no auto-vacuum, local index cells and the documented tree heights are required. Wide keys can exhaust the page budget sooner. Control history is append-only. Active pointers and Memory commands, metadata and outbox must fit individual leaves. Memory state may span leaves and overflow pages. A single oversized item, too many bindings or too many retained deployments can reject a transaction.
* The owner admits 34 connections per serialized executor, one statement loan each, 2048 projected fields (3075 for the full Memory snapshot) and 512 KiB of projected text and blob data per statement. Bound KV batches allow 256 revisions and 65536 copied bytes. Cache statements allow 512 KiB of body and 12 KiB of additional record space. Large bound bodies use statement-owned space in the projection arena. Other text binds remain at 4096 bytes. Source, KV and Memory state values retain their 12288-byte caps. Three live WAL-index regions allow 12254 frames. Long reader pins can inhibit progress and block writes before any database reaches its extent limit. General WAL reset, device power loss, full DD statements, worker supervision and safe production cutover remain separate requirements.

### Mutable overflow and reuse

Use [SQLite §§1.5–1.6](https://sqlite.org/fileformat2.html#the_freelist) and the [page ownership rules](PAGER.md#mutable-page-ownership). The image adapter’s 128-page ceiling includes schema, live trees, overflow and free space. The cache and worker_kv tables accept a leaf or one interior level. Their primary indexes support multiple interior levels subject to page budget and equal leaf depth. Index payloads must remain local (at most 1002 bytes). Other indexes still require single leaves. Cache bodies can reach 512 KiB. KV and Memory state values allow 12288 bytes and their encoded records allow 16384. The key, binding, index record and aggregate transaction limits still apply. Control history remains append-only. No file shrinking, auto-vacuum or pointer maps.

* Require TestPager.free_reuse and free_corruption in the offline gate. Start from stock KV overflow, tombstone without losing the rowid, use a stock-validated noncontiguous two-trunk freelist and replay the exact rollback preimages. Repeat after stock shrinks the value. Reject counts, duplicate leaves, cycles, out-of-range page numbers, root or live-chain aliases, and orphans.
* CandidateContract.test_overflow_recovery drives the pinned DD KV wrappers and typed rollback cache through extension, tombstone or eviction, then reuse at the same file length. Trace each successful transaction before interrupting every database write, database sync, journal unlink and final directory sync. Require both Goose and stock first recovery across 100 process cuts. Before unlink restore the original bytes and length. After unlink verify committed contents, including the unrelated cache entry.
* TestCache.test_reuse and TestBound.test_reuse require a stock producer, pinned stock and Goose readers, deletion or tombstone, reuse for different bytes, busy stock TRUNCATE, checkpoint after release and exactly three free pages when emptied. Also verify stock expiry cleanup, repeated KV keys and a rolled-back batch.
* TestCache.test_evictions alternates stock insertion and deletion with the DD JS bridge. Four cycles force cache root splits, separator gaps, collapse, empty-tree checkpoints and refill at the original high water mark. Audit all intermediate rows and page roles.
* TestCache.test_index and test_collapse start with a shuffled stock-built cache across namespaces. Run real DD get, refresh, expiry, delete, refill and restart for 48 keys and again for 32 wider keys with stock and Goose readers pinned. Check the promoted entry, byte-stable refresh of the index, shrinking node count, complete freelist, reuse at identical record widths, checkpoint and subsequent stock edits against a separate SQLite database. TestCache.test_bad_index rejects root, sibling and table aliases and an altered divider without mutation.
* TestRecycle.test_index interrupts simultaneous cache table and index splits, collapse, mixed reuse plus extension and an 18-frame commit promoting 25 long keys into a third index level. Require the original or committed rows, root type and exact free pages after stock first-open and independent DD restart. Inject process death at each frame header, body, database write, sync and checkpoint truncation plus ENOSPC and EIO.
* TestBound.test_extent fills the shard to 128 pages with 37 12288-byte values and five table leaves. Reject a further allocation with unchanged database and WAL bytes, then atomically replace a tombstoned key with a new key using only pages retired in that transaction.
* Both direct profiles require `/usr/bin/python3 -B tests/gate.py dd-recycle` after building the DD owner and sourcing scripts/reference.sh. [TestRecycle](tests/dd_recycle.py) starts with three free pages produced by stock. Kill the owner before each WAL frame header and body, at WAL sync, each checkpoint database page, sync and truncation. Inject ENOSPC and EIO. Use stock without SHM on a sibling and actual DD storage_init and checkpoint on the original. Require exact value, revision, freelist, integrity and subsequent stock reuse. Verify damaged checksums, stale salts and malformed partial headers preserve both files on rejection. These Linux process cuts cannot establish physical power-loss safety.
* Use [the independent inventory](tests/freelist.py) to compare the serialized header and big-endian trunk walk with stock freelist_count, every dbstat page and integrity_check. A live page must never be free. Every page must have an owner. The page numbers chosen by SQLite and Goose may differ.

### Fresh overflow chains

The reader and fresh writer use the same file-format §1.6 local payload calculation. On a 4096-byte page, larger records leave at least 489 bytes on the leaf. The cell retains the full payload length and a four-byte first-page number. Each overflow page contains the next page number in big-endian order followed by at most 4092 bytes. The last link is zero. Allocate the chain only once even if inserting the cell forces a leaf split. The fixed-layout DD adapters still refuse overflow writes.

- TestWriter.test_write_overflow compares the page types and payload lengths from stock dbstat on independently generated stock and Goose images at eight boundary sizes. Mix 70 full overflow pages with five leaves. Require exact typed scans before and after stock changes and zero emitted bytes on a late duplicate.
- TestWriter.test_writer_limits runs the [direct API probe](tests/writer_limits.goose) to bypass shell argument limits. Reject a 16 MiB plus one byte record and an image exceeding 128 MiB, each with empty output. At exactly 16 MiB including the header, require stock integrity, total payload length and every blob byte on reopen.

## Journaled KV growth

Both direct profiles require the following checks against pinned stock SQLite. Use [the pager protocol](PAGER.md#rollback-file-growth) and SQLite [rollback journals](https://sqlite.org/fileformat2.html#the_rollback_journal). State page 3 may be a leaf or a one-level table branch. Page 4 may be an index leaf or the root of a balanced multilevel index. Their children, KV overflow chains and the freelist must own exactly pages 13 through the end, with distinct nonempty tree leaves. Table leaves require ordered positive rowids. Each divider bounds the left subtree inclusively and is strictly below the right subtree. A stock deletion can leave a gap. Upserts and tombstones repack rowid leaves while preserving old rowids. Smaller values retain at least one row per existing leaf. Invalid page ownership, separators, overfull indexes and out-of-bounds payloads fail before publication.

The image editor’s working set is deliberately bounded to 116 pages shared by table children, index children, overflow and the freelist and 128 pages total. A complete one-segment journal at that bound fits the Linux adapter’s 1,053,696-byte segmented journal read limit. No unbounded freelist, second table interior level, shrinking commit, auto-vacuum or Memory tree growth is covered.

| Required test | Result required |
| --- | --- |
| TestPager.test_shard_growth_bounds | Stage 116 descending composite keys. Replay first, subsequent and final extensions. Check all mappings through stock SQLite. Reject an extra leaf, a misdirected child and a bad divider. |
| TestTransaction.test_extension_torn | Tear each of six page writes halfway. Recover the same interrupted bytes with both engines, including half-page extensions. Damaged geometry or a short journal must trigger no writes or truncation. |
| TestLinuxIO.test_extension | Stock fills page 3 to 27 free bytes. Respect a concurrent stock reader. Grow from 12 to 14 pages on the same inode. Require stock integrity, forced primary-index scan, stock edit and a subsequent Goose batch on the grown tree. |
| TestLinuxIO.test_extension_cuts | Kill at ten publication barriers and try both recovery paths. Check four original preimages, exact original length and bytes before deletion, and all committed rows after deletion. |
| TestLinuxIO.test_extension_faults | Inject ENOSPC or EIO at the new leaves, page one, database sync, truncate and recovery sync. Kill immediately around truncation and sync. Retain the journal on recovery failure. Retry and require a byte-identical base. |
| TestLinuxIO.test_stock_extension_replay | Kill a stock writer after a multi-segment spill extends the file. Refuse recovery while it owns RESERVED. Goose must restore the entire original file before stock reopens it. |

These are process and syscall tests on disposable local files. They do not establish storage-device durability.

### Composite KV index splits

[SQLite file format §1.6](https://sqlite.org/fileformat2.html#b_tree_pages) defines the type 2 index branch and type 10 leaf. The [index editor](sqlite/index.goose) validates every current index entry against the table in BINARY order before KV mutation. Keep the complete composite record and rowid in the branch when promoted. Count it exactly once. Index records must fit the local 1002-byte bound. Pack the next level from promoted entries and their child pointers until the stable root fits. Require all leaves at one depth. No index overflow chains, generic collations or arbitrary index DDL.

| Required test | Stock differential and boundary |
| --- | --- |
| CandidateContract.test_index_trace | Seed 0xA8EC259 selects 160 composite identities routed by independent SHA-256 to the DD fixture shard. Four stock DD groups of 60 operations include repeated keys, tombstones and UTF-8. Start the candidate from the first group's Online Backup with an already split index. Run the remaining three groups in both engines. Require exact typed contents, all six tables, rowids, forced PK scans and point lookups, at least four index leaves, then stock DD restart and another commit. |
| TestPager.test_random_indexes | For seeds 923 and 2851 compare 135 new identities and 45 repeated updates per seed against independent stock UPSERT statements. Require integrity, floor, full table and forced index order after each operation. |
| TestPager.test_index_limits | Force a four-level tree using 130 near-limit keys, replay journals across height increases, compare every promoted key and rowid via a forced stock index scan, preserve index bytes on value replacement and reject shared, duplicated and damaged child or divider cells. |
| TestLinuxIO.test_index_growth | Stock fills the PK leaf to three unused bytes. Split from 14 to 16 pages on the same inode. Check journal membership, stock and Goose reopen around nine kill points, short capacity, write and sync failures, failure to truncate and successful retry. |
| TestTransaction.test_index_torn | Tear each of eight page writes including both new index leaves. Require rollback to the exact stock original with both engines. |

## WAL append encoding · partial B2 and B6

Both profiles run `tests/gate.py wal-append`. [The encoder](sqlite/wal_append.goose) takes a prepared pager change set of up to 128 pages and an existing committed WAL prefix. The caller must supply the matching snapshot. The encoder requires 4096-byte pages and a result within 128 MiB. A fresh generation instead uses its new WAL header as the checksum seed. The live publisher separately enforces the 12,254-frame mapped limit. The [fixture driver](tests/linux/wal_write.goose) in encode mode emits only the suffix. It never edits either input.

- [test_recovery](tests/wal_append.py) creates a routed KV insert at floor 4 on the stock DD fixture. A stock SQL transaction on a recovered twin supplies the expected rows. Independently recompute both checksum orders. Require floor, table, PK and page-one frames, unchanged salts and exactly one commit marker. For both orders, stock SQLite alone rebuilds SHM on fresh copies at seven cuts per frame and after corruption in each frame. Verify schema, typed rows and rowids across all six tables, forced PK lookup and integrity. Only a complete valid commit exposes floor 5.
- **test_refuse** requires no suffix for a damaged prefix, uncommitted frames, stale salt tail, partial frame or stale floor.

Detached recovery establishes the on-disk boundary. It provides no evidence for locking, synchronization or shared index publication.

## Live WAL writer gate · partial B2, B5 and B6

Both profiles require `tests/gate.py wal-write`. [The Linux test executable](tests/linux/wal_write.goose) uses [the same encoder](sqlite/wal_append.goose) after pinning the current revision, taking WRITE and shared checkpoint locks and validating the snapshot again. The [publication contract](PAGER.md#live-wal-write-and-checkpoint-plan) requires a trusted active stock owner, default unix powersafe overwrite, an already durable WAL name and a clean partially or wholly uncheckpointed generation. Up to three 32 KiB regions, 4096-byte pages and an existing bounded DD state shard are covered. The database handle is read-only. The writer issues no SQL.

| Required test in [wal_write.py](tests/wal_write.py) | Evidence |
|---|---|
| test_publish | Hold a stock reader while adding a routed KV key. Pause after hash publication and before the header changes. Compare every lookup byte, both stock snapshots, writer and checkpoint contention. Require exact positional writes to the WAL, fsync before release, a stable base inode and an immediately visible commit for a new stock process. Check old-reader isolation through PASSIVE, another stock commit, a second Goose commit, stock TRUNCATE and same-file reopen. |
| test_stale | A stock writer prevents Goose acquisition. A newer commit between pin and WRITE invalidates the snapshot even with the same floor. Reject stale floors and database-only pins without appending. |
| test_region | Stock creates a dense collision chain. Require Goose to publish through frame 4062 with byte-exact directory contents, let stock write frame 4063 and append another Goose transaction in the second region. |
| test_kill | Stop before writing, after each frame header and payload, after fsync, after each lookup insertion, halfway through and after each header copy, after WRITE release and after closing. Kill at each pause. Separately observe acknowledgment. Require old pinned reads, exact WAL bytes, independent recovery without SHM and stock restart after killing the last owner with stale SHM still present. Check a later stock transaction and checkpoint on each reopened file. |
| test_io, test_short | Inject ENOSPC at each of eight writes, zero progress, failed fsync and failed WRITE unlock. Limit file size to force a real partial final payload. No acknowledgment. Require an uncertain outcome, preservation of earlier reads and stock restart through the last complete valid commit. |
| test_directory | Refuse a stray page-number slot even with a valid header and exact file length. |

A complete commit can be recoverable before publication. A surviving stock connection can still read the previous revision. A torn header pair can require recovery. The tests leave the WAL intact, reject further Goose appends to ambiguous tails, kill the last owner and have stock recover before allowing new writes. A competing stock writer or clean last close could discard an unpublished tail. Reconcile before resuming. These process-interruption results do not certify media durability.

A write or release error after append begins is uncertain. Never infer rollback from a missing acknowledgment. Goose can recover the surviving file pair after all owners leave. DD still needs to reconcile the command outcome before retrying. Live append is a low-level fixture operation. See the separate recovery and backfill gates below. DD workers, Memory groups through WAL, automatic retry, reset and device durability remain outside this gate.

## Recovery scan · partial B2 and B6

Both direct profiles run `tests/gate.py wal-recover`. [The recovery scanner](sqlite/wal_index.goose) consumes a matched base and WAL, independently of existing SHM. It follows [SQLite WAL recovery](https://sqlite.org/walformat.html#recovery). A bad frame checksum, zero page number, different salt or incomplete frame ends the scan. Never resume after an invalid frame. The strict frozen reader retains its error on checksum failure. For a nonempty 4096-byte generation with at least one commit and at most 12,254 physical frames, construct the native little-endian index through all valid frames, including uncommitted ones. Use the last commit alone for visibility, page count and header checksum seed. Set nBackfill to zero and nBackfillAttempted to mxFrame. A bad WAL header, unsupported geometry, missing growth pages or shrink fails closed.

[The oracle](tests/wal_recover.py) opens a second copy without SHM in pinned SQLite 3.46.1. Each successful scan requires byte equality across all defined bytes of the reconstructed 32 KiB regions, typed rows and rowids from all DD tables, schema, indexed lookup and integrity. The scan executable only emits bytes.

- **test_boundaries** truncates each header and payload in both checksum orders, including complete but uncommitted frames.
- **test_first_prefixes** truncates a copy of a real Goose first commit at 214 lengths. Test all 0–32 header lengths, 180 additional partial lengths from seed 16512 and the complete commit. Compare recovered index control bytes, defined lookup entries, all typed rows and integrity against independent stock first open.
- **test_malformed** damages a stock WAL followed by another commit, including checksum-correct zero page numbers. No later transaction may become visible.
- **test_reject** requires no result for a damaged WAL header, a header alone or partial header paired with an incomplete base, or physical region overflow.

## Exclusive first-owner recovery · partial B2, B5 and B6

[The live recovery path](sqlite/live_recover.goose) opens a trusted, stable local database/WAL pair under database SHARED. It requires no rollback journal and distinct regular inodes. Open the existing SHM file or create it exclusively. Hold exclusive DMS and the recovery lock set before reading the generation. Goose returns Busy if a stock connection holds DMS, even when that connection is idle. Require a 4 KiB aligned SHM extent of 0–96 KiB. Allocate missing pages before mapping and never shrink SHM. Rebuild from the validated WAL independently of the prior index. Invalidate both headers, overwrite all metadata and lookup words except the eight OS lock bytes, publish copy two then copy one with fences and verify. Retain shared DMS and database SHARED for the caller. Reacquire a snapshot pin for subsequent reads. The database and WAL bytes remain unchanged.

[The live gate](tests/wal_recover.py) runs as part of `wal-recover` in both profiles. All files are disposable.

- **test_lease** traces the recovery lock set, DMS downgrade and absence of data writes. Starting with no SHM or stock owner, another Goose process appends under the recovered lease. Stock reads, appends, truncates and reopens. Active stock writers and readers prevent recovery.
- **test_reserved** poisons the entire detached index. Preserve eight nonzero OS lock bytes, compare all other bytes with independent stock recovery, then require a stock write, reopen and integrity check. Only the exclusive rebuild may bulk-install recovered entries.
- **test_tails** replaces stale index contents on the same inode. Require stock-equivalent reconstruction, old or new visibility, a subsequent stock append and clean reopen for partial headers, partial payloads, valid uncommitted frames, damage and complete commits.
- **test_ownership** exercises each required byte conflict, an aliased WAL, short SHM and invalid WAL. No takeover or destructive resize is permitted.
- **test_interrupt** kills the owner at eight phases from lock acquisition through both header copies. Alternate Goose and stock recovery. Trace the stock writer encountering the exclusive DMS before killing the owner. Require the latest whole revision and integrity.
- **test_writer_crash** interrupts the actual direct-AOT WAL writer at eight write, sync and publication boundaries. Require Busy while the original lease exists, then kill that owner. Compare the Goose restart with detached stock recovery before admitting a new stock writer.

This is explicit first-owner recovery. A zero-length WAL after TRUNCATE permits a validated base and an empty native index. See the first-commit gate for interrupted headers and uncommitted generations. A missing WAL, more than three regions, existing owners, file replacement and network filesystems are outside the contract. No repair of a live stale index, tail truncation, automatic takeover, final-close unlink or DD worker integration. A dirty tail remains in place. Goose append still requires an exact committed end or a zero-length WAL.

## Quiescent checkpoint · partial B2, B5 and B6

Both direct profiles require `tests/gate.py wal-checkpoint`. [The checkpoint](sqlite/live_checkpoint.goose) requires a writable first-owner lease from the recovery gate. The active generation must still match that recovered header and every lookup byte. Allow a complete base or growth from an initialized shard of at least 12 pages to at most 128 pages. Require an exact committed WAL with no physical tail. Take WRITE and CKPT together and exclude all five reader slots without waiting. Publish attempted progress before the first database write. Sync WAL, write the latest version of each changed page once with page one last, sync and verify the entire base, then publish completed progress. Preserve all WAL bytes. See [the pager plan](PAGER.md#recovery-checkpoint-and-reset) for concurrency and reset requirements.

| Required test in [wal_checkpoint.py](tests/wal_checkpoint.py) | Independent evidence |
|---|---|
| test_full | A stock commit followed by a Goose commit contains two versions of the same page. Compare the entire checkpointed file against a stock FULL checkpoint on a twin. Trace locks, four exact writes and both syncs. Keep the inode, WAL and end frame intact. |
| test_reset | After releasing the checkpoint locks retain DMS. A stock database-only reader keeps its view through a stock writer’s new salt generation. Require zero PASSIVE progress while pinned, then successful stock truncation and reopen. |
| test_busy, test_reject | Stock reader and writer contention, a changed commit, a one-page uninitialized base requiring initial creation and an uncommitted tail must leave the base untouched. |
| test_cuts | Kill before and after log sync, after every page, after database sync and around progress publication and release. Require exact nBackfill and nBackfillAttempted, stock recovery of interrupted copies, Goose retry and stock reopen. |
| test_faults | Inject EIO at both syncs and ENOSPC at each page. A file-size limit forces a partial write within an existing page. Check actual bytes, unpublished backfill, intact WAL and successful recovery and retry. |

This stage excludes active readers and writers during copying. See the separate PASSIVE gate below. Only stock performs reset in this test. Process kills and syscall errors do not establish power-loss durability. The DD replacement gate must still exit 2.

## Reader-aware PASSIVE · partial B2, B5 and B6

Both profiles run `tests/gate.py wal-passive`. [The live checkpointer](sqlite/live_passive.goose) needs a trusted active owner and existing database, WAL and SHM files. The captured prefix must fit three regions, with 4096-byte pages and a complete or growing base of at most 128 pages. Follow the [pager protocol](PAGER.md#recovery-checkpoint-and-reset). The fixture driver emits the SQLite PASSIVE status triple. A competing checkpointer returns `1 -1 -1`. A reader can limit progress to zero without a busy result. Even an interrupted writer’s physical tail stays out of the captured commit. Never acquire WRITE for PASSIVE.

[The differential harness](tests/wal_passive.py) initializes two identical DD shards with pinned stock SQLite and applies the same commits and pins. Compare the status triple, base bytes, all read marks, completed and attempted progress, unchanged WAL bytes, old and fresh typed views, cross-process stock reopen and integrity.

| Required test | Evidence |
|---|---|
| test_pins | With readers at frames 2, 4 and 6, the seven-frame log advances through 2, 2, 4, 6 and 7. A page shadowed beyond the safe end stays unchanged. Check the kernel lock trace. |
| test_zero, test_competing | A database-only pin prevents all copying. Another Goose checkpointer and a stock checkpointer both report busy while CKPT is owned. |
| test_writer, test_racing_commit | Checkpoint during a real stock spill. Separately let a writer commit between WAL sync and page copying. Publish only the captured progress, then finish at the new end. |
| test_randomized | Seed 4161 varies page sets, BLOBs, reader acquisition and out-of-order release for 120 transactions. Reach four simultaneous pins. Check every retained snapshot and compare each checkpoint with stock. Require complete backfill and stock reopen after releasing every pin. |
| test_cuts, test_errors | Kill at seven barriers. Inject both sync failures, both page write failures and a real partial page write. Check attempted versus completed progress, pinned visibility and independent recovery, then require byte-exact retry against stock. |

This covers a bounded PASSIVE operation. No implicit recovery on attachment, automatic checkpoint scheduling, wait policy, shrink or DD worker integration. Requiring database sync on partial progress is a conservative extra barrier.

## Sole-owner WAL reset · partial B2, B5 and B6

The separate detached driver in both direct profiles requires `tests/gate.py wal-reset`. [The reset path](sqlite/live_reset.goose) implements only the final TRUNCATE step for a fully backfilled generation. See [SQLite 3.46.1 walRestartHdr](https://github.com/sqlite/sqlite/blob/version-3.46.1/src/wal.c#L2139) and [the lock and crash contract](PAGER.md#recovery-checkpoint-and-reset). The trusted database and WAL must exist. Require up to three regions, 4096-byte pages, at most 128 database pages and a complete valid commit at the physical end. Any owner, including a database-only reader, blocks reset. Verify the entire base against independently reconstructed committed bytes under exclusive DMS, WRITE, CKPT, RECOVER and reader locks 0–4. Ignore stale nBackfill as evidence of completion. No automatic transition from PASSIVE to TRUNCATE.

| Required test in [wal_reset.py](tests/wal_reset.py) | Evidence |
|---|---|
| test_stock | Compare contents, inodes, index layout, read marks and salts against an independent stock TRUNCATE. Verify both header checksums accounting for the random salt. Trace the lock set, WAL and database syncs, WAL truncation and final sync. Stock writes the next generation while a database-only reader retains its view. |
| test_refuse | Require Busy with another owner or any required lock held. Reject incomplete backfill, incomplete frames, stale or uncommitted tails without truncation. |
| test_cuts, test_failures | Kill at thirteen boundaries. Inject three sync failures and a truncate error. Require the exact previous WAL or a zero-length file according to the cut, byte-identical base, no false acknowledgment and Goose and stock restart with integrity. |
| test_rollover | Increment the first salt from 0xffffffff to zero and recover the empty generation. |
| test_passive_handoff | Run a real stock writer, Goose PASSIVE and attempted reset while still owned. Kill the last stock owner to exclude its cleanup. Require a successful first-owner reset and stock reopen at the committed version. |

A first owner can recover an existing zero-length WAL from a valid same-format base. Recycling a nonempty log in place, concurrent reset, automatic scheduling, shrink, DD worker parity and power-loss certification remain open. The DD replacement gate must still return 2.

## Shared-index layout across regions

Both profiles require [TestScan.test_regions](tests/wal_recover.py) under `wal-recover`. Stock creates 8180 frames and three 32 KiB regions with different pages on each side of the 4062/4063 and 8158/8159 boundaries. On an immutable WAL copy the direct-AOT driver builds the complete page directory and hash arrays with [the same address calculation](sqlite/wal_layout.goose) used in live publication, recovery and checkpointing. Require every byte after the 136-byte control area to match the independently generated stock mapping, including collisions and region-relative frame numbers. The driver emits bytes only. Live multi-region tests are specified below.

## First commit after truncation · partial B2, B5 and B6

Both profiles require [TestGeneration](tests/wal_generation.py) under `tests/gate.py wal-generation`. The same direct executable handles an established prefix and the [first-commit protocol](PAGER.md#first-commit-after-truncate). Require 4096-byte pages, bounded DD KV changes, an existing empty WAL and a trusted live owner. Allow stale directory data after stock TRUNCATE and an empty geometry after stock first open. Keep the first transaction within one region and allow retained capacity up to three regions.

- **test_truncate** holds a stock database-only reader across the entire operation. Require old visibility after lookup publication, stock writer exclusion, a byte-exact directory, header and frame checksums, exact positional writes, header and directory sync before frames and another WAL sync before publication. Compare a fresh stock process and detached recovery with an independent SQL transaction. Require stock append, checkpoint, truncate and reopen.
- **test_conflict** checks both a preexisting stock writer and a stock winner between the Goose read pin and WRITE acquisition. Never overwrite the winner’s data.
- **test_cold** starts after last-close reopen with no page geometry in SHM. Stock must accept the published geometry.
- **test_goose_reset** starts the first Goose transaction on the same files after Goose sole-owner TRUNCATE. Require a pinned stock reader to retain the old state, independent stock visibility of the new state and clean stock reopen.
- **test_randomized** uses seed 0xFEED32 for 40 generations with nine independently routed keys, binary values, repeated updates, competing first writers and reader pins. Compare every rowid and typed column, all six tables, index contents, salt changes, checksums, integrity and independent reopen against stock.

[TestFirstCrash](tests/wal_generation.py) runs in the same gate. A separate stock process truncates the WAL and holds a database-only transaction. Require unchanged database bytes, the original pinned view with integrity, independent stock recovery from the file pair, stock restart with stale SHM and a successful subsequent stock commit and checkpoint. On a sibling copy require direct Goose first-owner reconstruction, agreement with stock on control bytes and all defined lookup entries, then another stock transaction.

| Test | Required interruption coverage |
| --- | --- |
| test_kill | Kill the writer at 25 pauses from the read pin through directory clearing, WAL header write, both initial syncs, every frame header and payload, commit sync, each lookup, both half and complete header copies and lock release. Check the acknowledged case separately. |
| test_faults | Inject ENOSPC on each of nine writes, EIO on each of three syncs and a writer unlock error. Never report a successful commit after these errors. |
| test_short | Enforce eight real file-size limits within the WAL header, frame header and frame bodies. Require the exact resulting length. |
| test_bad_header | Refuse malformed prefixes and a damaged complete header without changing the base, WAL or existing SHM. |

An intact base is required before accepting a zero-frame view. With 1–31 WAL bytes accept only a prefix of the sequence-zero header generated here, validating every available checksum byte. At 32 bytes check the full WAL header. With additional bytes retain the salt and checksum order and index valid frames. Until the first valid commit, publish zero visible frames and no geometry. A fresh stock recovery may leave lookup bytes unspecified if there is no complete frame. A surviving owner can still see the old view when the on-disk commit is complete. A mismatched header pair requires recovery. No retry over a nonempty WAL with zero published end. Process death and injected I/O failures leave device power-loss durability and DD replacement blocked.

## Live index regions · partial B2, B5 and B6

Both direct profiles require [wal-regions](tests/wal_regions.py). Bound the active index to three 32 KiB regions and 12,254 frames. Use global frame numbers for commit, checkpoint and WAL offsets. Restart the hash numbering within each region. See [the growth protocol](PAGER.md#extending-the-mapped-index).

- **TestRegionRecovery.test_rebuild** recovers 8,160 stock frames. Interrupt allocation in the second and third regions, mapping, lookup copying and header publication. Require exact first-owner reconstruction against an independent stock mapping, unchanged WAL and inode, stock integrity and a new stock transaction.
- **test_space** injects ENOSPC at three SHM allocations. Verify the exact partial extent and unchanged data files. Resume under exclusive recovery locks and compare every required index byte.
- **test_backfill** requires a three-region exclusive checkpoint to match stock FULL database bytes and progress. Follow with verified sole-owner TRUNCATE and stock reopen. Preserve the SHM extent.

The live writer uses the same three-region bound. It locks WRITE and shared CKPT before any growth, remaps its own descriptor, checks the committed directory and both header copies, and clears only newly entered regions before entering the WAL write path.

Require [writer lookup transfers](PAGER.md#writer-lookup-transfers) to use
the same bounded readback as recovery. Check the complete lookup under
WRITE. Bulk clear only unreachable slots. Retain atomic publication of
live entries and both headers, all reader locks and the original sync
sequence. Concurrent PASSIVE checks remain independent.

- **TestRegionWriter.test_lookup_edges** holds a stock reader at 8,160 frames. Reject single-byte differences at the directory start, hash boundary, both transfer boundaries, a region transition and the last unused byte. Require unchanged WAL and headers, then successful append after restoration and stock restart.
- **TestRegionWriter.test_second, test_third** span 4062–4063 and 8158–8159 within one four-frame transaction. Pause on the new region’s first lookup. Require stock writer and checkpoint exclusion, old stock and Goose snapshots, all lookup bytes against stock recovery, subsequent stock append, partial checkpoint and truncation. Reuse stale second-region capacity without extending the file.
- **test_interrupt** kills at 17 allocation, mapping, frame, lookup, publication and release boundaries. Require exact WAL lengths and bytes, the prior pinned stock view, stock last-owner reopen, another stock write, then Goose recovery on a sibling copy with the stale index.
- **test_space, test_remap_failure** force disk-full during third-region allocation and ENOMEM on the exact second-region mapping. Preserve the WAL, release locks and successfully retry on the retained extent.
- **test_bound** reaches frame 12,254, rejects the next Goose update, then permits stock to open a fourth region.

PASSIVE applies the same resource cap. Reader and backfill counts are global. Validate the prefix in each mapped region independently and ignore later entries only beyond the captured local end. Require the same status, marks, attempted and completed counts, database bytes, WAL preservation, all typed rows, integrity and stock reopen as a separate stock checkpointer.

- **TestRegionPassive.test_marks** pins four stock revisions at 4062, 4063, 8158 and 8159. Kill during the first partial copy. Retry and compare progress against stock after each reader release through 8160.
- **test_race** pauses after mapping region two. A stock writer commits frames 8158 and 8159 while the checkpointer owns CKPT. Exclude a competing checkpointer, finish only the captured 8157 frames, then catch up in region three.
- **test_damage** alters a directory number and a hash entry in each later region separately. Reject before changing the base or progress. After restoring the bytes, match stock PASSIVE and reopen.
- **TestRegionWriter.test_second, test_third** also check Goose partial and full progress after a boundary-spanning Goose transaction followed by a stock append, retaining both pinned readers until release.

These Linux x86-64 fixture tests leave shrink, general resizing, concurrent reset, larger generations, asynchronous DD workers, full rollback rehearsal and media durability blocked.

## WAL database growth · partial B2, B3, B5 and B6

Both profiles require [wal-growth](tests/wal_growth.py). Stock SQLite fills the actual DD worker_kv leaf or its automatic primary index on shard 12. Use the same routed mutation, [pager](sqlite/pager.goose) and WAL publisher as other live transactions. Require a complete dense suffix of new pages, no duplicates, one page-one change naming the final size and exactly one commit frame carrying that size. Reject overflow or a result beyond the mutable shard bound. Verify all DD tables, typed values and rowids, forced index order, dbstat shape and integrity independently.

- **TestGrowthWrite.test_table, test_index, test_first** split root 3 from 12 to 14 pages and root 4 from 14 to 16 pages. Test established and empty generations. Hold stock and Goose readers before publication, pause after WAL sync and lookup entries, then verify paired header visibility, old snapshots, fresh reads, stock checkpoint, reopen and subsequent write.
- **test_interrupt** kills the writer after each of eight frame headers and payloads, after sync, during lookup and header publication and after release. Inject a WAL sync failure. Compare both stock and Goose recovery with the stock SQL twin. A complete commit can survive without an acknowledgment.

The database stays unchanged during append. The original stock owner handles growth checkpoints in these writer tests. The following tests exercise [Goose checkpoint resizing](PAGER.md#database-length-changes-and-reset) through the same gate.

| Required cases in wal-growth | Independent comparison |
| --- | --- |
| TestResize.test_stock_table, test_stock_index, test_goose_table, test_goose_index | Compare every resized byte with a FULL checkpoint of the identical WAL in stock SQLite, for both split types and writers. Require WAL sync before copying, ascending extension writes, page one last, exact file size adjustment, database sync, completed progress, inode continuity, stock CLI reopen and subsequent transaction. |
| TestResize.test_kill | Interrupt at 13 barriers including both new pages, the size call, database sync and progress publication. Require the exact physical size for each cut. Reopen a sibling with stale SHM using stock alone, then retry the original through Goose. Both must reproduce the complete stock file. |
| TestResize.test_faults, test_short, test_missing | Inject both sync errors, truncate failure and ENOSPC at all nine page writes. Force three real short extensions, including one byte of a new page. Require no false completion, stock recovery and Goose retry. A checksum-correct log missing a required page cannot supply the torn extent. |
| TestGrowthPassive.test_pinned | Pin pre-split and post-split readers. Compare against a separate SQLite PASSIVE after each release. A later update to page 14 leaves only 13 physical pages at the second safe mark. Verify bytes, both prior snapshots, marks, attempted and completed counts, catch-up and reopen. |
| TestGrowthSequence.test_limit | Seed 216 inserts independently routed keys with 350–484 byte BLOBs then 2500-byte BLOBs after 220 writes. Compare every typed row and integrity after every attempt. Reach 12 through 128 except 13, 67 and 68, skipped at root splits. Each group of 16 starts with stock writer contention, retains a database-only Goose reader and checks PASSIVE before and after release. The current layout accepts 309 writes. The limit refusal must preserve the WAL and logical state through stock reopen. |
| TestGrowthPassive.test_zero, test_partial, test_race | Slot zero blocks all database growth. Hold readers across a partial page, retry and verify integrity. Let a stock writer commit between WAL sync and growth. Publish only the captured backfill without adjusting length to a racing end. |

The strict frozen-copy reader still refuses unaligned files. For live pinned reads or recovery only, a trailing page fragment in an initialized 4096-byte-page base can be ignored when the committed log supplies page one, the entire damaged page and every missing page through the logical end. No shrink, initial database creation through checkpoint, general page reclamation or device durability claim. The replacement command remains blocked.

### DD revision positions in the shared WAL encoder

DD's scheduler reserves a revision for every request and may emit only the last upsert of an uninterrupted run on one key. `sqlite::Batch` accepts ordered one-based positions up to 256. The final position determines the reservation length. Empty positions retain consecutive numbering. The same stage_batch, page builder and frame checksum code service rollback, live WAL and first-generation WAL operations. TestAppend.test_positions compares gaps, a cached floor above the persisted floor and the upper bound against independent stock transactions. Zero, negative, reversed, duplicate and oversized positions must produce no frames.

### DD page window

Both default profiles run `tests/gate.py dd-window`. [TestWindow](tests/dd_window.py) drives real DD initialization, JS cache reads and the executor's KV lookup on stock 4096-byte WAL files. Measure successful base preads via strace and require at most 32 page reads per process in each traced point case. Check exact binary results, a subsequent stock commit, cache cold reopen, startup maxima and a sparse header mismatch. These counts exclude WAL bytes. The [snapshot window](PAGER.md#snapshot-page-window) retains 16 clean pages, a 16-frame scan buffer, up to 12,254 packed latest-frame entries and up to three SHM regions. Each new snapshot validates the committed WAL prefix. Large reads support complete fixed cache/shard WAL catalogs within the live limits below. A malformed large WAL fails closed. See the narrow recovery grant below. Small provisioning, control, Memory and rollback retain the earlier image bounds.

**Window mutations.** A cache put that runs out of compact pages retries against the same locked snapshot in the window. Cache put, delete and expiry can replace or retire overflow chains. Validate the old row, recycle its pages and stage new links before balancing the leaf. Grouped KV mutations still require local records of at most 4061 encoded bytes. Up to three rowid leaves under one parent can redistribute to at most five leaves. Splits and merges propagate through rowid and primary-index ancestors as described below. The dirty budget includes page one and allows 64 pages for KV or 160 for cache. KV validates maxima by scanning the three revision-bearing tables under WRITE. DD startup MAX and these checks are linear in rows. Point-read measurements do not describe those scans.

The required dd-window siblings and floor cases compare stock rowids and contents, revision reservations, a mixed stock write, pinned snapshot, refusal and restart after DD checkpoint. The existing small adapter retains overflow, bulk batch and reclamation behavior within its bounds. Neither path enables arbitrary SQLite schemas, generalized WAL recycling, distributed supervision or hardware power-loss guarantees.

The dd-window transition test grows a stock 128-page cache and shard to 129 pages through DD writes, checks the still-unmodified physical extent, then tests live and detached cold checkpoint and stock integrity. A full image adapter can hand off a rejected local KV batch or single cache put at its exact extent before publication. Writers decide from the pinned logical size under their loan. Cold recovery uses the physical end and a last-frame hint to select the scanner, which must still validate the complete generation. The KV completion-loss check compares key, floor and values within the pinned window under both writer and checkpoint guards, consuming borrowed receipts before any owner close can compact results.

### Live capacity envelope

For the live 4096-byte window, separate the representable page number from
the workloads tested. The offline reader retains its 128 MiB image limit.

| Operation | Guard or required evidence |
| --- | --- |
| Point read and in-place local edit | 64-bit byte offset, page 1 through 0xfffffffe excluding reserved page 262145. No claim of testing the entire address space. |
| Allocation or retirement | Up to 4,194,304 pages (16 GiB), including growth, for a complete free-chain check with at most 4 MiB of ownership bytes. Trunk reads scale with the free chain. |
| Admission with a split Memory tree | Full shard ownership audit up to 262,144 pages (1 GiB). Includes a directory of table leaves. |
| Local publication | 64 distinct KV or 12 cache dirty pages including page one. Active log up to 12,254 frames across three regions. Oversized idle SHM can still block publication until stock owners close. |
| Offline and compact operations | Existing independent bounds apply. No wider Memory mutation, overflow edit or batch support. |

Both direct profiles require the following cases in `dd-window`.

* `extent` fills a stock cache with 33,289 entries to exactly 32,768 pages,
  closes the producer, splits a leaf, checkpoints beyond 128 MiB, refreshes
  again and checks stock integrity and cold DD bytes. Require less than 8 MiB
  VmHWM growth against 264 pages. RSS includes runtime and initialization.
* `large_kv` uses two copies of a 34,001-row stock shard with 3 KiB
  background values. Compare the actual bound floor reservation and upsert
  response against stock SQL, preserve the prior stock reader, bound the WAL
  and checkpoint. Stream every row and rowid against the oracle on reopen,
  require both integrity checks, then recheck the DD startup floor.
* The direct `writer_limits.goose` probe checks logical change sets right at
  the pending byte and at 0xfffffffe, including a hole and an out-of-range
  page. Exercise the actual 4120-byte stride, exact 64-frame maximum,
  excess count and one-byte-short rejection. Physical growth to those
  exact page boundaries is unverified.
* `high_offset` relocates a stock leaf to page 1,048,593, builds a sparse
  stock freelist, and requires stock integrity before and after mixed writes.
  Check exact high-offset pread and checkpoint pwrite, page and freelist
  counts, pinned visibility, frame numbers and commit size, bounded base
  and WAL transfers, a fresh process below 64 MiB VmHWM and restart. A
  deliberately aliased lock page must then fail mutation.
* `space_limit` and `space_refusal` use stock-checked sparse caches at 16 GiB
  and one page above. Both must permit a local replacement. At the limit a
  split must reuse one free page. Above it the same split must be rejected
  with a byte-identical WAL. Checkpoint, reopen and verify stock integrity,
  row, page and freelist counts in both cases. These fixtures occupy about
  17 MB each on the tested filesystem. Use a sparse-file-capable test volume.
* `ceiling` rejects a mismatched physical extension. Larger sparse files
  alone do not establish populated workload performance.

**Interrupted windows.** The exclusive writable DD provisioning owner can trim a partial transaction after a valid generation header. It looks back at most 64 trailing frames (12 admitted for cache), validates the committed prefix and fixed catalog, then checks suffix page order, salts, dense growth, unique numbers and every complete checksum. Take slot zero before truncating and syncing. Require a complete base or a complete committed view. Damaged full frames, shorter generation headers and unrecognized suffixes require separate recovery. The dd-window interrupt test kills a process at each split frame header and payload write, WAL sync, database page writes, database syncs and WAL truncate. Open separate untouched copies with stock SQLite and DD, then checkpoint and compare stock integrity and results again. A corrupt full uncommitted frame must leave the WAL intact. These are process interruptions on local storage. Device flush ordering, torn sectors and power removal remain untested.

### Grouped KV writes on bounded windows

Both direct profiles require [dd-grouped-kv](tests/dd_grouped_kv.py).
Use the bound DD SQL worker branch with the scheduler's reservation,
conditional UPSERT and floor query. The batch format reserves up to 256
positions and copies at most 65536 parameter bytes. Reject unordered or
missing final positions. Each surviving command gets the greater of the
locked floor and cached hint plus its one-based position, including gaps.
A delete retains the rowid and writes a tombstone. Validate all three
persisted maxima once before changing trees. Never replay an uncertain
append. This gate supplies serialized batches to the worker. Scheduling
and queue supervision require separate composed evidence.

* `split` starts with 640 stock-inserted keys routed to one real shard.
  Apply 96 set/delete operations with one commit marker in 12 distinct
  frames. Require table and primary index growth, a pinned prior reader,
  matching stock results including rowids and floor, checkpoint and reopen.
* `mixed` compares gaps, repeated keys, tombstones and 24 seeded rounds
  with intervening stock commits against independent stock transactions.
* `limits` requires byte-identical WAL on dirty overflow (63 dispersed
  updates requiring 65 pages), oversize final record, invalid order, unfinished batch or
  257 reservations. Require success for 256 edits to eight nearby keys
  at 65536 parameter bytes and refusal one byte beyond.
* `space` retires and reuses split leaves inside one transaction and
  reuses the published freelist after restart. Check integrity and page
  accounting on every outcome.

* `competing` observes actual writer-byte contention behind a stock
  transaction. Re-read the floor on acquisition, preserve a pinned
  reader, reject a stale reservation after an external row-only change
  and admit the updated hint.
* `churn` uses 200 deterministic mixed groups, 29 stock transactions and
  171 candidate commits. Verify every row and restart every 20 groups.
* `capacity` compares the same 62 updates at stride one and stride eight.
  Require exactly 18 and 64 frames respectively and reject a 65th page.
* `cuts` and `full_cuts` interrupt the 12- and 64-frame publications after
  a stock WAL prefix. Exercise all 24 and 128 header/payload calls, disk
  full, sync interruption and error, and writer unlock interruption and
  error. Compare exact WAL prefixes and old and new live readers, then
  cold recovery on independent stock and DD copies without resubmission.
  An ambiguous failure requires an empty reply and retired handle.
  A complete commit can be recoverable even when live readers still
  observe the prior revision. Reject a damaged checksum or a fully
  checksummed 64th non-commit frame with unchanged files. These process
  tests exclude device failure.
* `memory` reads the direct worker's post-commit Linux VmHWM after 1,
  62 (nearby and dispersed), 96 and 256 operations. Require less than 16 MiB per process on this
  fixture, record final frame counts and compare the stock outcome.
* `dd-window` also requires `group_transition` to cross from 128 to
  130 pages under one two-key reservation, then checkpoint and reopen.

For optional latency measurements, build the release profile at effd641
and the candidate in separate directories. Source `scripts/reference.sh`
and run `/usr/bin/python3 -B tests/dd_grouped_perf.py /path/to/previous/out/dd-sql out/dd-sql`.
Alternate 31 pairs on fresh copies for single-key update and insert.
Run the 96-operation split, 256-operation repeated-key case and both
62-key distributions on the candidate. Verify identical ordered contents, floor, integrity and
stable frame counts. Timings include process launch and worker commit,
exclude fixture setup and verification, and carry no wall-time threshold.

### Populated shard comparison

Both profiles require [dd-scatter](tests/dd_scatter.py). Use the pinned
DD worker's transaction branch, open settings and batch decoder. The
candidate uses the memory64 owner. The reference runs DD's SQL over the
test transport to stock SQLite. Require identical framed replies and
one BEGIN IMMEDIATE, reservation, ordered mutations, floor read and
COMMIT. This measures persistence semantics. The reference transport
is unsuitable for a native throughput comparison.

Start both engines from the same 141012992-byte stock shard with
34000 routed accounts and 3072-byte values. Insert 48 invoice changes,
commit an intervening stock update, then reserve five positions for
four mutations including tombstones and repeated keys. Check both
tree splits and floor 55 at restart. Repeat with 20 dispersed changes
above 2^53, 62 dispersed updates with 1000-byte values, another stock
writer and 20 neighboring changes ending at
the maximum signed 64-bit floor. Refuse the next reservation with an
unchanged WAL. The 20-key updates require 22 frames each. Require 64
frames for the 62-key update and refuse 63 keys before any WAL change.
No branch rewrites are necessary for these fixed child ranges.
On detached copies with a pinned reader, inject disk full at the
last frame payload and I/O failure at WAL sync. Both must suppress
the reply and retire the owner. Verify exact prefix bytes and cold
recovery of the prior or complete group on separate stock and DD
copies without replay. This does not simulate device power loss.
Compare every rowid, typed column and integrity result
after each commit and after both checkpoints. Keep a prior stock reader
through each sequence. Measure distinct frames, table branches and
worker VmHWM (under 16 MiB on this fixture). The 34,000-key gate is
separate from the ordinary composed public-read workload.

### Single-write latency with retained revisions

Use clean release builds of 5702ca8 and the candidate. In the candidate
checkout source `scripts/reference.sh`, then run
`/usr/bin/python3 -B tests/dd_writer_perf.py /previous/out/dd-sql out/dd-sql`.
This optional timing comparison requires both binaries. The two modes
start with identical 34,000-key rows and apply the same stock changes.
Ordinary traffic starts with TRUNCATE and grows its log normally.
Retained traffic keeps a stock reader on the original state with a
1,401-frame WAL at the first timed write. Rotate prior, current and
stock-transport order over 31 single-key updates and 31 inserts. Check
exact replies, rowids, typed data, integrity, WAL sizes and frame counts
between candidate builds, then checkpoint and reopen. Report nearest-rank
p50 and p95 separately by scenario. The measurement includes a fresh DD
worker launch, database open and FULL commit. The independent stock
transport includes IPC, so use it as a semantic oracle. Neither these
times nor the composed HTTP reads measure persistent server write latency.

To isolate costs in this same workload, build release, source
`scripts/reference.sh` and run
`GOOSEW_DAEMON=0 /usr/bin/python3 -B tests/dd_writer_phases.py 31`.
The harness instruments only a temporary guest. It compares each write to
the normal release worker and stock transport, including pinned reads and
stock reopen. Times are nanoseconds, with frame pass counts and database
growth in pages. Open includes shard configuration. Both open and the DD
write job include their own prefix scans, which include frame checksums.
Do not sum nested times. The job also reports the revision scans, WAL and
directory sync calls and residual time. Probe overhead is included. Use
the uninstrumented comparison above for end-to-end latency.

### Ordinary native DD gate

Run `scripts/dd-ordinary.sh fast /path/to/goose-linux /path/to/goose-codecs /path/to/goose-https` and repeat with `release`. Use git checkouts containing the script's pinned commits, Node v24.22.3, the usual Linux tool prerequisites and access to the pinned archives. The script stages Linux 1d0d203 in a temporary directory, checks the exact codec and HTTPS pins, uses the committed SQLite HEAD with Linux's signed snapshot registration and its opt-in v1 list probe and runs Linux's `integration/full_dd_native.py --persist --deployment` with all providers. The staged gate checks the static executable, native lost KV replies, grouped Memory results, authenticated deployment, rollback, stock disk contents and restarts. No consumer checkout edits are required. Run separately from the standalone dd-window profile tests. It uses the Linux test grants and instrumentation. It does not exercise large live deployments, unrelated outbound transport scenarios, general supervision or physical-device failure.

**Admin lifecycle.** With the stock DD executable supplied, the same
[ordinary harness](tests/dd_live_snapshot.py) calls [dd_admin](tests/dd_admin.py).
It stages two real deployments for one worker and an expired temporary
worker using stock DD on loopback. After stopping that server only the
disposable deadline is backdated. Require the original HTTP handlers to
clear the expired pointer, list the full and filtered history, undeploy
twice while a stock reader is pinned, return 404 before and after restart,
then roll back and serve the old release. Compare the JSON trace with stock
and verify untouched history, active IDs, integrity and stock DD reopen.
Without the optional stock executable these comparisons print NOT RUN.

**Populated shard comparison.** Supply the verified stock DD server as the
fifth argument to both ordinary commands. Without it the comparison is
explicitly unrun. The test uses Linux's pinned 100,000-key deployment,
routes 34,000 extra 3 KiB values to shard 16 and places the first result
at the end of that populated shard. Use independent copies of identical
stock data. Execute DD's real HTTP list with prefix `k`, cursor `k090000`
and limit 10 on stock and registered DD. Check all keys and values,
change the first result and floor with a stock writer while a reader is
pinned, then check the old revision, next response, restart and stock
integrity. Report the first request after health and nearest-rank warm
p50/p95 of 20 requests per launch in nanoseconds. This includes HTTP and
runtime work. The first request can include linear MAX scans. The OS cache
is uncontrolled. Timings are diagnostic, with no performance parity claim.

**Fast-profile regression check.** At 57c371b the direct -O0 standalone WAL driver trapped after confirming WAL length, before the first database read. The release driver and the composed owner passed. Increasing the memory maximum in a disposable build did not fix the trap. Keep the lookup buffer local to the phase after frame encoding. Reproduce with `./scripts/check.sh fast` and the required wal-write gate, including its stale-floor rejection and all publication cuts. The precise backend cause remains unconfirmed.

### DD indexed range and point gate

Both profiles run `tests/gate.py dd-ranges` through the direct memory64 owner. Stage DD's pinned state_kv_list_json, state_kv_get, memory_items and memory_point in the isolated DD driver. The [#83](https://github.com/mewhhaha/dd/issues/83) workload uses 100000 keys across 32 file-backed stock shards, an exclusive nonempty cursor at 90%, ten results, tombstones, Unicode, missing prefixes and pages crossing promoted keys. Seek to the greater of prefix and cursor in each BINARY primary index. Preserve DD's prefix check, merge and value fetches. The pinned DD contract still treats an empty cursor as absent. An explicit cursor after the empty key requires a bridge change. The [#84](https://github.com/mewhhaha/dd/issues/84) workload uses 1000 fields of 151 bytes, the capped initial page, last-key and missing point reads and a stale revision check. The full JS snapshot has its own separate gate below. General Memory list and arbitrary SQL remain unsupported.

`tests/dd_ranges.py` reports startup separately from measured storage operations using a marker after the shard handles are warm. Sum successful shard database and WAL reads separately. For committed prefix validation, include the successful read-only WAL mapping extent as well as preads. These are logical bytes, not physical disk I/O. Stock readers retain the original snapshot while stock extends every WAL from one frame to 33. Only the floor page changes, so the queried values come from the base. Ordinary calls require a complete scan per statement. Compare with the explicit [synchronous read scope](PAGER.md#scoped-wal-prefix-reuse). Cold starts without prefix evidence and warm repeats the same DD operation before releasing the read marks. Both run with initialized handles. Warm includes teardown. The read scope does not span independent requests. No change to DD, default registration or the production launcher.

| Measured DD call | Base bytes each | Full WAL bytes, 1 / 33 frames | Cold scoped WAL bytes, 1 / 33 | Warm scoped WAL bytes, either |
|---|---:|---:|---:|---:|
| Late page of ten, 42 statements | 913408 | 174384 / 5711664 | 133184 / 4352064 | 1344 |
| Last-field point | 28672 | 4152 / 135992 | 4152 / 135992 | 32 |
| Field lookup plus version | 32768 | 8304 / 271984 | 4184 / 136024 | 64 |

The 32 independent shard prefixes must each be scanned once on a cold page. A warm hit reads the 32-byte WAL header and checks the publication again. A query whose data lives in WAL also reads the relevant pages. The gate checks reply bytes, validation traffic and unchanged warm base reads. It reports nearest-rank p50 and p95 nanoseconds over 31 interleaved rounds using clock_ns without strace. These are local storage-call measurements. Host contention and filesystem cache state influence timing. Startup scans, JS, network and the Linux standard gate are separate.

* TestRanges.transfer checks the complete 33-frame prefix, including
  obsolete-frame corruption in three mapped positions, exact unmap,
  forced ENOMEM with complete pread fallback, stock TRUNCATE and reopen.
  A held nonzero reader mark and shared checkpoint guard protect the
  read-only range. At eight or more frames use up to 1 MiB of complete
  pages starting at file offset 4096, copying at most 15 frames at once.
  Read the ends, any uncovered suffix and failed transfers with pread.
  Release before returning, including checksum failure. No mapping spans
  statements. All frame checks, read mark rules and whole-prefix fallback
  remain mandatory. Mapping assumes cooperating SQLite locks and a healthy
  local filesystem. Truncation outside the locking protocol or a mapped
  media error can fault the process. Device qualification remains open.
* Each new window initializes its page cache, directory and frame batch
  by copying a constant zero block. Allocate only the frames to be read
  for short logs. Never reuse previous window contents as initialization.
  Keep committed-prefix checks independent of allocation and transfer
  choices. The same zero initialization applies to writer and reader
  directory restoration. Exercise tiny, partial, exact-batch and multi-
  region WALs through the existing read, recovery and publication gates.
* TestRanges.generation interleaves a stock append, full backfill with a blocked TRUNCATE, equal-length generation recycle between scopes and cold reopen. Check stock values, WAL-resident pages and integrity.
* TestRanges.damage rejects five changes during a held mark, including same-length obsolete-frame corruption and a short committed tail. Restore only the disposable input after each injection.
* TestRanges.bounds checks a hit at 256 frames and full validation on the same prefix with an incomplete unpublished tail or 257 committed frames.
* TestRanges.busy holds a stock writer during a repeat. Require the updated result after release. Check abandoned statement cleanup, stale handles, preparation limit and stock TRUNCATE. Test-only synchronization pauses are forbidden in a serving read scope.

### Recursive window repair

Both direct profiles require `tests/gate.py dd-tree`. On independently validated stock files above the image policy, a cache or KV edit can grow the table and primary-index roots without changing their catalog page numbers. Keys are local BINARY index payloads through 1002 bytes and positive rowids. Ordered descent retains at most 32 page numbers and ordinals per tree. The writer merges adjacent siblings when a divider and both children fit. It can substitute a predecessor for a deleted interior key, repair an empty child and contract the root. Underfull nonempty pages may remain. Retire pages onto the ordinary SQLite freelist and consume validated trunk entries before extending. No file shrink or auto-vacuum.

The distinct-page limit (64 for KV, 160 for cache) includes changed leaves, ancestors, allocation metadata, the KV revision floor and the last commit-size page one. Unchanged pages consume no frame. Refuse excess work before WAL or SHM directory publication. The corresponding budget bounds exclusive tail recovery. Large batches, rewriting windowed KV overflow records, malformed or aliased trees, broader schemas, unrestricted depth and unrestricted page allocation remain unsupported. The independently integrity-checked input precondition applies. Only touched paths and the free chain at allocation or retirement are examined.

* TestTree.rowid grows 527 stock cache leaves through the first full rowid root and back. TestTree.index and limit grow three- and four-level primary indexes and collapse after deletion. Check pinned stock visibility, unchanged roots, dbstat accounting, TRUNCATE, reuse and cold integrity.
* TestTree.kv commits a stock-differential eleven-page write. TestTree.limit admits the twelve-page cache cascade. TestTree.deep_kv admits the thirteen-page KV cascade and verifies the floor after reopen.
* TestTree.promoted evicts all 155 keys of a stock multilevel index in a seeded permutation. Check exact keys, levels and stock integrity at each step through empty roots and regrowth.
* TestTree.split_cuts, merge_cuts and floor_cuts interrupt 12-page index expansion, seven-page contraction and eleven-page KV publication at every frame header, payload and WAL sync syscall. Recover untouched unbackfilled pairs independently with stock SQLite and DD and verify shape, effect, floor, free space and integrity after DD checkpoint. A process killed at sync may already expose all committed bytes. This does not prove device durability.
* TestTree.growth_io keeps an older stock read transaction open across 64 cache inserts with 967-byte keys and 2400-byte values. Count database and WAL preads and pwrites over the entire disposable storage invocation including initialization. Require no base writes, a dense WAL delta of at most 12 frames, stock visibility and integrity after restart. Report write amplification as WAL bytes divided by value bytes, excluding key bytes and checkpoint I/O. In the initial run the file grew from 157 to 255 logical pages, writes ranged from four to ten frames, and aggregate WAL bytes per value byte were 8.637. The final process read 3938552 WAL bytes against a prior 1297832-byte WAL. Startup and the write each validate a snapshot. This measures a cold storage process, separately from the warmed read counters above.

### Split Memory shard admission

Both profiles require `tests/gate.py dd-split`. Generate the two stock SQLite 3.46.1 extents from the d35ccaf probe using seed 5884. The 72-page image holds 1,000 Memory fields and the 247-page image adds 3,125 KV rows. Assert exact page counts before edits. TestSplit.compact and window compare DD's point result with stock across a live stock revision change, check a stale get, an absent field, a second scoped read, a cold reopening and a DD checkpoint. Reopen with stock, compare every Memory row and require integrity_check=ok.

TestSplit.bad_compact and bad_window mutate nine structures on each cold file. Reject repeated, cyclic and reserved child references, wrong tree ownership, a bad separator, overlapping cells, a damaged promoted record, duplicate index links and a freelist conflict. Check unchanged bytes and no WAL side effect. The audit is an admission check on split Memory state roots 5 or 6 under the existing fixed WAL schema. The compact mutation path still requires its prior layout. No new write grants, general corruption certification or physical durability claim.

### Scriptw Memory prefix continuation

Exercise DD ca6dff2 [memory_items](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose#L1183-L1229)
via `tests/gate.py dd-split`. Three equality terms bind the entity. The
fourth parameter supplies both the inclusive lower bound and the prefix
of the exclusive upper bound `?4 || x'ff'`. Seek to the lower bound in
the composite index and visit matching UTF-8 keys in SQLite BINARY
order, including interior entries. Stop before crossing a prefix or
entity. Omit deleted rows. Return full typed TEXT and BLOB pairs,
including empty values and values larger than the initial 4 KiB
partial-open cutoff. Empty prefix means the entire entity. DD Scriptw
performs its own sorting, reversal and limit after merging the response.
There is no separate upper-bound or cursor parameter.

* `prefix_binding` compares the original SQL via DD's binary parameter and
  result codecs with stock including NULL, numeric, BLOB and text binds.
* `prefix` and `prefix_limit` cover split trees, empty and missing ranges,
  combining characters, NUL and non-ASCII suffixes, neighboring entities,
  overflow and deleted keys. Reject the entire SQL result beyond 1,024
  live items or 512 KiB of projected bytes. No limit pushdown.
* `prefix_revision` suspends after a real partial open. Require DD's
  separate version check to reject a changed revision above 2^53 without
  returning rows. An unrelated floor update is allowed. Check a pinned
  old reader, TRUNCATE and a fresh request. The read scope still requires
  an uninterrupted mark and rechecks the current publication.

* The [ordinary gate](tests/dd_prefix_live.py) compares six HTTP response bodies
  between stock and registered DD. Run partial-open and point-first callbacks
  on a stock 1,004-item entity, including repeated reads, a committed stock
  deletion, overlapping prefixes, Unicode, reverse, missing and zero-limit lists.
  Empty-prefix SQL is tested directly. Materializing all 1,000 values in JS
  can exhaust the stock Scriptw fuel budget even with a small result limit.

### Pinned range descent

KV list, Memory item, prefix and snapshot scans carry the last table
descent inside the current immutable statement. For increasing rowids,
start at the prior validated slot only along the common ancestor path.
Check the slot again and validate every newly traversed separator and
leaf cell. Restart from the first slot after changing children or moving
backwards. The cursor retains no page slices, never crosses a read mark
and is unavailable to table mutation. `dd-split` rowid_order compares
1,000 exact stock rows across shuffled runs, eviction, checkpoint and
reversed rowids. Keep the full WAL and record checks intact.

### DD raw Memory transactions

Run `tests/gate.py dd-raw` after `scripts/dd.sh`. The disposable owner
executes the [pinned worker body](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose#L1385-L1415)
between job delivery and completion. Include the original parser,
parameter binding, single and grouped commit paths. Stock SQLite
independently executes the inventoried SQL on a second database. Compare
replies, committed count, cached floor and all typed rows with rowids.
Bound each attempt timestamp by the test clock. Keep the ordinary native
dispatcher and its typed adapter separate from this synchronous gate.

* Hold one pinned snapshot and writer loan through command lookup,
  revision check, conditional floor update and fallback RETURNING. Keep
  repeated state edits visible to subsequent statements. Require the
  matching meta, preserve owner epoch and bind the checked receipt key
  before completion. Validate each outbox ID, ordinal and revision.
* After the complete, unchanged shard catalog, admit only page-one
  triggers of the form `CREATE TRIGGER name BEFORE INSERT ON memory_outbox
  WHEN NEW.kind = 'value' BEGIN SELECT RAISE(ABORT,'message'); END`.
  [Parse each definition](sqlite/trigger.goose) in full. Support simple
  or double-quoted names and doubled quotes in string literals. Compare
  the new kind byte for byte in the writer snapshot. A match fails the
  insert through the existing DD error path. DD rolls back the command
  or its savepoint. DD does not expose the SQL message. No general SQL
  trigger execution or trigger DDL is provided. TestRaw.test_trigger and
  test_unknown_trigger compare live stock-installed triggers, grouped
  rollback, retry after DROP and rejection of other bodies and predicates.
* Support one named dd_item savepoint at a time. Snapshot dirty pages
  and the floor, restore both on failure, then release. Publish one WAL
  commit after the last successful release. A replay reserves nothing.
  Refuse a partial command or an unfinished mutation. Rollback and close
  discard private pages.
* The compact writer accepts at most 128 pages. Memory state and its
  primary index may split. Values use up to 12288 encoded bytes, with
  overflow pages shared with the shard allocator. Keys still need local
  index cells. Metadata, command receipts and outbox require local leaves.
  Text binds remain at most 4 KiB and MemoryVersion keys at most 256 bytes.
  Mixed KV/Memory transactions and nested savepoints remain unsupported.
* The shared arena grows on first use per concurrent loan by 256 pages
  (128 immutable base, 64 working and 64 saved) with at most 34 loans.
  Admit at most 63 staged pages and reserve the last WAL slot for page one.
  Keep the private freelist visible across statements. Publish the final
  header only after all referenced pages. TestRaw.test_pages and test_split
  compare overflow, rollback, split, merge, delete and page reuse with
  stock SQLite, including a KV overflow chain on the same shard.
* Test a failed command after receipt and effects, same-group replay,
  two entities on one shard, invalid bindings, abandoned loans, oversized
  rows, pinned stock reads, stock writes above 2^53 and checkpoint.
  Interrupt writes and final sync. A missing acknowledgement can mean
  a fully visible commit on reopen. Never retry that mutation blindly.
  The worker's provisional counts are invalid on outer failure. Only
  a successful completion can release replies or actions.

### DD default Memory snapshot

Run the unedited pinned DD state_mem_load_snapshot_json through `disposable-storage snapshot WORKER BINDING ENTITY`. The exact UNION returns a NULL / integer revision / NULL row even for an absent entity. Under that same reader mark, visit every live key in SQLite BINARY order including promoted entries. Preserve BLOB contents and encoding. The caller emits a decimal revision string. Support at most 1,024 live entries, 3,075 projected fields including the revision row, and 512 KiB of text and BLOB bytes combined. Refuse excess data before returning the first row. No automatic read scope or hidden marks between callbacks.

TestSplit.snapshot checks an absent entity, deleted keys, a 64-bit revision above the JavaScript safe integer range, a concurrent pinned stock reader and a stock revision change. TestSplit.snapshot_limit checks 1,024 versus 1,025 items, independent byte exhaustion and a subsequent point read. These are storage checks. Actual runtime behavior requires the separate signed server test.

### Native Memory contract and Linux transport handoff

Append the absolute path to the stock DD executable (SHA256 38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179) to the ordinary command above. This requires both real HTTP runtimes to pass. Without this argument the paired test prints NOT RUN. Use the Linux L80 generator on fresh disposable data. Require the 69-page Scriptw and 230-page default JS fixtures, 33 pinned frames, two initial HTTP calls, a stock write advancing the entity to revision 35 under an older stock reader, live visibility, two calls after restart, listener health, exact stock projection and integrity. Check repeated point reads, missing and deleted keys, reverse prefix order, zero and full limits, expired handles, promise refusal, thrown exceptions and a later callback.

**Linux host contract.** A full DD snapshot here is 212025 UTF-8 bytes. Linux eeba2e2 rejected packets above 65536 bytes including metadata. Replaying the last 308 fields worked but 309 disconnected. The 1d0d203 L80 host now owns op 5 framing through `live_registered.install_snapshot`. Keep one blocked consumer on each dedicated answer queue. Validate request serial, operation, slot, offsets, lengths and kind before decoding a complete reply. Linux uses at most 52 fragments of 61440 bytes including an allowance for JSON escaping. No change to DD's SQL statement, projection limits or callback. The old SQLite-side transport experiment is removed.

Run Linux's snapshot_limits on the same executable, including large escaped results and a projection above 512 KiB. Stock must accept all three fixtures. Only the over-budget case should return HTTP 500 from the candidate, twice, with a healthy listener.

**Scope integration.** Linux L80 now owns the versioned list probe. It binds the slot instance and passes the captured token to the versioned owner. For a scoped list, check the instance and abort flag after the synchronous storage call and end the scope before exposing output. The unscoped path remains the default. The host must not reuse marks after a return, cancellation or reader unlock. Run the real 100000-key HTTP list, verify stock commits with older readers across two WAL resets, and trace four post-startup requests each with 1 and 33 pinned frames. Require the original ten results and 224 database pages per request. The scoped path must scan 32 complete prefixes plus ten headers per request. Count 42 complete prefixes without it. The standalone storage counters exclude other host activity. Historical L70 comparisons and the extended transport suite remain separate.

### Cancellation and synchronous scope ownership

Use the [versioned Linux handoff](PAGER.md#scoped-wal-prefix-reuse) on a single synchronous owner. TestRanges.cancel holds a validated prefix with an unfinished statement. Wrong-generation and wrong-token cleanup must leave stock TRUNCATE busy. Matching cancellation retires the statement and releases the mark before the next call. Truncate, commit a new revision, start the next generation on the same owner, inject late cancellation, and require TRUNCATE busy again. Verify only the new result is delivered, then stock integrity and successful reset. Closing a connection during a scope discards its private output. The test pauses are barriers for deterministic contention. Never retain a prefix across a reader unlock. Scheduler-level socket cancellation and reply-queue teardown require separate host evidence.

### DD recycled WAL extents

Both direct profiles require `tests/gate.py dd-reuse`. Follow [SQLite file format §4](https://sqlite.org/fileformat2.html#the_write_ahead_log), [WAL locks](https://sqlite.org/walformat.html) and stock SQLite 3.46.1 walRestartHdr and walRestartLog. A restart can leave a 36-frame physical file containing one committed frame and multiple older generations. Use the published end for live operation. Under WRITE or exclusive recovery, recognize only bounded, frame-aligned old runs behind a nonzero checkpoint sequence. Require monotonically older first salts modulo 2^32 within the half range, consistent second salts within each run and plausible frame geometry. Never skip a current-salt frame. Validate the active generation normally including its checksums, commit, geometry and catalog. The stale bytes are outside the snapshot. They do not count as commit evidence. Scope reuse and lost-completion attribution still require the exact physical end.

* TestRestart.tail and reset compare repeated stock RESTART, rollback, pinned old visibility, a DD KV batch, cold stock recovery, TRUNCATE and stock integrity. Refuse ambiguous physical ends and current-generation suffixes under the live writer without modifying either file.
* TestRestart.window covers the larger pager, 95 recycled stock frames after one live frame, longer than the 64-frame dirty budget, independent cold reopen, DD mutation and live checkpoint. Keep three index regions, 12254-frame physical WAL and 64-page KV and 12-page cache mutation limits.
* TestRestart.cuts injects process death or EIO during obsolete-tail retirement and append. Check the exact durable prior or complete new state independently with stock. No power-loss, hardware sync or media-corruption claim.

### Commit-time restart under live readers

For checkpoint-enabled DD owners, defer restart until the first successfully staged commit following full backfill. Explicit TRUNCATE retains its separate lock and busy contract. The versioned Linux host owns read cancellation checks. WAL directories still require the same uninterrupted nonzero mark. The required dd-reuse gate adds the following direct AOT cases.

* TestRestart.append holds stock and Goose readers on the latest WAL revision through FULL. Require append without replacing the pinned prefix. Admit a stock writer, keep RESTART busy and recycle after the readers exit.
* TestRestart.cycles uses two DD processes and two independent stock processes against one file. Alternate FULL and RESTART for 32 cycles. Require unchanged rollback bytes, increasing salt and sequence, unchanged inode and extent, stable pinned readers, a stock append after each Goose commit, exact row and index comparisons against a separate stock execution, cold stock recovery and final TRUNCATE. Report nearest-rank p50/p95 for the DD batch plus immediate floor read over the persistent actor pipe. These measurements include local scheduling and sync costs.
* TestRestart.regions recycles 4064 frames into a first-region commit on a large shard. Verify stock recovery, a detached DD append, live checkpoint and stock integrity. TestRestart.sync injects EIO at the four syncs. TestRestart.restart_cuts kills the writer at 24 points including both header publications, checkpoint metadata, old payload replacement, commit sync and lookup changes. Compare a surviving stock pager with two independent cold copies opened by stock and DD. Require fresh reads and stock integrity after DD checkpoint.
* Keep existing limits on catalogs, database size, dirty pages and index capacity. A saturated log with a blocking reader cannot advance beyond that capacity. Sequence 0xffffffff requires explicit TRUNCATE before a new generation. The bounded recycling path does not admit arbitrary damaged files, salt histories, preallocation, page shrink, general SQL, or online healing of uncertain results. Replacement remains blocked.

### Native reply cancellation and post-reset freshness

With the pinned stock DD argument, require these additional tests on the same signed deployment executable in both profiles of the ordinary gate.

* Run Linux 1d0d203's snapshot transfer cases. Pause after the first or third 61440-byte part. Require a separate stock commit and TRUNCATE during the pause, then a TCP reset. Verify four retirements, joined children, stable descriptor counts, strictly newer generations in the same slot, fresh values, restart and a normal client write half-close. This covers a uniquely identified direct fetch. Shared ambiguous slots, continuations without a direct fetch ID, cancellation after the last part and abrupt worker death with a dirty queue remain open.
* Cancel a scoped 100000-key list after reading and before delivery. Require discard status zero from end_reads_v1, HTTP 500 for that cancellation, stock TRUNCATE on all 32 nonempty shards and two correct replacement reads. Never reuse a validated prefix after unlock.
* Run tests/dd_live_snapshot.py recycled_reads with stock and registered DD on separate copies of the same 1000-field Scriptw catalog. Start with a 33-frame WAL. Perform 20 stock RESTART and commit pairs. Require changed salts, unchanged inode and 135992-byte extent, the exact new value on the immediately following HTTP request, stock integrity and revision 54's value after restart. Report nearest-rank p50 and p95 for those 20 loopback calls including scheduling, excluding the preceding checkpoint and commit. These are local observations without a latency threshold.

### Live writer loss with an intact published end

Both direct profiles require `tests/gate.py dd-survivor`. Use SQLite 3.46.1's [WAL reader algorithm](https://sqlite.org/fileformat2.html#reader_algorithm) and [TRUNCATE checkpoint](https://sqlite.org/c3ref/wal_checkpoint_v2.html) on independent disposable files. Keep the original stock connections open from before each writer exits. At each cut compare the live result and checkpointed database bytes with the stock checkpoint twin. Separately let stock recover a cold database/WAL copy without shared memory. A complete frame on disk can be absent from the surviving clients' published snapshot.

* TestSurvivor.append and zero cover 32 boundaries across a normal DD batch, first commit after TRUNCATE, full backfill and in-place recycling. Require exact rows, floor, primary index, stock integrity, a later stock commit and DD batch and cold stock reopen. Lost completion evidence must remain unavailable while the live end disagrees with the physical file. Evidence after checkpoint describes visibility only.
* TestSurvivor.busy holds stock and DD readers individually and together. Require busy, unchanged files and the original snapshot until release. TestSurvivor.damage refuses damaged active frames, salts and suffix checksums. TestSurvivor.repeat stops a second process while settling the first loss. TestSurvivor.io injects four sync or truncate errors and requires handle retirement and a new successful checkpoint.
* Only explicit checkpoint on a writable DD shard may discard the recognized suffix. Require both header copies, all control and reader locks, valid published prefix, matching visible lookup, checked backfill and a bounded single transaction in DD page order. Complete frames must pass rolling checksums. A final header without its payload is permitted. Unknown shape, over 64 suffix frames or a conflicting reader cannot authorize retirement. No claim for arbitrary spill, damaged storage, a lost acknowledgment, or external job replay.

### Live split-header recovery

The same dd-survivor gate requires TestSurvivor.split for 13 torn publications. Exercise each with a newly attaching owner and with an already attached owner issuing DD's checkpoint, before any stock query can repair the candidate. Compare with a surviving stock client on an independent torn pair. Require stock recovery of a completed batch when a header copy tore during commit and the prior backfilled state when restart tore before a new write. TestSurvivor.locked holds a reader across writer death. TestSurvivor.split_damage checks a bad frame, directory mismatch and two invalid witnesses. TestSurvivor.repair_exit interrupts the repairing owner four ways before the surviving owner completes recovery.

Only a checkpoint-enabled shard owner can initiate repair. Require a real live lease, a split pair with a valid witness, all eight WAL locks, a complete committed log, exact hash and directory, validated base progress and a supported DD shard. No direct file truncation during header repair. Ambiguous states stay blocked. Observing a repaired commit does not prove delivery to the original caller.

### Stock producer at transaction sync

TestSurvivor.stock_writer runs the pinned stock SQLite library in a separate process with DD's real KV reservation and UPSERT parameters. Calibrate the file sync ordinal on a successful twin, then use strace to deliver SIGKILL at that same fdatasync on two more live copies. Verify signal exit, final complete page write, independently recovered new cold rows and the prior live version. Run once on an existing WAL, once after FULL and once after TRUNCATE. Compare DD checkpoint against the surviving stock checkpoint byte for byte and require a subsequent DD commit and stock reopen. Signal delivery at this syscall does not certify that a device persisted those bytes.

The additional admitted stock suffix is exactly the floor leaf and the existing KV root leaf, with the unchanged commit page count on the second frame. Check both salts and rolling checksums. This does not cover arbitrary stock page ordering or general stock spill.

### Compact shards with long WALs

For a 12-page stock DD shard exercise 128, 129, 4063 and 12254 active 4096-byte frames. TestSurvivor.capacity disables stock autocheckpoint to isolate WAL size, restores FULL sync before handoff, and requires the real DD owner to return the exact floor and checkpoint through TRUNCATE. Record elapsed nanoseconds and Linux VmHWM. Require below 16 MiB peak for this small-fixture process at each size. The largest log is 50,486,512 bytes. Give another copy without SHM to DD for three-region cold recovery, stock FULL, DD recycling, stock verification, DD TRUNCATE and stock reopen. TestSurvivor.long_exit also interrupts the next transaction on a 4063-frame prefix. Only trim a recognized unfinished suffix under exclusive recovery. A damaged full frame must fail unchanged.

The mandatory direct AOT path checks the standalone load and both header copies through wal-reader and wal-write in addition to the DD owner. Forwarding the output slice through a second header-load function caused an out-of-bounds trap in the standalone fast build. Keep the acquire loop directly inside index_header.

#### Operating envelope

* Linux x86-64 local files, SQLite WAL geometry of 4096 bytes, three shared index regions and at most 12254 physical frames. At 1000 four-frame transactions an otherwise empty log occupies 16,480,032 bytes. At most 3063 such transactions fit without backfill or reuse. Existing frames, larger writes and retained snapshots reduce that headroom. Checkpoint early and monitor busy readers. If a reader prevents recycling at the cap, release the snapshot and checkpoint before attempting any independently authorized new work. Never retry an uncertain request based on remaining space.
* Compact image operations are bounded to 128 database pages (512 KiB). Larger KV and cache paths use the shared 16-slot window with operation-dependent limits, 64 dirty pages per KV or 12 per cache window transaction and restricted operation shapes. Large KV reservations share one dirty budget across all positions. Full-log validation still scales with the active prefix. Peak results here apply to the measured compact DD fixture, not arbitrary catalogs, a complete server, many owners or device latency.
* Split-header repair requires all eight SQLite WAL locks. Missing witnesses, unknown tails, bad checksums, log or database shrink, reader contention and unsatisfied lock or sync conditions do not grant recovery authority. A bare standalone tool, general SQL executor and deployed DD have separate support requirements. Replacement remains blocked.

TestSurvivor.invalid_base damages the checkpointed KV primary-index root after a writer exits at sync and during the second header copy. Require refusal before any WAL shortening or shared-header store, byte-identical database, WAL and SHM after refusal, then successful recovery when the disposable test restores the original root. Both exceptional paths audit ownership of the entire shard, including index links and overflow pages. This can cost a full database walk and can reject layouts beyond the bounded audit.

The window's latest-frame map is bounded by the validated WAL prefix. Require
`dd-survivor`, `dd-reuse` and `dd-ranges` for interrupted publication, scoped
restoration and multi-page reads after compaction of repeated frame numbers.

### Matched whole-server reads

Set `DD_MATCHED_READS=1` with the ordinary gate and pinned stock DD.
Use full history for the SQLite checkout. The script compiles the same
server twice with the same profile, flags and siblings, changing only
the SQLite revision from 1ec79bb to HEAD. Run Linux L80's unmodified
list, default and point requests. Keep ordinary and opt-in scoped lists
separate. The one-frame control and 33-frame case both hold a stock
reader, with 32 more stock updates in the latter. Each MATCH line gives
trial, fixture, frames per shard, provider, scope, first, p50 and p95 ms.
Each trial has 31 warm samples. Reverse provider order for trial two.
IO uses a separate clone with four traced warm calls and reports base
pread, WAL pread and WAL mapping counts and bytes, then the first call.
Count a mapping as its virtual extent. The mapped interior and read
edges are disjoint on this successful path. One ordinary 33-frame list
still validates 5,711,664 bytes, including 42 mappings of 131,072 bytes.
No file timestamp, historical checksum or unlocked mark authorizes reuse.

### Matched DD startup and request costs

With the pinned stock server argument, both ordinary profiles also run
`populated_io` in a separate traced clone of the 134,000-key deployment.
Count successful base and WAL calls and bytes on state shards through
health, first request, warm request, a stock WAL append with unchanged
floor, TRUNCATE and a new-generation append. Check that all ten values are
current at every step and stock integrity and revision maxima survive close.
Health alone does not initialize the lazy shards. The first response
includes their startup and the first query. Use the standalone DD trace
marker to separate shard initialization from query work. Never use traced
wall times as latency samples.

Both profiles require [revision projection](PAGER.md#projecting-dd-revision-columns)
in `dd-window`. In `revision_map`, require at most 1 MiB per read-only
mapping, fewer than 100 base preads for the 1,400 large rows, and at least
1,400 preads with the same result on injected ENOMEM. `revision_dense`
requires the same mapping bound and fewer than 100 preads for 12,000
dense keys. Fail the second mapping after the first successful range.
Require fallback reads for all uncovered leaves. In both shapes a stock
writer lowers the maximum without changing the floor. An older reader
must retain its value while DD sees the new maximum both before and
after TRUNCATE and reopen. `revisions` reruns
DD's pinned four-query startup fragment on a single real owner against a
stock oracle. Include changing serial widths, decreasing maxima without a
floor update, old stock readers, overflow, checkpoint and reopen. Check
mapping retirement, schema invalidation and restoration. `revision_damage`
requires write rejection before publication on a negative version,
malformed UTF-8 or bad deletion flag. `revision_runs` issues single-key
transactions on the same DD owner, interleaves stock-only revision changes
in different positions of mapped sibling runs and checks refusal without
any WAL change. Include older readers, decreasing maxima, Memory state
and metadata above 2^53, RESTART, TRUNCATE, close, reopen and integrity.
Require valid multibyte text to work and a codepoint split across two key
fields to fail. The scan still visits every row. A mapping transfer covers
at most 64 KiB of consecutive unshadowed children.

The [writer proof](PAGER.md#wal-validation-inside-one-dd-transaction)
is checked by `dd-window` in `writer_prefix`. Keep a stock reader over
4080 uncheckpointed frames. Count WAL preads between the calls on a
single staged DD owner. Each BEGIN must scan the entire committed prefix.
An eligible COMMIT reads less than 64 KiB from the WAL in this fixture.
Change a timestamp or begin a second owner's transaction and require
the complete prefix to be read again. Inject a bad checksum into an
obsolete frame and require refusal without publication. Also exercise
rollback, close, reopen, TRUNCATE and stock integrity. The corruption
case tests an additional rejection signal. Unlocked modification of live
files is outside the SQLite locking contract.

Repeat as `writer_growth` with 300 more stock rows in WAL-only pages.
Require the first scan, allow the actual revision leaf reads plus 64 KiB
of overhead at COMMIT and check both fallbacks against the larger prefix.
A stock-only revision above 2^53 in the new suffix must prevent a
reservation without changing a WAL byte. Restore that row, write through
DD, retain the old stock snapshot, TRUNCATE, restart, repeat with a new
stock generation and verify the reopened floor and integrity. No map
may cross the unlock. Neither 64 dirty slots nor the WAL limit increases.

In the ordinary traced clone count DB mmap calls, sum of requested mapping
lengths and largest mapping separately. These potentially overlapping
ranges are neither bytes physically read nor resident memory. On the
matched fixture require initial registered shard preads below 64 MiB, a
nonempty mapping series bounded to 1 MiB per mapping and zero shard DB
mappings on subsequent list requests. Preserve checkpoint, writer freshness
and complete WAL validation. The 134,000-key comparison remains a diagnostic
for elapsed time, with no absolute latency threshold.

### Cold public list attribution

Prefix the ordinary release command (including its pinned stock server)
with `DD_COLD_PHASES=1` for a separate, instrumented build in an isolated
Linux archive. The probe requires three fresh processes and clones of
the same 134,000-key fixture, 32 first shard opens per list and all ten
expected values. It fails if any pinned timing site or event is missing.
Keep the ordinary build for end-to-end samples.

`COLD` reports nanoseconds. The host request starts after health. Subtract
the synchronous list callback to bound everything else in the request,
including dispatch, guest execution and response delivery. The guest
interval measures reservation through JS_READY and can precede the
request. Do not add it to request time. Timeline endpoints are host
monotonic samples, inner four stamps are process-relative DD samples.
Open includes path construction, connection setup and journal pragmas.
Schema covers shard initialization. Floor and each MAX include materializing
and finishing that statement. Shard 16 is a subset of KV. List remainder
includes merge and lookup. These diagnostics have no elapsed-time cutoff.

### DD mapped WAL checksum and list materialization

For every independently acquired mark, validate all committed frames in order. The DD query validator uses a private 4 KiB little-endian word buffer for full native-order pages, including short WALs and pread fallback after mapping failure. A checked memory64 copy from the filled frame precedes the checksum. No pointers into the file mapping reach the decoder. Compare the rolling checksum after **each** frame, including obsolete pages. The byte path covers opposite byte order, shorter inputs and the general pager outside the DD query validator. Zero blocks still advance both checksum words. Within one append-only private index region, consecutive versions of the same page can resume probing after the last occupied slot. A new region or a different page restarts at the standard hash.

Loan one result block per simultaneous prepared statement on a serialized
executor. Retain its index across pool growth and check the unique statement
ticket on release. Finish or close drops the loan, including partial results.
Keep offsets into the separate result-byte arena and repair them on
out-of-order release. The maximum remains 34 × 3075 fields.
`dd-sql.test_capacity` prepares 34 simultaneous statements and checks
their ownership. `dd-cache.test_overlap` closes the middle statement,
reuses its block, submits a stale finish and verifies the other live columns.
`dd-sql.test_frames` covers every two-byte varint, truncated continuation
and the transition to longer encodings. All revision columns and page
offsets remain checked under the same mark.

The range cursor decodes index probes from a borrowed page before the next fetch. No key slice survives eviction. A last-prepared slot hint may accelerate lookup only after equality with the current, non-recycled statement token. Run `dd-ranges` for independent dense, sparse and corrupt WALs, mapping failure, mixed revisions, checkpoint, truncation and cancellation. The scope and pin lifetime in the existing reader contract are unchanged.

When DD already holds shared WRITE and CKPT through mark acquisition,
no cooperating stock process can publish, checkpoint, reset or rebuild
the WAL index. Under those two guards only, read the two 48-byte header
copies with ordered region transfers and a barrier. Check equality,
geometry and checksum every time. Keep individual acquire loads for
unlocked copies, scalar marks and recovery. `dd-ranges.test_guarded`
injects inconsistent copies and matching bad checksums. Mapped batches
can borrow the as-yet untagged clean-page cache. No page can be tagged
before its own complete read. Clear every bound parameter at finish.

### Deploy-token storage

DD ca6dff2, [dd_storage.goose lines 500–601](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose#L500-L601).
Run the `dd-deploy` gate in both direct profiles. Stage the seven original
functions including the JSON formatter. Use disposable opaque text labels.
The SQL layer never interprets capabilities or issues credentials. Expiry
and authorization decisions belong to DD. This gate covers storage only.

| Operation | Required behavior | TestDeployment evidence |
|---|---|---|
| Insert | Bind nullable name, deadline and use limit. Start at zero uses and NULL last use. Reject either duplicate BINARY key. | tokens, token_bounds |
| List and get | Eight columns, descending creation time for list, pinned stock rowid tie order. Distinguish NULL, missing and empty. | tokens |
| Find by hash | Exact five-column typed result including a zero-row header. | tokens, token_cuts |
| Increment | Under WRITE, reload and test the current use count, update both integers atomically. Missing or depleted rows produce no WAL frames. | tokens, token_race |
| Delete | Remove the matching row and both index entries together. A miss reports zero changes. | tokens |
| Both indexes | Reject a mismatch with row contents on read or mutation. Interrupt every frame header and body, sync and publication. Compare Goose and independent stock reopen, indexes and integrity. | token_indexes, token_cuts |

The table and both unique indexes must fit roots 6, 7 and 8 without
overflow. A record may occupy at most 4061 bytes, an index record 1002.
Use positive rowids, non-NULL text identifiers and nonnegative signed
64-bit counters and timestamps. Reject increment overflow. Fail before
publication on constraint, capacity or index-validation errors. Validate
both indexes again against prospective rows. Only one standalone mutation
is allowed per writer loan. A process exit after the last frame or a sync
failure may expose a committed transaction on recovery. Do not replay an
ambiguous increment. These limits leave multi-page token growth, actual
HTTP policy, token data migration outside this schema and device failure
behavior as distinct open gates.

### First shard open visibility

`dd-bootstrap.test_stock` extracts the four ordered queries from DD
ca6dff2 and executes them with the pinned stock SQLite 3.46.1 oracle.
DD's db_run drains and finishes each statement. On an existing shard the
six IF NOT EXISTS calls and conflict-ignored singleton insert leave the
fixture unchanged. There is no surrounding transaction. A writer between
SELECTs can yield a floor of 33 followed by maxima of 79, 81 and 82,
while an older stock read transaction still sees 33, 3, 4 and 5. DD
takes the maximum of the observed results. A single snapshot for the
whole sequence would change that result. A retained mark can also
delay TRUNCATE after an otherwise finished statement. Any such retention
requires an explicit bounded caller and a new publication check at each
statement. Keep ordinary DD policy unchanged. See the SQLite
[transaction](https://sqlite.org/lang_transaction.html) and
[WAL concurrency](https://sqlite.org/wal.html#concurrency) contracts.

The opt-in [staged adapter](scripts/dd_shard_unit.py) brackets just the
seven schema and seed calls and four SELECTs after dd_db_open, on the
serialized executor. The token is bound to one non-recycled DB ID. A
large existing shard uses its normal page window. Compact databases
and migrations stay on the ordinary path. A missing singleton fails
the unit. No actual creation, write or checkpoint belongs inside it.
Delivery requires all eleven statements to finish successfully and
release the reader before publishing the handle and floor. A failed
or interrupted sequence discards the result. This is stricter than
DD's independent best-effort floor query handling.

The first window can retain a directory only under the existing
[read prefix](sqlite/read_prefix.goose) contract. The same reader byte
remains held. Every following statement reacquires the shared WRITE
and CKPT guards, checks path identities, both index headers, mark,
extent, backfill, attempted backfill, WAL stamp and header, and rereads
the catalog and requested pages. Drop evidence before releasing the
reader on a miss and revalidate from the beginning. No proof survives
the unit. Database-only reads, non-exact extents and prefixes longer
than 256 frames cannot take this shortcut. The MAX scans remain separate
and read every applicable row once. Do not infer an idle boundary or
treat the three maxima as a single snapshot.

Use `DD_SHARD_UNIT=1` only on the staged server. It leaves the public
list and guest unchanged. The stock visibility, rollback, older pinned
reader, reset delay, same-size old WAL generation, obsolete corrupt
frame, truncation, wrong token, cancellation and final unlock fault
schedules are mandatory in `dd-bootstrap`. The fault calibration first
establishes an available mark on a separate disposable process. That
calibration is absent from all timing runs. No default change is approved.

### Consolidated first-open identity checks

Only the opt-in startup unit may combine the current statement's file
observations. Under shared WRITE and CKPT and the existing reader byte,
require an absent rollback journal. Freshly open each database, WAL and
SHM name beneath its directory using the pinned Linux provider, with
no symlink following, read permission and nonblocking opens. Require a
regular file and equal device and inode on each fresh and owned pair.
Require successful closes. Use the owned database size and owned WAL
length, device, inode, mtime and ctime from those same fstat results
for this check only. No file metadata sample is saved for a later call.
The original validation proof still expires before unlock. Compare both
index header copies across a barrier and verify the checksum, full WAL
header, publication, mark and backfill state. Fail the unit on an identity
error. A publication miss still drops the proof and independently repins.

Run as an unprivileged Linux user so mode 000 removes read access.
`dd-bootstrap.test_names` swaps the names under a live mark, including
same-byte replacements and symlinks to the original inodes. It also
tests missing paths, FIFOs, denied reads and a new journal.
`test_metadata` requires four opens, six fstats and three closes on each
of ten successful rechecks, then faults every one of these operations
on the last recheck. Stock TRUNCATE must succeed before the paused
process exits, followed by stock integrity verification.

### Current DD KV projections

DD 7688d2b uses a two-column (value, encoding) point lookup with tombstones
filtered out and four ordered range statements. The range starts at or
after parameter 3, takes its limit from parameter 4 and optionally stops
before parameter 5 concatenated with FF. The exclusive form skips an
exact empty key as well. The pager checks the upper bound against valid
UTF-8 index bytes before reading the table row. Existing limits on field
sizes and result storage apply. These are exact statements only.

After building the registered owner, run
`python3 -B tests/dd_current_kv.py out/dd-sql`. The independent SQLite
connection keeps its WAL open. The test compares binary values, missing
and deleted rows, both cursor forms and the U+10FFFF prefix boundary,
then checks database integrity. The historical inventory remains pinned.

### Shard writer storage

A fresh reader must not allocate a 256-entry KV transaction arena.
The connection gets an exclusive arena on first transaction, migration
or activation, indexed independently from the DB pool. Keep that index
through rollback, busy retry and commit. Close scrubs the used ranges,
releases raw Memory state and returns the slot. There are at most 34
live owners. DB and statement tickets never recycle. The control history
binder and the crash probe must use the live connection's arena.
`dd-sql.test_capacity` opens all 34 before any arena allocation, assigns
arenas in reverse order, reuses a middle slot and checks stale close,
outstanding statements and cleanup. The DD write, storage, bootstrap
and Memory suites exercise the corresponding real transaction paths.

### Existing shard open and dense revision scans

An existing state directory opens with O_DIRECTORY and O_NOFOLLOW.
Only ENOENT on a creating open attempts mkdir. Keep parent sync even
after observing a peer's newly created directory. For each attachment
stat the three held descriptors once and compare all device/inode pairs.
Name checks and later snapshot checks still run independently.
`dd-bootstrap.test_scans` traces directory sync, locks and WAL reads.

Within one revision scan, equal validated header bytes and record length
determine offsets and literal integers 0/1. The fast path applies only
when both deletion and version have zero body bytes. Check text for
every row and fall back to individual UTF-8 fields on any high bit.
Never reuse body values or a previous statement's maximum.
`dd-window.test_revision_literals` compares changing widths against
stock with an older reader pinned and rejects a damaged encoding.

For the ordinary cold-open control run `DD_LIST_PHASES=open` with
`scripts/dd-read-phases.sh` and the Linux checkout and pinned stock
DD binary. The disposable direct release timer splits first open
into connection allocation, attachment, preparation and residual
time. Split revision MAX into page acquisition and remaining traversal.
The 33-frame test asserts 426 first and 42 subsequent validations,
170 first and 42 subsequent window queries, and exact list contents.
The [recorded samples](benchmarks/dd-reads/8d62601-storage.dat) are
elapsed nanoseconds without HTTP. Four alternating pairs compare
`4c71271` and `8d62601`. Use the separate server runs for latency.

### Exact catalog comparisons in the memory64 owner

Check page-one geometry, target and page count on each new window.
The ordinary DD reader may compare the 3,996 schema bytes as aligned
64-bit words using the existing private checksum scratch after WAL
validation. Compare bytes [100,2100) and [2096,4096) in full. Any
difference takes the normal schema parser. There is no digest shortcut,
new host import or change to reader marks. The independent byte path
remains in use for other pager operations. The DD range checksum
test flips each of the 3,996 bytes separately, checks wrong lengths,
then reuses the buffer for independent rolling checksum comparisons.

Use `DD_MATCHED_READS=words` for the cumulative ordinary DD server
comparison and `DD_LIST_PHASES=words` for the separate timed storage
probe. The original `open` pair remains reproducible. Both use identical
`4c71271` control binaries. Preserve the 12 fresh starts per provider
and WAL setting, six CPU runs, and independent 20-pair zero/one-frame
retest. The [release data](benchmarks/dd-reads/b93fcd4-release.dat)
includes a high 33-frame CPU observation. The [short-WAL
retest](benchmarks/dd-reads/b93fcd4-short-release.dat) includes two
slow first requests at one frame. Do not infer a worst-case bound.

### Ordinary DD read lookup

After acquiring the same reader and checkpoint guards, validate the
whole committed prefix with the existing header, salt, checksum, page,
commit and growth checks. Ordinary DD connections request the full
stock directory. The separate compact lookup experiment requires a
successful WAL mapping (at least eight frames). Short WALs
and failed mapping attempts keep the original full region path. The
[all-length experiment](LOOKUP_COSTS.md) did not establish short-WAL
tail non-regression. A mapped ordinary read allocates just the first
136 bytes of private index metadata for header reconstruction. It uses
the existing bounded list of absolute (page, frame) pairs for lookup.
At most 12,254 pairs of 8 bytes are live before compaction. Adjacent
duplicates keep the last validated frame, including across region
boundaries. Monotone input is now unique and sorted. For a decrease
use the usual sort and last-frame reduction. Check the final extent
and the entire expected header slice before reading through the map.

Stock hash insertion into a fresh private region does no input validation
beyond this scan. Local ordinal j is in 1..4096 by construction. At
most j-1 entries occupy the 8,192 slots, so j consecutive probes always
find a free one. No shared lookup bytes are trusted in its place.
Retained directory capture, writes, publication and recovery still
build full stock-format regions. Lock lifetimes and disk formats stay
unchanged.

`dd-ranges.test_lookup` compares the two private representations under
one pin and independently derives the latest page map from stock bytes
at 0, 1, 7, 8, 33, 4062, 4063, 8158, 8159 and 12254 frames. Require
all private index bytes to match at zero, one and seven frames and
when the first eight-frame map gets injected ENOMEM. It exercises
scattered and repeated writes, old readers, passive backfill, obsolete
frame damage across both boundaries, TRUNCATE, a new generation,
stock point results and integrity. Existing range and bootstrap tests
cover stale or truncated input, lock failures and generation changes.

Use `DD_LIST_PHASES=lookup` with `scripts/dd-read-phases.sh` for the
disposable release diagnostic on `49ee0bf` and `ac15047`. Archive
the header and provider lines and validate them with
`tests/dd_boot_report.py`. The [samples](benchmarks/dd-reads/ac15047-storage.dat)
cover six alternating pairs at each of 33, one and zero frames per shard.
A first request must verify 426 complete windows and each subsequent
request 42. Every row reports the exact frame count. Timed sections
distinguish private directory and latest-map work, checksum validation,
frame transfer and page reads. The same-call tick column estimates the
clock cost per frame. Never subtract times from different HTTP requests.

For the ordinary HTTP comparison use `DD_MATCHED_READS=lookup` and
the pinned stock DD argument in `scripts/dd-ordinary.sh`. Keep the
[primary wall and diagnostic samples](benchmarks/dd-reads/ac15047-release.dat)
separate. Measure CPU, elapsed time, run queue delay and faults on the
same diagnostic request. Use 24 diagnostic starts for zero and one
frame and six for 33. The checker verifies executable hashes, trial
order, stable task membership, sample cardinality and logical I/O parity.

For the guarded implementation use `DD_LIST_PHASES=mapped` and
`DD_MATCHED_READS=mapped`. Both commands pin `49ee0bf` and
`a3d5210`. Keep the earlier `lookup` comparison reproducible.
Use the same stock DD executable, bootstrap sequence, copy schedule
and timing columns for both experiments. Additionally, repeat 20
pairs of ordinary Goose starts per short-WAL length and profile with
`tests/dd_short_wal.py`. The two Goose versions must have identical
base and WAL access counts and bytes in each primary comparison.
Measure short-WAL latency independently even though the guard retains
the original directory algorithm there.

### Stock last-close and shard startup

Use `DD_LIST_PHASES=startup ./scripts/dd-read-phases.sh "$linux" "$stock_dd"`
to compare `49ee0bf` and `ea83a6c`. Extract the header and rows with
`grep -E '^(build trial|[0-9a-f]{40} )'` and run
`python3 -B tests/dd_open_stages.py benchmarks/dd-reads/ea83a6c-startup.dat`
on the [saved run](benchmarks/dd-reads/ea83a6c-startup.dat) or its replacement.
Require 20 alternating pairs of fresh processes on identical stock
copies. Each first list starts after stock checkpoint and last close,
with no WAL or SHM. Check all 32 list results per process and zero
additional opens after the first. Time host calls within preparation
and attachment, including 32 WAL and 32 SHM creates, 96 syncs,
448 lock operations, 736 descriptor stats and 256 SHM growth writes.
Keep exclusive recovery and all admission checks intact.

Rank each build's calls by preparation plus attachment. Report medians
for the lower ten, all twenty and slowest four calls, both per request
and per shard. The timed catalog, publication and scratch sections
overlap host calls. Reference construction is nested in catalog time.
In the initial run, sync took 19.83 ms at the median and 24.43 ms in
the slow group at ea83a6c. Creating and opening a separate reference
shard for each catalog check took 2.80 ms across 64 admissions.
Measure removing that private construction while still checking
every current schema record, without caching database facts across
statements. No timing threshold substitutes for the call counts.


### Direct shard catalog comparison

The window path reads the current page one and still parses geometry,
encoding, extent and root constraints. On a schema miss, compare eleven
ordered, fully decoded records from the actual leaf to the same encoder
and root definitions used for fresh shard creation. Require matching
rowids and every payload byte. Disallow overflow into another page.
Validate every extra record with the existing restricted trigger parser.
No database-specific facts are reused by this change. Keep the cache,
control and general image readers separate. The mapped WAL lookup is
only exercised by the explicit differential test and historical pins.

In both profiles `dd-window.test_shard_catalog` starts with stock DD
DDL, a stock-populated large shard and a valid current floor. Check
an accepted assertion trigger, a rejected additional trigger, stock
last-close and validation after trigger removal. Reject a changed rowid
and changed payload in each of the eleven rows before creating any WAL.
Check a successful reopen and stock integrity, then reject a stock-valid
ALTER in an active WAL. Existing stock interleavings, real statement
admission, corruption and recovery cases remain required.

Run `DD_LIST_PHASES=catalog` for the same 20-pair startup probe on
`49ee0bf` and `b1a7b82`. The [raw calls](benchmarks/dd-reads/b1a7b82-startup.dat)
must contain all 64 schema admission checks and zero full reference
shard constructions for the new build. Require the same counts of all
external calls. The ordinary three-server `DD_MATCHED_READS=catalog`
comparison uses the same order, binary checks, CPU and PSS diagnostics
and repeated zero/one-frame trials as the earlier mapped comparison.
The raw tag `lookup` identifies the candidate executable in this common
harness. Compact lookup is disabled for ordinary calls at this pin.

For the [full startup report](SHARD_STARTUP.md), also require
`tests/dd_short_wal.py --retained` at 33 frames with the same two
Goose binaries. Use 20 fresh pairs, reverse provider order in
balanced blocks and check the complete list, retained reader and
stock integrity on every copy. Reject a wrong binary or a missing,
reordered or incomplete trial. Keep these wall samples distinct
from the separate three-provider CPU and PSS runs.

### Zero-frame sidecar discovery

Run `scripts/dd-sidecars.sh` with each direct profile, the pinned Linux,
codecs and HTTPS repositories, and the pinned stock DD executable.
[The comparison](tests/dd_sidecars.py) builds on the ordinary Linux L80
list workload. Use 32 stock-created shards with 100,000 total keys,
floor 34, and no WAL frames. Require two distinct starting states per
provider. Stock SQLite must either close and leave both names absent,
or keep a transaction open after TRUNCATE with the same database, WAL
and shared memory inodes, zero WAL bytes, one 32 KiB shared region and
the same visible floor. Require exact HTTP results and stock SQLite
3.46.1 integrity on each shard before discarding the copy.

For stock, f729acc and the benchmark-only filename patch, require all
six provider orders in both states, repeated four times for first and
warm HTTP, twice for CPU and PSS, once for syscall tracing. Check the
executable hashes and the exact sequence of opens and syncs on every
shard. No filtered operations may occur in the four timed warm trace
requests. The comparison must reject incomplete, reordered or wrongly
pinned evidence. Trace timings include instrumentation overhead and
cannot serve as untraced latency. No sidecar may be prepared before
the fresh first request. A benchmark patch changes no shipped code.

Repeat the 24 HTTP starts per cell with `DD_SIDECAR_REPEAT=1` to
reverse provider and sidecar order within each trial. Generate a new
stock seed. Keep the primary and repeat distributions separate. The
repeat rechecks every response and stock database. It has no CPU
or trace phase. Reject an unexpected phase or a missing repeat.

Run `/usr/bin/python3 -B tests/dd_sidecars.py --archive` to verify
the four [sidecar recordings](SIDECARS.md) against their respective
profiles, schedules and binary pins. The filename patch is excluded
from ordinary builds. Do not infer one-frame performance from a
zero-byte WAL with live shared memory.

### Revision decoder trial

[Runtime acceptance](RUNTIME.md) applies to the ordinary DD path.
The [experimental diff](benchmarks/dd-reads/runtime-revision.patch)
is relative to `21bf9ab7b35576c990462f8b0d32d1aee63c95c5`.
It must produce Git tree `dc51b62553863c340a7e36c4815b0ee21db770ae`.
Keep it out of shipped code pending repeatable runtime evidence.

The trial reads table leaf cells under the existing statement mark.
When both the payload size and positive rowid have two-byte varints,
check all four continuation bits and the remaining page width before
decoding them together. The general parser still handles every other
width. Require strict increasing rowids, payload bounds, correct overflow
handling and complete header equality before using a zero-width
integer. Validate text in the current record, including separate UTF-8
checks when any key byte has its high bit set. Nothing survives unlock.

The patch extends `dd-window` with stock-generated mixed cell sizes at
rowids 127, 128, 129, 130, 16383 and 16384. Require exact MAX under an
older reader, a later lower maximum, stock checkpoint and integrity.
For malformed final bytes of four through seven byte encodings require
the write to fail before appending to the empty WAL. Use the writer
guard to check refusal because DD startup can return a stored floor
when querying a table fails. Do not treat a floor as proof of a scan.
