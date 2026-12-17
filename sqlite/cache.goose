// DD response cache. The caller supplies a wall clock in milliseconds, and
// runs expiry cleanup in a new transaction after the unpinned read.
namespace sqlite;
import sqlite.leaf;

struct CacheKey {
    ns: const u8[:],
    key: const u8[:],
}

struct CacheValue {
    status: i64 = 0,
    headers: const u8[:] = "",
    body: const u8[:] = "",
    vary: const u8[:] = "",
    expires: i64 = 0,
    updated: i64 = 0,
}

enum CacheAction { Put, Delete, Expire }
enum CacheHit { Live, Expired, Missing, Invalid }

fn cache_lookup(db: Database, k: CacheKey, now: i64, matched: Row&, raw: bool = false) -> CacheHit {
    if matched.payload.len != 0 || matched.values.len != 0 { return CacheHit.Invalid; }
    if !cache_layout(db) { return CacheHit.Invalid; }
    var row = Row {};
    var cur = Cursor { db: db, .. };
    if start(cur, 2).len != 0 { return CacheHit.Invalid; }
    loop {
        let more, issue = next(cur, row);
        if issue.len != 0 { return CacheHit.Invalid; }
        if !more { return CacheHit.Missing; }
        let v = row.values[..];
        if !valid_record(2, v, 0, false) { return CacheHit.Invalid; }
        if bytes(row, v[0]) == k.ns && bytes(row, v[1]) == k.key {
            if !raw && v[6].kind == Kind.Integer && v[6].integer <= now { return CacheHit.Expired; }
            matched.rowid = row.rowid;
            matched.payload.append(row.payload[..]);
            matched.values.append(row.values[..]);
            return CacheHit.Live;
        }
    }
}

fn cache_record(record: u8[>..]&, k: CacheKey, value: CacheValue, action: CacheAction) -> bool {
    record.push(0);
    write_varint(record, 13 + 2*k.ns.len);
    write_varint(record, 13 + 2*k.key.len);
    if action == CacheAction.Put {
        if value.body.len > MAX_CACHE_BODY || !valid_utf8(value.headers) || !valid_utf8(value.vary)
            || value.updated < 0 || value.status < 0 { return false; }
        record.push(positive_type(value.status));
        write_varint(record, 13 + 2*value.headers.len);
        write_varint(record, 12 + 2*value.body.len);
        write_varint(record, 13 + 2*value.vary.len);
        record.push(if value.expires > 0 { positive_type(value.expires) } else { 0 });
        record.push(positive_type(value.updated));
    }
    record[0] = record.len as u8;
    record.append(k.ns);
    record.append(k.key);
    if action == CacheAction.Put {
        positive_body(record, value.status);
        record.append(value.headers);
        record.append(value.body);
        record.append(value.vary);
        if value.expires > 0 { positive_body(record, value.expires); }
        positive_body(record, value.updated);
    }
    return true;
}

// A large cell can cross the compact extent before the file reaches 128
// pages. Retry only an allocation failure, never an invalid record or tree.
const CACHE_NEEDS_WINDOW: i64 = -2;

// Return 1 for a staged mutation, 0 for no change, or a negative status.
fn stage_cache(tx: ChangeSet&, k: CacheKey, value: CacheValue, action: CacheAction, now: i64) -> i64 {
    if tx.ready || tx.numbers.len != 0 || !valid_utf8(k.ns) || !valid_utf8(k.key) { return -1; }
    var record: u8[>..] = [];
    if !cache_record(record,k,value,action) { return -1; }
    if action == CacheAction.Put {
        if !cache_layout(tx.db) { return -1; }
    } else {
        // Recheck under RESERVED. Never remove a live replacement that arrived
        // between the original read and the acquisition of the write lock.
        var row = Row {};
        let hit = cache_lookup(tx.db, k, now, row);
        if hit == CacheHit.Invalid { return -1; }
        if hit == CacheHit.Missing || (action == CacheAction.Expire && hit != CacheHit.Expired) {
            return 0;
        }
    }
    var edits = Revisions {};
    let mode = if action == CacheAction.Put { Action.Upsert } else { Action.Remove };
    if !append_change(edits,record[..],mode,MAX_CACHE_RECORD) { return -1; }
    let issue = stage_rows(tx,2,edits,0,true);
    if action == CacheAction.Put && (issue == "overflow page limit"
        || issue == "KV page limit" || issue == "index page limit") { return CACHE_NEEDS_WINDOW; }
    if issue.len != 0 { return -1; }
    bump_generation(tx);
    if !cache_layout(local_view(tx)) { return -1; }
    tx.ready = true;
    return 1;
}
