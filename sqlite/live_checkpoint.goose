// Same-size quiescent and reader-limited backfill. No resize or log reuse.
// A recovered lease retains SHARED on the database and on the DMS byte.
namespace pager_linux;
import sqlite.live_recover;
import sqlite.wal_index;
import sqlite.pager;
import linux.file;
import linux.lock;
import linux.shared;
import binary;
import std;

enum Checkpoint { Complete, Busy, Refused, Failed }

struct Backfill {
    frames: i64,
    prior: i64,
    safe: i64,
}

// CKPT serializes progress. While prior < frames, no writer may reset
// this generation. A stock writer may still publish a newer commit.
fn same_generation(r: const WalReader&, plan: Backfill) -> bool {
    var now: u8[48] = [0; 48];
    return index_header(r.region,now[..]) && now[32..40] == r.header[32..40]
        && binary::u32le(now[..],16) >= plan.frames
        && linux::load_acquire(r.region,96) == plan.prior;
}

fn write_back<S>(r: const WalReader&, base: u8[:], image: const u8[:], region: const u8[:],
                 plan: Backfill, observer: S&) -> Checkpoint {
    let pages = image.len/4096;
    var latest: i64[>..] = [];
    latest.resize(pages,0);
    for i in plan.frames {
        let page: i64 = binary::u32le(region,sqlite::frame_address(i+1).page_offset);
        if page < 1 || page > pages { return Checkpoint.Refused; }
        latest[page-1] = i+1;
    }
    // SQLite's iterator deduplicates through mxFrame BEFORE applying the
    // reader limit. An older shadowed page must not be copied in its place.
    for frame,i in latest {
        let off = i*4096;
        if frame <= plan.prior && base[off..off+4096] != image[off..off+4096] { return Checkpoint.Refused; }
        if frame > plan.prior && frame <= plan.safe {
            copy_from(base[off..off+4096],image[off..off+4096]);
        }
    }
    if !same_generation(r,plan) || !publish_word(r,128,plan.safe as u32) { return Checkpoint.Failed; }
    linux::shared_barrier();
    observer.phase("attempt",0);
    if linux::sync(r.log) != 0 { return Checkpoint.Failed; }
    observer.phase("logsync",0);
    // The scanner already resolved the last committed frame for each
    // page. Finish with the database header and its change counter.
    for i in pages {
        let index = (i+1)%pages;
        if latest[index] <= plan.prior || latest[index] > plan.safe { continue; }
        let off = index*4096;
        let n,rc = linux::write_at(r.db,off,image[off..off+4096]);
        if rc != 0 || n != 4096 { return Checkpoint.Failed; }
        observer.phase("page",index+1);
    }
    if linux::sync(r.db) != 0 { return Checkpoint.Failed; }
    observer.phase("dbsync",0);
    var check: u8[>..] = [];
    if !read_extent(r.db,image.len,check) || check[..] != base || !same_generation(r,plan) {
        return Checkpoint.Failed;
    }
    linux::shared_barrier();
    if !publish_word(r,96,plan.safe as u32) { return Checkpoint.Failed; }
    observer.phase("complete",0);
    return Checkpoint.Complete;
}

fn checkpoint_locked<S>(r: const WalReader&, observer: S&) -> Checkpoint {
    let mx: i64 = binary::u32le(r.header[..],16);
    if mx < 1 || mx > sqlite::FIRST_REGION_FRAMES || !consistent(r,mx)
        || linux::load_acquire(r.region,96) != 0 || linux::load_acquire(r.region,128) != mx
        || !exact_length(r,mx) { return Checkpoint.Refused; }
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var region: u8[>..] = [];
    if !read_extent(r.db,4096*sqlite::MAX_SHARD_PAGES,base)
        || !read_extent(r.log,sqlite::REGION_WAL_LIMIT,log)
        || sqlite::recover_index(base[..],log[..],image,region).len != 0
        || image.len != base.len || region[..48] != r.header[..] || !lookup_matches(r,region[..]) {
        return Checkpoint.Refused;
    }
    let plan = Backfill { frames: mx, prior: 0, safe: mx };
    return write_back(r,base[..],image[..],region[..],plan,observer);
}

// Zero-wait: acquire WRITE and CKPT together, then exclude every reader,
// including database-only slot zero. A new opener cannot read the base
// midway through a copy. Leave every WAL byte and lookup entry unchanged.
fn checkpoint<S>(r: const WalReader&, observer: S&) -> Checkpoint {
    if !r.may_backfill || r.pinned || r.slot >= 0 || r.region.token == 0 { return Checkpoint.Refused; }
    let control = linux::lock_exclusive(r.shm,WAL_WRITE,2);
    if control != 0 { return if linux::lock_busy(control) { Checkpoint.Busy } else { Checkpoint.Failed }; }
    var result = Checkpoint.Failed;
    let readers = linux::lock_exclusive(r.shm,WAL_READ,5);
    if readers == 0 {
        result = checkpoint_locked(r,observer);
        if linux::unlock(r.shm,WAL_READ,5) != 0 { result = Checkpoint.Failed; }
    } else if linux::lock_busy(readers) { result = Checkpoint.Busy; }
    if linux::unlock(r.shm,WAL_WRITE,2) != 0 { return Checkpoint.Failed; }
    return result;
}
