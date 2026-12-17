# Pager and recovery design

**Next slice.** Measure synchronous scoped reads under independently changing shard generations and real request cancellation before any native server opt-in. Preserve the fallback scanner and the separate writer and recovery validation paths.

**Long term.** Keep the bounded page cache, stable handles, locked checkpoint state, change sets and crash recovery shared across DD operations. Extend local tree editing to overflow and grouped savepoints. Verify scheduler ownership, general WAL reset and physical durability separately. An inode swap would break locks on the existing file. Do not substitute whole-file replacement or an alternate storage format.

## Host boundary

Run `./build.sh && /usr/bin/python3 tests/pager_probe.py` on Linux x86-64. The pinned direct AOT host admits the granted-directory whole-file and entropy control. It rejects the standard library range-read import. This probe tracks the standalone backend. The [Linux adapter](sqlite/linux_store.goose) uses the [goose-linux typed file and OFD lock API](https://github.com/mewhhaha/goose-linux/tree/36c54c40228c656614462492bf73775fed3893cf) through its own verified build path. The [pinned subset](vendor/goose-linux/README.md) includes the upstream build helper with OFD and shared region extensions. It constructs a temporary wtime Linux linker from 5349e35a9270489c0b3c622598d2223ea6611d55 via the v0.14.0 bootstrap and direct memory64 goosew v2026.6-2. There are no SQLite-specific host imports. No upstream checkout is modified.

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

`sqlite::restore_snapshot(image, log, out)` handles known matching test copies of a bounded state shard or cache database and its rollback journal. Either file may include a partially written extension. It checks segment geometry, positive record counts, page ranges, uniqueness, sparse checksums and the restored database header. The supported input uses 4096-byte pages, power-of-two sectors from 512 to 4096 bytes, and no super-journal. Replay stops at an unpublished zero-magic, zero-count trailing segment. This is neither a corruption audit nor a test for whether a journal is hot. The caller must supply a trusted pair captured together. Mismatched files can cause silent corruption.

The [offline example](replay_example.goose) runs as `out/replay-example --allow-files . --` from a dedicated test directory containing only `database.copy` and `journal.copy`. Use an absolute path to the executable if running outside this checkout. The example reads both files and emits a restored DD-layout image on stdout, leaving both copies intact. Prefer running the automated test rather than assembling pairs manually.

The independent test uses the pinned stock SQLite engine with DELETE mode, synchronous FULL and a one-page cache. A single connection spills modified pages during a transaction. The harness copies the changed bytes and a multi-segment journal, then asks SQLite to roll back. Goose replay must reproduce the original and SQLite's result byte for byte. The stock shell reopens that result and runs integrity checking. Separate negative cases reject duplicate records, damaged checksums, short records and invalid headers without emitting partial output.

## Rollback file growth

A KV split keeps the schema root fixed. Reuse the [table interior encoder](sqlite/create.goose) and the ordinary dirty-page set. Append a dense sequence of private, zeroed pages, then include the final page count in page one. No extension occurs before the durable journal. Header offset 16 in the journal stays at the old page count and the record count excludes new pages. Each positional page write can extend the file. Publication still ends with the generation change on page one, database sync, journal deletion and directory sync.

For recovery under EXCLUSIVE, validate all segments, restore only the original extent in memory, then check its header and supported layout before modifying the file. Refuse a file shorter than that extent. Restore changed original pages and issue TruncateDatabase at the old byte length when any extra bytes remain. Sync the restored database before unlink. If restoration, truncation or sync fails, preserve the journal for another recovery attempt. A rollback journal contains no database identity. Only use matching, trusted disposable file sets.

### Index ownership and promotion

Pages 3 and 4 retain their schema identities. Validate both root child lists against one ownership map, permitting interleaved stock page numbers. A KV value update preserves index bytes. On insertion, keep the single-leaf fast path through compaction. Once a branch is necessary, traverse the old index in order, checking the actual records between adjacent leaf runs against sorted table keys. The writer copies the left maximum into a table separator. Accept stock separators in the gap left by a deletion when both adjacent key ranges still route correctly. An index divider owns a full key and rowid and must be excluded from both neighboring leaves.

The [partitioner](sqlite/index.goose) uses prefix sums of encoded cell widths and a sliding minimum of possible divider costs. For each feasible leaf count, minimize branch bytes while reserving at least one key per leaf. Choose the smallest feasible sibling count. Removing a short promoted key can require a wider replacement and even another parent page. Reject atomically if the replacement no longer fits the extent budget. If the promoted records need more than one parent, partition that level again, adding the four-byte left child to each encoded width and reserving a twelve-byte interior header. At every split the promoted record leaves its old level. Its left link becomes the left sibling’s rightmost child. Repeat until the remaining level fits the original root. Two cost rows and a sliding queue scale with key count. Append predecessor rows only for attempted sibling counts, at most the smaller of available pages and half the entry count rounded up. Reuse child pages from the verified inventory, retiring any surplus. Allocate from the freelist before appending a dense suffix. Write the original root last within the private edit set. Use the same journal, publication and truncate-on-replay protocol as table splits. Future incremental rebalancing can replace the bounded repack without changing the file format or commit protocol.

## Rollback coordinator

[sqlite/transaction.goose](sqlite/transaction.goose) runs the same commit and recovery ordering against a compile-time Goose storage type. It introduces no WebAssembly imports. The driver owns the database and directory handles, and implements the following operations on a single connection.

- `step(phase, offset, bytes)` executes the SQLite protocol phase named by `Step`. Writes borrow the slice until return and must either transfer it completely or report failure. `Revalidate` compares the locked database against the supplied snapshot. `Release` must unwind even a partial acquisition and close resources exactly once. Never remove the journal as part of cleanup.
- `read_base(out)` and `read_journal(out)` return complete, bounded contents under lock. All three calls return `Io`. Only a lock conflict yields Busy. Inspect must reject WAL, detect sidecars and distinguish an active writer from an abandoned journal. Recover rechecks the sidecar under EXCLUSIVE and never takes RESERVED.
- `commit_batch` takes 1 to 256 ordered KV mutations on one shard, a floor and fresh nonce. Exact mode checks the expected floor. Reservation mode assigns versions after the maximum of persisted and cached floors. The caller supplies same-shard keys. Repeated keys retain their original rowid and consume a version for each operation. Each modified original page is journaled once. KV table and index roots can each acquire one level of children. The only affirmative result is Committed. The returned floor changes only after successful release. The DD group entry points can call begin_write and finish_batch separately to reserve the writer before queuing mutations. The caller must explicitly release on cancellation or failed begin. A conflict before journal creation can be retried against a fresh snapshot. A precondition failure is Rejected. RecoveryRequired preserves evidence for inspection. Uncertain includes ambiguous unlink, final directory-sync or post-commit release failure. Never automatically retry an uncertain result. The caller must treat failed handles as unusable. The current replay path refuses incomplete or malformed headers and leaves the sidecar in place.

The [in-memory test driver](tests/transaction/drive.goose) captures visible bytes and the last synchronized file contents and directory entries separately. It uses a fixed test nonce. Its file writes only export test copies. The model does not perform kernel locking or flushes. [Stock reopen checks](tests/transaction_test.py) interrupt each of 21 commit and 15 recovery operations before and after completion and tear each write in half. They require a whole preimage or postimage through SQLite, with exact bytes and integrity checks, including the two permitted outcomes around an unsynced unlink. These cuts are deterministic scenarios rather than an exhaustive storage-device simulation.


## Linux rollback fixtures

Run both profiles in [SPEC.md](SPEC.md) with strace and permission to trace a child. The [driver](tests/linux/shard_io.goose) grants only a dedicated temporary directory. It mutates the fixed name shard.db **in place**. Never invoke it in a directory with real data. Its scope is a trusted matching file set, one process-local connection per invocation, regular local Linux files, 4096-byte pages and sectors no larger than a page. Stable names, no hard links or directory manipulation, OFD lock support, working file and directory fsync and standard SQLite DELETE journaling are assumptions. The preferred I/O size returned by stat cannot establish the hardware sector size.

The adapter takes a shared lock on PENDING before obtaining SHARED, releases the gate, checks conflicts on RESERVED, then follows the coordinator. It compares device and inode at inspection, checks the base again under EXCLUSIVE, and opens the journal exclusively for creation. Recovery reopens the journal under EXCLUSIVE. Closing the owning descriptor releases its OFD locks. Independent opens do not drop those locks. Failure to check lock ownership is an error. Busy is immediate by default. The DD adapter opts into bounded waits as documented in SPEC.md. A writer holding RESERVED blocks competing writers and recovery. A reader already holding SHARED can read committed bytes while that writer is unable to spill. A sidecar with no validated published header requires inspection and remains in place. Do not blindly retry, pair unrelated files or delete recovery evidence.

The tests interrupt native processes and inject real syscall errors. Kernel caches survive SIGKILL. These checks provide no power-loss, device reordering, arbitrary journal recovery or cross-platform guarantee. The CLI remains offline only.

The DD candidate opts into `pager_linux::reserve` and `committed_snapshot`. If a journal is present without a conflicting writer, these entry points close the first handles, reopen for recovery, inspect under SHARED and recheck under EXCLUSIVE. They attempt at most one successful replay before starting the requested operation again. An already absent sidecar permits one recheck. A malformed log, partial recovery error or uncertain outcome stops the operation. Automatic recovery assumes a trusted matching shard and journal and the fixed geometry above.

## WAL integration boundary

The [WAL copy gate](SPEC.md#wal-copy-gate--partial-b2) validates salts, cumulative checksums and commit frames in a frozen pair. Do not treat the last physical frame as a live snapshot. SQLite's [WAL-index protocol](https://sqlite.org/walformat.html) needs the host to share the same file-backed index regions as stock SQLite, retain mappings until readers release, synchronize native-endian header and reader-mark access with memory barriers and provide byte-range locks on the shared file. Keep lock ordering, read-mark validation, recovery and checkpoint policy here. Gate writes on readers surviving concurrent commits and checkpoints, resets excluding stale frames and two-way crash/reopen tests.

### Host coordination for live WAL

The [goose-linux L15 contract](https://github.com/mewhhaha/goose-linux/blob/526f9677cead5f9660c5fbfd3800e81e09fbb349/SPEC.md#l15-shared-wal-index-host-primitives) supplies map_shared, load_acquire, store_release, shared_barrier, unmap and read-only opens alongside the existing OFD lock and file primitives. The host maps existing extents only. The SQLite adapter must manage directory-granted, stable SHM handles, safe creation and growth under lock, file-backed shared 32 KiB regions at aligned offsets, bounded byte access, aligned native-endian atomic 32-bit reads and writes, explicit acquire/release barriers and a way to unmap after all users and locks release. Preserve existing mappings on region growth. Report mapping, size and synchronization failures explicitly. Existing OFD locking must interoperate with stock POSIX shared-memory byte locks on that same inode. Keep region indices, lock ranges, duplicated header validation, read marks, salts, frame selection, recovery, reset and checkpoint logic in goose-sqlite.

[The live reader](sqlite/live_wal.goose) takes the database SHARED range and the SHM dead-man switch at byte 128. It maps region zero read-only by default. The allocation option opens the existing shared index for writes, keeping the database and WAL read-only. Read the two 48-byte headers in publication-reverse order across a barrier and verify the native checksum. When nBackfill equals mxFrame, first take SHARED on byte 123. Recheck both header copies, the attempted and completed backfill counts and the zero mark after a barrier. A racing commit or reset invalidates the attempt. A freshly opened stock index can report zero page size and page count before its first frame. Accept that combination only with zero frames and validate the actual database header, 4096-byte geometry and any nonzero pinned page count. Slot zero reads the base alone. A stock writer may restart and reuse the WAL while this pin is held. No checkpointer may overwrite the protected base. Do not consult a later log generation or require the original salts to remain current. Represent an unowned lock separately from slot zero.

For incomplete backfill, first try a shared lock at 123+i on an existing exact mark. When explicitly allowed to allocate, make a second bounded pass over slots 1 through 4. Only lock conflicts allow moving to another candidate. A different mark requires an exclusive byte lock. Fence, revalidate the complete header and backfill bounds and read the mark again. Publish mxFrame using store_release at 100+4*i, fence and downgrade the same byte on the same open file description to SHARED with F_OFD_SETLK. Never assign slot zero. There is no intermediate unlock.

After either path, fence and verify the mark, both headers, nBackfill and nBackfillAttempted. Refuse a race without returning bytes. Discard this attempt and start over with a fresh header. Leave published marks in place, since other processes may now rely on them. No lock is retained after failure. Busy means the eligible slot locks conflicted. Refused covers invalid input, changed views and I/O errors. The adapter does not spin or silently use a stale frame.

Keep a nonzero pin while stock writers append and checkpoints run. Serialize its base copy against the checkpoint lock at byte 121. Read the WAL only through mxFrame, require matching salts, commit size and rolling checksums, and materialize through the frozen scanner. Unmap, unlock and close before exposing the test result. Fail closed on a missing mark, lock conflict or inconsistent view. This interface assumes a trusted, active stock owner. Never truncate a mapped extent.

The [reader gate](SPEC.md#live-wal-reader-gate--partial-b2-and-b5) exercises stock publication, a partial checkpoint and reset after release. The bounded writer and checkpoint gates also reverse roles and interrupt publication. Before enabling WAL, exercise the same failures under DD worker scheduling and concurrent checkpoint progress. Require newest complete commits and integrity on reopen with both engines. Neither the standalone file probe nor a frozen WAL scanner tests that contract.

## Per-command savepoints

The enclosing change set pins the original database while holding RESERVED. A scoped child borrows a read-only view of the parent's most recent pages. Cursor reads, index checks and first edits all resolve through the same page accessor. The child owns independent edits until command success. RELEASE merges those pages once into the parent's dirty-page map. DD immediately follows ROLLBACK TO with RELEASE, so a failed child can simply go out of scope. Its state, command token, outbox and provisional version never reach the parent. This avoids copying the whole database for every command and keeps page preimages stable for the one outer journal. Do not retain a page view after its parent changes.

The outer transaction seals page one exactly once. A replay-only group has no dirty pages and needs no journal. Replies remain private until commit and handle release succeed. A group failure invalidates all replies, even when a later reopen proves a commit survived. Use the persisted command result for reconciliation.

## Live WAL write and checkpoint plan

**Bounded append, recovery, PASSIVE and sole-owner TRUNCATE implemented. Adoption remains blocked.** Follow the [SQLite WAL file format](https://sqlite.org/fileformat2.html#wal_file_format), [shared index and locks](https://sqlite.org/walformat.html) and [checkpoint modes](https://sqlite.org/c3ref/wal_checkpoint_v2.html). Keep the same DD operations, transaction-local page views, savepoints, ordered reply buffering and change set. Select the snapshot source and publication policy at the pager boundary. Do not reinterpret WAL pages as DELETE images, write the base during append or use rename to simulate a transaction.

### First independent atomic write test

Both profiles run the detached and live append gates. [The writer](sqlite/live_write.goose) holds an additional shared checkpoint lock through publication to exclude concurrent backfill, alongside WRITE and its read pin. It accepts up to three 32 KiB regions with an exact physical WAL length and completed backfill no greater than attempted backfill. Stock recovery can set the attempted count to mxFrame even with zero completed backfill. The pinned view reads every frame through mxFrame. An ambiguous tail requires reconciliation. No automatic retry. A valid commit outside mxFrame is especially important because a stock writer could overwrite it before recovery.

Assume a previously durable directory entry and [powersafe overwrite](https://sqlite.org/psow.html), the default SQLite unix VFS contract. No existing WAL bytes are overwritten and no next-sector padding is needed under that assumption. One successful fsync of the entire WAL is required after the commit payload. This assumption is external, cannot be inferred from a filesystem block size and excludes non-PSOW media. Keep power-loss certification blocked.

1. Use a local disposable shard initialized through DD and stock SQLite 3.46.1, WAL with synchronous FULL, 4096-byte pages, autocheckpoint disabled, an existing valid bounded index and a committed, non-backfilled prefix. Hold a stock read transaction. Begin with no uncommitted tail, no concurrent initialization, no hash overflow, no reset and enough capacity within the limit for the new frames. Reject other shapes.
2. Acquire a current nonzero read pin and the exclusive writer byte 120. Revalidate the exact generation and end frame after locking. Return a conflict on a stale snapshot. Force a competing stock BEGIN IMMEDIATE to report busy and test the reverse ordering. Derive pages from the pinned snapshot. Stage a single DD put that inserts a small key, changes the floor, table and PK index and preserves the rest of the shard.
3. Exercise the production frame encoder first against a **detached copy** of that stock prefix. Append full pages, with the generation's salt bytes and cumulative checksum seeded from the previous commit. Use zero database size on every nonfinal frame and the actual resulting page count on the commit frame. Verify frame order, byte order and checksum against stock recovery. At every header, partial payload and complete frame boundary, reopen a fresh matching database and WAL copy without SHM in stock SQLite. Require the entire prior state until a valid commit is complete, then the entire new state, including forced index lookups, all six tables and integrity. Preserve each input pair. This tests the serialized commit boundary only.
4. For **live publication**, keep the writer lock, append through exact positional writes and enforce SQLite FULL synchronization and sector-boundary handling. Resolve sector assumptions and any required padding before accepting the fixture. Only after sync publish the frame lookup entries and new header. Never acknowledge before publication and successful release. Retain the old pin until publication finishes. Require the original stock reader to stay on its old revision, a new stock reader to see the entire commit immediately and an independently reopened stock process to agree. Then let stock append, checkpoint and reopen the same inode. Compare with a separate SQL transaction on a twin fixture. Any failure after a commit frame could exist is uncertain until reconciled. Do not retry blindly.

### Shared index publication and failure boundaries

The first 32 KiB region contains 136 header bytes, 4062 page numbers and 8192 native u16 hash entries. Later regions hold 4096 page numbers each. Use the SQLite page hash, multiplier 383 modulo 8192, linear probing and one-based region-relative frame numbers. Populate page numbers before making their lookup entries visible. Never invalidate a prior reader's result. Validate collisions and the 4062/4063 boundary independently. The pinned host exposes aligned 32-bit loads and stores. On x86-64, exclusive WRITE excludes other hash writers. Reconstruct and compare the entire directory including unused slots, then require the target half to be empty and its neighbor to match the expected word. An aligned 32-bit atomic release store changes one 16-bit lane while preserving its neighbor. Verify by acquire load. Stock aligned readers can see only the old or new entry and must ignore frames beyond their end mark. Reassess this contract before adding another architecture.

Publish the native checksum-protected header with updated change sequence, end frame, database size and final rolling checksum. Write the second copy, fence, then the first copy. Treat a torn pair as a retry or recovery condition. Inject process interruption and short I/O before and after frame writes, WAL sync, lookup changes, each header copy and lock release. Test both a still-open stock owner and a fresh last-close restart. The committed prefix on disk can outlive the in-memory header. A synchronized commit must not be silently abandoned when the index is stale. Preserve evidence, refuse ambiguous new writes and require recovery before resuming. Keep device power-loss guarantees separately blocked.

### Recovery, checkpoint and reset

[First-owner recovery](sqlite/live_recover.goose) takes database SHARED and exclusive DMS before acquiring WRITE, CKPT and RECOVER as bytes 120–122, then reader locks 1–4 at 124–127. DMS excludes all stock owners, including idle ones. Release the recovery bytes and downgrade DMS in place only after a verified pair. A process death releases kernel locks. The next first owner must reconstruct even when both old headers look valid. Rebuilding under a shared DMS would risk exposing an older cached snapshot or overwriting a concurrent publication.

[The first checkpoint stage](sqlite/live_checkpoint.goose) targets an existing complete or growing base, a clean WAL end and no other readers. Require exclusive CKPT, WRITE and reader bytes 0–4, revalidate the end, generation, checksums and lookup arrays, set nBackfillAttempted, sync the WAL, then copy each latest page once with page one last. Sync the database and publish nBackfill only after verification. Leave WAL bytes, salts, end frame and index intact. Any conflict must stop before changing data. An interrupted copy is recoverable through the unchanged WAL. Compare with separate stock checkpoint bytes. This conservative lock set excludes concurrent readers and writers. It does not implement SQLite PASSIVE progress.

[Reader-aware PASSIVE](sqlite/live_passive.goose) attaches to an existing trusted DMS owner without pinning a reader slot. Hold only CKPT throughout the operation. Capture mxFrame, nBackfill and the generation, rechecking after the counter loads to exclude a racing restart. Once nBackfill is below the captured end, no writer can reset until checkpoint progress is published. Check the committed prefix including the page and hash directory, ignoring later frames from an in-flight writer. Inspect nonzero marks in order. Try an exclusive lock before advancing slot 1 or retiring an unused later mark. A conflicting lock lowers the safe boundary. Slot zero contention or no progress returns the current counts immediately. Another checkpointer gets Busy.

Under exclusive slot zero, deduplicate page numbers across the entire captured prefix and then filter the newest occurrence to (nBackfill, safe]. Copy nothing from later frames. The progress count may advance even if all entries were shadowed. Use the shared write-back and verification loop with a database sync even on partial progress. A writer may publish newer frames without changing the generation or the end being reported. See [SQLite 3.46.1 walCheckpoint](https://github.com/sqlite/sqlite/blob/version-3.46.1/src/wal.c#L2186). Apply the same write-back loop to growth, including a partial physical last page. Shrink remains disabled.

[Sole-owner TRUNCATE](sqlite/live_reset.goose) uses the first-owner locks plus exclusive reader zero. Hold DMS exclusively through the final WAL sync. Rebuild privately and require an exact commit at EOF with all resulting database bytes already present. Sync the WAL and database. Increment the big-endian first salt modulo 2³² and draw the second from the host random source. Publish zero end, backfill and attempted counts and fresh read marks with a verified header pair. Truncate the WAL on its existing descriptor and sync it before downgrading DMS. A new Goose writer can start the next generation once attached to a live owner. Death before truncation leaves a recoverable old WAL. After truncation the synced base is authoritative. The next first owner reconstructs SHM regardless of the stale bytes it finds. If truncation or final sync reports an error, reconcile from disk before retrying.

### First commit after TRUNCATE

A newly attached writer starts at sequence zero, as in [SQLite walFrames](https://github.com/sqlite/sqlite/blob/version-3.46.1/src/wal.c#L4032). Require an existing zero-byte WAL, mxFrame, completed and attempted backfill all zero, one bounded mapping and a validated database-only snapshot. Keep slot zero shared. Under WRITE and shared CKPT recheck the original header pair and the floor. Exclude nonzero readers when clearing the old directory. Their prior entries can survive a successful TRUNCATE. No new frame is visible until the synchronized commit and native header pair are published.

Obtain fresh salt bytes and checksum the 32-byte WAL header. Write at offset zero, sync the WAL and sync its directory before writing any frames. Seed the first frame from that header. Reuse the normal frame sync, lookup publication and paired headers, supplying page geometry, byte order and salts even if a cold index had none. Never infer an empty physical WAL from a zero visible end. A nonempty tail at that end may contain an unpublished commit.

On interruption, preserve the existing database and WAL. While an owner survives, its pinned slot-zero reader continues to use the old database. An unpublished complete commit can still be recovered from disk. Once all owners leave, rebuild from the physical WAL under exclusive DMS. With a valid standalone base, recognize a partial first header by regenerating its prefix, including any persisted checksum bytes. No valid commit means zero visible frames, no page geometry and no nonzero read marks in use. Index valid uncommitted frames for stock compatibility without making them visible. Never start a new generation over a nonempty tail. Require reconciliation and a clean physical end before retrying.

### Remaining concurrency and durability work

- The opt-in DD checkpoint now supports surviving DMS owners using [the live reset protocol](SPEC.md#dd-owner-checkpoint). Follow [SQLite 3.46.1 walRestartHdr](https://github.com/sqlite/sqlite/blob/version-3.46.1/src/wal.c#L2139) for salts, marks and paired headers. Keep copies unequal while resetting counters to force recovery on interruption. Stock recovery or cold reattachment is required after a torn pair. A deliberately suspended checkpointer holding every reader lock beyond stock's retry window can cause SQLITE_PROTOCOL. Keep general recycling, long stalls and final-close cleanup gated.
- Require a measured memory and time budget before lifting the three-region ceiling. Verify partial backfill during resizing, interrupt length changes and exercise competing recovery. Never truncate mapped SHM.
- Exercise DD asynchronous workers, cancellation, idempotent retry, Memory/outbox atomicity and return to the stock adapter under real scheduling. Require device-level durability evidence before deployment. Keep defaults and consumer repositories unchanged.

### Extending the mapped index

Keep the WAL checksum chain and global frame offsets independent of the mapped region count. Only region zero reserves the 136 control bytes. [FrameAddress](sqlite/wal_layout.goose) separates the mapping number, local directory offset and one-based local hash value. Detached comparisons cover three regions. Grow SHM only under writer or first-owner recovery exclusion. Write a zero to the last byte of each missing 4 KiB page before mapping, so allocation can fail before any indexed access. Retain page-aligned partial extensions for retry. Never shrink SHM or release the lock descriptors during a remap. Rebuild only required regions and ignore inactive capacity. Finish all per-region lookup publication before changing the single global header pair. The writer validates the complete active directory under WRITE after remapping. Only whole inactive regions can be cleared before append. A failed allocation or remap precedes the first WAL write. Keep the prior active mappings readable for other owners. Test this at both 4062/4063 and 8158/8159, with a three-region resource cap.

A PASSIVE checkpointer maps only the captured prefix under CKPT. It never grows the mapping. Validate each committed page and hash lane, allowing later slots only past the captured local end in the last region. Once the prefix is verified, deduplicate by global frame number before applying the oldest reader’s limit. A later writer can enter another region while the checkpointer copies the earlier snapshot. Keep the captured counts in the result.

### Database length changes and reset

The shared prepared_pages check admits only unique dirty pages, a dense suffix in allocation order and the matching page-one size. Rollback journals omit preimages for those new pages. WAL records the new count only on the final frame and publishes that value in the paired index headers after sync. The base file is unchanged during publication. Derive the logical page count from the final commit of each snapshot.

Use the same [backfill loop](sqlite/live_checkpoint.goose) for exclusive and PASSIVE checkpoints. Predict the physical extent by applying eligible page writes to a private byte buffer. The latest occurrence across the captured prefix determines eligibility. A page superseded after the reader limit stays in the WAL. Extending the database eagerly to the latest commit could expose bytes beyond an older snapshot. Let positional writes extend the base in page order after WAL sync. Copy page one last. Only at a fully captured end, after all added pages have been written and the physical size matches, request the exact length on the same descriptor. Skip the final adjustment for a newer observed commit. Sync and compare the physical bytes before publishing completed progress.

Recovery and live readers ignore a partial trailing page only when the committed WAL supplies the entire page and all subsequent pages, including a committed page one with the final size. Never use an incomplete suffix as a preimage. Preserve the WAL while retrying even if a failed sync left every expected byte in the page cache. Leave shrink disabled.

### Device qualification

SIGKILL leaves the operating system and its page cache running. Syscall injection tests failure propagation, and file-size limits exercise real short writes. Neither demonstrates survival of interrupted storage writes. On isolated hardware with the target filesystem and controller, cut power around WAL header and commit sync, directory sync, each extension, file-size metadata updates, database sync and reset. Reboot cold and compare independent stock and Goose recovery, acknowledged transaction IDs, all six tables and indexes, and integrity. Test volatile controller caches, flush ordering, torn sectors, collateral overwrite of neighboring bytes and the assumed powersafe-overwrite guarantee. Keep production use blocked until acknowledged commits survive and unacknowledged outcomes can be reconciled.

### Concurrent reset

Do not recycle a generation based solely on the checkpoint counters. Multi-owner reset requires proving active reader locks, verifying generation identity after lock acquisition and admitting a safe reopening path for surviving owners at every interrupted reset boundary. The detached reset driver still requires sole ownership. The DD path now permits idle owners and verified slot-zero readers.

### DD linkage after growth

[goose-linux 3d2a742](https://github.com/mewhhaha/goose-linux/tree/3d2a742e0afb2fb75d0a230410420bb6f2d08376) reports event-loop coverage using restored stock deployment fixtures. Its [L23 full-server link control](https://github.com/mewhhaha/goose-linux/blob/3d2a742e0afb2fb75d0a230410420bb6f2d08376/SPEC.md#l23-full-dd-link-gate) stops at memory64 import `env.sql_open(i64,i64) → i64`. Run [the launcher control](scripts/dd-launch.sh) from a disposable snapshot of the Linux host to reproduce L23 and L27 with Scriptw and the [L39 native binding handoff](scripts/dd_server.py). Linux b89d44f binds the shared descriptor and notification service. The full DD tree reaches dd_guest_reset after 22 typed forwarders and [memory helper lowering](scripts/dd_relocate.py). Keep this diagnostic separate from launch. The full module still needs other DD host services and one owner across all instances. [Stock DD restart](SPEC.md#stock-dd-loopback-restart) checks the external service across a Goose control commit and interrupted reset. Repeat that sequence with a native candidate when the host and SQL surface are complete. This repo also compiles the pinned DD storage benchmark in both memory models. The default memory32 build lowers the same path slice to one i64. Do not assume that the full server, benchmark and synchronous adapter share an ABI or that the event loop exercises candidate writes.

1. **Current boundary.** [Linux's versioned inventory and ownership rules](https://github.com/mewhhaha/goose-linux/blob/70e3f7ca6e51b432f5c70eea2161cc67326dadae/SQL_ABI.md) define the permanent memory64 signatures. Linux owns files, locks, mappings, polling and eventual process launch. Goose-sqlite owns statement plans, borrowed row values, transaction state and observer semantics. [The disposable DD slice](SPEC.md#opt-in-dd-memory64-owner) exercises 22 functions through the original DD query path in a single serialized instance. A read-only db_batch uses independent statement snapshots. Retry only genuine lock conflicts, dropping any mark before waiting for checkpoint access. An uncertain checkpoint unlock retires the connection. The per-call memory primitives transfer only guest bytes. Never transfer a pointer between instances.
2. **Bound KV batches.** The synchronous KV arm of DD's worker now reaches the shared WAL publisher under a connection-owned write loan. Keep pending input as copied values until commit, then stage one ChangeSet under the original generation lock. Preserve gaps introduced by scheduler coalescing. See [the transaction gate](SPEC.md#bound-dd-kv-writes). An independent SQL storage path would duplicate lock and crash behavior. Process interruption and injected I/O errors now distinguish live publication from cold recovery. The auxiliary observer now follows external and local publications while excluding queued writes on the serialized executor. Reconcile lost acknowledgments before reissuing a job. Generalize the transaction-local page view to Memory commands and per-command savepoints. The [control transaction](sqlite/deployment.goose) and KV batch now encode through the same generic locked publisher. Both build one ChangeSet over the pinned image. After [control first open](#control-first-open), handle bounded growth and overflow, then extend to expiry, token operations and full-service checkpoints with the existing reset exclusions. Never approximate a missing table by accepting DDL unconditionally.
3. **Point reads and checkpoint.** [The L27 status table](SPEC.md#dd-observer-and-invalidation) covers seven bound scheduling entries. Serialized lane and queue transitions already use pollable Linux wakeups. Keep the Memory word separate from queued writes. Route every worker’s pin and transfer to this owner before sharing lanes. TRUNCATE checks the checkpoint grant, names and reader exclusions while retaining both DMS leases. Next exercise interrupted multi-region generations, stale physical tails and recovery by a surviving Goose-only owner.
4. **Native launch and rollback.** The event loop and worker instances must reach one owning service via generation-checked IDs and copied requests, or a verified shared runtime. Preserve a writer loan through transaction completion. Join lanes, drain registrations and pins, finish statements, close observer then writer, and invalidate IDs. Run restored stock and opt-in candidate traces through the linked DD event loop. Verify TTL, idempotency, ordered atomic Memory and outbox effects, interruption and stock restart on identical files. Require B1–B7, concurrent reset and independent device qualification before a switch.

### Next native handoff

Use [DD storage handoff v1](LINUX_ABI.md) for the Linux registration and completion gates.

Pair env.dd_notify() → void with env.dd_completion_fd() → i64 in the Linux launcher. The process owning the descriptor must create it before dispatch, deliver wakeups from all workers after enqueue, drain before polling the queue and close only after joins. Verify coalesced and racing release notifications, cancellation and shutdown against the real DD scheduler in a disposable launch. The point test's local eventfd validates this contract on a single serialized executor only. Giving each worker its own unrelated eventfd or a cloned SQL registry would strand waiters. Keep the other non-SQL host services, including guest, HTTP, crypto and encoding, separately gated.

## Control first open

The [catalog planner](sqlite/catalog.goose) verifies a 4096-byte schema with 0, 1, 3, 5 or 8 physical pages. It compares each existing sqlite_schema record and root type and checks the deployment indexes before adding missing roots. Existing data pages keep their numbers. Extend with the same dense ChangeSet allocator as state writes. Preserve the header metadata and advance the schema cookie by the number of missing definitions. Account for SQLite's one-page empty schema with format and encoding unset. The offline reader remains strict.

[First open](sqlite/live_bootstrap.goose) uses exclusive creation, never a rename over a live inode. A single nonblocking lock spans PENDING, RESERVED and the complete shared range. Recheck the name, size and sidecars before publication. The [DELETE coordinator](sqlite/transaction.goose) writes one standard rollback journal with original size zero for a new database or a page-one preimage for a DELETE catalog. For an empty state_floor created before the singleton insertion, journal its page two as well. Regenerate both preimages before replay. Sync the journal body and header and the directory before database writes. Sync the database before unlink, then sync the directory. A zero-length database may remain before commit. A failed final sync is uncertain. Reopen and inspect before responding. Only create an absent WAL under database exclusion on a checked WAL image. Sync the empty sidecar and its directory before attaching.

For interrupted creation under the same locks, reproduce the expected journal with its recorded nonce. Validate the original catalog, checksum, geometry, expected dirty bytes and every supplied preimage before restoring page one and original length. Sync before deleting the journal. An unarmed journal can only accompany a valid original. Refuse foreign hot journals. Stock's own hot-journal recovery is exercised on independent copies.

An existing WAL goes through normal shared attach or exclusive first-owner recovery. During provisioning, the serialized reads hold WRITE and CKPT shared only from header sampling through reader-slot acquisition. This prevents a concurrent first writer changing the paired header during that handoff. Release the guard before copying, waiting or promoting. Drop the read pin, take WRITE and a checkpoint guard and check the committed catalog again before migration. One commit supplies all missing pages and the updated page one. Only exclusive first-owner recovery may trim an unfinished catalog append matching the generated suffix byte for byte. A valid complete commit wins. Arbitrary damaged tails and recovery under live peers stay out of scope. Partial checkpoint extension requires committed replacements for all missing pages.

For larger catalogs, derive root ownership from the verified catalog, extend the existing allocator and traversal to interior levels and overflow chains, and test growth and interrupted backfill before lifting leaf limits. Avoid a separate bootstrap file format or a second writer. Keep storage_init and lazy shard opens under the same directory capability. The fixed cache, shard and control targets are selected by exact name before opening. Migrate only the corresponding catalog family. Require explicit provisioning authority to checkpoint a small base into a cache or full shard. The next owner slice should bind DD’s cache lookup, put, expiry and delete statements to the existing typed cache operations and WAL publisher. Keep the independent stock API trace for cache rebuild and restart. Preserve the native concurrency, last-close and device gates.

## Deployment overflow

The [HTTPS differential](SPEC.md#oversized-deployment-differential) needs the exact 5610-byte source for rollback and stock reopen. A separate source store or trimmed script would break those contracts. The owner stages long bindings in the unused tail of its existing transaction arena. A failed UTF-8 rebind cannot overwrite a valid parameter.

1. Verify all eight fixed roots independently of page count. The deployments tree may own an interior root, leaves and overflow pages. Its cursor excludes every other root and must visit every additional page exactly once. Retain old chains and rowids when splitting a leaf.
2. Fresh creation and ChangeSet share the local payload calculation and chain encoder. Allocate a dense run once per inserted row, before retrying a full leaf. Store the full length, local prefix and first link. Each spill page has a four-byte next link and up to 4092 payload bytes. Terminate the final link with zero. Index keys come from the complete record.
3. Verify the prospective catalog before sealing. Publish all new pages, tables, changed indexes and page one in the same WAL commit. The commit size authorizes extension. Repair partial backfill only from a complete committed view. See dd-deploy for independent byte comparisons and interruption schedules.

**Interrupted publication.** A valid committed WAL end is authoritative, even if the writer died before sending an HTTP response. Restore the last commit on ordinary reads without altering the WAL. For a complete verified control catalog, the provisioning owner may also remove an unfinished append under exclusive DMS, WRITE, CKPT, RECOVER and every reader lock. Check every complete frame with a strict checksum scan. Require a bounded set of unique permitted pages and dense growth. Validate available page-number, size and salt bytes on the final incomplete frame. A partial body has no verifiable checksum and contributes no data. Keep all committed frames, truncate to that end, sync and reconstruct the shared index. For a first transaction without a commit, return to a zero-length WAL after validating the generation prefix. Any failed trim retires the open attempt. A complete frame with a bad checksum or stale generation remains blocked. Never use this authority under live peers or on an ordinary read handle. The narrower mutable recovery contract below also requires an explicit provisioning grant.

Keep control history append-only. History retirement needs a separate contract for active pointers, rollback eligibility and deployment expiry.

## Mutable page ownership

Cache and KV use the same ChangeSet and spill encoder as history. Identify the catalog by its fixed schema because a grown cache can be as large as a shard. The schema and fixed roots, interior children, overflow chains and SQLite freelist must partition the file. Validate big-endian header offsets 32 and 36, all trunk links and leaf counts before granting reuse. Claim each free page once and exclude it from the table walk. Verify index ownership and reject orphan pages and unsupported root shapes.

Retire the old chain only after the key matches. Multiple writes to one key retire it once and allocate the final payload only. KV tombstones preserve rowids. Cache deletion can collapse a split tree, so return old children to the private pool before repacking surviving cells. Allocate free pages before appending a dense suffix. Reserve all page numbers before writing a chain and link them explicitly even when noncontiguous. Fully initialize any reused page. A changed free set fits in one trunk at this bound. Write its leaf numbers and update page one, then verify the complete prospective view before publication.

A released leaf can retain old bytes until reused. This is logical deletion without secure erasure. The rollback journal carries original preimages even for reused free pages. New suffix pages require restoring the previous file length on abort. WAL readers retain old frame versions through a pin. Recovery must make the header and every page role visible together. Never shrink a live file to reclaim a hole. Wider extents require multi-trunk output, bounded dirty-page caching and verified deeper tree balancing.

**Interrupted reuse.** During authorized cold provisioning of a complete cache or shard, apply the same exclusive recovery protocol to an unfinished cache-table or KV transaction. Require the first identifiable page to be page 2. Refuse a shard suffix touching Memory roots 5–12. Strictly validate full frame checksums, every available generation and page field, unique page IDs, dense extension and the commit size if present. Truncate only the uncommitted suffix, sync, and rebuild from the verified committed end. An interrupted last body cannot contribute any bytes to the snapshot. This never grants replay of a user request or a general WAL reset. Ordinary readers cannot truncate a tail. With a live peer, any mismatched physical end still blocks writing.


## Cache index and capacity plan

The cache has a rowid table at 2 and a BINARY composite index at 3. KV uses 3 and 4. Pass the root and tree kind explicitly through the same child validator and index packer. Verify strict in-order key and rowid agreement with the table, consuming each promoted record exactly once between its children. Never infer tree type from a page number. An explicit traversal stack visits each index page once. Reject unequal leaf heights, invalid cells, cycles and collisions with other page roles. The minimum number of pages doubles plus one for each additional interior level because all nonempty branches have at least two children. The actual verified extent bounds depth before admitting a new level. A refresh preserves the existing rowid and index pages. For an insertion that overflows or changes an interior index, eviction or expiry, return the replaced children to the transaction pool only after validation. Pack the table first, including overflow, and choose the minimum feasible sibling count at each level. Collapse into the original root when all survivors fit. A failed partition cannot be sealed. The same preimage and WAL rules apply when an index page becomes a table page or a freelist trunk.

### Lifting the extent limit

1. Separate the physical file limit from per-statement result bytes, per-command bindings, overflow-chain length and partition scratch. Bound all page-number checks before indexing. Exercise a hot journal larger than the former adapter read cap, cold recovery, pinned reader backfill through the former ceiling, exact new-limit rejection and same-transaction reuse at capacity. Measure process memory as well as file size.
2. Replace full-image materialization with a page source keyed by stable file identity, generation, pinned end mark and page number. Resolve a page from the command, parent transaction, last visible committed WAL frame or base in that order. Keep referenced pages pinned during parsing. Evict clean unpinned pages only. Bound dirty bytes separately and reject before publication until journal-before-spill and rollback of spilled savepoints are independently proven.
3. Replace whole-tree repartition with a root-to-leaf cursor stack and byte-balanced local sibling redistribution. Propagate splits and merges upward with stable roots, correct promoted index entries, inclusive table dividers and overflow retention. Constrain depth and scratch from verified geometry. Add chained freelist output respecting SQLite's reserved tail slots, with incremental ownership checks and a full independent audit. Preserve page one as the commit boundary.
4. Repeat stock differential and fault campaigns across each additional level, trunk and WAL region. Bound checkpoint memory by visible frame ranges. Require lock revalidation across generation reset, pending-byte page exclusion before large-file support, independent power interruption tests, supervised DD scheduling and rollback to stock before cutover.

The first step replaces the 36-page cap with a 128-page policy across allocation, header validation, CLI input, rollback, WAL suffix validation, checkpoint and reset. The rollback reader allows a header sector per preimage plus one unpublished sector. The maximum valid output in one segment is 529408 bytes. The 1053696-byte input guard covers the worst supported segmented shape. This avoids multiplying every connection's buffers or reserving scratch for unused pages. The database and pinned WAL still have whole-image reads. A cold mutation can rewrite most tree pages, so this intermediate policy is unsuitable for unbounded DD workloads.

## Snapshot page window

**Short term.** Route DD's real cache and worker KV point reads through a 16-slot, 4096-byte LRU on one pinned file pair. Use this same source for local leaf redistribution and bounded checkpoint verification. Keep the small image adapter for migrations, rollback, control and unsupported tree shapes within its explicit extent. Increasing the image limit would keep the work per point lookup proportional to file length.

**Long term.** Keep the page source independent of logical tree size. Separate dirty pages and overflow loans from evictable reads. Add ancestor repair, audited freelist access and transaction-local reads after proving bounded dirty publication. Move from streaming an entire committed WAL prefix to validating incremental frames across a lifetime-bound generation. Never reuse an earlier generation's mapping after reset or an uncertain close.

A window belongs exclusively to one pinned read or writer transaction. A fetched view lasts until the next fetch. Copy row data before fetching overflow or another node. A reader retains its mark through result ownership and takes a shared checkpoint guard during WAL lookup and base reads. Slot zero uses only the protected base. For other slots, validate salts, checksum chain, commit end, extent and frame coverage against the captured header. Reconstruct the native directory and keep only final frame numbers. An ordered MAX scan retains page numbers and reacquires ancestors on demand. DD point queries binary-search composite index pages, consume promoted entries and seek the matching rowid, then recheck all key fields. As with the offline contract, only use intact independently checked stock catalogs. Point lookup does not audit unreachable pages.

### Local sibling redistribution

For complete DD cache or shard catalogs on a large base, take the same writer loan and checkpoint guard as the image path. Resolve the composite key and rowid inside that snapshot. Copy encoded cells from up to three adjacent leaves of one parent. Keep unchanged overflow references, retain each original child, repack in rowid order and append at most one new child. Rebuild only that parent with exact separator widths. Retain the previous outer upper bound so an ancestor never needs silent repair. Repack one nonempty index leaf only for an inserted or removed key. A promoted key can be refreshed in place. Suppress identical dirty pages and reject any unsupported shape before publication. A rejected stage owns only private buffers.

The shared change-set validator checks page numbers, dense growth, uniqueness and final header length before the common WAL encoder and publisher. A window transaction borrows only page one for generation metadata. It cannot use full-image export or rollback preimages. The DD reset lock set excludes other writers, checkpoint owners and affected readers. Compare already durable latest pages, sync WAL, write remaining latest frames with page one last, sync database and rescan the WAL. Reread each affected database page, confirm the extent and header pair before publishing completed backfill and using the same TRUNCATE sequence. Errors before restart leave WAL authority intact.

**After the local split.** Prioritize recursive promotion and underflow repair shared by index and rowid paths, followed by audited overflow and free-page loans in the same dirty map. Retain the image editor for shapes still requiring its ownership audit. Keep a per-generation verified floor watermark only once invalidation across external writes, missed notifications, recovery, reset and inode replacement is tested. Otherwise preserve full MAX scans. Test long-lived mixed workloads across the WAL region and file guards before extending them. Keep Memory group savepoints, rollback-mode recovery, private launch supervision, external checkpoint races, device sync and torn-sector tests as independent gates.

### Shared cursor and ancestor plan

The immediate step stores root-to-leaf page numbers and child ordinals on seek. A lower bound can land on a promoted index record. Return that record before descending its right subtree, then resume at the next ancestor key. Never keep borrowed page slices across cursor movement. Use these same paths to propagate splits and repair underflow to a stable root, sharing the dirty-page account with the floor, freelist and page one. Whole-tree rebuilding would preserve the existing scaling problem.

### Scoped WAL prefix reuse

Linux integration v1 is a same-memory Goose call pair in sqlite.sql_owner. The 22 DD imports stay unchanged. Linux 1d0d203 registers this pair directly in its opt-in list path. When repinning, capture the positive DD slot instance on the serialized executor. Only after all needed shards have opened, call `ddsql::begin_reads_v1(generation: i64) -> i64`. Require a positive executor-local token. A busy executor or exhausted identifier space refuses admission. The first lazy shard opening can still use ordinary unscoped SQL before admitting any scope.

Call `ddsql::end_reads_v1(generation: i64, token: i64, deliver: bool) -> i64` once on every exit with the original pair. Recheck the slot instance and cancellation after the call to DD and before queueing any response. Pass false for error, cancellation or retirement. Only 1 authorizes delivery. Zero retires the scope and discards the result, including incomplete statement or connection close. A negative status forbids delivery. A stale pair leaves the current owner untouched. A release failure invalidates the affected connection. Fence unexpected mismatches and release failures at the launcher. Never call cleanup from an asynchronous signal handler. On worker death discard all results and private tokens with that executor. The replacement executor opens fresh descriptors and validates from scratch.

Remain synchronous, without suspension or idle time. Only DD shard KV list and tuple, Memory point, item, get and version reads are admitted. Allow at most 2048 prepares across the existing 34 slots. Reject nested scopes, writes, checkpoint and new opens. Ending an unfinished statement reports failure and retires the handle. Unscoped calls still drop marks at statement completion.

Under SQLite's [WAL read protocol](https://sqlite.org/walformat.html), a continuously held nonzero read mark prevents reset and keeps the committed bytes through its end immutable for cooperating writers. Only after the full checksum chain, geometry, coverage, catalog and published end validate, save the mapping from frame to page for at most 256 frames per connection. Require an exact physical end and unchanged database extent. Keep no result or clean page beyond the statement. Each subsequent statement reacquires writer and checkpoint guards, checks file identities, the WAL header, the mark, both published header copies, backfill counters and base extent. Release the writer guard before reading rows. Rebuild the latest-page lookup from the private directory and repeat the catalog check. Readers can see later commits. This is not a multi-statement transaction.

Discard the directory before releasing its mark. On contention or change, repin normally, revalidate the entire new prefix and obtain fresh rows. A fully backfilled snapshot follows the existing slot-zero base protocol. Reject mismatched file names and lock errors. A stock append always triggers full validation. Reusing a checksum seed across an unlock or just because salts match would lose the immutability proof. Retaining idle marks indefinitely could starve stock resets. Neither shortcut is used.

The pinned Linux x64 fstat size, inode and nanosecond change and modification times are extra rejection signals for damaged fixtures. They cannot establish immutability. The trust boundary still requires cooperative SQLite locking, stable names and intact media. External tampering that bypasses locks and leaves metadata unchanged, concurrent hardware corruption and physical power loss are outside this proof. Keep asynchronous shared-executor use disabled until cancellation, scope teardown and checkpoint fairness are verified under that scheduler.

### Recursive window repair

Use a bottom-up loop over retained page numbers and child slots. Keep table-leaf rowids in table cells. Interior table dividers are inclusive upper bounds. Index dividers are actual records and occur once. Each branch has one more link than encoded keys. Choose a split by byte occupancy, lift one divider, then splice its right link into the next ancestor. On root growth stage two children and retain the original catalog root as their parent. On a deletion substitute the predecessor before joining the affected siblings. If a merged pair exhausts the root, copy it into the stable root and release both children.

The transaction owns a bounded dirty set (64 frames for KV, 160 for cache) independent of the 16-slot clean cache. Reserve page one, count distinct changed pages as they stage and validate again before encoding. Verify every stock trunk, count and free number once per space-changing transaction. Consume leaves from the current trunk's tail, then the empty trunk itself. Retire removed pages in a separate trunk linked to the unspent list. Trunk changes and page-one counts commit with tree edits. A failed plan has no persistent allocator state. Keep the same budget in recovery. Cache writes retire the old overflow chain into the private page pool and reserve each new link before staging the payload. This leaves allocation and release in the same commit as the new row. Grouped KV overflow remains separate work. Preserve corruption rejection, interruptible publication and stock reopening before increasing any ceilings.

### Split Memory ownership

Read admission must account for Memory children without granting the compact editor permission to rewrite a tree it cannot maintain. Both compact images and large pinned windows expose fetch to the same iterative audit in sqlite/shard_audit.goose. Reserve the twelve catalog pages, then claim the free chain, child pages and overflow chains in one bitmap. Check physical cells, free blocks, fragment counts, leaf depths, inclusive table bounds and strict rowid order. Retain only a maximum rowid and page number per table leaf. Stream primary entries including interior dividers in BINARY order and seek each corresponding table row. Equality of all key components, strict index order and equal counts establish one-to-one coverage. No row buffer survives as a borrowed window page across eviction.

Require complete ownership before accepting the split shape on startup, recovery and checkpoint. Keep the separate 1 GiB audit ceiling, 32-level descent, 16 KiB encoded row and local 1002-byte index payload bounds. Unchanged catalog and write checks still apply outside the supported read subset. Keep the existing local editor restricted until Memory splits can participate in its transaction, savepoint, idempotency and outbox budgets. The three-column DD snapshot projection reuses the pinned index walk. Keep reply framing separate from the SQL owner. Use Linux 1d0d203 for op 5 framing. For uniquely identified direct fetches require slot retirement, queue discard and generation fencing during delivery of large replies. Test both cancellation and normal half-close on the registered server. A second storage adapter would duplicate lock and revision semantics.

### WAL recycling and writer admission

Treat the physical WAL end and the published commit as distinct. On a live handle only an exclusive writer can retire a recognized old-generation suffix. Validate the pinned prefix and index before shortening to the committed end and syncing. A failed write then leaves an incomplete frame at EOF. Overwriting arbitrary stale payload in place could leave an apparently complete frame with a new header and old data on interruption. Keep rollback free of file changes. Under exclusive recovery, find the active extent before selecting the image or window scanner. Never authorize a commit from the untrusted extent hint. The backward walk is bounded by the absolute WAL capacity and uses one frame-header buffer.

Match the two decisions made by stock walRestartLog under WRITE. When fully backfilled, restart only after excluding every WAL-dependent reader and verifying the base. When a reader still depends on the log, preserve its frame numbers and append to the validated generation if capacity permits. Keep DD's explicit TRUNCATE operation separate. Longer term require mixed-process admission, recovery of ambiguous interrupted publications and device-level fault tests before cutover.

Checkpoint-enabled DD writers take a nonzero mark on a nonempty WAL even after FULL. This preserves a validated rollback point through staging. At COMMIT recheck the current end, complete backfill, attempted counter, index, all checksums and latest page bytes in the base under WRITE and shared CKPT. Atomically upgrade the four nonzero reader bytes on the same Linux OFD. A competing WAL reader leaves the original shared mark intact. Append in that case. Database-only readers keep byte zero throughout.

On successful upgrade, sync WAL and base, publish the zero end, reset marks and counters and clear the first region. Release the nonzero bytes before publishing any nonzero end. Blocking every slot through the final header can make a stock contender exhaust its read retries with SQLITE_PROTOCOL. WRITE and CKPT remain held. Increment the sequence and first salt, randomize the second, sync the new WAL header and rebase the staged checksums. Where complete obsolete sectors exist, write each payload before its current-salt header. At EOF write the header first. Sync the whole transaction before publishing lookup entries and both header copies. This order limits ambiguous complete frames at process interruption boundaries. It does not establish ordering after a torn syscall or device power loss.

Release decisions use the same slot and connection. Retire any connection with uncertain sync, map or publication state. A surviving shared index can retain the prior commit while a cold reopen already sees the next commit. Never acknowledge or replay that ambiguous transaction. Next prove live owner retirement and reconciliation after publication loss with multiple surviving processes, then test storage barriers on actual devices. Linux L80 fences identified direct fetches during transfer. A worker dying with a dirty queue still requires scheduler fencing and a separate recovery protocol.

### Resolving a live writer exit

Separate lost request evidence from the explicit checkpoint decision. With two valid matching shared headers the live end is authoritative. A first owner rebuilding from disk may instead recover a complete later frame. Never replay or acknowledge the missing request on that basis. Reuse the window scanner, the checkpoint prefix comparison and the cold recovery cell validator. A second private recovery format would make the two authorities disagree.

For a recognized shard tail, acquire WRITE, CKPT, RECOVER and all five reader bytes on the existing lease before making a decision. Check the named files and all active frame checksums. Validate one bounded append or a verified backfilled generation displaced by a published zero. Sync WAL and base, shorten to the published end, sync again, then use the normal backfill and reset path. A live observer still sees the original end at each step. A failure retires the handle. A new checkpoint can resume. Preserve the distinction between a live observer and a disconnected opener in every test.

The next stage must recover a split header under the same lock exclusions from a validated WAL and a complete lookup. Keep cold ownership, durable device testing and scheduler-level resolution of an unknown job separate.

Live split repair now takes all eight lock bytes together and checks again after exclusion. Preserve a valid copy across the stores. Derive the native change counter from a sealed copy or one proved DD transition. On an interrupted restart with a backfilled WAL, restore its nonzero end as a stock opener would. Sync before publishing. Keep the active directory and marks in place. Release before attempting normal checkpoint admission, which rechecks the current snapshot under its own locks. The next interoperability target is the stock writer's distinct frame order at transaction sync.

Stock existing-key updates now have their own validated two-leaf shape inside the common suffix verifier. No SQL dispatch, recovery log or retry mechanism is added. Next measure checkpoint work as log length grows independently of the database size.

### Independent database and log budgets

Use the verified window directory to reconstruct only the compact database when necessary. For long active logs stream checksums in 16-frame chunks and retain at most three lookup regions. The live encoder takes the verified checksum, salts, frame count and database size under the same WRITE lease. The detached encoder derives the same state from a strict full scan. A caller cannot carry a validated prefix through reader release. No guessed WAL header or synthetic log can represent the prior commit.

Keep the compact catalog and prospective image checks intact on streaming checkpoint. Cold recovery accepts a complete long prefix, or a validated bounded unfinished append with the required provisioning authority. Reject a full bad frame. Increasing the memory region or frame ceiling alone would reintroduce allocation failures on small databases with long logs. Next extend bounded streaming to other standalone adapters, add backpressure before exhausting a pinned WAL and retain precise uncertainty handling across scheduler replacement. Require physical persistence evidence separately.

Before resolving either an intact or split publication after writer loss, check backfill at a real commit boundary and audit the complete visible shard. Before shortening a compact WAL, also run the ordinary compact checkpoint validator. A floor and a valid schema alone cannot establish ownership of the primary index. Keep this extra work on the exceptional path and retain the WAL as evidence on refusal.

### Bounded WAL lookup

Build one sortable 64-bit word per committed frame during checksum and index
validation. Sort by page then frame and compact to the last frame per page.
Binary search on cache misses and ordered traversal during backfill keep this
metadata independent of the base file length. Reader-scope restoration rebuilds
the same map from the pinned index. The 16-bit frame field fits the current
12,254-frame limit. Revisit it before extending the number of regions.

### Live database geometry

Use SQLite's unsigned page domain for the 4096-byte live pager. Keep byte
offsets signed 64-bit through the host. Skip the page containing PENDING_BYTE
on extension, disallow it in frames, freelists and reads, and bound growth by
the number of committed frames plus at most one reserved hole. Validate
duplicates within the bounded write set or tail. Ordered MAX scans retain a
32-level path and enforce strict rowid order across nonempty leaves.

See [live capacity](SPEC.md#live-capacity-envelope) for the distinct costs of
point operations, free-space changes and full Memory admission. Next replace
the byte-per-page space check with a bounded chunked ownership proof and make
the split-tree audit stream its leaf directory. Preserve cross-tree alias
detection before increasing those budgets. A larger base does not justify a
larger WAL or write set.

### Stock first opener and DD attachment

A missing SHM file at first inspection can already belong to another process
by the time recovery takes DMS. Return to ordinary attachment on Busy after
closing every descriptor acquired during cold recovery. Share one bounded
wait budget across attempts. Never resume a failed rebuild or republish a
transaction from the open loop. Preserve the distinction between cold
recovery and live repair under other owners' leases. A future scheduler
must also honor cancellation between attempts without retaining any lease.

### Reducing first-owner work

Use the versioned Linux `gl_region_copy` interface on stable ranges only.
For an exclusive DMS rebuild, invalidate the two headers and verify the
checkpoint words individually, preserving [120,128). For a single region
the 8158 directory and hash words formerly required 16316 host entries.
Write and read back the directory and hash separately in four transfers,
then compare every byte before publishing either header. Later regions
use the same bounded buffer. Fail closed on a transfer error. Keep the
reader exclusion, existing crash boundaries and downgrade order.

### Writer lookup transfers

Use the same bounded [checked transfer](sqlite/live_write.goose) under
exclusive WRITE. An append must compare every byte of the independently
reconstructed lookup area from offset 136 through the active extent,
including unused slots. While WRITE is held, other processes may read
these bytes but cannot modify them. A mismatch or transfer failure stops
the append before writing frames. Each read uses at most 32 KiB of
scratch. The first chunk may cross a region boundary.

Bulk stores are non-atomic. Clear only unreachable bytes and read every
byte back. At a fresh or restarted generation require zero published
frames, exclusive ownership of WAL reader bytes 1–4 and the existing
mark checks. Slot zero can only access the base. Preserve the directory
pause and the barrier after clearing the hash. On growth restrict stores
to entire newly entered regions beyond the prior end. In both cases a
partial clear leaves no visible frame pointing into the changed area.
Never transfer control bytes, read marks or lock lanes in these copies.
Keep aligned atomic publication and readback for new entries, neighbors,
headers and reset counters. PASSIVE can race an appending writer and
retains its atomic prefix checks. No sync, lock or acknowledgment moves.

Larger WALs should use the same per-region verification independent of
the eventual region count. Neither a copied range nor a verified directory
authorizes reuse across a snapshot boundary.

### WAL validation inside one DD transaction

Keep one optional WAL directory and latest-frame map per serialized
executor. This costs at most 98304 plus 98032 logical bytes, separate
from 64 dirty slots. Store no row values or revision results. An
interleaved writer can displace the entire entry without affecting
correctness. The displaced transaction scans again.

A large KV BEGIN validates the complete prefix under exclusive WRITE,
shared CKPT and a nonzero reader mark. That same loan protects the base
and WAL continuously through COMMIT. Accept evidence only for an exact
physical WAL end, page-aligned base, partial or zero backfill and unchanged
WAL identity, size and timestamps before and after the scan. Keep the
physical database length separate from the committed page count in the
verified index header. The scanner and writer both require the sorted
latest-frame map to cover page one and the whole WAL-only suffix on
growth, except the reserved pending-byte page. This check walks backward
over just that suffix and allocates nothing. Shrink remains unsupported.
An incomplete last base page may be recoverable from the WAL but never
qualifies for reuse. The read-only prefix still requires equal extents.

On the first commit attempt consume it once. Match the live connection,
mark, base size, timestamp evidence, WAL header, both index headers and
checkpoint counters. Use the validated checksum seed and index only on
a match. Recheck names, schema and floor, scan all current revision
columns and check the stock directory again before publication.

A miss invokes the complete scanner. On rollback, close or unlock discard
the evidence. Never extend it over an unlock, reuse it in recovery or use
a stamp as proof without the locks. This is independent of the read-only
256-frame synchronous scope. Preserve ordinary reset, recovery, capacity
and uncertain-outcome rules. Longer term, any persistent skip of MAX must
prove invalidation against stock-only changes in every revision table.

### Projecting DD revision columns

**Current step.** Keep the three MAX queries and writer floor checks on the
same ordered traversal. Stock can change a version without changing the
floor, and checkpoints can remove the only WAL evidence. Persisting a
maximum keyed by a header, timestamp or inode would allow stale results.
Cache only the small serial layout during one scan. Reuse requires an
identical payload length and exact record header. Validate all current text
and integers, including deleted and revision fields. Ordinary local rows
decode on borrowed bytes. Overflow always uses the full checked reader.

Hold the database read mark and shared checkpoint guard for nonzero
marks. One 4096-byte owned branch survives its children's visits. A nested
branch replaces it and forces a parent reload. The next addresses come
from the branch itself. Group up to 16 successive child numbers within
one 256-page read-only mapping, respecting physical extent and live page
numbers. Search the verified WAL directory for **every** address before
copying. Stop the run before a gap, a shadowed page or an invalid pointer.
A staged edit disables the mapping path. Checked pager reads supply roots,
overlays and overflow. Mapping or copy refusal falls back to pager reads
for this page and the rest of the scan. Release the token before unlocking
and fail on unmap error. Truncation outside SQLite locking or media faults
can still signal SIGBUS.

For identical validated record layouts, contiguous ASCII key fields can be
checked in eight-byte words. On any high bit validate each field separately,
including UTF-8 boundaries. Always check current encoding text, deletion flag
and version. In memory_meta only the revision affects the maximum and the
other integer's type is fixed by its serial code. The only saved evidence
belongs to this scan. No cross-write high-water mark can be inferred from
the floor, WAL salts or file attributes.

For repeated statements the owner keeps a 3996-byte copy of the verified
sqlite_schema leaf. Always fetch current page one and check geometry,
catalog kind and root capacity. Compare every byte from offset 100 before
bypassing canonical schema construction. No result, maximum, data page or
reader mark is reused by this optimization.

**Next.** Measure an optional stock-maintained covering index for each MAX
only after the pager can prove, update and recover all affected indexes in
one transaction. Keep legacy schemas fully readable. Require equivalence on
external updates and deletes, checkpoint, reset and interrupted commits
before changing schema admission. Until then every maximum scans the
current snapshot. Preserve the independent bounds on write sets and WALs.

### A single private writer view

**Current step.** Share one window across all KV operations under WRITE
and the checkpoint guard. Keep the pinned page count separate from the
provisional dense extent. Look up staged bytes first, then the immutable
WAL and clean base. Re-seek paths after each edit. Overwrite an existing
dirty slot only on a later operation, preserving allocation order and
rejecting aliasing within one repair. Reserve one slot for the generation
header. Stage the floor once. The same path serves cache and single KV
changes. Publishing individual statements would expose intermediate
floors and repeated-key values.

After rowid redistribution, compare every affected child's page number
and upper bound against the same parent in the transaction view. If the
vectors match, preserve the parent bytes. Re-encoding stock cell offsets
alone consumed 20 extra frames on the populated dispersed workload.
Repair any changed divider, link or child count through the usual path.

Read the original freelist from pinned pages, track loans and returns,
reuse retired pages first and clear any superseded staged bytes left on
free pages. Reserve 24 bytes immediately ahead of each private page.
Grow the frame array on demand and keep only indices across growth.
After sealing trunk metadata, append the generation header last.
Validate uniqueness, dense growth and header extent with the same
validator as compact images. Write the salts, commit word and rolling
checksums directly into the reserved bytes. Only the final frame carries
a commit size. Discard private staging on any refusal. If publication
loses its outcome, retire the owner and reconcile through recovery.

The [group gate](SPEC.md#grouped-kv-writes-on-bounded-windows) exercises
64 distinct KV pages including the floor and page one. That permits
262144 bytes of images and 1536 bytes of WAL headers in one logical
buffer. The page directory uses up to 512 logical bytes and per-operation
stamps share the cache writer’s 320-byte array. No second change set or full suffix copy at seal.
Allocator slack, temporary tree repairs, clean cache, parameter storage,
freelist and WAL mapping are separate. Measure process high-water memory
as well as these logical bounds. The cache budget of 160 frames covers a 512 KiB response plus record, tree, allocation and commit pages.

**Next.** Keep recovery lookback and dirty budget coupled. The last
possible slot must be page one even after interruption. Preserve bounded
validation before any future increase. Add transaction-local overflow
ownership and Memory command savepoints with the same publication rules.
Groups beyond the memory envelope need bounded backing storage and
checked recovery, never intermediate commits.
