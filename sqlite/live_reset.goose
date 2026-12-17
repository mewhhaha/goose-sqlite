// Sole-owner TRUNCATE after complete backfill. Reconstruct all state
// under exclusive DMS and never infer durability from stale SHM counters.
namespace pager_linux;
import sqlite.live_recover;
import sqlite.live_passive;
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

fn truncate_locked<S>(r: WalReader&, observer: S&) -> sqlite::Outcome {
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var region: u8[>..] = [];
    if !read_extent(r.db,4096*sqlite::MAX_SHARD_PAGES,base)
        || !read_extent(r.log,sqlite::LIVE_WAL_LIMIT,log)
        || sqlite::recover_index(base[..],log[..],image,region).len != 0
        || base[..] != image[..] { return sqlite::Outcome.Rejected; }
    let mx: i64 = binary::u32le(region[..],16);
    if mx == 0 || log.len != 32+mx*sqlite::FRAME_SIZE { return sqlite::Outcome.Rejected; }
    observer.phase("verified",0);
    if !restart_header(region[..]) || !map_index(r,region.len,true,observer) || linux::sync(r.log) != 0 {
        return sqlite::Outcome.Failed;
    }
    observer.phase("logsync",0);
    if linux::sync(r.db) != 0 { return sqlite::Outcome.Failed; }
    observer.phase("dbsync",0);
    // An interrupted paired-header publication cannot be consumed before
    // the next first owner rebuilds. The database is already durable.
    if !rebuild_region(r,region[..],observer) { return sqlite::Outcome.Failed; }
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

// Under sole DMS and all eight WAL locks, the same generation survives
// both stages. Never reset on claimed backfill progress alone.
fn backfill_and_reset<S>(r: WalReader&, observer: S&) -> sqlite::Outcome {
    if !r.may_backfill || r.pinned || r.slot >= 0 || !index_header(r.region,r.header[..]) {
        return sqlite::Outcome.Rejected;
    }
    let mx: i64 = binary::u32le(r.header[..],16);
    if mx > sqlite::LIVE_FRAMES || !consistent(r,mx)
        || (mx == 0 && !empty_extent(r)) || (mx > 0 && !exact_length(r,mx)) {
        return sqlite::Outcome.Rejected;
    }
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var region: u8[>..] = [];
    if !read_extent(r.db,4096*sqlite::MAX_SHARD_PAGES,base)
        || !read_extent(r.log,sqlite::LIVE_WAL_LIMIT,log,true)
        || sqlite::recover_index(base[..],log[..],image,region).len != 0
        || !backfill_extent(base[..],image[..]) || !observer.accept(image[..]) {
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
    return truncate_locked(r,observer);
}
