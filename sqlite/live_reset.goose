// TRUNCATE after verified backfill. Rebuild a detached index only
// under exclusive DMS. A live reset preserves all lookup entries.
namespace pager_linux;
import sqlite.live_recover;
import sqlite.live_passive;
import sqlite.window;
import linux.shared;
import sqlite.wal_index;
import sqlite.pager;
import linux.file;
import linux.lock;
import binary;
import os;
import std;

fn restart_header(region: u8[:]) -> bool {
    let salt: i64 = binary::u32be(region,32);
    sqlite::put32(region,32,salt+1);
    if !random_bytes(region[36..40]) { return false; }
    sqlite::native32(region,16,0);
    sqlite::seal_header(region[..48]);
    copy_from(region[48..96],region[..48]);
    // Reader 1 is available at end zero, the others are unused. The
    // prior hash entries have no visible frames and are cleared on reuse.
    sqlite::native32(region,96,0);
    sqlite::native32(region,104,0);
    sqlite::native32(region,128,0);
    return true;
}

// Keep the copies unequal until all counters are safe for mxFrame=0.
// A surviving stock reader that encounters a torn pair will serialize
// recovery on WRITE. Slot-zero readers need only the already synced base.
fn publish_restart<S>(r: WalReader&, region: const u8[:], observer: S&) -> bool {
    if !publish_header(r,region[..48],48,observer) { return false; }
    for offset in [96,104,108,112,116,128] {
        if !publish_word(r,offset,binary::u32le(region,offset)) { return false; }
    }
    linux::shared_barrier();
    observer.phase("counters",0);
    return publish_header(r,region[..48],0,observer) && index_header(r.region,r.header[..])
        && r.header[..] == region[..48] && consistent(r,0);
}

fn truncate_locked<S>(r: WalReader&, observer: S&, live: bool = false) -> sqlite::Outcome {
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var region: u8[>..] = [];
    var info = linux::FileStat {};
    if !read_extent(r.db,4096*sqlite::MAX_PAGER_PAGES,base)
        || linux::stat(r.log,info) != 0 || !read_generation(r.log,generation_extent(r.log,info.size),log)
        || sqlite::recover_index(base[..],log[..],image,region,r.allow_blank).len != 0
        || base[..] != image[..] { return sqlite::Outcome.Rejected; }
    let mx: i64 = binary::u32le(region[..],16);
    if mx == 0 || log.len != 32+mx*sqlite::FRAME_SIZE { return sqlite::Outcome.Rejected; }
    if live {
        if !consistent(r,mx) || linux::load_acquire(r.region,96) != mx
            || region[12..40] != r.header[12..40] { return sqlite::Outcome.Rejected; }
        // Recovery starts iChange at zero. A live reset must retain it.
        copy_from(region[..48],r.header[..]);
    }
    return finish_reset(r,region[..],observer,live);
}

fn finish_reset<S>(r: WalReader&, region: u8[:], observer: S&, live: bool) -> sqlite::Outcome {
    observer.phase("verified",0);
    if !restart_header(region[..]) || !map_index(r,region.len,true,observer) || linux::sync(r.log) != 0 {
        return sqlite::Outcome.Failed;
    }
    observer.phase("logsync",0);
    if linux::sync(r.db) != 0 { return sqlite::Outcome.Failed; }
    observer.phase("dbsync",0);
    let ok = if live { publish_restart(r,region[..],observer) } else { rebuild_region(r,region[..],observer) };
    if !ok { return sqlite::Outcome.Failed; }
    observer.phase("restart",0);
    if linux::truncate(r.log,0) != 0 { return sqlite::Outcome.Uncertain; }
    observer.phase("truncated",0);
    if linux::sync(r.log) != 0 || !empty_wal(r.log) {
        return sqlite::Outcome.Uncertain;
    }
    observer.phase("durable",0);
    return sqlite::Outcome.Committed;
}

fn empty_wal(file: const linux::File&) -> bool {
    var info = linux::FileStat {};
    return linux::stat(file,info) == 0 && info.size == 0;
}

fn reset_backfilled<S>(dir: const linux::Directory&, name: const u8[:], observer: S&) -> sqlite::Outcome {
    var r = WalReader {};
    var result = first_owner(r,dir,name,true,true);
    if result == sqlite::Outcome.Recovered {
        let zero = linux::lock_exclusive(r.shm,WAL_READ,1);
        if zero == 0 {
            result = truncate_locked(r,observer);
            if linux::unlock(r.shm,WAL_READ,1) != 0 { result = sqlite::Outcome.Uncertain; }
            if result == sqlite::Outcome.Committed {
                if share_owner(r) { observer.phase("ready",0); }
                else { result = sqlite::Outcome.Uncertain; }
            }
        } else { result = lock_status(zero); }
    }
    if !end_read(r) { return sqlite::Outcome.Uncertain; }
    return result;
}

// Caller owns WRITE, CKPT, RECOVER and every WAL-dependent reader
// lock. Slot zero is excluded only if the database requires changes.
fn backfill_and_reset<S>(r: WalReader&, observer: S&, target: sqlite::Target) -> sqlite::Outcome {
    if !r.may_backfill || r.pinned || r.slot >= 0 || !index_header(r.region,r.header[..]) {
        return sqlite::Outcome.Rejected;
    }
    let mx: i64 = binary::u32le(r.header[..],16);
    if mx > sqlite::LIVE_FRAMES || !consistent(r,mx)
        || (mx == 0 && !empty_extent(r)) || (mx > 0 && append_extent(r,mx) < 0) {
        return sqlite::Outcome.Rejected;
    }
    if large_snapshot(r) { return reset_window(r,mx,target,observer); }
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var region: u8[>..] = [];
    if !read_extent(r.db,4096*sqlite::MAX_PAGER_PAGES,base)
        || !read_generation(r.log,if mx == 0 { 0 } else { 32+mx*sqlite::FRAME_SIZE },log)
        || sqlite::recover_index(base[..],log[..],image,region,r.allow_blank).len != 0
        || !backfill_extent(base[..],image[..],r.allow_blank) || !observer.accept(image[..]) {
        return sqlite::Outcome.Rejected;
    }
    if mx == 0 { return sqlite::Outcome.Committed; }
    if !map_index(r,region.len,false,observer) { return sqlite::Outcome.Failed; }
    let prior = linux::load_acquire(r.region,96);
    if prior < 0 || prior > mx || !commit_boundary(log[..],prior)
        || !prefix_matches(r,region[..],mx) { return sqlite::Outcome.Rejected; }
    if prior < mx {
        let plan = Backfill { frames: mx, prior: prior, safe: mx };
        let rc = write_back(r,base,image[..],region[..],plan,observer);
        if rc == Checkpoint.Refused { return sqlite::Outcome.Rejected; }
        if rc != Checkpoint.Complete { return sqlite::Outcome.Failed; }
    }
    // Re-read the persisted base and the entire log before publication.
    return truncate_locked(r,observer,true);
}

// With the complete reset lock set, backfill directly from last frames.
// A partial prior checkpoint may have copied older versions. Trust only
// unshadowed pages already known durable, and compare those before I/O.
fn verify_base(w: Window&, through: i64) -> bool {
    var page: u8[4096] = [0;4096];
    for i in w.pages {
        if w.latest[i] == 0 || w.latest[i] > through { continue; }
        if !read_exact(w.db,i*4096,page[..]) || page[..] != fetch(w,i+1) { return false; }
    }
    return true;
}

fn reset_window<S>(r: WalReader&, mx: i64, target: sqlite::Target, observer: S&) -> sqlite::Outcome {
    var w = Window { db: r.db, wal: r.log, .. };
    let kind = if target == sqlite::Target.None { sqlite::Target.Shard } else { target };
    if !scan_window(w,mx,r.header[..]) || !window_catalog(w,kind) || !admit_memory(w)
        || (kind == sqlite::Target.Shard && window_floor(w) < 0) { return sqlite::Outcome.Rejected; }
    if mx == 0 { return sqlite::Outcome.Committed; }
    let prior = linux::load_acquire(r.region,96);
    var commit: u8[4] = [0;4];
    if prior < 0 || prior > mx || (prior > 0 && (!read_exact(r.log,36+(prior-1)*sqlite::FRAME_SIZE,commit[..])
        || binary::u32be(commit[..],0) == 0)) || !verify_base(w,prior) { return sqlite::Outcome.Rejected; }
    if !map_index(r,w.region.len,false,observer) { return sqlite::Outcome.Failed; }
    if !prefix_matches(r,w.region[..],mx) { return sqlite::Outcome.Rejected; }
    if prior < mx {
        if !publish_word(r,128,mx as u32) { return sqlite::Outcome.Failed; }
        linux::shared_barrier();
        observer.phase("attempt",0);
        if linux::sync(r.log) != 0 { return sqlite::Outcome.Failed; }
        observer.phase("logsync",0);
        for i in w.pages {
            let idx = (i+1)%w.pages;
            if w.latest[idx] <= prior { continue; }
            let data = fetch(w,idx+1);
            if data.len != 4096 { return sqlite::Outcome.Failed; }
            let n,rc = linux::write_at(r.db,idx*4096,data);
            if n != 4096 || rc != 0 { return sqlite::Outcome.Failed; }
            observer.phase("page",idx+1);
        }
        if linux::sync(r.db) != 0 { return sqlite::Outcome.Failed; }
        observer.phase("dbsync",0);
    }
    var check = Window { db: r.db, wal: r.log, .. };
    if !scan_window(check,mx,r.header[..]) || check.size != w.pages*4096
        || !verify_base(check,mx) || !consistent(r,mx) || append_extent(r,mx) < 0 { return sqlite::Outcome.Failed; }
    if prior < mx && !publish_word(r,96,mx as u32) { return sqlite::Outcome.Failed; }
    copy_from(check.region[..48],r.header[..]);
    return finish_reset(r,check.region[..],observer,true);
}
