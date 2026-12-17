// First owner only. A shared DMS owner could still have a private page
// cache or an active snapshot. Never rebuild underneath such an owner.
namespace pager_linux;
import sqlite.live_write;
import sqlite.catalog;
import sqlite.window;
import sqlite.wal_index;
import linux.file;
import linux.lock;
import linux.shared;
import binary;
import std;

fn lock_status(rc: i64) -> sqlite::Outcome {
    return if linux::lock_busy(rc) { sqlite::Outcome.Busy } else { sqlite::Outcome.Failed };
}

fn first_owner(r: WalReader&, dir: const linux::Directory&, name: const u8[:], writable: bool, write_log: bool = false) -> sqlite::Outcome {
    if name.len > 247 || !linux::leaf(name) { return sqlite::Outcome.Rejected; }
    let opened = if writable { linux::open_file(dir,name,r.db) } else { linux::open_readonly(dir,name,r.db) };
    if opened != 0 { return sqlite::Outcome.Failed; }
    let pending = linux::lock_shared(r.db,0x40000000,1);
    if pending != 0 { return lock_status(pending); }
    let shared = linux::lock_shared(r.db,0x40000002,510);
    if shared != 0 { return lock_status(shared); }
    if linux::unlock(r.db,0x40000000,1) != 0 { return sqlite::Outcome.Failed; }
    if !journal_absent(dir,name) { return sqlite::Outcome.Rejected; }
    var path: u8[>..] = [];
    path.append(name);
    path.append("-wal");
    let opened_log = if write_log { linux::open_file(dir,path[..],r.log) }
        else { linux::open_readonly(dir,path[..],r.log) };
    if opened_log != 0 || !separate_files(r.db,r.log) {
        return sqlite::Outcome.Rejected;
    }
    path.clear();
    path.append(name);
    path.append("-shm");
    var rc = linux::open_file(dir,path[..],r.shm);
    if rc == -2 { rc = linux::open_file(dir,path[..],r.shm,true); }
    if rc == -17 { return sqlite::Outcome.Busy; }
    if rc != 0 || !separate_files(r.db,r.shm) || !separate_files(r.log,r.shm) {
        return sqlite::Outcome.Rejected;
    }
    // Exclusive DMS spans the entire reconstruction. Also take the SQLite
    // recovery lock set. Closing the descriptors unwinds all partial locks.
    let dms = linux::lock_exclusive(r.shm,WAL_DMS,1);
    if dms != 0 { return lock_status(dms); }
    let control = linux::lock_exclusive(r.shm,WAL_WRITE,3);
    if control != 0 { return lock_status(control); }
    let readers = linux::lock_exclusive(r.shm,WAL_READ+1,4);
    if readers != 0 { return lock_status(readers); }
    return sqlite::Outcome.Recovered;
}

fn read_extent(file: const linux::File&, limit: i64, out: u8[>..]&, allow_empty: bool = false) -> bool {
    var info = linux::FileStat {};
    if linux::stat(file,info) != 0 || info.size < 0 || info.size > limit { return false; }
    if info.size == 0 { return allow_empty; }
    out.resize(info.size,0);
    let n,rc = linux::read_at(file,0,out[..]);
    return n == info.size && rc == 0;
}

// The length was determined under WRITE. Never feed a stale suffix to
// the current generation's frame scanner, even for a backfilled WAL.
fn read_generation(file: const linux::File&, length: i64, log: u8[>..]&) -> bool {
    if length < 0 || length > sqlite::LIVE_WAL_LIMIT { return false; }
    if length == 0 { return true; }
    log.resize(length,0);
    return read_exact(file,0,log[..]);
}

fn rebuild_region<S>(r: WalReader&, region: const u8[:], observer: S&) -> bool {
    if region.len < SHM_SIZE || region.len%SHM_SIZE != 0 { return false; }
    // Invalidate both copies before touching payload. Bytes 120..127 are
    // reserved for OS locks. Never overwrite them through a mapped view.
    if !publish_word(r,12,0) || !publish_word(r,60,0) { return false; }
    linux::shared_barrier();
    observer.phase("invalid",0);
    // Only these two exclusive DMS callers may transfer the directory
    // in bulk. Keep checkpoint words atomic and skip the lock bytes.
    for i in 24..34 {
        if i == 30 || i == 31 { continue; }
        if !publish_word(r,i*4,binary::u32le(region,i*4)) { return false; }
    }
    if !copy_lookup(r,region,136,16384) { return false; }
    observer.phase("directory",0);
    if !copy_lookup(r,region,16384,SHM_SIZE) { return false; }
    observer.phase("lookup",0);
    if region.len > SHM_SIZE {
        if !copy_lookup(r,region,SHM_SIZE,region.len) { return false; }
        observer.phase("extended",0);
    }
    if !publish_header(r,region[..48],48,observer) || !publish_header(r,region[..48],0,observer) {
        return false;
    }
    return index_header(r.region,r.header[..]) && r.header[..] == region[..48];
}

fn share_owner(r: const WalReader&) -> bool {
    if linux::unlock(r.shm,WAL_READ+1,4) != 0 || linux::unlock(r.shm,WAL_WRITE,3) != 0 {
        return false;
    }
    // Downgrade without opening a window for another first owner.
    return linux::lock_shared(r.shm,WAL_DMS,1) == 0;
}

// Under exclusive DMS, look back at most one dirty budget. Unverified
// commit words can only select a scanner, never authorize publication.
fn recent_end(file: const linux::File&, length: i64) -> i64,i64 {
    if length < 32 || length > sqlite::LIVE_WAL_LIMIT { return 0,0; }
    var frame = (length-32)/sqlite::FRAME_SIZE;
    var word: u8[4] = [0;4];
    for i in (sqlite::CACHE_DIRTY+1) {
        if frame == 0 { break; }
        if !read_exact(file,36+(frame-1)*sqlite::FRAME_SIZE,word[..]) { return -1,-1; }
        let pages: i64 = binary::u32be(word[..],0);
        if pages != 0 { return frame,pages; }
        frame -= 1;
    }
    return 0,0;
}

fn trim_tail(r: WalReader&, keep: i64) -> bool {
    if linux::lock_exclusive(r.shm,WAL_READ,1) != 0 { return false; }
    let trimmed = linux::truncate(r.log,keep) == 0 && linux::sync(r.log) == 0;
    return linux::unlock(r.shm,WAL_READ,1) == 0 && trimmed;
}

// Only DD provisioning with the complete recovery lock set may remove
// a trailing partial transaction. A complete bad checksum is never a cut.
fn resume_window(r: WalReader&, w: Window&, length: i64, mx: i64, target: sqlite::Target, trim: bool) -> bool {
    if length < 0 || length > sqlite::LIVE_WAL_LIMIT || !scan_window(w,mx,"")
        || !window_catalog(w,target) || !admit_memory(w) { return false; }
    return resume_suffix(r,w,length,mx,target,trim);
}

fn resume_suffix(r: WalReader&, w: Window&, length: i64, mx: i64, target: sqlite::Target, trim: bool) -> bool {
    let keep = if mx == 0 { 0 } else { 32+mx*sqlite::FRAME_SIZE };
    if length == keep { return true; }
    let pos = max(32,keep);
    if !trim || length < pos || length-pos > sqlite::CACHE_DIRTY*sqlite::FRAME_SIZE { return false; }
    if mx == 0 {
        var header = sqlite::WalBoundary {};
        if !read_exact(r.log,0,w.head[..]) || sqlite::scan_wal(w.head[..],header).len != 0
            || header.width != 4096 { return false; }
        w.a = binary::u32be(w.head[..],24);
        w.b = binary::u32be(w.head[..],28);
    }
    var tail: u8[>..] = [];
    tail.resize(length-pos,0);
    if tail.len > 0 && (!read_exact(r.log,pos,tail[..])
        || !unfinished_cells(tail[..],w.head[16..24],w.pages,target,true)) { return false; }
    var sum = sqlite::WalSum { a: w.a as u32, b: w.b as u32, big: (w.head[3]&1) != 0 };
    for i in (tail.len/sqlite::FRAME_SIZE) {
        let frame = tail[i*sqlite::FRAME_SIZE..(i+1)*sqlite::FRAME_SIZE];
        sqlite::accumulate(sum,frame[..8]);
        sqlite::accumulate(sum,frame[24..]);
        if !sqlite::matches_sum(sum,frame,16) { return false; }
    }
    return trim_tail(r,keep);
}

// On success the caller owns a live DMS lease, released with end_read.
// It must acquire a fresh reader pin before performing any new reads.
fn recover_live<S>(r: WalReader&, dir: const linux::Directory&, name: const u8[:],
                   observer: S&, writable: bool = false, write_log: bool = false, target: sqlite::Target = sqlite::Target.None) -> sqlite::Outcome {
    let provision = target != sqlite::Target.None;
    if r.db.handle != 0 || r.region.token != 0 { return sqlite::Outcome.Rejected; }
    var result = first_owner(r,dir,name,writable,write_log);
    if result == sqlite::Outcome.Recovered {
        observer.phase("exclusive",0);
        var base: u8[>..] = [];
        var log: u8[>..] = [];
        var image: u8[>..] = [];
        var region: u8[>..] = [];
        var info = linux::FileStat {};
        if linux::stat(r.log,info) != 0 { let _ = end_read(r); return sqlite::Outcome.Failed; }
        let length = generation_extent(r.log,info.size);
        let mx,hint = recent_end(r.log,length);
        if length < 0 || mx < 0 { result = sqlite::Outcome.Failed; }
        else if large_base(r.db) || hint > sqlite::MAX_PAGER_PAGES {
            var w = Window { db: r.db, wal: r.log, .. };
            if !resume_window(r,w,length,mx,target,provision && write_log && writable) {
                result = sqlite::Outcome.Rejected;
            }
            else { region.append(w.region[..]); }
        } else if length > 32+sqlite::MAX_PAGER_PAGES*sqlite::FRAME_SIZE {
            // A long log need not imply a large database. Stream the
            // same full checksums, then apply the compact catalog checks.
            var w = Window { db: r.db, wal: r.log, .. };
            if length > sqlite::LIVE_WAL_LIMIT || !scan_window(w,mx,"")
                || !compact_image(w,provision,image) {
                result = sqlite::Outcome.Rejected;
            } else if provision {
                let db,ok = sqlite::catalog_base(image[..],target);
                if !ok || db.pages < sqlite::root_count(target) || !writable || !write_log {
                    result = sqlite::Outcome.Rejected;
                }
            }
            if result == sqlite::Outcome.Recovered {
                let ok = if provision { resume_suffix(r,w,length,mx,target,true) }
                    else { index_inflight(w,length) };
                if ok { region.append(w.region[..]); }
                else { result = sqlite::Outcome.Rejected; }
            }
        } else if !read_extent(r.db,sqlite::MAX_IMAGE,base) || !read_generation(r.log,length,log)
            || sqlite::recover_index(base[..],log[..],image,region,provision).len != 0 {
            result = sqlite::Outcome.Rejected;
        } else if provision && (!write_log || !writable || !resume_catalog(r,base[..],log,image,region,target)) {
            result = sqlite::Outcome.Rejected;
        }
        if result != sqlite::Outcome.Recovered { let _ = end_read(r); return result; }
        if !map_index(r,region.len,true,observer) {
            result = sqlite::Outcome.Failed;
        } else if !rebuild_region(r,region[..],observer) || !share_owner(r) {
            result = sqlite::Outcome.Failed;
        } else {
            r.may_backfill = writable;
            observer.phase("ready",0);
            return sqlite::Outcome.Recovered;
        }
    }
    if !end_read(r) { return sqlite::Outcome.Failed; }
    return result;
}

fn copy_lookup(r: const WalReader&, region: const u8[:], start: i64, stop: i64) -> bool {
    if start < 136 || stop > region.len || start >= stop { return false; }
    // Headers are still invalid. Verify every byte before publishing
    // either header, including stale entries beyond the last frame.
    var check: u8[SHM_SIZE] = [0;SHM_SIZE];
    var pos = start;
    while pos < stop {
        let n = min(stop-pos,SHM_SIZE);
        let expected = region[pos..pos+n];
        if linux::write_region(r.region,pos,expected) != 0
            || linux::read_region(r.region,pos,check[..n]) != 0
            || check[..n] != expected { return false; }
        pos += n;
    }
    return true;
}

// Only a provisioning owner may discard an unfinished append.
// The recovered image must already have a valid complete catalog. Require a
// strict scan through every full frame, including the uncommitted suffix.
// A checksum failure, stale generation or unsupported shape needs review.
fn unfinished_append(log: const u8[:], pages: i64, mx: i64, target: sqlite::Target) -> bool {
    var end = sqlite::WalBoundary {};
    if sqlite::scan_wal(log,end).len != 0 || end.width != sqlite::PAGE_SIZE
        || end.commit != mx || end.tail >= sqlite::FRAME_SIZE { return false; }
    return unfinished_cells(log[32+mx*sqlite::FRAME_SIZE..],log[16..24],pages,target,target == sqlite::Target.Cache);
}

fn unfinished_cells(tail: const u8[:], salts: const u8[:], pages: i64, target: sqlite::Target, window: bool, allow_commit: bool = false) -> bool {
    let count = (tail.len+sqlite::FRAME_SIZE-1)/sqlite::FRAME_SIZE;
    let limit = if window { WINDOW_LIMIT } else { sqlite::MAX_PAGER_PAGES };
    let budget = if target == sqlite::Target.Cache { sqlite::CACHE_DIRTY } else { sqlite::WINDOW_DIRTY };
    if count < 1 || count > (if window { budget } else { sqlite::MAX_PAGER_PAGES }) { return false; }
    var extent = pages;
    var memory = false;
    for i in count {
        let pos = i*sqlite::FRAME_SIZE;
        let frame = tail[pos..min(pos+sqlite::FRAME_SIZE,tail.len)];
        if frame.len < 4 {
            for b in frame { if b != 0 { return false; } }
            return true;
        }
        let n: i64 = binary::u32be(frame,0);
        // A window always needs the last slot for page one. Even a
        // checksummed non-commit at that position cannot be our append.
        if window && i+1 == budget && n != 1 { return false; }
        if !sqlite::live_page(n) || n > limit || n > sqlite::next_page(extent) { return false; }
        for j in i { if binary::u32be(tail,j*sqlite::FRAME_SIZE) == n { return false; } }
        if target == sqlite::Target.Control && n >= 6 && n <= 8 { return false; }
        // A shard append starts with the shared floor. A cold Memory
        // append continues with state or metadata, then its related roots.
        // Never mix KV and Memory pages or widen live reset authority.
        if target != sqlite::Target.Control && i == 0 && n != 2
            && !(window && target == sqlite::Target.Cache && n > 3) { return false; }
        if target == sqlite::Target.Shard {
            if i == 1 && !allow_commit && (n == 5 || n == 7) { memory = true; }
            if memory && (n == 3 || n == 4) { return false; }
            if !memory && n >= 5 && n <= 12 { return false; }
        }
        extent = max(extent,n);
        // A live TRUNCATE may see a complete but unpublished commit.
        // Cold recovery must never discard a complete page-one frame.
        var expected: u8[4] = [0;4];
        if n == 1 {
            if i+1 != count || (frame.len == sqlite::FRAME_SIZE && !allow_commit) { return false; }
            sqlite::put32(expected[..],0,extent);
        }
        if frame[4..min(8,frame.len)] != expected[..min(4,frame.len-4)] { return false; }
        if frame.len > 8 && frame[8..min(16,frame.len)] != salts[..min(8,frame.len-8)] { return false; }
    }
    return true;
}

// Called with exclusive DMS, WRITE, CKPT, RECOVER and WAL readers.
// An unfinished DDL additionally requires exact deterministic bytes.
fn resume_catalog(r: WalReader&, base: const u8[:], log: u8[>..]&, image: u8[>..]&, region: u8[>..]&, target: sqlite::Target) -> bool {
    let db,ok = sqlite::catalog_base(image[..],target);
    if !ok || db.pages == 0 { return false; }
    let complete = db.pages >= sqlite::root_count(target);
    if log.len == 0 { return true; }
    let mx: i64 = binary::u32le(region[..],16);
    let keep = if mx == 0 { 0 } else { 32+mx*sqlite::FRAME_SIZE };
    if log.len == keep { return true; }
    // recover_index already validated any partial generation header.
    if complete {
        if log.len > 32 && !unfinished_append(log[..],db.pages,mx,target) { return false; }
    } else if log.len >= 32 {
        let start = max(32,keep);
        var frames: u8[>..] = [];
        if start > log.len || sqlite::encode_frames(sqlite::Catalog { target: target },image[..],sqlite::verified_seed(log[..start]),frames).len != 0
            || log.len-start >= frames.len || frames[..log.len-start] != log[start..] { return false; }
    }
    if !trim_tail(r,keep) { return false; }
    log.resize(keep,0);
    image.clear();
    region.clear();
    return sqlite::recover_index(base,log[..],image,region,true).len == 0;
}

// A non-provisioning first owner has no authority to shorten the file.
// Like stock, index each complete valid frame past the last commit, but
// preserve the committed mxFrame, database size, checksum and read marks.
fn index_inflight(w: Window&, length: i64) -> bool {
    let f = sqlite::FRAME_SIZE;
    let start = 32+w.mx*f;
    if length < start || length-start > sqlite::CACHE_DIRTY*f { return false; }
    let count = (length-start)/f;
    if count == 0 { return true; }
    var sum = sqlite::WalSum { a: w.a as u32, b: w.b as u32, big: (w.head[3]&1) != 0 };
    w.region.resize(sqlite::index_bytes(w.mx+count),0);
    var frame: u8[4120] = [0;4120];
    for i in count {
        if !read_exact(w.wal,start+i*f,frame[..]) || binary::u32be(frame[..],4) != 0
            || frame[8..16] != w.head[16..24] { return false; }
        sqlite::accumulate(sum,frame[..8]);
        sqlite::accumulate(sum,frame[24..]);
        let n: i64 = binary::u32be(frame[..],0);
        if !sqlite::matches_sum(sum,frame[..],16) || !sqlite::live_page(n) { return false; }
        let addr = sqlite::frame_address(w.mx+i+1);
        let pos = addr.region*SHM_SIZE;
        if sqlite::index_entry(w.region[pos..pos+SHM_SIZE],addr,n) < 0 { return false; }
    }
    return true;
}
