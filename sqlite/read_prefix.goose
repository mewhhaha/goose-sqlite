// Read-only evidence from one complete scan. Valid only while the SAME
// nonzero reader byte stays locked. Never used for writers or recovery.
namespace pager_linux;
import sqlite.window;
import linux.file;
import linux.shared;
import binary;
import std;

const PREFIX_FRAMES: i64 = 256;

struct ReadPrefix {
    slot: i64 = 0,
    base: i64 = 0,
    backfill: i64 = 0,
    attempted: i64 = 0,
    header: u8[48] = [0;48],
    wal: u8[32] = [0;32],
    stamp: u8[56] = [0;56],
    directory: u32[PREFIX_FRAMES] = [0;PREFIX_FRAMES],
}

// Additional rejection signal for out-of-protocol damage. Use the same
// Linux x64 fstat operation as linux::stat, excluding access time. These
// fields alone cannot establish immutability or survive an unlock.
fn wal_stamp(r: const WalReader&, out: u8[:]) -> bool {
    var raw: u8[144] = [0;144];
    let mx: i64 = binary::u32le(r.header[..],16);
    if !r.pinned || r.slot < 1 || r.slot > 4 || mx < 1 || mx > PREFIX_FRAMES
        || linux::read_at_op(raw[..],r.log.handle-1,0,3) != raw.len { return false; }
    let length,ok = binary::read_i64le(raw[..],48);
    if !ok || length != 32+mx*sqlite::FRAME_SIZE { return false; }
    copy_from(out[..16],raw[..16]); // device and inode
    copy_from(out[16..24],raw[48..56]);
    copy_from(out[24..],raw[88..120]); // mtime and ctime, including nanoseconds
    return true;
}

// Called under the shared checkpoint guard, after a successful pinned
// scan and query. Save frame numbers, never borrowed pages or results.
fn remember_prefix(p: ReadPrefix&, w: const Window&, r: const WalReader&, before: const u8[:]) {
    if w.mx < 1 || w.mx > PREFIX_FRAMES || w.size != w.pages*4096
        || !wal_stamp(r,p.stamp[..]) || before != p.stamp[..] || !confirm_slot(r) { return; }
    p.backfill = linux::load_acquire(r.region,96);
    p.attempted = linux::load_acquire(r.region,128);
    if p.backfill < 0 || p.backfill >= w.mx || p.attempted < 0 || p.attempted > w.mx { return; }
    for j in w.mx {
        p.directory[j] = binary::u32le(w.region[..],sqlite::directory_offset(j+1));
    }
    copy_from(p.header[..],r.header[..]);
    copy_from(p.wal[..],w.head[..]);
    p.base = w.size;
    p.slot = r.slot;
}

// A fresh statement must still see the current publication. Any change
// (even a compatible append) goes through normal repinning and a full scan.
fn restore_prefix(p: const ReadPrefix&, w: Window&, r: const WalReader&) -> bool {
    var info = linux::FileStat {};
    var stamp: u8[56] = [0;56];
    if p.slot == 0 || p.slot != r.slot || !r.pinned || r.header[..] != p.header[..]
        || linux::load_acquire(r.region,96) != p.backfill
        || linux::load_acquire(r.region,128) != p.attempted
        || linux::stat(r.db,info) != 0 || info.size != p.base
        || !wal_stamp(r,stamp[..]) || stamp[..] != p.stamp[..]
        || !read_exact(r.log,0,w.head[..]) || w.head[..] != p.wal[..]
        || !confirm_slot(r) { return false; }
    w.size = p.base;
    w.pages = p.base/4096;
    w.mx = binary::u32le(p.header[..],16);
    w.data.resize(WINDOW_SLOTS*4096,0);
    w.latest.resize(w.mx,0);
    for j in w.mx {
        let page: i64 = p.directory[j];
        if !sqlite::live_page(page) || page > w.pages { return false; }
        w.latest[j] = page*FRAME_UNIT+j+1;
    }
    finish_map(w);
    return true;
}
