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

// Valid double headers define the live snapshot, even after a writer
// synced more frames. Only an explicit TRUNCATE holding WRITE, CKPT,
// RECOVER and all five reader bytes may retire this single DD suffix.
// No inference about the interrupted request or its acknowledgment.
fn settle_shard<S>(r: WalReader&, mx: i64, observer: S&) -> sqlite::Outcome {
    var info = linux::FileStat {};
    if !r.may_backfill || r.pinned || r.slot >= 0 || !consistent(r,mx)
        || linux::stat(r.log,info) != 0 || info.size > sqlite::LIVE_WAL_LIMIT { return sqlite::Outcome.Rejected; }
    let length = generation_extent(r.log,info.size);
    let prior = linux::load_acquire(r.region,96);
    let attempted = linux::load_acquire(r.region,128);
    let start = 32+mx*sqlite::FRAME_SIZE;
    if length < start || prior < 0 || attempted < prior || attempted > mx { return sqlite::Outcome.Rejected; }
    var w = Window { db: r.db, wal: r.log, .. };
    if !scan_window(w,mx,r.header[..]) || !window_catalog(w,sqlite::Target.Shard)
        || !admit_memory(w) || window_floor(w) < 0 { return sqlite::Outcome.Rejected; }
    if mx > 0 {
        var word: u8[4] = [0;4];
        if !map_index(r,w.region.len,false,observer) || !prefix_matches(r,w.region[..],mx)
            || !verify_base(w,prior) || (prior > 0 && (!read_exact(r.log,36+(prior-1)*sqlite::FRAME_SIZE,word[..])
            || binary::u32be(word[..],0) == 0)) { return sqlite::Outcome.Rejected; }
    }
    if !recognized_suffix(w,r.header[..],length) || !consistent(r,mx) { return sqlite::Outcome.Rejected; }
    // Sync the authoritative base and prefix before reducing the extent.
    // A kill after truncate leaves an ordinary live prefix with at most
    // obsolete hash entries, which the subsequent TRUNCATE can ignore.
    if linux::sync(r.log) != 0 || linux::sync(r.db) != 0 { return sqlite::Outcome.Failed; }
    observer.phase("resolved",0);
    let keep = if mx == 0 { 0 } else { start };
    if linux::truncate(r.log,keep) != 0 { return sqlite::Outcome.Uncertain; }
    observer.phase("shortened",0);
    if linux::sync(r.log) != 0 || !consistent(r,mx) { return sqlite::Outcome.Uncertain; }
    observer.phase("settled",0);
    return sqlite::Outcome.Recovered;
}

fn recognized_suffix(w: Window&, header: const u8[:], length: i64) -> bool {
    let start = 32+w.mx*sqlite::FRAME_SIZE;
    if w.mx == 0 {
        var boundary = sqlite::WalBoundary {};
        if !read_exact(w.wal,0,w.head[..]) || sqlite::scan_wal(w.head[..],boundary).len != 0
            || boundary.width != 4096 { return false; }
        // A restart can stop after publishing zero but before replacing
        // the previous WAL header. Require exact prior backfill in this case.
        let old: i64 = binary::u32be(w.head[..],16);
        let next: i64 = binary::u32be(header,32);
        if next == (old+1)%4294967296 && length > 32 {
            var prev = Window { db: w.db, wal: w.wal, .. };
            return (length-32)%sqlite::FRAME_SIZE == 0 && scan_window(prev,(length-32)/sqlite::FRAME_SIZE,"")
                && prev.pages == w.pages && prev.region[20..32] == header[20..32] && verify_base(prev,prev.mx);
        }
        if binary::u32be(w.head[..],12) != 0 && w.head[16..24] != header[32..40] { return false; }
        w.a = binary::u32be(w.head[..],24);
        w.b = binary::u32be(w.head[..],28);
        if length == 32 { return true; }
    }
    let size = length-start;
    if size < 24 || size > sqlite::WINDOW_DIRTY*sqlite::FRAME_SIZE
        || (size%sqlite::FRAME_SIZE != 0 && size%sqlite::FRAME_SIZE != 24) { return false; }
    var tail: u8[>..] = [];
    tail.resize(size,0);
    if !read_exact(w.wal,start,tail[..])
        || !unfinished_cells(tail[..],w.head[16..24],w.pages,sqlite::Target.Shard,true,true) { return false; }
    var sum = sqlite::WalSum { a: w.a as u32, b: w.b as u32, big: (w.head[3]&1) != 0 };
    for i in (size/sqlite::FRAME_SIZE) {
        let frame = tail[i*sqlite::FRAME_SIZE..(i+1)*sqlite::FRAME_SIZE];
        sqlite::accumulate(sum,frame[..8]);
        sqlite::accumulate(sum,frame[24..]);
        if !sqlite::matches_sum(sum,frame,16) { return false; }
    }
    return true;
}
