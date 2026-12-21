// Live TRUNCATE for an explicitly checkpoint-enabled state shard or control database.
// The original SHARED database lease spans both the copy and the reset.
namespace ddsql;
import sqlite.sql_owner;
import sqlite.sql_observer;
import sqlite.live_reset;
import linux.lock;
import linux.file;
import std;
import linux.shared;
import binary;

struct CheckpointHook { target: sqlite::Target = sqlite::Target.None }
fn phase(h: CheckpointHook&, label: const u8[:], n: i64) {}
fn accept(h: CheckpointHook&, image: const u8[:]) -> bool {
    let db,err = sqlite::parse_header(image,true,h.target != sqlite::Target.None);
    if h.target != sqlite::Target.None { return err.len == 0 && sqlite::catalog_prefix(db,h.target); }
    return err.len == 0 && (sqlite::control_layout(db) || (sqlite::shard_layout(db) && sqlite::persisted_floor(db) >= 0));
}

// Per-instance scratch buffers used only inside serialized checkpoint/commit calls
// (each DD worker thread runs in its own isolated Wasm memory).
var name_path_buf: u8[256] = [0;256];
var name_raw_buf: u8[144] = [0;144];
var name_wal_raw: u8[144] = [0;144];

// Verify directory entry resolves via O_RDONLY|O_NOFOLLOW|O_NONBLOCK|RESOLVE_BENEATH
// to a regular file with the open descriptor's immutable (st_dev, st_ino).
fn still_named_id(dir: const linux::Directory&, path: const u8[:], expected_id: const u8[:],
                  raw: u8[:], size_out: i64&) -> bool {
    if dir.handle <= 0 || !linux::leaf(path) || expected_id.len != 16 || raw.len != 144 { return false; }
    let fd = linux::open_at(path,dir.handle-1,0x20800);
    if fd < 0 { return false; }
    var f = linux::File { handle: fd+1 };
    let ok = linux::read_at_op(raw,fd,0,3) == 144
        && (binary::u32le(raw,24)&0xf000) == 0x8000
        && raw[..16] == expected_id;
    let closed = linux::close(f) == 0;
    if !closed || !ok { return false; }
    let sz,sz_ok = binary::read_i64le(raw,48);
    if !sz_ok || sz < 0 { return false; }
    size_out = sz;
    return true;
}

fn names_match_stat(c: const Connection&, db_size: i64&, wal_size: i64&, shm_size: i64&) -> bool {
    let name = c.name[..c.name_len];
    if !pager_linux::journal_absent(c.dir,name)
        || !still_named_id(c.dir,name,c.db_id[..],name_raw_buf[..],db_size) { return false; }
    let n = name.len;
    name_path_buf[..n].move_from(name);
    name_path_buf[n..n+4].move_from("-wal");
    if !still_named_id(c.dir,name_path_buf[..n+4],c.wal_id[..],name_wal_raw[..],wal_size) { return false; }
    name_path_buf[n..n+4].move_from("-shm");
    return still_named_id(c.dir,name_path_buf[..n+4],c.shm_id[..],name_raw_buf[..],shm_size);
}

fn names_match(c: const Connection&) -> bool {
    var d: i64 = 0;
    var w: i64 = 0;
    var s: i64 = 0;
    return names_match_stat(c,d,w,s);
}

// Never wait for one lock while holding another. Take all WAL readers
// before backfill. This intentionally forgoes partial progress on BUSY.
fn attempt_reset<S>(c: Connection&, hook: S&, fast: bool = false) -> sqlite::Outcome {
    if !pager_linux::index_header(c.reader.region,c.reader.header[..]) {
        if (c.target != sqlite::Target.None && c.target != sqlite::Target.Shard) || !names_match(c) {
            return sqlite::Outcome.Rejected;
        }
        let repair = pager_linux::recover_split(c.reader,hook);
        if repair != sqlite::Outcome.Recovered { return repair; }
    }
    let control = linux::lock_exclusive(c.reader.shm,pager_linux::WAL_WRITE,3);
    if control != 0 { return pager_linux::lock_status(control); }
    var result = sqlite::Outcome.Rejected;
    var keep_floor = false;
    var audited_ok = false;
    var audited_pages: i64 = 0;
    var audited_change: u32 = 0;
    var db_sz: i64 = 0;
    var wal_sz: i64 = 0;
    var shm_sz: i64 = 0;
    if names_match_stat(c,db_sz,wal_sz,shm_sz) && pager_linux::index_header(c.reader.region,c.reader.header[..]) {
        let mx: i64 = binary::u32le(c.reader.header[..],16);
        var extent = false;
        var known_phys: i64 = -1;
        if mx == 0 {
            extent = shm_sz >= pager_linux::SHM_SIZE && shm_sz <= sqlite::LIVE_INDEX_LIMIT
                && shm_sz%4096 == 0 && wal_sz == 0;
            if extent { known_phys = 0; }
        } else if mx <= sqlite::LIVE_FRAMES && shm_sz >= sqlite::index_bytes(mx)
            && shm_sz <= sqlite::LIVE_INDEX_LIMIT && shm_sz%4096 == 0 {
            let end = 32+mx*sqlite::FRAME_SIZE;
            if wal_sz == end {
                extent = true;
                known_phys = wal_sz;
            } else if wal_sz > end {
                let phys = pager_linux::append_extent(c.reader,mx);
                extent = phys >= 0;
                known_phys = phys;
            }
        }
        let first = if extent && linux::load_acquire(c.reader.region,96) == mx { 1 } else { 0 };
        let start = pager_linux::WAL_READ + first;
        let lock = linux::lock_exclusive(c.reader.shm,start,5-first);
        if lock == 0 {
            let trusted = fast && c.floor_proven && c.reader.header[..] == c.proven_header[..];
            let audited = fast && c.shard_audited && c.reader.header[..] == c.audited_header[..];
            if extent {
                if fast {
                    result = pager_linux::backfill_and_reset_fast(c.reader,hook,c.target,word_reader,c.catalog,audited,c.audited_db_size,c.audited_pages,c.audited_page1_change,db_sz,shm_sz,known_phys,audited_pages,audited_change);
                } else {
                    result = pager_linux::backfill_and_reset(c.reader,hook,c.target);
                }
                keep_floor = trusted && result == sqlite::Outcome.Committed;
                audited_ok = fast && result == sqlite::Outcome.Committed && audited_pages > sqlite::MAX_PAGER_PAGES;
            } else if c.target == sqlite::Target.None || c.target == sqlite::Target.Shard {
                result = pager_linux::settle_shard(c.reader,mx,hook);
                if result == sqlite::Outcome.Recovered {
                    result = pager_linux::backfill_and_reset(c.reader,hook,c.target);
                    if result == sqlite::Outcome.Rejected { result = sqlite::Outcome.Uncertain; }
                }
            }
            if linux::unlock(c.reader.shm,start,5-first) != 0 { result = sqlite::Outcome.Uncertain; keep_floor = false; audited_ok = false; }
        } else { result = pager_linux::lock_status(lock); }
    }
    if keep_floor {
        if pager_linux::index_header(c.reader.region,c.proven_header[..]) {
            c.proven_db_size = c.proven_pages*4096;
        } else { c.floor_proven = false; }
    } else if result != sqlite::Outcome.Busy {
        c.floor_proven = false;
    }
    if audited_ok {
        if pager_linux::index_header(c.reader.region,c.audited_header[..]) {
            c.audited_db_size = audited_pages*4096;
            c.audited_pages = audited_pages;
            c.audited_page1_change = audited_change;
            c.shard_audited = true;
        } else { c.shard_audited = false; }
    } else if result != sqlite::Outcome.Busy {
        c.shard_audited = false;
    }
    if linux::unlock(c.reader.shm,pager_linux::WAL_WRITE,3) != 0 { return sqlite::Outcome.Uncertain; }
    return result;
}

fn checkpoint_owner(c: Connection&) -> i64 {
    if !c.writable || !c.reader.may_backfill || c.memory < 0 || c.observer.failed { return -1; }
    if scoped_reads >= 0 || c.active || c.stmt != 0 || c.observer.sampling || c.observer.pending != 0 || c.memory != 0 { return -2; }
    var hook = CheckpointHook { target: c.target };
    var wait = pager_linux::BusyWait {};
    loop {
        let result = attempt_reset(c,hook,true);
        if result == sqlite::Outcome.Committed { return 0; }
        if result == sqlite::Outcome.Busy {
            if !pager_linux::busy_delay(wait) { return -2; }
            continue;
        }
        if result != sqlite::Outcome.Rejected { close(c.db); }
        return -1;
    }
}
