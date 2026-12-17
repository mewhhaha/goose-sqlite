// Quiescent and reader-limited backfill. Never shrink or recycle the WAL.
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
fn backfill_end(r: const WalReader&, plan: Backfill) -> i64 {
    var now: u8[48] = [0; 48];
    if !index_header(r.region,now[..]) || now[32..40] != r.header[32..40]
        || linux::load_acquire(r.region,96) != plan.prior { return -1; }
    let frames: i64 = binary::u32le(now[..],16);
    return if frames >= plan.frames { frames } else { -1 };
}

fn backfill_extent(base: const u8[:], image: const u8[:], provisioning: bool = false) -> bool {
    return backfill_size(base.len,image,provisioning);
}

fn backfill_size(size: i64, image: const u8[:], provisioning: bool) -> bool {
    if image.len == size { return true; }
    // Initial DD migration can extend a verified catalog prefix.
    // The WAL scanner requires committed frames for every missing page.
    if size >= 4096 && size < image.len {
        let db,err = sqlite::parse_header(image,true);
        if err.len != 0 { return false; }
        if sqlite::control_layout(db) { return true; }
        if size < 12*4096 {
            return provisioning && (sqlite::cache_layout(db) || sqlite::shard_layout(db));
        }
    }
    return size >= 12*4096 && size < image.len
        && sqlite::state_size(image.len/4096);
}

fn write_back<S>(r: const WalReader&, base: u8[>..]&, image: const u8[:], region: const u8[:],
                 plan: Backfill, observer: S&) -> Checkpoint {
    let pages = image.len/4096;
    let previous = base.len;
    var latest: i64[>..] = [];
    latest.resize(pages,0);
    for i in plan.frames {
        let page: i64 = binary::u32le(region,sqlite::directory_offset(i+1));
        if page < 1 || page > pages { return Checkpoint.Refused; }
        latest[page-1] = i+1;
    }
    // SQLite's iterator deduplicates through mxFrame BEFORE applying the
    // reader limit. An older shadowed page must not be copied in its place.
    for frame,i in latest {
        let off = i*4096;
        if frame <= plan.prior {
            if off+4096 > previous || base[off..off+4096] != image[off..off+4096] {
                return Checkpoint.Refused;
            }
        } else if frame <= plan.safe {
            // Predict the actual extent of positional writes. A newer
            // version past the safe mark may leave a hole until catch-up.
            if off+4096 > base.len { base.resize(off+4096,0); }
            copy_from(base[off..off+4096],image[off..off+4096]);
        }
    }
    if backfill_end(r,plan) < 0 || !publish_word(r,128,plan.safe as u32) { return Checkpoint.Failed; }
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
    // Match SQLite's final size adjustment only at the current end.
    // New pages have already been written. Never pad a missing page,
    // truncate a newer extent, or size a partial copy to the latest end.
    if previous < image.len && plan.safe == plan.frames {
        let current = backfill_end(r,plan);
        if current < 0 || base.len != image.len { return Checkpoint.Failed; }
        if current == plan.frames {
            var info = linux::FileStat {};
            if linux::stat(r.db,info) != 0 || info.size != image.len { return Checkpoint.Failed; }
            observer.phase("sizing",0);
            if linux::truncate(r.db,image.len) != 0 { return Checkpoint.Failed; }
            observer.phase("sized",0);
        }
    }
    if linux::sync(r.db) != 0 { return Checkpoint.Failed; }
    observer.phase("dbsync",0);
    var check: u8[>..] = [];
    if !read_extent(r.db,image.len,check) || check[..] != base[..] || backfill_end(r,plan) < 0 {
        return Checkpoint.Failed;
    }
    linux::shared_barrier();
    if !publish_word(r,96,plan.safe as u32) { return Checkpoint.Failed; }
    observer.phase("complete",0);
    return Checkpoint.Complete;
}

fn checkpoint_locked<S>(r: const WalReader&, observer: S&) -> Checkpoint {
    let mx: i64 = binary::u32le(r.header[..],16);
    if mx < 1 || mx > sqlite::LIVE_FRAMES || !consistent(r,mx)
        || linux::load_acquire(r.region,96) != 0 || linux::load_acquire(r.region,128) != mx
        || !exact_length(r,mx) { return Checkpoint.Refused; }
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var region: u8[>..] = [];
    if !read_extent(r.db,4096*sqlite::MAX_PAGER_PAGES,base)
        || !read_extent(r.log,sqlite::LIVE_WAL_LIMIT,log)
        || sqlite::recover_index(base[..],log[..],image,region).len != 0
        || !backfill_extent(base[..],image[..]) || region[..48] != r.header[..] || !lookup_matches(r,region[..]) {
        return Checkpoint.Refused;
    }
    let plan = Backfill { frames: mx, prior: 0, safe: mx };
    return write_back(r,base,image[..],region[..],plan,observer);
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
