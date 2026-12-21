// TRUNCATE after verified backfill. Rebuild a detached index only
// under exclusive DMS. A live reset preserves all lookup entries.
namespace pager_linux;
import sqlite.live_recover;
import sqlite.live_passive;
import sqlite.window;
import sqlite.read_prefix;
import sqlite.shard_audit;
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
        region[..48].move_from(r.header[..]);
    }
    return finish_reset(r,region[..],observer,live);
}

fn finish_reset<S>(r: WalReader&, region: u8[:], observer: S&, live: bool,
                   region_size: i64 = -1, known_shm_size: i64 = -1) -> sqlite::Outcome {
    let map_len = if region_size >= SHM_SIZE { region_size } else { region.len };
    observer.phase("verified",0);
    if !restart_header(region[..])
        || !map_index(r,map_len,true,observer,known_shm_size)
        || linux::sync(r.log) != 0 {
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
    var reader = ByteChecksum {};
    var proof = CatalogProof {};
    var out_pages: i64 = 0;
    var out_change: u32 = 0;
    return backfill_and_reset_fast(r,observer,target,reader,proof,false,0,0,0,-1,-1,-1,out_pages,out_change);
}

fn backfill_and_reset_fast<S,R>(r: WalReader&, observer: S&, target: sqlite::Target,
                                reader: R&, proof: CatalogProof&,
                                audited: bool, expected_size: i64, expected_pages: i64,
                                expected_change: u32,
                                known_db_size: i64, known_shm_size: i64,
                                known_phys: i64,
                                out_pages: i64&, out_change: u32&) -> sqlite::Outcome {
    out_pages = 0;
    out_change = 0;
    if !r.may_backfill || r.pinned || r.slot >= 0 || !index_header(r.region,r.header[..]) {
        return sqlite::Outcome.Rejected;
    }
    let mx: i64 = binary::u32le(r.header[..],16);
    if mx > sqlite::LIVE_FRAMES || !consistent(r,mx) { return sqlite::Outcome.Rejected; }
    if known_phys < 0 {
        if (mx == 0 && !empty_extent(r)) || (mx > 0 && append_extent(r,mx) < 0) {
            return sqlite::Outcome.Rejected;
        }
    }
    let is_large = binary::u32le(r.header[..],20) > sqlite::MAX_PAGER_PAGES
        || (if known_db_size >= 0 { known_db_size > sqlite::MAX_PAGER_PAGES*4096 } else { large_base(r.db) });
    if is_large || mx > sqlite::MAX_PAGER_PAGES {
        return reset_window_fast(r,mx,target,observer,reader,proof,audited,expected_size,expected_pages,expected_change,known_shm_size,out_pages,out_change);
    }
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

fn reset_window_fast<S,R>(r: WalReader&, mx: i64, target: sqlite::Target, observer: S&,
                          reader: R&, proof: CatalogProof&,
                          audited: bool, expected_size: i64, expected_pages: i64,
                          expected_change: u32, known_shm_size: i64,
                          out_pages: i64&, out_change: u32&) -> sqlite::Outcome {
    var w = Window { db: r.db, wal: r.log, .. };
    let kind = if target == sqlite::Target.None { sqlite::Target.Shard } else { target };
    var empty = linux::Region {};
    if !scan_pages(w,mx,r.header[..],empty,0,reader,mx > 0) { return sqlite::Outcome.Rejected; }
    var p1_change: u32 = 0;
    if w.pages <= sqlite::MAX_PAGER_PAGES {
        var image: u8[>..] = [];
        if !compact_image(w,r.allow_blank,image) || !backfill_size(w.size,image[..],r.allow_blank)
            || !observer.accept(image[..]) { return sqlite::Outcome.Rejected; }
    } else {
        if !verify_catalog(w,kind,proof,reader) { return sqlite::Outcome.Rejected; }
        let p1 = fetch(w,1);
        if p1.len != 4096 { return sqlite::Outcome.Rejected; }
        p1_change = binary::u32be(p1,24);
        let audit_ok = audited && kind == sqlite::Target.Shard
            && w.size == expected_size && w.pages == expected_pages && p1_change == expected_change;
        if audit_ok {
            if window_floor(w) < 0 { return sqlite::Outcome.Rejected; }
        } else if !admit_memory(w) || (kind == sqlite::Target.Shard && window_floor(w) < 0) {
            return sqlite::Outcome.Rejected;
        }
    }
    if mx == 0 {
        if w.pages > sqlite::MAX_PAGER_PAGES && kind == sqlite::Target.Shard {
            out_pages = w.pages;
            out_change = p1_change;
        }
        return sqlite::Outcome.Committed;
    }
    let prior = linux::load_acquire(r.region,96);
    var commit: u8[4] = [0;4];
    if prior < 0 || prior > mx || (prior > 0 && (!read_exact(r.log,36+(prior-1)*sqlite::FRAME_SIZE,commit[..])
        || binary::u32be(commit[..],0) == 0)) || !verify_base(w,prior) { return sqlite::Outcome.Rejected; }
    let reg_len = w.region.len;
    if !map_index(r,reg_len,false,observer,known_shm_size) { return sqlite::Outcome.Failed; }
    if !lookup_matches_reader(r,w.region[..],reader) { return sqlite::Outcome.Rejected; }
    if prior < mx {
        if !publish_word(r,128,mx as u32) { return sqlite::Outcome.Failed; }
        linux::shared_barrier();
        observer.phase("attempt",0);
        if linux::sync(r.log) != 0 { return sqlite::Outcome.Failed; }
        observer.phase("logsync",0);
        // Preserve ascending write order with page one last.
        let first = if w.latest[0]/FRAME_UNIT == 1 { 1 } else { 0 };
        for i in w.latest.len {
            let word = w.latest[(i+first)%w.latest.len];
            let frame = word%FRAME_UNIT;
            if frame <= prior { continue; }
            let idx = word/FRAME_UNIT-1;
            if !read_exact(r.log,56+(frame-1)*sqlite::FRAME_SIZE,scratch_page[..]) { return sqlite::Outcome.Failed; }
            let n,rc = linux::write_at(r.db,idx*4096,scratch_page[..]);
            if n != 4096 || rc != 0 { return sqlite::Outcome.Failed; }
            observer.phase("page",idx+1);
        }
        if linux::sync(r.db) != 0 { return sqlite::Outcome.Failed; }
        observer.phase("dbsync",0);
    }
    // Re-read both persisted base and WAL frames directly from disk before
    // publishing backfill and retiring the WAL under uninterrupted exclusive locks.
    for i in w.used_slots { w.tags[i] = 0; w.age[i] = 0; }
    w.used_slots = 0;
    w.data.clear();
    var db_info = linux::FileStat {};
    if linux::stat(r.db,db_info) != 0 || db_info.size != w.pages*4096
        || !verify_base(w,mx) || !consistent(r,mx) || append_extent(r,mx) < 0 { return sqlite::Outcome.Failed; }
    if prior < mx && !publish_word(r,96,mx as u32) { return sqlite::Outcome.Failed; }
    w.region[..48].move_from(r.header[..]);
    let res = finish_reset(r,w.region[..],observer,true,reg_len,known_shm_size);
    if res == sqlite::Outcome.Committed && w.pages > sqlite::MAX_PAGER_PAGES && kind == sqlite::Target.Shard {
        out_pages = w.pages;
        out_change = p1_change;
    }
    return res;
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
    if !scan_window(w,mx,r.header[..]) || !verified_shard(w,prior) { return sqlite::Outcome.Rejected; }
    if w.pages <= sqlite::MAX_PAGER_PAGES {
        var image: u8[>..] = [];
        if !compact_image(w,r.allow_blank,image) || !backfill_size(w.size,image[..],r.allow_blank)
            || !observer.accept(image[..]) { return sqlite::Outcome.Rejected; }
    }
    if mx > 0 {
        if !map_index(r,w.region.len,false,observer) || !prefix_matches(r,w.region[..],mx) {
            return sqlite::Outcome.Rejected;
        }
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
    if !read_exact(w.wal,start,tail[..]) { return false; }
    // Stock SQLite overwriting existing DD keys can finish on the
    // unchanged-size KV root after updating the floor. It has no
    // page-one frame. Require the exact pair and both full checksums.
    let f = sqlite::FRAME_SIZE;
    let stock = size == 2*f && binary::u32be(tail[..],0) == 2 && binary::u32be(tail[..],4) == 0
        && binary::u32be(tail[..],f) == 3 && binary::u32be(tail[..],f+4) == w.pages
        && tail[8..16] == w.head[16..24] && tail[f+8..f+16] == w.head[16..24]
        && tail[24] == 13 && tail[f+24] == 13;
    if !stock && !unfinished_cells(tail[..],w.head[16..24],w.pages,sqlite::Target.Shard,true,true) { return false; }
    var sum = sqlite::WalSum { a: w.a as u32, b: w.b as u32, big: (w.head[3]&1) != 0 };
    for i in (size/sqlite::FRAME_SIZE) {
        let frame = tail[i*sqlite::FRAME_SIZE..(i+1)*sqlite::FRAME_SIZE];
        sqlite::accumulate(sum,frame[..8]);
        sqlite::accumulate(sum,frame[24..]);
        if !sqlite::matches_sum(sum,frame,16) { return false; }
    }
    return true;
}

// A split pair is different from a valid pair with an unpublished tail.
// No shared reader is entitled to use a half-published header. Require
// all eight SQLite locks in one nonblocking operation and resample.
fn recover_split<S>(r: WalReader&, observer: S&) -> sqlite::Outcome {
    if !r.may_backfill || r.pinned || r.slot >= 0 { return sqlite::Outcome.Rejected; }
    let control = linux::lock_exclusive(r.shm,WAL_WRITE,8);
    if control != 0 { return lock_status(control); }
    var status = sqlite::Outcome.Recovered;
    if !index_header(r.region,r.header[..]) {
        status = repair_locked(r,observer);
    }
    if linux::unlock(r.shm,WAL_WRITE,8) != 0 { return sqlite::Outcome.Uncertain; }
    return status;
}

fn torn_copy(part: const u8[:], before: const u8[:], after: const u8[:]) -> bool {
    for i in 1..13 {
        if part[..4*i] == after[..4*i] && part[4*i..] == before[4*i..] { return true; }
    }
    return false;
}

// Determine iChange from a sealed copy. A reset may leave a valid
// zero-end copy while the WAL still contains the entire backfilled log.
// Restore the prior end in this case, as stock recovery does.
fn select_header(r: WalReader&, w: Window&, a: const u8[:], b: const u8[:]) -> bool {
    let final = w.region[..48];
    if valid_header(b) && b[12..40] == final[12..40] {
        r.header[..].move_from(b);
        return true;
    }
    if valid_header(a) && a[12..40] == final[12..40] {
        if !verify_base(w,w.mx) || w.size != w.pages*4096 { return false; }
        r.header[..].move_from(a);
        return true;
    }
    if valid_header(b) && binary::u32le(b,16) == 0 && b[20..32] == final[20..32]
        && binary::u32be(b,32) == ((binary::u32be(final,32) as i64)+1)%4294967296 {
        if !verify_base(w,w.mx) || w.size != w.pages*4096 { return false; }
        r.header[..].move_from(final);
        r.header[8..12].move_from(b[8..12]);
        sqlite::seal_header(r.header[..]);
        return torn_copy(a,r.header[..],b);
    }
    // Copy two was interrupted during append. Prove a single DD
    // transition from the still-valid first copy to the scanned end.
    if !valid_header(a) { return false; }
    let old: i64 = binary::u32le(a,16);
    var prev = Window { db: r.db, wal: r.log, .. };
    if old >= w.mx || !scan_window(prev,old,a)
        || !recognized_suffix(prev,a,32+w.mx*sqlite::FRAME_SIZE) { return false; }
    r.header[..].move_from(final);
    let change: i64 = binary::u32le(a,8);
    sqlite::native32(r.header[..],8,change+1);
    sqlite::seal_header(r.header[..]);
    return torn_copy(b,a,r.header[..]);
}

fn repair_locked<S>(r: WalReader&, observer: S&) -> sqlite::Outcome {
    var a: u8[48] = [0;48];
    var b: u8[48] = [0;48];
    var info = linux::FileStat {};
    if !index_header(r.region,a[..],0) || !index_header(r.region,b[..],48) || a[..] == b[..]
        || (!valid_header(a[..]) && !valid_header(b[..])) || linux::stat(r.log,info) != 0 {
        return sqlite::Outcome.Rejected;
    }
    let length = generation_extent(r.log,info.size);
    if length <= 32 || length > sqlite::LIVE_WAL_LIMIT || (length-32)%sqlite::FRAME_SIZE != 0 {
        return sqlite::Outcome.Rejected;
    }
    let mx = (length-32)/sqlite::FRAME_SIZE;
    let prior = linux::load_acquire(r.region,96);
    let attempted = linux::load_acquire(r.region,128);
    var w = Window { db: r.db, wal: r.log, .. };
    if prior < 0 || attempted < prior || attempted > mx || !scan_window(w,mx,"")
        || !verified_shard(w,prior) || !map_index(r,w.region.len,false,observer)
        || !lookup_matches(r,w.region[..]) || !select_header(r,w,a[..],b[..]) {
        return sqlite::Outcome.Rejected;
    }
    for i in 1..5 {
        let mark = linux::load_acquire(r.region,100+4*i);
        if mark < 0 || (mark > mx && mark != 0xffffffff) { return sqlite::Outcome.Rejected; }
    }
    if linux::sync(r.log) != 0 { return sqlite::Outcome.Failed; }
    observer.phase("repair",0);
    // Preserve a valid witness if interrupted while restoring a restart.
    let first = if valid_header(a[..]) { 48 } else { 0 };
    if !publish_header(r,r.header[..],first,observer) || !publish_header(r,r.header[..],48-first,observer)
        || !consistent(r,mx) { return sqlite::Outcome.Uncertain; }
    return sqlite::Outcome.Recovered;
}


// Exceptional recovery has no ordinary writer's trusted input. Audit
// the visible tree, including every primary index and overflow owner,
// before the first file change or repair of a shared header.
fn verified_shard(w: Window&, prior: i64) -> bool {
    if prior < 0 || prior > w.mx || !window_catalog(w,sqlite::Target.Shard)
        || window_floor(w) < 0 || !audit_window_shard(w) { return false; }
    if prior == 0 { return true; }
    var word: u8[4] = [0;4];
    return read_exact(w.wal,36+(prior-1)*sqlite::FRAME_SIZE,word[..])
        && binary::u32be(word[..],0) != 0 && verify_base(w,prior);
}
