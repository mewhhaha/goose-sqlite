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

// Reuse metadata just collected by names_match_stat under the held WRITE+CKPT
// lock, avoiding duplicate fstat(db) and fstat(wal) syscalls at commit.
fn same_pin_stat(p: const PinProof&, r: const WalReader&, limit: i64, db_size: i64, wal_raw: const u8[:]) -> bool {
    let mx: i64 = binary::u32le(r.header[..],16);
    var stamp: u8[56] = [0;56];
    return mx >= 1 && mx <= limit && matching_mark(p,r) && db_size == p.base
        && wal_raw.len == 144 && copy_stamp(wal_raw,mx,stamp[..])
        && verified_pin(p,r,db_size,stamp[..],true);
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
