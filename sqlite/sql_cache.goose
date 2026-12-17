// Cache statements share the DD connection, writer locks and WAL publisher.
// The consumer decides expiry after decoding a row. SQL SELECT must return
// even an expired row with its original NULL or integer expiry.
namespace ddsql;
import sqlite.sql_owner;
import sqlite.sql_control;
import sqlite.sql_write;
import sqlite.sql_checkpoint;
import sqlite.cache;
import sqlite.live_write;
import sqlite.window_edit;

fn cache_write(p: Plan) -> bool {
    return p == Plan.CachePut || p == Plan.CacheDelete || p == Plan.CacheExpire;
}

fn cache_key(c: const Connection&) -> sqlite::CacheKey {
    return sqlite::CacheKey { ns: c.params[0].text[..c.params[0].length],
        key: c.params[1].text[..c.params[1].length] };
}

fn cache_columns(out: Projection&, row: const sqlite::Row&) -> i64 {
    out.used = 0;
    out.offset = 0;
    out.count = 0;
    for col in 2..7 { if !project(out,row,col,sqlite::MAX_CACHE_RECORD) { return -1; } }
    return 1;
}

fn cache_mutation(c: Connection&) -> i64 {
    if c.active || !c.writable || c.target != sqlite::Target.Cache
        || c.params[0].tag != 3 || c.params[1].tag != 3 { return -1; }
    let key = cache_key(c);
    var value = sqlite::CacheValue {};
    var body: u8[>..] = [];
    var action = sqlite::CacheAction.Delete;
    var cutoff: i64 = 0;
    if c.plan == Plan.CachePut {
        action = sqlite::CacheAction.Put;
        if c.params[2].tag != 1 || c.params[3].tag != 3 || c.params[4].tag != 4
            || c.params[5].tag != 3 || c.params[7].tag != 1 { return -1; }
        let expiry = c.params[6].tag;
        if expiry != 0 && (expiry != 1 || c.params[6].number <= 0) { return -1; }
        let start = results[c.projection].base;
        let size = results[c.projection].used;
        let n = c.params[4].length;
        if n > c.blob.len && size != n { return -1; }
        // Writer acquisition can compact the shared statement arena.
        if n > c.blob.len { body.append(result_bytes[start..start+size]); }
        value = sqlite::CacheValue { status: c.params[2].number,
            headers: c.params[3].text[..c.params[3].length],
            body: if n > c.blob.len { body[..] } else { c.blob[..n] },
            vary: c.params[5].text[..c.params[5].length],
            expires: if expiry == 0 { 0 } else { c.params[6].number },
            updated: c.params[7].number };
    } else if c.plan == Plan.CacheExpire {
        if c.params[2].tag != 1 { return -1; }
        cutoff = c.params[2].number;
        action = sqlite::CacheAction.Expire;
    } else if c.plan != Plan.CacheDelete { return -1; }

    let lock = lock_writer(c);
    if lock != 0 { return lock; }
    if pager_linux::large_snapshot(c.reader) { return window_cache(c,key,value,action,cutoff); }
    var image: u8[>..] = [];
    let rc = locked_image(c,image);
    if rc != 0 { return rc; }
    let db,err = sqlite::parse_header(image[..],true);
    var tx = sqlite::ChangeSet { db: db, .. };
    var status = sqlite::Outcome.Rejected;
    var changes: i64 = 0;
    if err.len == 0 && sqlite::catalog_prefix(db,c.target) && names_match(c) {
        changes = sqlite::stage_cache(tx,key,value,action,cutoff);
        if changes == sqlite::CACHE_NEEDS_WINDOW {
            return window_cache(c,key,value,action,cutoff);
        }
        if changes == 0 { status = sqlite::Outcome.Committed; }
        if changes == 1 {
            var hook = Recovery {};
            status = pager_linux::append_locked(c.reader,c.dir,tx,hook);
        }
    }
    let result = finish_implicit(c,status);
    if result == 0 { c.changes = changes; }
    return result;
}

fn window_cache(c: Connection&, key: sqlite::CacheKey, value: sqlite::CacheValue,
                action: sqlite::CacheAction, cutoff: i64) -> i64 {
    var w = pager_linux::Window { db: c.reader.db, wal: c.reader.log, .. };
    var record: u8[>..] = [];
    var outcome = sqlite::Outcome.Rejected;
    var changed = 0;
    if names_match(c) && sqlite::valid_utf8(key.ns) && sqlite::valid_utf8(key.key)
        && pager_linux::pinned_window(w,c.reader,c.target)
        && (action != sqlite::CacheAction.Put || sqlite::cache_record(record,key,value,action)) {
        changed = pager_linux::mutate_window(w,bound_key(c,true),record[..],
            action == sqlite::CacheAction.Expire,cutoff);
        if changed == 0 { outcome = sqlite::Outcome.Committed; }
        if changed == 1 {
            var monitor = Recovery {};
            outcome = pager_linux::publish_window(w,c.reader,c.dir,monitor);
        }
    }
    let done = finish_implicit(c,outcome);
    if done == 0 { c.changes = changed; }
    return done;
}
