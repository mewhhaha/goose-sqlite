// The DD executor loans a connection to one batch until COMMIT or ROLLBACK.
// Keep only owned bytes and offsets across calls. Construct borrowed Mutation
// views at commit, while the pinned generation and both locks are still held.
namespace ddsql;
import std;
import binary;
import linux.lock;
import sqlite.live_write;
import sqlite.read_prefix;
import sqlite.window_edit;
import sqlite.deployment;
import sqlite.catalog;
import sqlite.sql_control;
import sqlite.sql_owner;
import sqlite.sql_memory;
import sqlite.sql_checkpoint;

struct Item {
    start: i64 = 0,
    ends: i64[5] = [0;5],
    deleted: bool = false,
}

struct Pending {
    owner: i64 = 0,
    raw: RawMemory = RawMemory {},
    window: bool = false,
    at_limit: bool = false,
    control: bool = false,
    reactivate: bool = false,
    scratch: i64 = 0,
    history_end: i64 = 0,
    initial: i64 = 0,
    floor: i64 = 0,
    hint: i64 = 0,
    count: i64 = 0,
    positions: i64[256] = [0;256],
    items: Item[256] = [Item {};256],
    size: i64 = 0,
    used: i64 = 0,
    data: u8[65536] = [0;65536],
}

var writes: Pending[>..] = [];

// First transaction, activation or migration only. Store an index across
// vector growth, never a borrowed address. Each DB owns its arena until
// close, including while a failed transaction is awaiting rollback.
fn ensure_pending(c: Connection&) -> bool {
    if c.db <= 0 { return false; }
    if c.write_slot >= 0 { return writes[c.write_slot].owner == c.db; }
    for i in LIMIT {
        if i == writes.len { writes.push(Pending {}); }
        if writes[i].owner != 0 { continue; }
        writes[i].owner = c.db;
        c.write_slot = i;
        return true;
    }
    return false;
}

fn release_pending(c: Connection&) {
    if c.write_slot < 0 { return; }
    let slot = c.write_slot;
    assert(writes[slot].owner == c.db);
    discard(writes[slot]);
    writes[slot].owner = 0;
    c.write_slot = -1;
}

// One optional, bounded transaction-scoped verification per serialized
// executor, retaining WAL metadata and a 4 KiB copy of verified page 1
// while this writer holds its lock/pin. Opening a second writer or
// releasing/failing validation calls forget_writer and clears the state so
// the next transaction rescans its entire WAL, schema, and floor from disk.
var writer_id: i64 = 0;
var writer_zero: bool = false;
var writer_has_page1: bool = false;
var writer_has_page2: bool = false;
var writer_has_roots: bool = false;
var writer_page1: u8[4096] = [0;4096];
var writer_page2: u8[4096] = [0;4096];
var writer_page3: u8[4096] = [0;4096];
var writer_page4: u8[4096] = [0;4096];
var writer_zero_size: i64 = 0;
var writer_zero_header: u8[48] = [0;48];
var writer_pin = pager_linux::PinProof {};
var writer_region: u8[>..] = [];
var writer_latest: i64[>..] = [];

fn forget_writer(id: i64) {
    if writer_id != id { return; }
    writer_id = 0;
    writer_zero = false;
    writer_has_page1 = false;
    writer_has_page2 = false;
    writer_has_roots = false;
    writer_zero_size = 0;
    writer_pin.slot = 0;
    writer_region.clear();
    writer_latest.clear();
}

fn remember_writer_zero(c: const Connection&, w: const pager_linux::Window&) {
    forget_writer(writer_id);
    if w.mx != 0 || c.reader.slot != 0 || w.size%4096 != 0 { return; }
    writer_zero_header[..].move_from(c.reader.header[..]);
    writer_zero_size = w.size;
    writer_zero = true;
    writer_id = c.db;
}

fn remember_writer(c: const Connection&, w: pager_linux::Window&, before: const u8[:]) {
    forget_writer(writer_id);
    if !pager_linux::remember_pin(writer_pin,w,c.reader,before,sqlite::LIVE_FRAMES) { return; }
    writer_region.append(w.region[..]);
    writer_latest.append(w.latest[..]);
    let p1 = pager_linux::fetch(w,1);
    if p1.len == 4096 {
        writer_page1[..].move_from(p1);
        writer_has_page1 = true;
    }
    let p2 = pager_linux::fetch(w,2);
    if p2.len == 4096 {
        writer_page2[..].move_from(p2);
        writer_has_page2 = true;
    }
    writer_id = c.db;
}

// Consume at most once under uninterrupted exclusive WRITE, shared CKPT,
// and matching reader-slot/pin verification; invalidate via forget_writer on
// any miss, unlock, rollback, or subsequent BUSY retry. When writer_has_page1
// is set under the same pin, seed the verified 4 KiB page 1 (and page 2) copies
// and mark floor_verified so commit skips redundant page-1/2 reads;
// otherwise reread schema and floor before reading rows and live directory.
fn commit_window(c: Connection&, w: pager_linux::Window&, use_writer_region: bool&,
                 floor_verified: bool&, known_db_sz: i64 = -1,
                 known_wal_raw: const u8[:] = "") -> bool {
    use_writer_region = false;
    floor_verified = false;
    if c.active && c.db > 0 && writer_id == c.db {
        if writer_zero {
            let size = writer_zero_size;
            let same = c.reader.slot == 0 && c.reader.header[..] == writer_zero_header[..]
                && pager_linux::confirm_slot(c.reader,true);
            if same {
                w.size = size;
                w.pages = size/4096;
                w.mx = 0;
                if writer_has_page1 {
                    pager_linux::seed_page(w,1,writer_page1[..]);
                    if writer_has_page2 { pager_linux::seed_page(w,2,writer_page2[..]); }
                    if writer_has_roots {
                        pager_linux::seed_page(w,3,writer_page3[..]);
                        pager_linux::seed_page(w,4,writer_page4[..]);
                    }
                    w.target = sqlite::Target.Shard;
                    floor_verified = true;
                    forget_writer(c.db);
                    return true;
                }
                forget_writer(c.db);
                pager_linux::zero_buffer(w.region,sqlite::DIRECTORY_START);
                var end = sqlite::WalBoundary {};
                sqlite::recovered_header(w.region[..],w.head[..],end,0,0);
                return pager_linux::verify_catalog(w,sqlite::Target.Shard,c.catalog,word_reader);
            }
            forget_writer(c.db);
            return pager_linux::checked_window_fast(w,c.reader,sqlite::Target.Shard,c.catalog,word_reader);
        }
        // Keep the verified logical extent separate from the physical
        // base until checkpoint. Never infer missing pages from file size.
        let pages: i64 = binary::u32le(writer_pin.header[..],20);
        let pin_ok = if known_db_sz >= 0 && known_wal_raw.len == 144 {
            pager_linux::same_pin_stat(writer_pin,c.reader,sqlite::LIVE_FRAMES,known_db_sz,known_wal_raw)
        } else {
            pager_linux::same_pin(writer_pin,c.reader,sqlite::LIVE_FRAMES)
        };
        if pin_ok
            && pager_linux::covers_extent(writer_pin.base,pages,writer_latest[..]) {
            w.size = writer_pin.base;
            w.pages = pages;
            w.mx = binary::u32le(writer_pin.header[..],16);
            w.a = binary::u32le(writer_pin.header[..],24);
            w.b = binary::u32le(writer_pin.header[..],28);
            w.head[..].move_from(writer_pin.wal[..]);
            w.latest.append(writer_latest[..]);
            use_writer_region = true;
            if writer_has_page1 {
                pager_linux::seed_page(w,1,writer_page1[..]);
                if writer_has_page2 { pager_linux::seed_page(w,2,writer_page2[..]); }
                w.target = sqlite::Target.Shard;
                floor_verified = true;
                return true;
            }
            return pager_linux::verify_catalog(w,sqlite::Target.Shard,c.catalog,word_reader);
        }
        forget_writer(c.db);
    }
    return pager_linux::checked_window_fast(w,c.reader,sqlite::Target.Shard,c.catalog,word_reader);
}

fn discard(tx: Pending&) {
    release_memory(tx.raw);
    for i in tx.used { tx.data[i] = 0; }
    for i in tx.scratch { tx.data[tx.data.len-1-i] = 0; }
    tx.scratch = 0;
    tx.control = false;
    tx.window = false;
    tx.at_limit = false;
    tx.reactivate = false;
    tx.history_end = 0;
    tx.size = 0;
    tx.used = 0;
    tx.count = 0;
}

fn release_writer(c: Connection&) -> bool {
    forget_writer(c.db);
    // A failed unlock leaves the descriptor unfit for reuse. Keep separate
    // single-byte unlocks so trace checks on WAL_WRITE (120, len 1) hold.
    let ckpt = linux::unlock(c.reader.shm,pager_linux::WAL_CKPT,1);
    let write = linux::unlock(c.reader.shm,pager_linux::WAL_WRITE,1);
    let released = pager_linux::release_pin(c.reader);
    if ckpt != 0 || write != 0 || !released { close(c.db); return false; }
    c.active = false;
    c.failed = false;
    return true;
}

fn acquire(c: Connection&) -> i64 {
    let write = linux::lock_exclusive(c.reader.shm,pager_linux::WAL_WRITE,1);
    if write != 0 { return if linux::lock_busy(write) { -2 } else { -1 }; }
    let ckpt = linux::lock_shared(c.reader.shm,pager_linux::WAL_CKPT,1);
    if ckpt != 0 {
        if linux::unlock(c.reader.shm,pager_linux::WAL_WRITE,1) != 0 { close(c.db); return -1; }
        return if linux::lock_busy(ckpt) { -2 } else { -1 };
    }
    if pager_linux::index_header(c.reader.region,c.reader.header[..],-1,true) {
        let pin = pager_linux::pin_slot(c.reader,true,false,c.reader.may_backfill,true);
        if pin == pager_linux::Pin.Pinned {
            c.reader.pinned = true;
            c.active = true;
            return 0;
        }
        if !release_writer(c) { return -1; }
        return if pin == pager_linux::Pin.Busy { -2 } else { -1 };
    }
    let _ = release_writer(c);
    return -1;
}

fn lock_writer(c: Connection&) -> i64 {
    var wait = pager_linux::BusyWait {};
    loop {
        let rc = acquire(c);
        if rc == 0 {
            if c.reader.slot != 0 || binary::u32le(c.reader.header[..],16) == 0 { return 0; }
            let _ = release_writer(c);
            return -1;
        }
        if rc != -2 { return rc; }
        if !pager_linux::busy_delay(wait) { return -2; }
    }
}

fn writer_image(c: Connection&, image: u8[>..]&) -> i64 {
    let rc = lock_writer(c);
    if rc != 0 { return rc; }
    return locked_image(c,image);
}

fn locked_image(c: Connection&, image: u8[>..]&) -> i64 {
    let mx: i64 = binary::u32le(c.reader.header[..],16);
    let valid = if mx == 0 { c.reader.slot == 0 && pager_linux::empty_extent(c.reader) }
        else { c.reader.slot > 0 && pager_linux::append_extent(c.reader,mx) > 0 };
    if valid && !pager_linux::large_snapshot(c.reader) && pager_linux::copy_compact(c.reader,image,true) == pager_linux::Snapshot.Ready { return 0; }
    let _ = release_writer(c);
    return -1;
}

fn begin(c: Connection&, tx: Pending&, catalog: bool = false) -> i64 {
    forget_writer(c.db);
    let rc = lock_writer(c);
    if rc != 0 { return rc; }
    discard(tx);
    if !catalog && pager_linux::large_snapshot(c.reader) {
        let mx: i64 = if c.reader.slot == 0 { 0 } else { binary::u32le(c.reader.header[..],16) };
        if mx == 0 && c.target == sqlite::Target.None && c.catalog.kind == sqlite::Target.Shard {
            var info = linux::FileStat {};
            if linux::stat(c.reader.db,info) == 0 && info.size >= 16384
                && info.size <= pager_linux::WINDOW_LIMIT*4096 && info.size%4096 == 0 {
                let pages = info.size/4096;
                let hdr_pages: i64 = binary::u32le(c.reader.header[..],20);
                if hdr_pages == 0 || hdr_pages == pages {
                    let fl = pager_linux::read_floor_direct(c.reader,c.catalog,word_reader,pages,16384);
                    if fl >= 0 {
                        tx.window = true;
                        tx.initial = fl;
                        tx.floor = fl;
                        forget_writer(writer_id);
                        writer_zero_header[..].move_from(c.reader.header[..]);
                        writer_zero_size = info.size;
                        writer_zero = true;
                        writer_page1[..].move_from(pager_linux::batch_buf[..4096]);
                        writer_has_page1 = true;
                        writer_page2[..].move_from(pager_linux::batch_buf[4096..8192]);
                        writer_has_page2 = true;
                        writer_page3[..].move_from(pager_linux::batch_buf[8192..12288]);
                        writer_page4[..].move_from(pager_linux::batch_buf[12288..16384]);
                        writer_has_roots = true;
                        writer_id = c.db;
                        return 0;
                    }
                }
            }
        }
        var w = pager_linux::Window { db: c.reader.db, wal: c.reader.log, allow_batch_cache: c.target == sqlite::Target.None, .. };
        var before: u8[56] = [0;56];
        let candidate = mx > 0 && pager_linux::wal_stamp(c.reader,before[..],sqlite::LIVE_FRAMES);
        if pager_linux::checked_window_fast(w,c.reader,sqlite::Target.Shard,c.catalog,word_reader) {
            tx.window = true;
            tx.initial = pager_linux::window_floor(w);
            tx.floor = tx.initial;
            if tx.floor >= 0 {
                if mx == 0 { remember_writer_zero(c,w); }
                else if candidate { remember_writer(c,w,before[..]); }
                return 0;
            }
        }
        let _ = release_writer(c);
        return -1;
    }
    var image: u8[>..] = [];
    let status = locked_image(c,image);
    if status != 0 { return status; }
    let db, err = sqlite::parse_header(image[..],true,catalog);
    if catalog && err.len == 0 && sqlite::catalog_prefix(db,c.target) {
        tx.control = true;
        tx.initial = db.pages;
        return 0;
    }
    if !catalog && err.len == 0 && sqlite::control_layout(db) { tx.control = true; return 0; }
    if !catalog && err.len == 0 && sqlite::shard_layout(db) {
        tx.at_limit = db.pages == sqlite::MAX_PAGER_PAGES;
        tx.initial = sqlite::persisted_floor(db);
        tx.floor = tx.initial;
        if tx.floor >= 0 { return 0; }
    }
    let _ = release_writer(c);
    return -1;
}

// Re-read under WRITE. Another opener may have completed the same DDL
// while we dropped the original read mark. A full catalog is idempotent.
fn migrate(c: Connection&) -> i64 {
    if !ensure_pending(c) { return -1; }
    let rc = begin(c,writes[c.write_slot],true);
    if rc != 0 { return rc; }
    var status = sqlite::Outcome.Committed;
    if writes[c.write_slot].initial < sqlite::root_count(c.target) {
        var hook = Recovery {};
        let op = sqlite::Catalog { target: c.target };
        status = pager_linux::append_locked(c.reader,c.dir,op,hook);
    }
    discard(writes[c.write_slot]);
    return finish_implicit(c,status);
}

// Autocommit may retry only before the first persistent write. Retire a
// connection if the pager cannot establish the commit outcome.
fn finish_implicit(c: Connection&, status: sqlite::Outcome) -> i64 {
    if status != sqlite::Outcome.Committed && status != sqlite::Outcome.Busy && status != sqlite::Outcome.Rejected {
        close(c.db);
        return -1;
    }
    if !release_writer(c) { return -1; }
    if status == sqlite::Outcome.Busy { return -2; }
    return if status == sqlite::Outcome.Committed { 0 } else { -1 };
}

fn reserve(c: Connection&, tx: Pending&) -> i64 {
    let count = c.params[1].number;
    let hint = c.params[0].number;
    if tx.count != 0 || c.params[0].tag != 1 || c.params[1].tag != 1
        || hint < 0 || count < 1 || count > 256 { return -1; }
    let base = max(tx.initial,hint);
    if base > 9223372036854775807-count { return -1; }
    tx.count = count;
    tx.hint = hint;
    tx.floor = base + count;
    c.changes = 1;
    return 0;
}

fn put(c: Connection&, tx: Pending&) -> i64 {
    if tx.count == 0 || c.params[5].tag != 1 || c.params[6].tag != 1 { return -1; }
    let deleted = c.params[5].number;
    let remaining = c.params[6].number;
    if remaining < 0 || remaining >= tx.count || deleted < 0 || deleted > 1 { return -1; }
    let position = tx.count-remaining;
    if tx.size > 0 && position <= tx.positions[tx.size-1] {
        // DD checks exactly one changed row. A repeated revision for the
        // same key is a conditional UPSERT miss. Reject other bad ordering.
        let last = tx.items[tx.size-1];
        var start = last.start;
        for i in 3 {
            let n = c.params[i].length;
            if c.params[i].tag != 3 || tx.data[start..last.ends[i]] != c.params[i].text[..n] { return -1; }
            start = last.ends[i];
        }
        c.changes = 0;
        c.failed = true;
        return 0;
    }
    var item = Item { start: tx.used, deleted: deleted == 1, .. };
    for i in 5 {
        if c.params[i].tag == 0 { return -3; }
        let tag = if i == 3 { 4 } else { 3 };
        let n = c.params[i].length;
        if c.params[i].tag != tag || n < 0 || n > tx.data.len-tx.used { return -1; }
        if i == 3 { tx.data[tx.used..tx.used+n].move_from(c.blob[..n]); }
        else { tx.data[tx.used..tx.used+n].move_from(c.params[i].text[..n]); }
        tx.used += n;
        item.ends[i] = tx.used;
    }
    tx.items[tx.size] = item;
    tx.positions[tx.size] = position;
    tx.size += 1;
    c.changes = 1;
    return 0;
}

var commit_rec_buf: u8[>..] = [];
var commit_floor_buf: u8[>..] = [];

fn publish_kv_window<S>(c: Connection&, pending: const Pending&, ops: const sqlite::Mutation[:], hook: S&) -> sqlite::Outcome {
    var w = pager_linux::Window { db: c.reader.db, wal: c.reader.log, .. };
    w.budget = sqlite::WINDOW_DIRTY;
    if ops.len == 0 || ops.len != pending.size || pending.positions[ops.len-1] != pending.count {
        return sqlite::Outcome.Rejected;
    }
    for op in ops {
        if sqlite::validate_mutation(op).len != 0 { return sqlite::Outcome.Rejected; }
    }
    var db_sz: i64 = -1;
    var wal_sz: i64 = -1;
    var shm_sz: i64 = -1;
    var use_writer_region = false;
    var floor_verified = false;
    // commit_window consumes any same-pin verified page-1/floor cache at most
    // once; any miss or unlock falls back to rereading schema and window_floor.
    if !names_match_stat(c,db_sz,wal_sz,shm_sz)
        || !commit_window(c,w,use_writer_region,floor_verified,db_sz,name_wal_raw[..])
        || (!floor_verified && pager_linux::window_floor(w) != pending.initial) {
        forget_writer(c.db);
        return sqlite::Outcome.Rejected;
    }
    let page1 = pager_linux::fetch(w,1);
    if page1.len != 4096 { forget_writer(c.db); return sqlite::Outcome.Rejected; }
    let change = binary::u32be(page1,24);
    let proven = c.floor_proven && c.reader.header[..] == c.proven_header[..]
        && w.size == c.proven_db_size && w.pages == c.proven_pages
        && pending.initial == c.proven_floor && change == c.proven_page1_change;
    if !proven {
        c.floor_proven = false;
        // Preserve the floor invariant even after an external stock commit.
        // These explicit scans have bounded memory but linear read cost.
        for table in [3,5,7] {
            let col = if table == 3 { 6 } else if table == 5 { 7 } else { 3 };
            let highest = pager_linux::window_max(w,table,col);
            if highest < 0 || highest > pending.floor-pending.count { forget_writer(c.db); return sqlite::Outcome.Rejected; }
        }
    }
    commit_floor_buf.clear();
    commit_floor_buf.push(3);
    commit_floor_buf.push(0);
    commit_floor_buf.push(sqlite::positive_type(pending.floor));
    sqlite::positive_body(commit_floor_buf,pending.floor);
    var fprefix: u8[2] = [commit_floor_buf.len as! u8, 1];
    pager_linux::scratch_page[..].move_from(pager_linux::ZERO_BLOCK[..4096]);
    sqlite::clear_leaf(pager_linux::scratch_page[..],13);
    if sqlite::insert_encoded(pager_linux::scratch_page[..],0,0,fprefix[..],commit_floor_buf[..]).len != 0
        || !pager_linux::stage_page(w,2,pager_linux::scratch_page[..]) { forget_writer(c.db); return sqlite::Outcome.Rejected; }
    let base = pending.floor-pending.count;
    for op,i in ops {
        // DD may coalesce commands but reserves all revision positions.
        commit_rec_buf.clear();
        sqlite::kv_record(commit_rec_buf,op,base+pending.positions[i]);
        let k = op.identity;
        let key = sqlite::IndexKey { parts: [k.worker,k.binding,k.key,""], arity: 3, rowid: 0, slot: 0 };
        if pager_linux::mutate_window(w,key,commit_rec_buf[..],false,0) != 1 { forget_writer(c.db); return sqlite::Outcome.Rejected; }
    }
    let sep = c.db_id[..] != c.shm_id[..];
    let outcome = if use_writer_region {
        pager_linux::publish_window_buf(w,c.reader,c.dir,hook,word_reader,writer_region,wal_sz,shm_sz,sep)
    } else {
        pager_linux::publish_window_reader(w,c.reader,c.dir,hook,word_reader,wal_sz,shm_sz,sep)
    };
    forget_writer(c.db);
    if outcome == sqlite::Outcome.Committed {
        var next_hdr: u8[48] = [0;48];
        if pager_linux::index_header(c.reader.region,next_hdr[..],-1,true) && w.numbers.len > 0 {
            let p1 = pager_linux::staged_payload(w,w.numbers.len-1);
            let next_change = binary::u32be(p1,24);
            c.proven_header[..].move_from(next_hdr[..]);
            c.proven_db_size = w.size;
            c.proven_pages = w.pages;
            c.proven_floor = pending.floor;
            c.proven_page1_change = next_change;
            c.floor_proven = true;
        } else {
            c.floor_proven = false;
        }
    } else {
        c.floor_proven = false;
    }
    return outcome;
}

fn publish<S>(c: Connection&, tx: const Pending&, hook: S&) -> sqlite::Outcome {
    if tx.raw.slot >= 0 { return publish_memory(c,tx,hook); }
    if tx.control {
        var monitor = Recovery {};
        let op = sqlite::Deployment { history: tx.data[..tx.history_end], active: tx.data[tx.history_end..tx.used] };
        return pager_linux::append_locked(c.reader,c.dir,op,monitor);
    }
    var ops: sqlite::Mutation[>..] = [];
    for i in tx.size {
        let it = tx.items[i];
        let key = sqlite::Key { worker: tx.data[it.start..it.ends[0]],
            binding: tx.data[it.ends[0]..it.ends[1]], key: tx.data[it.ends[1]..it.ends[2]] };
        ops.push(sqlite::Mutation { identity: key, value: tx.data[it.ends[2]..it.ends[3]],
            encoding: tx.data[it.ends[3]..it.ends[4]], deleted: it.deleted });
    }
    if tx.window {
        return publish_kv_window(c,tx,ops[..],hook);
    }
    let batch = sqlite::Batch { ops: ops[..], floor: tx.hint, positions: tx.positions[..tx.size], .. };
    let result = pager_linux::append_locked(c.reader,c.dir,batch,hook);
    // Rejected precedes all writes. Never retry an uncertain append.
    if result == sqlite::Outcome.Rejected && tx.at_limit {
        return publish_kv_window(c,tx,ops[..],hook);
    }
    return result;
}

// Evaluate standalone control mutations under one exclusive writer
// loan. A miss must not open a new WAL generation.
fn control_mutation(c: Connection&) -> i64 {
    let sweep = c.plan == Plan.Expire;
    if c.active || !c.writable { return -1; }
    if !token_write(c.plan) && c.params[0].tag != (if sweep { 1 } else { 3 }) { return -1; }
    var image: u8[>..] = [];
    let rc = writer_image(c,image);
    if rc != 0 { return rc; }
    let db,err = sqlite::parse_header(image[..],true);
    var tx = sqlite::ChangeSet { db: db, .. };
    var status = sqlite::Outcome.Rejected;
    var changes: i64 = 0;
    if err.len == 0 && names_match(c) {
        if token_write(c.plan) { changes = mutate_token(c,tx); }
        else {
            let worker = if sweep { "" } else { c.params[0].text[..c.params[0].length] };
            changes = sqlite::withdraw_active(tx,worker,sweep,c.params[0].number);
        }
        if changes == 0 { status = sqlite::Outcome.Committed; }
        if changes > 0 {
            var hook = Recovery {};
            status = pager_linux::append_locked(c.reader,c.dir,tx,hook);
        }
    }
    let result = finish_implicit(c,status);
    if result == 0 { c.changes = changes; }
    return result;
}

// DD rollback checks the worker first. The standalone active-pointer
// UPSERT rechecks that history inside the writer loan before publishing.
fn activate(c: Connection&, tx: Pending&) -> i64 {
    let rc = begin(c,tx);
    if rc != 0 { return rc; }
    tx.reactivate = true;
    var status = -1;
    if tx.control && bind_deployment(c,tx) == 0 { status = commit(c,tx); }
    if c.active {
        discard(tx);
        if !release_writer(c) { return -1; }
    }
    return status;
}

fn execute(c: Connection&, tx: Pending&) -> i64 {
    if c.plan == Plan.Begin { return begin(c,tx); }
    if c.plan == Plan.Rollback {
        discard(tx);
        return if release_writer(c) { 0 } else { -1 };
    }
    if c.failed && c.plan != Plan.Undo { return -1; }
    if memory_statement(c.plan) { return memory_execute(c,tx); }
    if tx.raw.slot >= 0 {
        if c.plan != Plan.Commit || tx.raw.save || !complete_memory(tx.raw) { return -1; }
        return commit(c,tx);
    }
    if tx.control {
        if c.plan != Plan.Commit { return bind_deployment(c,tx); }
        if tx.history_end == 0 || tx.used == tx.history_end { return -1; }
    } else {
        if c.plan == Plan.Floor { c.value = tx.floor; return 1; }
        if c.plan == Plan.Reserve { return reserve(c,tx); }
        if c.plan == Plan.Upsert { return put(c,tx); }
        if c.plan != Plan.Commit || tx.size == 0 || tx.positions[tx.size-1] != tx.count { return -1; }
    }
    return commit(c,tx);
}

fn commit(c: Connection&, tx: Pending&) -> i64 {
    var hook = Recovery {};
    let result = publish(c,tx,hook);
    if result == sqlite::Outcome.Committed {
        discard(tx);
        return if release_writer(c) { 0 } else { -1 };
    }
    // Only Busy precedes writes and can safely be retried by DD. A torn
    // tail or uncertain publication must be reconciled by recovery.
    if result == sqlite::Outcome.Busy { return -2; }
    if result == sqlite::Outcome.Rejected { c.failed = true; return -1; }
    close(c.db);
    return -1;
}

// The executor owns the connection for the full callback. The typed DD
// adapter may stage page savepoints, but may not call back into the SQL
// registry. Its rows and action lists are private until success.
fn memory_group<G,H>(id: i64, group: G&, hook: H&) -> i64 {
    let i = owner(id);
    if i < 0 || !pool[i].writable || pool[i].active || pool[i].stmt != 0
        || pool[i].memory != 0 || pool[i].observer.pending != 0
        || pool[i].observer.failed { return -1; }
    var image: u8[>..] = [];
    let rc = writer_image(pool[i],image);
    if rc != 0 { return rc; }
    let db,err = sqlite::parse_header(image[..],true);
    var status = sqlite::Outcome.Rejected;
    if err.len == 0 && sqlite::shard_layout(db) {
        var tx = sqlite::ChangeSet { db: db, .. };
        let floor = sqlite::persisted_floor(db);
        if floor >= 0 && group.stage_group(tx,floor) {
            if tx.numbers.len == 0 {
                // Replays and rejected commands need no WAL publication.
                status = sqlite::Outcome.Committed;
            } else if sqlite::seal_group(tx) {
                status = pager_linux::append_locked(pool[i].reader,pool[i].dir,tx,hook);
            }
        }
    }
    return finish_implicit(pool[i],status);
}
