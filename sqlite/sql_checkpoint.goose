// Quiescent TRUNCATE for an explicitly checkpoint-enabled state shard.
// The original SHARED database lease spans both the copy and the reset.
namespace ddsql;
import sqlite.sql_owner;
import sqlite.sql_observer;
import sqlite.live_reset;
import linux.lock;
import linux.file;
import std;

struct CheckpointHook {}
fn phase(h: CheckpointHook&, label: const u8[:], n: i64) {}
fn accept(h: CheckpointHook&, image: const u8[:]) -> bool {
    let db,err = sqlite::parse_header(image,true);
    return err.len == 0 && sqlite::shard_layout(db) && sqlite::persisted_floor(db) >= 0;
}

fn still_named(dir: const linux::Directory&, path: const u8[:], original: const linux::File&) -> bool {
    var f = linux::File {};
    if linux::open_readonly(dir,path,f) != 0 { return false; }
    let ok = identical(f,original);
    return linux::close(f) == 0 && ok;
}

fn names_match(c: const Connection&) -> bool {
    let name = c.name[..c.name_len];
    if !pager_linux::journal_absent(c.dir,name) || !still_named(c.dir,name,c.reader.db) { return false; }
    var path: u8[>..] = [];
    path.append(name);
    path.append("-wal");
    if !still_named(c.dir,path[..],c.reader.log) { return false; }
    path.clear();
    path.append(name);
    path.append("-shm");
    return still_named(c.dir,path[..],c.reader.shm);
}

fn exclusive_checkpoint(c: Connection&) -> sqlite::Outcome {
    var wait = pager_linux::BusyWait {};
    loop {
        let dms = linux::lock_exclusive(c.reader.shm,pager_linux::WAL_DMS,1);
        if dms == 0 { break; }
        if !linux::lock_busy(dms) { return sqlite::Outcome.Failed; }
        if !pager_linux::busy_delay(wait) { return sqlite::Outcome.Busy; }
    }
    let lock = linux::lock_exclusive(c.reader.shm,pager_linux::WAL_WRITE,8);
    var result = sqlite::Outcome.Rejected;
    if lock == 0 {
        if names_match(c) {
            var hook = CheckpointHook {};
            result = pager_linux::backfill_and_reset(c.reader,hook);
        }
        if linux::unlock(c.reader.shm,pager_linux::WAL_WRITE,8) != 0 { return sqlite::Outcome.Uncertain; }
    } else { result = pager_linux::lock_status(lock); }
    // A failed reset may have invalidated the index. Retire the entire
    // owner without downgrading so a fresh opener recovers from disk.
    if result == sqlite::Outcome.Uncertain || result == sqlite::Outcome.Failed { return result; }
    if linux::lock_shared(c.reader.shm,pager_linux::WAL_DMS,1) != 0 { return sqlite::Outcome.Uncertain; }
    return result;
}

fn checkpoint_owner(c: Connection&) -> i64 {
    if !c.writable || !c.reader.may_backfill || c.memory < 0 || c.observer.failed { return -1; }
    if c.active || c.stmt != 0 || c.observer.sampling || c.observer.pending != 0 || c.memory != 0 { return -2; }
    // Only this serialized owner's idle auxiliary lease may be parked.
    // The primary DMS lock stays held throughout, including busy returns.
    let observed = c.observer.reader.shm.handle != 0;
    if observed && linux::unlock(c.observer.reader.shm,pager_linux::WAL_DMS,1) != 0 {
        close(c.db);
        return -1;
    }
    let result = exclusive_checkpoint(c);
    if result == sqlite::Outcome.Failed || result == sqlite::Outcome.Uncertain
        || (observed && linux::lock_shared(c.observer.reader.shm,pager_linux::WAL_DMS,1) != 0) {
        close(c.db);
        return -1;
    }
    if result == sqlite::Outcome.Committed { return 0; }
    return if result == sqlite::Outcome.Busy { -2 } else { -1 };
}
