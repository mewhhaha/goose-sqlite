// First owner only. A shared DMS owner could still have a private page
// cache or an active snapshot. Never rebuild underneath such an owner.
namespace pager_linux;
import sqlite.live_write;
import sqlite.wal_index;
import linux.file;
import linux.lock;
import linux.shared;
import binary;
import std;

fn separate_files(a: const linux::File&, b: const linux::File&) -> bool {
    var left = linux::FileStat {};
    var right = linux::FileStat {};
    return linux::stat(a,left) == 0 && linux::stat(b,right) == 0
        && (left.device != right.device || left.inode != right.inode);
}

fn lock_status(rc: i64) -> sqlite::Outcome {
    return if linux::lock_busy(rc) { sqlite::Outcome.Busy } else { sqlite::Outcome.Failed };
}

fn first_owner(r: WalReader&, dir: const linux::Directory&, name: const u8[:], writable: bool, reset: bool = false) -> sqlite::Outcome {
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
    let opened_log = if reset { linux::open_file(dir,path[..],r.log) }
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

fn recovery_extent(r: WalReader&) -> bool {
    var info = linux::FileStat {};
    if linux::stat(r.shm,info) != 0 { return false; }
    if info.size == 0 {
        if linux::truncate(r.shm,SHM_SIZE) != 0 { return false; }
    } else if info.size != SHM_SIZE { return false; }
    return linux::map_shared(r.shm,0,SHM_SIZE,true,r.region) == 0;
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

// On success the caller owns a live DMS lease, released with end_read.
// It must acquire a fresh reader pin before performing any new reads.
fn recover_live<S>(r: WalReader&, dir: const linux::Directory&, name: const u8[:],
                   observer: S&, writable: bool = false) -> sqlite::Outcome {
    if r.db.handle != 0 || r.region.token != 0 { return sqlite::Outcome.Rejected; }
    var result = first_owner(r,dir,name,writable);
    if result == sqlite::Outcome.Recovered {
        observer.phase("exclusive",0);
        var base: u8[>..] = [];
        var log: u8[>..] = [];
        var image: u8[>..] = [];
        var region: u8[>..] = [];
        if !read_extent(r.db,sqlite::MAX_IMAGE,base) || !read_extent(r.log,sqlite::REGION_WAL_LIMIT,log,true)
            || sqlite::recover_index(base[..],log[..],image,region).len != 0 {
            result = sqlite::Outcome.Rejected;
        } else if !recovery_extent(r) || !rebuild_region(r,region[..],observer) || !share_owner(r) {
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
    if region.len != SHM_SIZE { return false; }
    for i in start..stop {
        if i == 30 || i == 31 { continue; }
        if !publish_word(r,i*4,binary::u32le(region,i*4)) { return false; }
    }
    return true;
}

fn journal_absent(dir: const linux::Directory&, name: const u8[:]) -> bool {
    var path: u8[>..] = [];
    path.append(name);
    path.append("-journal");
    var undo = linux::File {};
    let journal = linux::open_readonly(dir,path[..],undo);
    if journal == 0 { let _ = linux::close(undo); }
    return journal == -2;
}
