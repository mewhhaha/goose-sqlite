// PASSIVE never waits for WRITE. Hold CKPT from the initial snapshot
// through release of reader zero. Only an existing live owner may attach.
namespace pager_linux;
import sqlite.live_checkpoint;
import sqlite.wal_index;
import sqlite.pager;
import linux.file;
import linux.lock;
import linux.shared;
import std;
import binary;

struct Progress {
    frames: i64 = -1,
    backfilled: i64 = -1,
}

fn commit_boundary(log: const u8[:], frame: i64) -> bool {
    if frame == 0 { return true; }
    return frame > 0 && frame <= (log.len-32)/sqlite::FRAME_SIZE
        && binary::u32be(log,36+(frame-1)*sqlite::FRAME_SIZE) != 0;
}

// Unlocked marks are hints. Only a conflicting kernel lock limits the
// checkpoint. Readers may be concurrently acquiring a more recent mark.
fn reader_limit(r: const WalReader&, log: const u8[:], mx: i64) -> i64 {
    var safe = mx;
    for slot in 1..5 {
        let mark = linux::load_acquire(r.region,100+4*slot);
        if mark < 0 { return -1; }
        if mark >= safe { continue; }
        if !commit_boundary(log,mark) { return -1; }
        let lock = linux::lock_exclusive(r.shm,WAL_READ+slot,1);
        if linux::lock_busy(lock) { safe = mark; continue; }
        if lock != 0 { return -1; }
        let value = if slot == 1 { safe } else { 0xffffffff };
        let ok = publish_word(r,100+4*slot,value as u32);
        if linux::unlock(r.shm,WAL_READ+slot,1) != 0 || !ok { return -1; }
    }
    return safe;
}

// A spilling writer may have populated slots beyond the captured end.
// Every committed page number and hash entry must still match the disk.
fn hash_matches(r: const WalReader&, buf: const u8[:], off: i64, visible: i64) -> bool {
    let capacity = if off == 0 { sqlite::FIRST_REGION_FRAMES } else { sqlite::REGION_FRAMES };
    for i in 4096..8192 {
        let pos = off+i*4;
        let word = linux::load_acquire(r.region,pos);
        if word < 0 { return false; }
        for j in 2 {
            let actual = (word >> (16*j)) & 65535;
            let expected = binary::u16le(buf,pos+j*2);
            if actual != expected && (expected != 0 || actual <= visible || actual > capacity) {
                return false;
            }
        }
    }
    return true;
}

fn prefix_matches(r: const WalReader&, region: const u8[:], mx: i64) -> bool {
    if region[12..40] != r.header[12..40] || region.len != sqlite::index_bytes(mx) { return false; }
    for i in mx {
        let offset = sqlite::directory_offset(i+1);
        if linux::load_acquire(r.region,offset) != binary::u32le(region,offset) { return false; }
    }
    // A later frame's slot is invisible only in its own region. Hash
    // entries restart at 1, whereas reader marks always count globally.
    let last = sqlite::frame_address(mx);
    for i in (last.region+1) {
        let full = if i == 0 { sqlite::FIRST_REGION_FRAMES } else { sqlite::REGION_FRAMES };
        let visible = if i == last.region { last.local_frame } else { full };
        if !hash_matches(r,region,i*SHM_SIZE,visible) { return false; }
    }
    return true;
}

fn passive_locked<S>(r: WalReader&, report: Progress&, observer: S&) -> Checkpoint {
    if !index_header(r.region,r.header[..]) { return Checkpoint.Refused; }
    let mx: i64 = binary::u32le(r.header[..],16);
    let prior = linux::load_acquire(r.region,96);
    let attempted = linux::load_acquire(r.region,128);
    if mx > sqlite::LIVE_FRAMES || prior < 0 || prior > mx
        || attempted < prior || attempted > mx || linux::load_acquire(r.region,100) != 0 {
        return Checkpoint.Refused;
    }
    // Recheck after sampling the counters. A previously complete generation
    // might have been reset between the header and nBackfill loads.
    if !consistent(r,mx) { return Checkpoint.Refused; }
    report = Progress { frames: mx, backfilled: prior };
    if prior == mx { return Checkpoint.Complete; }
    // CKPT and prior < mx pin the generation. A writer can extend the
    // index concurrently. Map the captured prefix only and never grow it.
    if !map_index(r,sqlite::index_bytes(mx),false,observer) { return Checkpoint.Refused; }
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var region: u8[>..] = [];
    log.resize(32+mx*sqlite::FRAME_SIZE,0);
    let n,rc = linux::read_at(r.log,0,log[..]);
    if rc != 0 || n != log.len || !commit_boundary(log[..],prior)
        || !read_extent(r.db,4096*sqlite::MAX_SHARD_PAGES,base)
        || sqlite::recover_index(base[..],log[..],image,region).len != 0
        || !backfill_extent(base[..],image[..]) || !prefix_matches(r,region[..],mx) {
        return Checkpoint.Refused;
    }
    observer.phase("captured",0);
    let safe = reader_limit(r,log[..],mx);
    if safe < 0 { return Checkpoint.Refused; }
    if safe <= prior { return Checkpoint.Complete; }
    let zero = linux::lock_exclusive(r.shm,WAL_READ,1);
    if linux::lock_busy(zero) { return Checkpoint.Complete; }
    if zero != 0 { return Checkpoint.Failed; }
    let plan = Backfill { frames: mx, prior: prior, safe: safe };
    let result = write_back(r,base,image[..],region[..],plan,observer);
    if linux::unlock(r.shm,WAL_READ,1) != 0 { return Checkpoint.Failed; }
    if result == Checkpoint.Complete { report.backfilled = safe; }
    return result;
}

fn passive<S>(dir: const linux::Directory&, name: const u8[:], report: Progress&,
              observer: S&) -> Checkpoint {
    if name.len > 247 || !linux::leaf(name) { return Checkpoint.Refused; }
    var r = WalReader {};
    var result = Checkpoint.Refused;
    if attach_live(r,dir,name,true,false,true) && journal_absent(dir,name)
        && separate_files(r.db,r.log) && separate_files(r.db,r.shm) && separate_files(r.log,r.shm) {
        let lock = linux::lock_exclusive(r.shm,WAL_CKPT,1);
        if lock == 0 {
            result = passive_locked(r,report,observer);
            if linux::unlock(r.shm,WAL_CKPT,1) != 0 { result = Checkpoint.Failed; }
        } else { result = if linux::lock_busy(lock) { Checkpoint.Busy } else { Checkpoint.Failed }; }
    }
    if !end_read(r) { return Checkpoint.Failed; }
    return result;
}
