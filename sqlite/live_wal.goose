// Read-only attachment to a regular local database with an active stock
// WAL owner. Use only an already-published mark equal to the current mxFrame.
namespace pager_linux;
import sqlite;
import sqlite.wal;
import linux.file;
import linux.lock;
import linux.shared;
import binary;
import std;

const WAL_DMS: i64 = 128;
const WAL_READ: i64 = 123;
const WAL_CKPT: i64 = 121;
const SHM_SIZE: i64 = 32768;

root struct WalReader {
    db: linux::File = linux::File {},
    log: linux::File = linux::File {},
    shm: linux::File = linux::File {},
    region: linux::Region = linux::Region {},
    header: u8[48] = [0; 48],
    slot: i64 = 0,
    pinned: bool = false,
}

fn end_read(r: WalReader&) -> bool {
    r.pinned = false;
    var ok = true;
    if r.region.token != 0 && linux::unmap(r.region) != 0 { ok = false; }
    if r.slot != 0 && linux::unlock(r.shm, WAL_READ+r.slot, 1) != 0 { ok = false; }
    r.slot = 0;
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
fn index_header(region: const linux::Region&, buf: u8[:]) -> bool {
    for i in 12 {
        let word = linux::load_acquire(region, i*4);
        if word < 0 { return false; }
        for j in 4 { buf[i*4+j] = (word >> (8*j)) as! u8; }
    }
    linux::shared_barrier();
    for i in 12 {
        if linux::load_acquire(region, 48+i*4) != binary::u32le(buf, i*4) { return false; }
    }
    var sum = sqlite::WalSum { big: false, .. };
    sqlite::accumulate(sum, buf[..40]);
    return binary::u32le(buf,0) == 3007000 && buf[12] == 1 && buf[13] <= 1
        && binary::u16le(buf,14) == 4096 && binary::u32le(buf,40) == sum.a
        && binary::u32le(buf,44) == sum.b;
}

fn attach_read(r: WalReader&, dir: const linux::Directory&, name: const u8[:]) -> bool {
    // Require an existing DMS owner before attaching and after taking our
    // shared lock. A detached index may need stock crash recovery.
    var path: u8[>..] = [];
    path.append(name);
    path.append("-shm");
    if linux::open_readonly(dir, name, r.db) != 0
        || linux::lock_shared(r.db, 0x40000000, 1) != 0
        || linux::lock_shared(r.db, 0x40000002, 510) != 0
        || linux::unlock(r.db, 0x40000000, 1) != 0
        || linux::open_readonly(dir, path[..], r.shm) != 0
        || linux::lock_conflict(r.shm, WAL_DMS, 1) != 1
        || linux::lock_shared(r.shm, WAL_DMS, 1) != 0
        || linux::lock_conflict(r.shm, WAL_DMS, 1) != 1
        || linux::map_shared(r.shm, 0, SHM_SIZE, false, r.region) != 0 { return false; }
    path.clear();
    path.append(name);
    path.append("-wal");
    if linux::open_readonly(dir, path[..], r.log) != 0
        || !index_header(r.region, r.header[..]) { return false; }
    let mx: i64 = binary::u32le(r.header[..], 16);
    if mx == 0 || mx > (sqlite::MAX_IMAGE-32) / 4120 { return false; }
    // Lock a nonzero reader slot before trusting its value. A racing commit,
    // reset or reassignment requires a fresh attempt from the beginning.
    for i in 1..5 {
        let mark = linux::load_acquire(r.region, 100+i*4);
        if mark < 0 { return false; }
        if mark != mx { continue; }
        if linux::lock_shared(r.shm, WAL_READ+i, 1) != 0 { return false; }
        r.slot = i;
        linux::shared_barrier();
        var check: u8[48] = [0; 48];
        let backfill = linux::load_acquire(r.region, 96);
        return backfill >= 0 && backfill <= mx && linux::load_acquire(r.region, 100+i*4) == mx
            && index_header(r.region, check[..]) && check[..] == r.header[..];
    }
    return false;
}

fn begin_read(r: WalReader&, dir: const linux::Directory&, name: const u8[:]) -> bool {
    if r.db.handle != 0 || r.region.token != 0 || name.len > 251 || !linux::leaf(name) { return false; }
    if !attach_read(r, dir, name) {
        let _ = end_read(r);
        return false;
    }
    r.pinned = true;
    return true;
}

// Serialize just the base copy with the checkpointer. A reader mark excludes
// WAL recycling and backfill past our end, while writers may still append.
fn read_snapshot(r: const WalReader&, out: u8[>..]&) -> bool {
    if !r.pinned || out.len != 0 || linux::lock_shared(r.shm, WAL_CKPT, 1) != 0 { return false; }
    var info = linux::FileStat {};
    var base: u8[>..] = [];
    var copied = false;
    if linux::stat(r.db, info) == 0 && info.size >= 4096 && info.size <= sqlite::MAX_IMAGE {
        base.resize(info.size, 0);
        let n, rc = linux::read_at(r.db, 0, base[..]);
        copied = n == base.len && rc == 0;
    }
    if linux::unlock(r.shm, WAL_CKPT, 1) != 0 || !copied { return false; }
    let h = r.header[..];
    let mx: i64 = binary::u32le(h, 16);
    var log: u8[>..] = [];
    log.resize(32+mx*4120, 0);
    let n, rc = linux::read_at(r.log, 0, log[..]);
    let checksum = log.len - 4096 - 8;
    if rc != 0 || n != log.len || h[32..40] != log[16..24] || h[13] != (log[3] & 1)
        || binary::u32le(h, 20) != binary::u32be(log[..], checksum-12)
        || binary::u32le(h, 24) != binary::u32be(log[..], checksum)
        || binary::u32le(h, 28) != binary::u32be(log[..], checksum+4) { return false; }
    var end = sqlite::WalBoundary {};
    var snapshot: u8[>..] = [];
    if sqlite::wal_snapshot(base[..], log[..], snapshot, end).len != 0
        || end.width != 4096 || end.frames != mx || end.commit != mx { return false; }
    out.append(snapshot[..]);
    return true;
}
