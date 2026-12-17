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

// Never wait for one lock while holding another. Take all WAL readers
// before backfill. This intentionally forgoes partial progress on BUSY.
fn attempt_reset<S>(c: Connection&, hook: S&) -> sqlite::Outcome {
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
    if names_match(c) && pager_linux::index_header(c.reader.region,c.reader.header[..]) {
        let mx: i64 = binary::u32le(c.reader.header[..],16);
        let extent = if mx == 0 { pager_linux::empty_extent(c.reader) }
            else { pager_linux::append_extent(c.reader,mx) >= 0 };
        let first = if extent && linux::load_acquire(c.reader.region,96) == mx { 1 } else { 0 };
        let start = pager_linux::WAL_READ + first;
        let lock = linux::lock_exclusive(c.reader.shm,start,5-first);
        if lock == 0 {
            if extent {
                result = pager_linux::backfill_and_reset(c.reader,hook,c.target);
            } else if c.target == sqlite::Target.None || c.target == sqlite::Target.Shard {
                result = pager_linux::settle_shard(c.reader,mx,hook);
                if result == sqlite::Outcome.Recovered {
                    result = pager_linux::backfill_and_reset(c.reader,hook,c.target);
                    if result == sqlite::Outcome.Rejected { result = sqlite::Outcome.Uncertain; }
                }
            }
            if linux::unlock(c.reader.shm,start,5-first) != 0 { result = sqlite::Outcome.Uncertain; }
        } else { result = pager_linux::lock_status(lock); }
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
        let result = attempt_reset(c,hook);
        if result == sqlite::Outcome.Committed { return 0; }
        if result == sqlite::Outcome.Busy {
            if !pager_linux::busy_delay(wait) { return -2; }
            continue;
        }
        if result != sqlite::Outcome.Rejected { close(c.db); }
        return -1;
    }
}
