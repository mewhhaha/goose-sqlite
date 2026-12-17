// SQLite wal-index regions, native little endian on Linux x86-64.
namespace sqlite;
import sqlite.wal_append;
import binary;
import std;

fn native32(buf: u8[:], offset: i64, value: i64) {
    for j in 4 { buf[offset+j] = (value >> (8*j)) as! u8; }
}

fn next_header(old: const u8[:], frames: const u8[:], header: u8[:]) {
    copy_from(header, old);
    let last = frames[frames.len-FRAME_SIZE..];
    if binary::u32le(old,16) == 0 {
        header[13] = 0; // native little-endian checksum order
        header[14] = 0;
        header[15] = 16;
        copy_from(header[32..40],frames[8..16]);
    }
    let change: i64 = binary::u32le(old, 8);
    native32(header, 8, change+1);
    native32(header, 16, binary::u32le(old,16) + frames.len/FRAME_SIZE);
    native32(header, 20, binary::u32be(last,4));
    native32(header, 24, binary::u32be(last,16));
    native32(header, 28, binary::u32be(last,20));
    seal_header(header);
}

fn seal_header(header: u8[:]) {
    var sum = WalSum { big: false, .. };
    accumulate(sum, header[..40]);
    native32(header, 40, sum.a);
    native32(header, 44, sum.b);
}

fn index_entry(buf: u8[:], addr: FrameAddress, page: i64) -> i64 {
    return insert_frame(buf,addr,page,(page*383)%8192);
}

fn insert_frame(buf: u8[:], addr: FrameAddress, page: i64, start: i64) -> i64 {
    if start < 0 || start >= 8192 || buf.len != REGION_BYTES || addr.local_frame < 1 || addr.local_frame > REGION_FRAMES { return -1; }
    native32(buf,addr.page_offset,page);
    let frame = addr.local_frame;
    var slot = start;
    for probe in frame {
        let pos = 16384+2*slot;
        if binary::u16le(buf,pos) == 0 {
            buf[pos] = frame as! u8;
            buf[pos+1] = (frame >> 8) as! u8;
            return pos;
        }
        slot = (slot+1) % 8192;
    }
    return -1;
}

// First-owner recovery stops at the first invalid frame. A valid uncommitted
// suffix has directory entries but cannot advance mxFrame or its checksum.
fn recover_index(base: const u8[:], log: const u8[:], image: u8[>..]&,
                 region: u8[>..]&, allow_blank: bool = false) -> const u8[:] {
    if region.len != 0 || log.len > LIVE_WAL_LIMIT { return "WAL exceeds live index limit"; }
    var end = WalBoundary {};
    if log.len <= 32 {
        // No complete frame can exist. Require a self-contained base.
        // Recognize a torn prefix of our generation header, including
        // any checksum bytes already persisted, without accepting junk.
        let db,err = parse_header(base,true,allow_blank);
        if err.len != 0 || db.page_size != 4096 || image.len != 0 { return "invalid empty WAL base"; }
        if log.len == 32 {
            if scan_wal(log,end).len != 0 || end.width != 4096 { return "invalid generation header"; }
        } else if log.len > 0 {
            var check: u8[32] = [0; 32];
            var salts: u8[8] = [0; 8];
            if log.len > 16 {
                let n = min(8,log.len-16);
                copy_from(salts[..n],log[16..16+n]);
            }
            generation_header(check[..],salts[..]);
            if check[..log.len] != log { return "unrecognized partial WAL header"; }
        }
        image.append(base);
    } else {
        let issue = wal_snapshot(base,log,image,end,true,true,allow_blank);
        if issue.len != 0 { return issue; }
        if end.width != 4096 { return "unsupported WAL geometry"; }
    }
    region.resize(index_bytes(end.frames),0);
    let last = 32+(end.commit-1)*FRAME_SIZE;
    let a: i64 = if end.commit > 0 { binary::u32be(log,last+16) } else { 0 };
    let b: i64 = if end.commit > 0 { binary::u32be(log,last+20) } else { 0 };
    recovered_header(region[..],log,end,a,b);
    if end.frames > 0 && !build_lookup(log,end.frames,region[..]) { return "index insertion failed"; }
    return "";
}

// Fill a zeroed directory/hash area. The owner decides how many regions
// it can safely expose. Both live recovery and detached probes use this.
fn build_lookup(log: const u8[:], count: i64, regions: u8[:]) -> bool {
    if count < 1 || count > (log.len-32)/FRAME_SIZE
        || regions.len != index_bytes(count) { return false; }
    for i in count {
        let addr = frame_address(i+1);
        let off = addr.region*REGION_BYTES;
        let page = binary::u32be(log,32+i*FRAME_SIZE);
        if index_entry(regions[off..off+REGION_BYTES],addr,page) < 0 { return false; }
    }
    return true;
}

fn recovered_header(region: u8[:], log: const u8[:], end: WalBoundary, a: i64, b: i64) {
    let h = region[..48];
    native32(h,0,3007000);
    h[12] = 1;
    if end.commit > 0 || log.len > 32 {
        h[13] = log[3] & 1;
        copy_from(h[32..40],log[16..24]);
    }
    if end.commit > 0 {
        h[15] = 16; // native u16 page size 4096
        native32(h,16,end.commit);
        native32(h,20,end.pages);
        native32(h,24,a);
        native32(h,28,b);
    }
    seal_header(h);
    copy_from(region[48..96],h);
    // Unknown checkpoint progress. Attempted can be as high as the last
    // commit, but zero pages are known to have been copied and synced.
    native32(region[..],104,if end.commit > 0 { end.commit } else { 0xffffffff });
    for i in 2..5 { native32(region[..],100+i*4,0xffffffff); }
    native32(region[..],128,end.commit);
}
