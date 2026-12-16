# goose-sqlite

A pure-Goose **read-only SQLite image reader**. Give it a complete, offline SQLite 3 database image and scan the schema or the physical records of a rowid table. The library uses the Goose standard library and has no SQLite binding. The CLI compiles through WebAssembly to a standalone Linux executable.

This is the first storage milestone. There is no SQL executor, writer, locking or recovery. Use disposable fixtures or consistent offline snapshots only. Never point it at a live database or rely on it for production data.

## Try it

On Linux x86-64, use Bash, curl, tar, sha256sum and a recent glibc (tested on Debian 13). The script fetches and verifies the pinned releases of [goosew v2026.6-2](https://github.com/mewhhaha/goose-to-wasm/releases/tag/v2026.6-2) and [wtime-aot v0.14.0](https://github.com/mewhhaha/wtime/releases/tag/v0.14.0). Set `GOOSEW` and `WTIME_AOT` to local executables to skip downloads. Stock `sqlite3` and Python 3 are for fixture generation and verification.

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

The check prints `ok`, the KV scan yields 4,001 records, and the embedded example prints `4001`. The CLI accepts the image on stdin and writes one JSON object per line. The state floor record is

```json
{"rowid":1,"values":[null,4001]}
```

The separate rowid is the signed table key. SQLite stores a NULL placeholder for its `INTEGER PRIMARY KEY` alias. Schema records use the SQLite column order `type, name, tbl_name, rootpage, sql`. Table names must match the schema spelling exactly. Blobs use uppercase hex, for example `{"blob":"00FF"}`. Use a JSON reader that preserves 64-bit integers. Check exit status before accepting any output, since a scan can encounter an error after emitting earlier records.

## Embed in Goose

Put [sqlite.goose](sqlite.goose) and [sqlite/record.goose](sqlite/record.goose) under the entry file's directory. [example.goose](example.goose) is a complete consumer compiled and exercised by the test suite.

1. `import sqlite;` and call `let db, err = sqlite::open(image);` with a `const u8[:]`. Keep that image alive and immutable throughout the scan. Empty error strings mean success.
2. Initialize `var cursor = sqlite::Cursor { db: db, .. };` and `var row = sqlite::Row {};`. Start or reset the cursor with `sqlite::schema(cursor)` or `sqlite::table(cursor, name)`. Check the returned error.
3. Call `let found, why = sqlite::next(cursor, row);` until `found` is false. A nonempty `why` signals failure. Stop on errors.
4. Read `row.rowid` and inspect each `v.kind` in `row.values`. Use `v.integer`, `v.real` or `sqlite::bytes(row, v)` for text and blobs. Copy any bytes needed after advancing the cursor. The reader reuses the current row and tracks visited pages per scan.

## Compatibility boundary

- SQLite schema format 4, UTF-8, rollback-journal header versions 1/1, valid in-header page count and matching change counters. Page sizes 512 through 65,536, including the 1 sentinel. Page one includes the database header.
- Table interior and leaf b-trees, signed 1–9 byte rowid varints, overflow chains and record serial types for NULL, all integer widths, finite binary64, valid UTF-8 text and blobs. Records appear in rowid order. Schema scans list indexes, views and triggers too.
- Values reflect storage. There is no affinity conversion, SQL expression evaluation, expansion of omitted trailing defaults, or automatic substitution of rowid aliases. Index trees, `WITHOUT ROWID` tables, virtual tables and views cannot be scanned as ordinary tables.
- Current limits are 128 MiB per image, 16 MiB per payload, 32 tree levels and 32,767 values per record. These are implementation limits. The reader checks bounds, page reuse and record structure. It does not validate every SQLite invariant or inspect sidecar files. A hot rollback journal cannot be detected from the supplied image alone.

## Verification and next steps

`tests/test.py` creates fresh images through the stock SQLite shell (tested with 3.46.1), requires `PRAGMA integrity_check` to return `ok`, then compares schema and row data with the compiled Goose CLI. The tests include all eight page sizes, all supported serial types, 64-bit endpoints, a schema that spans pages, a 150-column record, overflow boundaries, a synthetic DD shard and deliberate corruption. Run `./build.sh --debug && python3 tests/test.py` for Goose's additional runtime checks.

The design follows the [SQLite file format](https://sqlite.org/fileformat2.html) and takes inspiration from [Turso](https://github.com/tursodatabase/turso)'s independent implementation. Future work has separate acceptance criteria.

1. **Interoperable writes.** Start with new disposable files for a fixed rowid-table schema. Encode records, pack and split pages, allocate overflow chains and maintain the schema, header counters and freelist. Require stock SQLite to reopen each file, return `ok` from `PRAGMA integrity_check`, and match ordered rows including `typeof` and blob bytes. Modify a scratch copy with SQLite and rescan in Goose. Keep indexed schemas outside the writable subset until index updates are atomic.
2. **Durability and concurrency.** Add a pager and locking compatible with stock readers and writers, rollback-journal sync and hot-journal recovery. Then cover WAL frame salts, checksums, commit boundaries, reader snapshots, shared lock coordination and checkpoints. Inject interruptions around writes, syncs and checkpoints. Require coherent pre- or post-commit state and a clean SQLite integrity check after restart.
3. **DD behavior.** Differentially test a scratch implementation against [DD storage](https://github.com/mewhhaha/dd/blob/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src/dd_storage.goose). Cover 32-shard routing, persisted version floors, monotonic conditional KV writes, tombstones, transactional memory conflicts, idempotent command replay and ordered outbox effects. Include restart, contention and rollback tests before considering integration.
