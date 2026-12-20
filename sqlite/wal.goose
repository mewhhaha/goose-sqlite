// SQLite file format §4. Inputs are immutable matched copies, a pinned
// snapshot or files protected by exclusive recovery locks.
namespace sqlite;
import sqlite;
import std;
import binary;

struct WalSum {
    a: u32 = 0,
    b: u32 = 0,
    big: bool,
}

struct WalBoundary {
    width: i64 = 0,
    frames: i64 = 0,
    commit: i64 = 0,
    pages: i64 = 0,
    tail: i64 = 0,
}

// SQLite §4.2 consumes pairs of 32-bit words. Split little-endian and
// big-endian loops and unroll 4 pairs (32 bytes) per step modulo 2^32.
fn accumulate(sum: WalSum&, data: const u8[:]) {
    var a: i64 = sum.a;
    var b: i64 = sum.b;
    let n = data.len;
    var p: i64 = 0;
    if !sum.big {
        while p + 32 <= n {
            let s = data[p..p + 32];
            assert(s.len == 32);
            let x0 = (s[0] as i64) | ((s[1] as i64) << 8) | ((s[2] as i64) << 16) | ((s[3] as i64) << 24);
            let y0 = (s[4] as i64) | ((s[5] as i64) << 8) | ((s[6] as i64) << 16) | ((s[7] as i64) << 24);
            let x1 = (s[8] as i64) | ((s[9] as i64) << 8) | ((s[10] as i64) << 16) | ((s[11] as i64) << 24);
            let y1 = (s[12] as i64) | ((s[13] as i64) << 8) | ((s[14] as i64) << 16) | ((s[15] as i64) << 24);
            let x2 = (s[16] as i64) | ((s[17] as i64) << 8) | ((s[18] as i64) << 16) | ((s[19] as i64) << 24);
            let y2 = (s[20] as i64) | ((s[21] as i64) << 8) | ((s[22] as i64) << 16) | ((s[23] as i64) << 24);
            let x3 = (s[24] as i64) | ((s[25] as i64) << 8) | ((s[26] as i64) << 16) | ((s[27] as i64) << 24);
            let y3 = (s[28] as i64) | ((s[29] as i64) << 8) | ((s[30] as i64) << 16) | ((s[31] as i64) << 24);
            a += b + x0; b += a + y0;
            a += b + x1; b += a + y1;
            a += b + x2; b += a + y2;
            a += b + x3; b += a + y3;
            a &= 0xffffffff;
            b &= 0xffffffff;
            p += 32;
        }
        while p + 8 <= n {
            let s = data[p..p + 8];
            assert(s.len == 8);
            let x = (s[0] as i64) | ((s[1] as i64) << 8) | ((s[2] as i64) << 16) | ((s[3] as i64) << 24);
            let y = (s[4] as i64) | ((s[5] as i64) << 8) | ((s[6] as i64) << 16) | ((s[7] as i64) << 24);
            a = (a + b + x) & 0xffffffff;
            b = (b + a + y) & 0xffffffff;
            p += 8;
        }
    } else {
        while p + 8 <= n {
            let s = data[p..p + 8];
            assert(s.len == 8);
            let x = (s[3] as i64) | ((s[2] as i64) << 8) | ((s[1] as i64) << 16) | ((s[0] as i64) << 24);
            let y = (s[7] as i64) | ((s[6] as i64) << 8) | ((s[5] as i64) << 16) | ((s[4] as i64) << 24);
            a = (a + b + x) & 0xffffffff;
            b = (b + a + y) & 0xffffffff;
            p += 8;
        }
    }
    sum.a = a as u32;
    sum.b = b as u32;
}

fn matches_sum(sum: WalSum, data: const u8[:], offset: i64) -> bool {
    return binary::u32be(data, offset) == sum.a && binary::u32be(data, offset+4) == sum.b;
}

fn scan_wal(log: const u8[:], boundary: WalBoundary&, recovery: bool = false) -> const u8[:] {
    if log.len < 32 || log.len > MAX_IMAGE { return "invalid WAL length"; }
    let magic = binary::u32be(log, 0);
    if (magic != 0x377f0682 && magic != 0x377f0683) || binary::u32be(log, 4) != 3007000 {
        return "unsupported WAL header";
    }
    let width: i64 = binary::u32be(log, 8);
    if width < 512 || width > 65536 || width & (width - 1) != 0 { return "invalid WAL page size"; }
    var sum = WalSum { big: magic == 0x377f0683, .. };
    accumulate(sum, log[..24]);
    if !matches_sum(sum, log, 24) { return "WAL header checksum"; }
    var end = WalBoundary { width: width, .. };
    var pos = 32;
    while log.len - pos >= width+24 {
        let frame = log[pos..pos+24+width];
        // Frames left over after a checkpoint belong to the previous salt.
        if frame[8..16] != log[16..24] { break; }
        accumulate(sum, frame[..8]);
        accumulate(sum, frame[24..]);
        if !matches_sum(sum, frame, 16) {
            if recovery { break; }
            return "WAL frame checksum";
        }
        let n: i64 = binary::u32be(frame, 0);
        let pages: i64 = binary::u32be(frame, 4);
        if recovery && n == 0 { break; }
        if n < 1 || n > MAX_IMAGE / width || pages > MAX_IMAGE / width {
            return "WAL page outside supported range";
        }
        end.frames += 1;
        if pages != 0 {
            if pages < end.pages { return "WAL shrink unsupported"; }
            end.commit = end.frames;
            end.pages = pages;
        }
        pos += width + 24;
    }
    end.tail = log.len - pos;
    boundary = end;
    return "";
}

// Copy only through the last commit. Multiple versions of a page can appear
// in a single log. Never consult a later transaction for missing base pages.
fn wal_snapshot(base: const u8[:], log: const u8[:], out: u8[>..]&, end: WalBoundary&, recovery: bool = false, live_base: bool = false, allow_blank: bool = false) -> const u8[:] {
    if out.len != 0 || base.len < 100 || base.len > MAX_IMAGE || base[..16] != "SQLite format 3\0"
        || base[18] != 2 || base[19] != 2 { return "expected immutable WAL database copy"; }
    let err = scan_wal(log, end, recovery);
    if err.len != 0 { return err; }
    let raw: i64 = binary::u16be(base, 16);
    let width = if raw == 1 { 65536 } else { raw };
    if end.width != width { return "WAL geometry mismatch"; }
    // A short write extending the base can leave an incomplete page.
    // Only live readers or first-owner recovery may ignore that fragment.
    // Every byte of every missing page must come from the committed WAL.
    let partial = base.len % width != 0;
    if partial && (!live_base || width != 4096 || base.len < width || (base.len < 8*width && end.pages != 8 && (!allow_blank || end.pages < 3)) || end.commit == 0) {
        return "WAL geometry mismatch";
    }
    let original = base.len / width;
    let count = if end.commit > 0 { end.pages } else { original };
    if count*width < base.len { return "WAL shrink unsupported"; }
    var last: i64[>..] = [];
    last.resize(count, 0);
    for i in end.commit {
        let pos = 32 + i * (width + 24);
        let page_no: i64 = binary::u32be(log, pos);
        if page_no > count { return "WAL page past end"; }
        last[page_no-1] = pos + 24;
    }
    if partial && last[0] == 0 { return "missing size change"; }
    var image: u8[>..] = [];
    for pos, i in last {
        if pos != 0 { image.append(log[pos..pos+width]); }
        else if i < original { image.append(base[i*width..(i+1)*width]); }
        else { return "missing WAL growth page"; }
    }
    let db, issue = parse_header(image[..], true, allow_blank);
    if issue.len != 0 || db.pages != count { return "invalid WAL view"; }
    out.append(image[..]);
    return "";
}
