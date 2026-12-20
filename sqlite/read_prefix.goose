// Evidence from one complete scan. Valid only while the SAME nonzero
// reader byte stays locked. Never used for recovery or after unlock.
namespace pager_linux;
import sqlite.window;
import linux.file;
import linux.shared;
import binary;
import std;

const PREFIX_FRAMES: i64 = 256;

struct PinProof {
    slot: i64 = 0,
    base: i64 = 0,
    backfill: i64 = 0,
    attempted: i64 = 0,
    header: u8[48] = [0;48],
    wal: u8[32] = [0;32],
    stamp: u8[56] = [0;56],
}

struct ReadPrefix {
    proof: PinProof = PinProof {},
    directory: u32[PREFIX_FRAMES] = [0;PREFIX_FRAMES],
}

// Additional rejection signal for out-of-protocol damage. Use the same
// Linux x64 fstat operation as linux::stat, excluding access time. These
// fields alone cannot establish immutability or survive an unlock.
fn wal_stamp(r: const WalReader&, out: u8[:], limit: i64 = PREFIX_FRAMES) -> bool {
    var raw: u8[144] = [0;144];
    let mx: i64 = binary::u32le(r.header[..],16);
    if !r.pinned || r.slot < 1 || r.slot > 4 || mx < 1 || mx > limit
        || linux::read_at_op(raw[..],r.log.handle-1,0,3) != raw.len { return false; }
    return copy_stamp(raw[..],mx,out);
}

fn copy_stamp(raw: const u8[:], mx: i64, out: u8[:]) -> bool {
    let length,ok = binary::read_i64le(raw,48);
    if !ok || length != 32+mx*sqlite::FRAME_SIZE { return false; }
    out[..16].move_from(raw[..16]); // device and inode
    out[16..24].move_from(raw[48..56]);
    out[24..].move_from(raw[88..120]); // mtime and ctime, including nanoseconds
    return true;
}

// File stamps are rejection checks. The proof of immutability is the
// uninterrupted reader loan and matching checkpoint and writer guards.
fn remember_pin(p: PinProof&, w: const Window&, r: const WalReader&, before: const u8[:], limit: i64) -> bool {
    p.slot = 0;
    if w.mx < 1 || w.mx > limit || w.size%4096 != 0
        || w.pages != binary::u32le(r.header[..],20)
        || !wal_stamp(r,p.stamp[..],limit) || before != p.stamp[..] || !confirm_slot(r) { return false; }
    p.backfill = linux::load_acquire(r.region,96);
    p.attempted = linux::load_acquire(r.region,128);
    if p.backfill < 0 || p.backfill >= w.mx || p.attempted < 0 || p.attempted > w.mx { return false; }
    p.header[..].move_from(r.header[..]);
    p.wal[..].move_from(w.head[..]);
    p.base = w.size;
    p.slot = r.slot;
    return true;
}

fn same_pin(p: const PinProof&, r: const WalReader&, limit: i64) -> bool {
    var info = linux::FileStat {};
    var stamp: u8[56] = [0;56];
    return matching_mark(p,r) && linux::stat(r.db,info) == 0 && info.size == p.base
        && wal_stamp(r,stamp[..],limit) && verified_pin(p,r,info.size,stamp[..],false);
}

fn matching_mark(p: const PinProof&, r: const WalReader&) -> bool {
    return p.slot > 0 && p.slot == r.slot && r.pinned && r.header[..] == p.header[..]
        && linux::load_acquire(r.region,96) == p.backfill
        && linux::load_acquire(r.region,128) == p.attempted;
}

// Called only with metadata collected in this very check. The guarded
// path owns WRITE and CKPT together through the final header comparison.
fn verified_pin(p: const PinProof&, r: const WalReader&, size: i64, stamp: const u8[:], guarded: bool) -> bool {
    var head: u8[32] = [0;32];
    return size == p.base && stamp == p.stamp[..]
        && read_exact(r.log,0,head[..]) && head[..] == p.wal[..]
        && confirm_slot(r,guarded);
}

fn remember_prefix(p: ReadPrefix&, w: const Window&, r: const WalReader&, before: const u8[:]) {
    // The read-only directory reconstructs pages from base length alone.
    p.proof.slot = 0;
    if w.size != w.pages*4096 || !remember_pin(p.proof,w,r,before,PREFIX_FRAMES) { return; }
    for j in w.mx {
        p.directory[j] = binary::u32le(w.region[..],sqlite::directory_offset(j+1));
    }
}

// A fresh statement must still see the current publication. Any change
// (even a compatible append) goes through normal repinning and a full scan.
fn restore_prefix(p: const ReadPrefix&, w: Window&, r: const WalReader&) -> bool {
    if !same_pin(p.proof,r,PREFIX_FRAMES) { return false; }
    return restore_directory(p,w);
}

fn restore_directory(p: const ReadPrefix&, w: Window&) -> bool {
    w.size = p.proof.base;
    w.pages = w.size/4096;
    w.mx = binary::u32le(p.proof.header[..],16);
    w.head[..].move_from(p.proof.wal[..]);
    w.latest.resize(w.mx,0);
    for j in w.mx {
        let page: i64 = p.directory[j];
        if !sqlite::live_page(page) || page > w.pages { return false; }
        w.latest[j] = page*FRAME_UNIT+j+1;
    }
    finish_map(w);
    return true;
}

// Connection-owned validated WAL prefix cache for independent statements.
// Never retains a snapshot or lock; every statement takes a fresh pin and
// revalidates header, backfill, db size, WAL fstat stamp and WAL header.
struct WalCache {
    owner: i64 = 0,
    mx: i64 = 0,
    base: i64 = 0,
    pages: i64 = 0,
    a: i64 = 0,
    b: i64 = 0,
    backfill: i64 = 0,
    attempted: i64 = 0,
    header: u8[48] = [0;48],
    wal: u8[32] = [0;32],
    stamp: u8[56] = [0;56],
    has_region: bool = false,
}

fn clear_wal_cache(c: WalCache&, latest: i64[>..]&, region: u8[>..]&) {
    c.owner = 0;
    c.mx = 0;
    c.has_region = false;
    latest.clear();
    region.clear();
}

fn save_wal_cache(c: WalCache&, latest: i64[>..]&, region: u8[>..]&, owner: i64, w: const Window&, r: const WalReader&, before: const u8[:], keep_region: bool) {
    clear_wal_cache(c,latest,region);
    if owner <= 0 || w.mx < 1 || w.mx > sqlite::LIVE_FRAMES || w.pages != binary::u32le(r.header[..],20)
        || !wal_stamp(r,c.stamp[..],sqlite::LIVE_FRAMES) || before != c.stamp[..]
        || !confirm_slot(r) { return; }
    let bf = linux::load_acquire(r.region,96);
    let att = linux::load_acquire(r.region,128);
    if bf < 0 || bf > w.mx || att < bf || att > w.mx { return; }
    c.backfill = bf;
    c.attempted = att;
    c.header[..].move_from(r.header[..]);
    c.wal[..].move_from(w.head[..]);
    c.base = w.size;
    c.pages = w.pages;
    c.a = w.a;
    c.b = w.b;
    latest.append(w.latest[..]);
    if keep_region && w.region.len == sqlite::index_bytes(w.mx) {
        region.append(w.region[..]);
        c.has_region = true;
    }
    c.mx = w.mx;
    c.owner = owner;
}

fn save_committed_cache(c: WalCache&, latest: i64[>..]&, region: u8[>..]&, owner: i64, w: const Window&, r: const WalReader&, new_header: const u8[:], new_mx: i64, new_pages: i64, new_a: i64, new_b: i64) {
    clear_wal_cache(c,latest,region);
    if owner <= 0 || new_mx < 1 || new_mx > sqlite::LIVE_FRAMES || new_pages != binary::u32le(new_header,20) { return; }
    var raw: u8[144] = [0;144];
    if linux::read_at_op(raw[..],r.log.handle-1,0,3) != raw.len
        || !copy_stamp(raw[..],new_mx,c.stamp[..]) { return; }
    var info = linux::FileStat {};
    if linux::stat(r.db,info) != 0 { return; }
    let bf = linux::load_acquire(r.region,96);
    let att = linux::load_acquire(r.region,128);
    if bf < 0 || bf > new_mx || att < bf || att > new_mx { return; }
    c.backfill = bf;
    c.attempted = att;
    c.header[..].move_from(new_header);
    c.wal[..].move_from(w.head[..]);
    c.base = info.size;
    c.pages = new_pages;
    c.a = new_a;
    c.b = new_b;
    latest.append(w.latest[..]);
    if w.region.len == sqlite::index_bytes(new_mx) {
        region.append(w.region[..]);
        c.has_region = true;
    }
    c.mx = new_mx;
    c.owner = owner;
}

fn validate_wal_cache(c: const WalCache&, latest: const i64[:], owner: i64, r: const WalReader&) -> bool {
    if owner <= 0 || c.owner != owner || c.mx < 1 || !r.pinned || r.slot < 1 || r.slot > 4 || r.header[..] != c.header[..] { return false; }
    if linux::load_acquire(r.region,96) != c.backfill
        || linux::load_acquire(r.region,128) != c.attempted { return false; }
    var info = linux::FileStat {};
    var stamp: u8[56] = [0;56];
    var head: u8[32] = [0;32];
    if linux::stat(r.db,info) != 0 || info.size != c.base
        || !wal_stamp(r,stamp[..],sqlite::LIVE_FRAMES) || stamp[..] != c.stamp[..]
        || !read_exact(r.log,0,head[..]) || head[..] != c.wal[..]
        || !confirm_slot(r) { return false; }
    return covers_extent(c.base,c.pages,latest);
}

fn restore_wal_cache(c: const WalCache&, latest: const i64[:], region: const u8[:], owner: i64, w: Window&, r: const WalReader&, need_region: bool) -> bool {
    if need_region && (!c.has_region || region.len != sqlite::index_bytes(c.mx)) { return false; }
    if !validate_wal_cache(c,latest,owner,r) { return false; }
    w.size = c.base;
    w.pages = c.pages;
    w.mx = c.mx;
    w.a = c.a;
    w.b = c.b;
    w.head[..].move_from(c.wal[..]);
    w.latest.append(latest);
    if need_region { w.region.append(region); }
    else { zero_buffer(w.region,sqlite::DIRECTORY_START); w.region[..48].move_from(c.header[..]); }
    return true;
}
