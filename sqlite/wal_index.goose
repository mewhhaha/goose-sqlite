// First SQLite wal-index region, native little endian on Linux x86-64.
namespace sqlite;
import sqlite.wal_append;
import binary;
import std;

const REGION_BYTES: i64 = 32768;
const REGION_WAL_LIMIT: i64 = 32 + FRAME_SIZE * FIRST_REGION_FRAMES;

fn native32(buf: u8[:], offset: i64, value: i64) {
    for j in 4 { buf[offset+j] = (value >> (8*j)) as! u8; }
}

fn next_header(old: const u8[:], frames: const u8[:], header: u8[:]) {
    copy_from(header, old);
    let last = frames[frames.len-FRAME_SIZE..];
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

// Canonical index for a clean generation. Requiring unused slots to be zero
// refuses rollback debris, interrupted publication and stale tail entries.
fn index_entry(buf: u8[:], frame: i64, page: i64) -> i64 {
    native32(buf,136+4*(frame-1),page);
    var slot = (page*383) % 8192;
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
                 region: u8[>..]&) -> const u8[:] {
    if region.len != 0 || log.len > REGION_WAL_LIMIT { return "expected one WAL region"; }
    // After a completed TRUNCATE, stock first-open recovery initializes
    // an empty native index with no encoded page geometry and no marks.
    if log.len == 0 {
        let db,err = parse_header(base,true);
        if err.len != 0 || db.page_size != 4096 || image.len != 0 { return "invalid empty WAL base"; }
        region.resize(REGION_BYTES,0);
        native32(region[..],0,3007000);
        region[12] = 1;
        seal_header(region[..48]);
        copy_from(region[48..96],region[..48]);
        for i in 1..5 { native32(region[..],100+i*4,0xffffffff); }
        image.append(base);
        return "";
    }
    var end = WalBoundary {};
    let issue = wal_snapshot(base,log,image,end,true);
    if issue.len != 0 { return issue; }
    if end.width != 4096 || end.commit == 0 { return "no supported WAL commit"; }
    region.resize(REGION_BYTES,0);
    let h = region[..48];
    let last = 32+(end.commit-1)*FRAME_SIZE;
    native32(h,0,3007000);
    h[12] = 1;
    h[13] = log[3] & 1;
    h[15] = 16; // native u16 page size 4096
    native32(h,16,end.commit);
    native32(h,20,end.pages);
    native32(h,24,binary::u32be(log,last+16));
    native32(h,28,binary::u32be(log,last+20));
    copy_from(h[32..40],log[16..24]);
    seal_header(h);
    copy_from(region[48..96],h);
    // Unknown checkpoint progress. Attempted can be as high as the last
    // commit, but zero pages are known to have been copied and synced.
    native32(region[..],104,end.commit);
    for i in 2..5 { native32(region[..],100+i*4,0xffffffff); }
    native32(region[..],128,end.commit);
    for i in end.frames {
        if index_entry(region[..],i+1,binary::u32be(log,32+i*FRAME_SIZE)) < 0 {
            return "index insertion failed";
        }
    }
    return "";
}
