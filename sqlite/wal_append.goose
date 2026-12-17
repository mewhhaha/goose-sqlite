// Encode from a fresh header or a fully committed prefix. The publisher owns the
// snapshot and must keep the writer lock through synchronization and release.
namespace sqlite;
import sqlite.wal;
import sqlite.wal_layout;
import sqlite.kv;
import binary;
import std;

// A newly attached first writer has checkpoint sequence zero. The
// publisher supplies fresh salt bytes before the header is synchronized.
fn generation_header(header: u8[:], salts: const u8[:], sequence: i64 = 0) {
    put32(header,0,0x377f0682);
    put32(header,4,3007000);
    put32(header,8,4096);
    put32(header,12,sequence);
    copy_from(header[16..24],salts);
    var sum = WalSum { big: false, .. };
    accumulate(sum,header[..24]);
    put32(header,24,sum.a);
    put32(header,28,sum.b);
}

// Owned checksum state for exactly one verified prefix under WRITE.
// Detached encoders validate the entire input here. The live scanner
// derives the same boundary while building its bounded page directory.
struct WalSeed {
    frames: i64 = -1,
    pages: i64 = 0,
    salts: u8[8] = [0;8],
    sum: WalSum = WalSum { big: false, .. },
}

fn verified_seed(log: const u8[:]) -> WalSeed {
    var end = WalBoundary {};
    if scan_wal(log,end).len != 0 || end.width != 4096 || end.frames != end.commit
        || end.tail != 0 { return WalSeed {}; }
    let pos = if log.len == 32 { 24 } else { log.len - 4096 - 8 };
    var seed = WalSeed { frames: end.frames, pages: end.pages, .. };
    copy_from(seed.salts[..],log[16..24]);
    seed.sum = WalSum { a: binary::u32be(log,pos), b: binary::u32be(log,pos+4), big: (log[3]&1) != 0 };
    return seed;
}

fn append_frames(tx: const ChangeSet&, prefix: WalSeed, out: u8[>..]&) -> const u8[:] {
    let pages = prepared_pages(tx);
    if pages == 0 || tx.db.image[18] != 2 || tx.db.image[19] != 2 || out.len != 0 {
        return "expected a prepared WAL transaction";
    }
    if prefix.frames < 0 || (prefix.frames > 0 && prefix.pages != tx.db.pages)
        || prefix.frames > (MAX_IMAGE-32)/FRAME_SIZE-tx.numbers.len { return "unsupported WAL append boundary"; }
    var sum = prefix.sum;
    encode_suffix(tx,pages,prefix.salts[..],sum,out);
    return "";
}

fn encode_suffix(tx: const ChangeSet&, pages: i64, salts: const u8[:], sum: WalSum&, out: u8[>..]&) {
    let count = tx.numbers.len;
    out.resize(count * FRAME_SIZE, 0);
    for i in count {
        copy_from(out[i*FRAME_SIZE+24..(i+1)*FRAME_SIZE],tx.dirty[i*4096..(i+1)*4096]);
    }
    seal_frames(tx.numbers[..],pages,salts,sum,out[..]);
}

// The page numbers and dense extent have already been checked. Make
// every commit word explicit, even if a header slot contains old bytes.
fn seal_frames(numbers: const i64[:], pages: i64, salts: const u8[:], sum: WalSum&, out: u8[:]) {
    let count = numbers.len;
    for number, i in numbers {
        let frame = out[i*FRAME_SIZE..(i+1)*FRAME_SIZE];
        put32(frame, 0, number);
        put32(frame,4,if i+1 == count { pages } else { 0 });
        copy_from(frame[8..16], salts);
        accumulate(sum, frame[..8]);
        accumulate(sum, frame[24..]);
        put32(frame, 16, sum.a);
        put32(frame, 20, sum.b);
    }
}

fn encode_frames(batch: Batch, image: const u8[:], prefix: WalSeed,
             out: u8[>..]&) -> const u8[:] {
    let db, err = parse_header(image, true);
    if err.len != 0 { return err; }
    var tx = ChangeSet { db: db, .. };
    var reserved: i64 = 0;
    let issue = stage_batch(tx, batch, reserved);
    if issue.len != 0 { return issue; }
    return append_frames(tx, prefix, out);
}

// A prepared page set must still name the exact snapshot under WRITE.
// Never apply dirty pages to a later generation or to a different file.
fn encode_frames(tx: const ChangeSet&, image: const u8[:], prefix: WalSeed,
                 out: u8[>..]&) -> const u8[:] {
    if image != tx.db.image { return "stale write snapshot"; }
    return append_frames(tx,prefix,out);
}
