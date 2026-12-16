# Pager and recovery design

**Next slice.** Drive the existing staged DD change set through the rollback protocol with a fault-injectable storage implementation. Verify ordering, busy and error exits, stock recovery and the acknowledged state independently. The fault model cannot acknowledge a live commit.

**Long term.** Put a bounded page cache behind the same change set. Acquire locks on a stable database handle before reading the base image. Add ordered, fault-injectable I/O, a recovery state machine and eventually WAL frames, shared-memory coordination and checkpoints. Keep record encoding and tree changes independent of the journal policy. A renamed whole-file copy would replace the inode that other connections locked, so it cannot substitute for a pager. Avoid a temporary alternate file format or an SQL proxy.

## Host boundary

Run `./build.sh && /usr/bin/python3 tests/pager_probe.py` on Linux x86-64. The pinned direct AOT host admits the granted-directory whole-file and entropy control. It rejects the standard library range-read import. The filesystem integration belongs to [goose-linux](https://github.com/mewhhaha/goose-linux/tree/c6dd87ee3321ef336394c822d8c1c9c73c650111/src/linux). This inspected revision has no pager filesystem module. Do not add speculative host symbols here. Pin a revision of its typed file API and use its verified direct memory64 / wtime-aot build whenever the required operations become available. Keep SQLite lock policy and journal ordering inside this repository. An expected rejection records the current blocker only. A changed diagnostic or successful admission requires a new behavioral test. The probe does not establish what other host APIs or future versions support.

A production adapter must provide these operations under an explicit directory grant.

- Open existing or create exclusively, retain a stable handle, identify the same underlying file, stat size and sector characteristics, close and report errors. Coordinate process-local descriptors so closing one does not silently release another connection's locks.
- Positional reads and writes on that handle, with 64-bit offsets, exact byte counts, short-I/O handling, truncate, file sync, directory sync and unlink. Propagate interrupted operations, disk-full, permission and I/O failures separately. Never acknowledge an uncertain sync.
- Nonblocking shared/exclusive/unlock and reserved-lock query on SQLite byte ranges, compatible with stock POSIX locking. Distinguish busy from I/O errors. The pinned [DD adapter](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/sqlite/host.goose) uses a 500 ms SQLite timeout, up to eight attempts and 5 ms times the retry number. Do not retry constraint failures.
- For WAL, map and synchronize the shared index and its locks, or explicitly reject WAL. DD opens WAL with synchronous FULL. Rollback-mode interoperability alone cannot meet that contract.

## Commit and recovery ordering

Follow [SQLite transactions](https://sqlite.org/lang_transaction.html), [locking](https://sqlite.org/lockingv3.html), [atomic commit](https://sqlite.org/atomiccommit.html) and the [rollback journal format](https://sqlite.org/fileformat2.html#the_rollback_journal).

1. Under SHARED, test for a hot journal, including whether another writer owns RESERVED. For recovery acquire PENDING then EXCLUSIVE without taking RESERVED. Validate the journal, replay preimages, restore the original length, sync the database, finalize the journal durably and downgrade. Never treat a live writer as a crashed one.
2. Acquire RESERVED for a write transaction, pin the committed generation and stage private changes. Keep one original image per dirtied page and include page one. Abort before publication on conflicts or capacity failures.
3. Promote to PENDING then EXCLUSIVE and revalidate the base before creating the journal. Holding EXCLUSIVE earlier costs reader concurrency but a busy exit leaves no sidecar. Create the journal exclusively beside the database. Write an initially invalid header, then original pages and their checksums. Sync records before publishing a valid sector-aligned header and count. Sync the journal and required directory metadata before touching the database. Cover every page sharing a written sector.
4. While EXCLUSIVE, write changed pages and sync. Commit by finalizing the journal under the lock, including directory durability for DELETE mode. Only acknowledge after successful durability barriers. On uncertainty retain recovery evidence, invalidate the cache and reopen under recovery rules.
5. Test every interruption point, including partial sectors, disk-full, lock loss and failed sync, then prove legacy SQLite reopen, integrity, isolation and pre/post state. Separate process-kill tests from power-loss simulation. Require the [DD replacement gate](SPEC.md) before consumer use.

## Single-segment interchange test

`sqlite::journal(tx, nonce, out)` encodes the original pages once each with big-endian numbers and checksums. Supply four fresh random bytes as a u32 for each transaction. The output is the final representation for 4096-byte pages and sectors, with positive page count and no super-journal. It omits the unsynchronized header phase. It is suitable only for controlled offline tests.

`stage-kv journal` accepts the same arguments and base bytes as `stage-kv image`. It exports test bytes to stdout. A journal does not identify its source database. Never put one alongside a live or unrelated database. The harness creates a new disposable pair for each prefix, synthesizes an interrupted write and lets stock SQLite recover it. The comparison includes every original byte, index contents, integrity, persisted floor and removal of the sidecar. A complete postimage without a journal tests the committed side of the boundary. These are fault fixtures, not a process-wide lock, sync or power-loss guarantee.

## Offline replay of a stock SQLite spill

`sqlite::restore_snapshot(image, log, out)` handles known matching test copies of a 12-page database and its rollback journal with no file growth or truncation. It checks segment geometry, positive record counts, page ranges, uniqueness, sparse checksums and the restored database header. The supported input uses 4096-byte pages, power-of-two sectors from 512 to 4096 bytes, and no super-journal. Replay stops at an unpublished zero-magic, zero-count trailing segment. This is neither a corruption audit nor a test for whether a journal is hot. The caller must supply a trusted pair captured together. Mismatched files can cause silent corruption.

The [offline example](replay_example.goose) runs as `out/replay-example --allow-files . --` from a dedicated test directory containing only `database.copy` and `journal.copy`. Use an absolute path to the executable if running outside this checkout. The example reads both files and emits a restored DD-layout image on stdout, leaving both copies intact. Prefer running the automated test rather than assembling pairs manually.

The independent test uses the pinned stock SQLite engine with DELETE mode, synchronous FULL and a one-page cache. A single connection spills modified pages during a transaction. The harness copies the changed bytes and a multi-segment journal, then asks SQLite to roll back. Goose replay must reproduce the original and SQLite's result byte for byte. The stock shell reopens that result and runs integrity checking. Separate negative cases reject duplicate records, damaged checksums, short records and invalid headers without emitting partial output.

## Rollback coordinator

[sqlite/transaction.goose](sqlite/transaction.goose) runs the same commit and recovery ordering against a compile-time Goose storage type. It introduces no WebAssembly imports. The driver owns the database and directory handles, and implements the following operations on a single connection.

- `step(phase, offset, bytes)` executes the SQLite protocol phase named by `Step`. Writes borrow the slice until return and must either transfer it completely or report failure. `Revalidate` compares the locked database against the supplied snapshot. `Release` must unwind even a partial acquisition and close resources exactly once. Never remove the journal as part of cleanup.
- `read_base(out)` and `read_journal(out)` return complete, bounded contents under lock. All three calls return `Io`. Only a lock conflict yields Busy. Inspect must reject WAL, detect sidecars and distinguish an active writer from an abandoned journal. Recover rechecks the sidecar under EXCLUSIVE and never takes RESERVED.
- `commit_kv` takes an expected floor, operation and fresh nonce. The only affirmative result is Committed. A conflict before journal creation can be retried against a fresh snapshot. A precondition failure is Rejected. RecoveryRequired preserves evidence for inspection. Uncertain includes ambiguous unlink, final directory-sync or post-commit release failure. Never automatically retry an uncertain result. The caller must treat failed handles as unusable. The current replay path refuses incomplete or malformed headers and leaves the sidecar in place.

The [in-memory test driver](tests/transaction/drive.goose) captures visible bytes and the last synchronized file contents and directory entries separately. It uses a fixed test nonce. Its file writes only export test copies. The model does not perform kernel locking or flushes. [Stock reopen checks](tests/transaction_test.py) interrupt each of 21 commit and 15 recovery operations before and after completion and tear each write in half. They require a whole preimage or postimage through SQLite, with exact bytes and integrity checks, including the two permitted outcomes around an unsynced unlink. These cuts are deterministic scenarios rather than an exhaustive storage-device simulation.
