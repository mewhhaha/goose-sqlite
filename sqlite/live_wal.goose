// A stock owner maintains the WAL index. The reader opens both data files read-only.
// Optional mark allocation writes just one native u32 in the shared index.
namespace pager_linux;
import sqlite;
import sqlite.wal;
import sqlite.wal_layout;
import linux.file;
import linux.lock;
import linux.shared;
import binary;
import std;

const WAL_WRITE: i64 = 120;
const WAL_DMS: i64 = 128;
const WAL_READ: i64 = 123;
const WAL_CKPT: i64 = 121;
const SHM_SIZE: i64 = sqlite::REGION_BYTES;

// Owned by the caller or a connection slot. Never copy an open reader.
struct WalReader {
    db: linux::File = linux::File {},
    log: linux::File = linux::File {},
    shm: linux::File = linux::File {},
    region: linux::Region = linux::Region {},
    header: u8[48] = [0; 48],
    slot: i64 = -1, // 0 is held for a database-only snapshot
    pinned: bool = false,
    may_backfill: bool = false,
    allow_blank: bool = false,
}

fn release_pin(r: WalReader&) -> bool {
    if r.slot >= 0 && linux::unlock(r.shm, WAL_READ+r.slot, 1) != 0 { return false; }
    r.pinned = false;
    r.slot = -1;
    return true;
}

fn end_read(r: WalReader&) -> bool {
    r.may_backfill = false;
    r.allow_blank = false;
    var ok = true;
    if r.region.token != 0 && linux::unmap(r.region) != 0 { ok = false; }
    if !release_pin(r) { ok = false; }
    r.slot = -1;
    r.pinned = false;
    if r.shm.handle != 0 {
        if linux::unlock(r.shm, WAL_DMS, 1) != 0 { ok = false; }
        if linux::close(r.shm) != 0 { ok = false; }
    }
    if r.log.handle != 0 && linux::close(r.log) != 0 { ok = false; }
    if r.db.handle != 0 && linux::close(r.db) != 0 { ok = false; }
    return ok;
}

// Stock SQLite publishes copy two, a barrier, then copy one. Read in
// reverse order. The index is native-endian on the pinned Linux x64 target.
// Only exclusive split recovery requests a raw single copy (0 or 48).
// Keep acquire loads in this frame. Forwarding the borrowed output
// slice to another getter traps in standalone direct AOT at -O0.
fn valid_header_words(words: const u32[:]) -> bool {
    var a: i64 = 0;
    var b: i64 = 0;
    for k in 5 {
        a = (a + b + (words[k*2] as i64)) & 0xffffffff;
        b = (b + a + (words[k*2+1] as i64)) & 0xffffffff;
    }
    let flags = words[3];
    let is_init = flags & 0xff;
    let big_end = (flags >> 8) & 0xff;
    let width = flags >> 16;
    let mx = words[4];
    let pages = words[5];
    let empty = mx == 0 && pages == 0 && width == 0;
    if !empty && (width != 4096 || !sqlite::live_page(pages as i64)) { return false; }
    return words[0] == 3007000 && is_init == 1 && big_end <= 1
        && words[10] == (a as! u32) && words[11] == (b as! u32);
}

fn index_header(region: const linux::Region&, buf: u8[:], single: i64 = -1, guarded: bool = false) -> bool {
    // Both WRITE and CKPT are held shared. No stock publisher, recovery
    // or reset can change the copies. Keep the barrier, both reads and
    // the complete checksum. Never use a bulk copy for racing headers.
    if guarded {
        var second: u8[48] = [0;48];
        if single != -1 || buf.len != 48 || linux::read_region(region,0,buf) != 0 { return false; }
        linux::shared_barrier();
        return linux::read_region(region,48,second[..]) == 0 && buf == second[..] && valid_header(buf);
    }
    let offset = if single == 48 { 48 } else { 0 };
    var words: u32[12] = [0; 12];
    for i in 12 {
        let word = linux::load_acquire(region, offset+i*4);
        if word < 0 { return false; }
        words[i] = word as! u32;
        buf[i*4] = word as! u8;
        buf[i*4+1] = (word >> 8) as! u8;
        buf[i*4+2] = (word >> 16) as! u8;
        buf[i*4+3] = (word >> 24) as! u8;
    }
    if single >= 0 { return single == offset; }
    linux::shared_barrier();
    for i in 12 {
        if linux::load_acquire(region, 48+i*4) != (words[i] as i64) { return false; }
    }
    return valid_header_words(words[..]);
}

fn valid_header(buf: const u8[:]) -> bool {
    var sum = sqlite::WalSum { big: false, .. };
    sqlite::accumulate(sum, buf[..40]);
    // A fresh stock index on a reopened database can have no geometry
    // until its first frame. Require the base header to confirm it later.
    let mx = binary::u32le(buf,16);
    let pages = binary::u32le(buf,20);
    let width = binary::u16le(buf,14);
    let empty = mx == 0 && pages == 0 && width == 0;
    if !empty && (width != 4096 || !sqlite::live_page(pages)) { return false; }
    return binary::u32le(buf,0) == 3007000 && buf[12] == 1 && buf[13] <= 1
        && binary::u32le(buf,40) == sum.a
        && binary::u32le(buf,44) == sum.b;
}

fn attach_live(r: WalReader&, dir: const linux::Directory&, name: const u8[:], allocate: bool, writer: bool, backfill: bool) -> bool {
    return attach_files(r,dir,name,allocate,writer,backfill) && index_header(r.region,r.header[..]);
}

fn attach_files(r: WalReader&, dir: const linux::Directory&, name: const u8[:], allocate: bool, writer: bool, backfill: bool) -> bool {
    // Require an existing DMS owner before attaching and after taking our
    // shared lock. A detached index may need stock crash recovery.
    var path: u8[>..] = [];
    path.append(name);
    path.append("-shm");
    let db_open = if backfill { linux::open_file(dir,name,r.db) } else { linux::open_readonly(dir,name,r.db) };
    if db_open != 0
        || linux::lock_shared(r.db, 0x40000000, 1) != 0
        || linux::lock_shared(r.db, 0x40000002, 510) != 0
        || linux::unlock(r.db, 0x40000000, 1) != 0 { return false; }
    let opened = if allocate { linux::open_file(dir, path[..], r.shm) }
        else { linux::open_readonly(dir, path[..], r.shm) };
    if opened != 0
        || linux::lock_conflict(r.shm, WAL_DMS, 1) != 1
        || linux::lock_shared(r.shm, WAL_DMS, 1) != 0
        || linux::lock_conflict(r.shm, WAL_DMS, 1) != 1
        || linux::map_shared(r.shm, 0, SHM_SIZE, allocate, r.region) != 0 { return false; }
    path.clear();
    path.append(name);
    path.append("-wal");
    let opened_log = if writer { linux::open_file(dir, path[..], r.log) }
        else { linux::open_readonly(dir, path[..], r.log) };
    return opened_log == 0;
}

// Verify both WAL-index header copies still equal an already-validated 48-byte
// header without allocating/scattering a temporary byte buffer or recomputing
// its checksum. Preserves the exact load_acquire / shared_barrier protocol.
fn header_matches(region: const linux::Region&, expected: const u8[:], guarded: bool = false) -> bool {
    if expected.len != 48 { return false; }
    if guarded {
        var copy: u8[48] = [0; 48];
        if linux::read_region(region, 0, copy[..]) != 0 || copy[..] != expected { return false; }
        linux::shared_barrier();
        return linux::read_region(region, 48, copy[..]) == 0 && copy[..] == expected;
    }
    for i in 12 {
        let want: i64 = binary::u32le(expected, i * 4);
        if linux::load_acquire(region, i * 4) != want { return false; }
    }
    linux::shared_barrier();
    for i in 12 {
        let want: i64 = binary::u32le(expected, i * 4);
        if linux::load_acquire(region, 48 + i * 4) != want { return false; }
    }
    return true;
}

enum Pin { Pinned, Busy, Refused }

fn consistent(r: const WalReader&, mx: i64, guarded: bool = false, barrier: bool = true) -> bool {
    if barrier { linux::shared_barrier(); }
    let backfill = linux::load_acquire(r.region, 96);
    let attempted = linux::load_acquire(r.region, 128);
    return backfill >= 0 && backfill <= mx && attempted >= 0 && attempted <= mx
        && header_matches(r.region, r.header[..], guarded);
}

// A writer can replace the sampled header before a reader mark is
// confirmed. Only the persistent owner can retry. Never reclassify a
// failed lock, unlock, store or downgrade as a concurrent publication.
fn changed_header(r: const WalReader&, retry: bool, sampled: bool = true) -> Pin {
    if !retry { return Pin.Refused; }
    let active = linux::lock_conflict(r.shm,WAL_WRITE,1);
    if active < 0 { return Pin.Refused; }
    var current: u8[48] = [0;48];
    linux::shared_barrier();
    if index_header(r.region,current[..]) {
        if !sampled || current[..] != r.header[..] { return Pin.Busy; }
    } else if active == 1 {
        // A publication can temporarily split the two copies. Force a
        // full revalidation on the next attempt under the DD busy budget.
        return Pin.Busy;
    }
    return Pin.Refused;
}

// Derive every byte address from the owned slot, including the conversion
// after publishing. Never carry the scan's loop index across a host store.
fn publish_mark(r: const WalReader&, retry: bool, guarded: bool = false) -> Pin {
    if r.slot < 1 || r.slot > 4 { return Pin.Refused; }
    let mx = binary::u32le(r.header[..], 16);
    if !consistent(r, mx, guarded) { return changed_header(r,retry); }
    let current = linux::load_acquire(r.region, 100+r.slot*4);
    if current < 0 || (current > mx && current != 0xffffffff) { return Pin.Refused; }
    if current != mx && linux::store_release(r.region, 100+r.slot*4, mx) != 0 { return Pin.Refused; }
    linux::shared_barrier();
    // Same open file description and byte. No unlocked window.
    return if linux::lock_shared(r.shm, WAL_READ+r.slot, 1) == 0 { Pin.Pinned } else { Pin.Refused };
}

fn confirm_slot(r: const WalReader&, guarded: bool = false) -> bool {
    linux::shared_barrier();
    let mx = binary::u32le(r.header[..], 16);
    return linux::load_acquire(r.region, 100+r.slot*4) == mx && consistent(r,mx,guarded,false);
}

// First share a current mark. If permitted, try each reader slot once
// under EXCLUSIVE. Only actual lock conflicts may advance the search.
// Slot zero protects database-only readers and must never be assigned.
fn pin_slot(r: WalReader&, allocate: bool, retry: bool = false, writer: bool = false, guarded: bool = false) -> Pin {
    let mx: i64 = binary::u32le(r.header[..], 16);
    if mx > (sqlite::MAX_IMAGE-32) / 4120 { return Pin.Refused; }
    let backfill = linux::load_acquire(r.region, 96);
    let attempted = linux::load_acquire(r.region, 128);
    if backfill < 0 || attempted < 0 { return Pin.Refused; }
    if backfill > mx || attempted > mx { return changed_header(r,retry); }
    // SQLite readers can ignore the entire WAL once every frame has been
    // backfilled. Lock zero prevents a later checkpoint changing the base.
    // Re-read after acquisition because a writer may have reset the WAL.
    // A DD writer needs a WAL mark even after FULL. Defer any reset
    // decision to COMMIT, when the actual dirty set is known.
    if backfill == mx && (!writer || mx == 0) {
        let rc = linux::lock_shared(r.shm, WAL_READ, 1);
        if linux::lock_busy(rc) { return Pin.Busy; }
        if rc != 0 { return Pin.Refused; }
        r.slot = 0;
        linux::shared_barrier();
        if linux::load_acquire(r.region, 96) != mx || linux::load_acquire(r.region, 100) != 0
            || linux::load_acquire(r.region, 128) != mx
            || !header_matches(r.region, r.header[..], guarded) {
            return changed_header(r,retry);
        }
        return Pin.Pinned;
    }
    var busy = false;
    for pass in 2 {
        if pass == 1 && !allocate { break; }
        for i in 1..5 {
            let offset = 100+i*4;
            let mark = linux::load_acquire(r.region, offset);
            if mark < 0 { return Pin.Refused; }
            if mark > mx && mark != 0xffffffff { return changed_header(r,retry); }
            let assign = mark != mx;
            if assign && pass == 0 { continue; }
            let rc = if assign { linux::lock_exclusive(r.shm, WAL_READ+i, 1) }
                else { linux::lock_shared(r.shm, WAL_READ+i, 1) };
            if linux::lock_busy(rc) { busy = true; continue; }
            if rc != 0 { return Pin.Refused; }
            r.slot = i;
            if assign {
                let result = publish_mark(r,retry,guarded);
                if result != Pin.Pinned { return result; }
            }
            if !confirm_slot(r,guarded) { return changed_header(r,retry); }
            return Pin.Pinned;
        }
    }
    return if busy { Pin.Busy } else { Pin.Refused };
}

fn begin_read(r: WalReader&, dir: const linux::Directory&, name: const u8[:], allocate: bool = false, writer: bool = false) -> Pin {
    if r.db.handle != 0 || r.region.token != 0 || name.len > 251 || !linux::leaf(name) { return Pin.Refused; }
    let status = if attach_live(r, dir, name, allocate, writer, false) { pin_slot(r, allocate) } else { Pin.Refused };
    if status != Pin.Pinned {
        if !end_read(r) { return Pin.Refused; }
        return status;
    }
    r.pinned = true;
    return Pin.Pinned;
}

// Serialize just the base copy with the checkpointer. A reader mark excludes
// WAL recycling and backfill past our end, while writers may still append.
fn read_snapshot(r: const WalReader&, out: u8[>..]&) -> bool {
    var log: u8[>..] = [];
    return read_pinned(r, out, log, false);
}

// A writer retains its shared checkpoint guard through publication.
fn read_pinned(r: const WalReader&, out: u8[>..]&, log: u8[>..]&, guarded: bool) -> bool {
    return copy_pinned(r,out,log,guarded) == Snapshot.Ready;
}

enum Snapshot { Ready, Busy, Refused, UnlockFailed }

// Busy is possible only before either output is touched. A persistent
// connection must drop its reader mark before waiting on the checkpointer.
fn copy_pinned(r: const WalReader&, out: u8[>..]&, log: u8[>..]&, guarded: bool) -> Snapshot {
    if !r.pinned || log.len != 0 || out.len != 0 || r.slot < 0 || r.slot > 4 { return Snapshot.Refused; }
    if !guarded && r.slot != 0 {
        let lock = linux::lock_shared(r.shm,WAL_CKPT,1);
        if linux::lock_busy(lock) { return Snapshot.Busy; }
        if lock != 0 { return Snapshot.Refused; }
    }
    var info = linux::FileStat {};
    var base: u8[>..] = [];
    var copied = false;
    if linux::stat(r.db, info) == 0 && info.size >= 4096 && info.size <= sqlite::MAX_IMAGE {
        base.resize(info.size, 0);
        let n, rc = linux::read_at(r.db, 0, base[..]);
        copied = n == base.len && rc == 0;
    }
    if !guarded && r.slot != 0 && linux::unlock(r.shm, WAL_CKPT, 1) != 0 { return Snapshot.UnlockFailed; }
    if !copied { return Snapshot.Refused; }
    let h = r.header[..];
    if r.slot == 0 {
        // The live index and salts can already belong to a newer commit.
        // Only the SHARED byte protecting this database version matters.
        let db, err = sqlite::parse_header(base[..], true, r.allow_blank);
        let pages: i64 = binary::u32le(h,20);
        if err.len != 0 || db.page_size != 4096 || (pages != 0 && pages != db.pages) { return Snapshot.Refused; }
        out.append(base[..]);
        return Snapshot.Ready;
    }
    let mx: i64 = binary::u32le(h, 16);
    log.resize(32+mx*4120, 0);
    let n, rc = linux::read_at(r.log, 0, log[..]);
    let checksum = log.len - 4096 - 8;
    if rc != 0 || n != log.len || h[32..40] != log[16..24] || h[13] != (log[3] & 1)
        || binary::u32le(h, 20) != binary::u32be(log[..], checksum-12)
        || binary::u32le(h, 24) != binary::u32be(log[..], checksum)
        || binary::u32le(h, 28) != binary::u32be(log[..], checksum+4) { return Snapshot.Refused; }
    var end = sqlite::WalBoundary {};
    var snapshot: u8[>..] = [];
    if sqlite::wal_snapshot(base[..], log[..], snapshot, end, false, true, r.allow_blank).len != 0
        || end.width != 4096 || end.frames != mx || end.commit != mx { return Snapshot.Refused; }
    out.append(snapshot[..]);
    return Snapshot.Ready;
}

fn separate_files(a: const linux::File&, b: const linux::File&) -> bool {
    var left = linux::FileStat {};
    var right = linux::FileStat {};
    return linux::stat(a,left) == 0 && linux::stat(b,right) == 0
        && (left.device != right.device || left.inode != right.inode);
}

var journal_buf: u8[260] = [0;260];

fn journal_absent(dir: const linux::Directory&, name: const u8[:]) -> bool {
    if name.len > 247 { return false; }
    journal_buf[..name.len].move_from(name);
    journal_buf[name.len..name.len+8].move_from("-journal");
    var undo = linux::File {};
    let journal = linux::open_readonly(dir,journal_buf[..name.len+8],undo);
    if journal == 0 { let _ = linux::close(undo); }
    return journal == -2;
}
