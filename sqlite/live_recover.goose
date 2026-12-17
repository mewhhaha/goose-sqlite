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

fn rebuild_region<S>(r: WalReader&, region: const u8[:], observer: S&) -> bool {
    // Invalidate both copies before touching payload. Bytes 120..127 are
    // reserved for OS locks. Never overwrite them through a mapped view.
    if !publish_word(r,12,0) || !publish_word(r,60,0) { return false; }
    linux::shared_barrier();
    observer.phase("invalid",0);
    if !copy_lookup(r,region,24,4096) { return false; }
    observer.phase("directory",0);
    if !copy_lookup(r,region,4096,8192) { return false; }
    observer.phase("lookup",0);
    if region.len > SHM_SIZE {
        if !copy_lookup(r,region,8192,region.len/4) { return false; }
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

// Under exclusive DMS, inspect the last frame only to choose a scanner.
// Validate the complete checksum chain before trusting any supplied size.
fn large_commit(file: const linux::File&) -> bool {
    var info = linux::FileStat {};
    var size: u8[4] = [0;4];
    return linux::stat(file,info) == 0 && info.size >= 32+sqlite::FRAME_SIZE
        && info.size <= sqlite::LIVE_WAL_LIMIT && (info.size-32)%sqlite::FRAME_SIZE == 0
        && read_exact(file,info.size-sqlite::FRAME_SIZE+4,size[..])
        && binary::u32be(size[..],0) > sqlite::MAX_PAGER_PAGES;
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
        if large_base(r.db) || large_commit(r.log) {
            var info = linux::FileStat {};
            var w = Window { db: r.db, wal: r.log, .. };
            if linux::stat(r.log,info) != 0 || info.size < 0 || info.size > sqlite::LIVE_WAL_LIMIT
                || (info.size != 0 && (info.size < 32+sqlite::FRAME_SIZE || (info.size-32)%sqlite::FRAME_SIZE != 0))
                || !scan_window(w,if info.size == 0 { 0 } else { (info.size-32)/sqlite::FRAME_SIZE },"")
                || !window_catalog(w,target) { result = sqlite::Outcome.Rejected; }
            else { region.append(w.region[..]); }
        } else if !read_extent(r.db,sqlite::MAX_IMAGE,base) || !read_extent(r.log,sqlite::LIVE_WAL_LIMIT,log,true)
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
    if stop*4 > region.len { return false; }
    for i in start..stop {
        if i == 30 || i == 31 { continue; }
        if !publish_word(r,i*4,binary::u32le(region,i*4)) { return false; }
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
    let count = end.frames-mx+(if end.tail == 0 { 0 } else { 1 });
    if count < 1 || count > sqlite::MAX_PAGER_PAGES { return false; }
    var extent = pages;
    var seen: u8[sqlite::MAX_PAGER_PAGES] = [0;sqlite::MAX_PAGER_PAGES];
    for i in count {
        let pos = 32+(mx+i)*sqlite::FRAME_SIZE;
        let frame = log[pos..min(pos+sqlite::FRAME_SIZE,log.len)];
        if frame.len < 4 {
            for b in frame { if b != 0 { return false; } }
            return true;
        }
        let n: i64 = binary::u32be(frame,0);
        if n < 1 || n > sqlite::MAX_PAGER_PAGES || n > extent+1
            || seen[n-1] != 0 { return false; }
        if target == sqlite::Target.Control && n >= 6 && n <= 8 { return false; }
        // Mutable transactions start on the KV floor or cache table.
        // A Memory transaction may share the floor, but never grant
        // recovery over frames for unrelated state tables.
        if target != sqlite::Target.Control && i == 0 && n != 2 { return false; }
        if target == sqlite::Target.Shard && n >= 5 && n <= 12 { return false; }
        seen[n-1] = 1;
        extent = max(extent,n);
        // Only the final, incomplete page-one frame may name a commit.
        var expected: u8[4] = [0;4];
        if n == 1 {
            if frame.len == sqlite::FRAME_SIZE { return false; }
            sqlite::put32(expected[..],0,extent);
        }
        if frame[4..min(8,frame.len)] != expected[..min(4,frame.len-4)] { return false; }
        if frame.len > 8 && frame[8..min(16,frame.len)] != log[16..min(24,frame.len+8)] { return false; }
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
        if start > log.len || sqlite::encode_frames(sqlite::Catalog { target: target },image[..],log[..start],frames).len != 0
            || log.len-start >= frames.len || frames[..log.len-start] != log[start..] { return false; }
    }
    if linux::lock_exclusive(r.shm,WAL_READ,1) != 0 { return false; }
    let trimmed = linux::truncate(r.log,keep) == 0 && linux::sync(r.log) == 0;
    if linux::unlock(r.shm,WAL_READ,1) != 0 || !trimmed { return false; }
    log.resize(keep,0);
    image.clear();
    region.clear();
    return sqlite::recover_index(base,log[..],image,region,true).len == 0;
}
