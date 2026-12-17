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

fn append_frames(tx: const ChangeSet&, prefix: const u8[:], out: u8[>..]&) -> const u8[:] {
    let count = tx.numbers.len;
    let pages = prepared_pages(tx);
    if pages == 0 || tx.db.image[18] != 2 || tx.db.image[19] != 2 || out.len != 0 {
        return "expected a prepared WAL transaction";
    }
    var end = WalBoundary {};
    let issue = scan_wal(prefix, end);
    if issue.len != 0 { return issue; }
    let initial = prefix.len == 32;
    if end.width != 4096 || (!initial && (end.pages != tx.db.pages || end.commit == 0))
        || end.frames != end.commit || end.tail != 0 || count > (MAX_IMAGE-prefix.len)/FRAME_SIZE {
        return "unsupported WAL append boundary";
    }
    let seed = if initial { 24 } else { prefix.len - 4096 - 8 };
    var sum = WalSum { a: binary::u32be(prefix, seed), b: binary::u32be(prefix, seed+4),
                       big: (prefix[3] & 1) != 0 };
    encode_suffix(tx,pages,prefix[16..24],sum,out);
    return "";
}

fn encode_suffix(tx: const ChangeSet&, pages: i64, salts: const u8[:], sum: WalSum&, out: u8[>..]&) {
    let count = tx.numbers.len;
    out.resize(count * FRAME_SIZE, 0);
    for number, i in tx.numbers {
        let frame = out[i*FRAME_SIZE..(i+1)*FRAME_SIZE];
        put32(frame, 0, number);
        if i+1 == count { put32(frame, 4, pages); }
        copy_from(frame[8..16], salts);
        copy_from(frame[24..], tx.dirty[i*4096..(i+1)*4096]);
        accumulate(sum, frame[..8]);
        accumulate(sum, frame[24..]);
        put32(frame, 16, sum.a);
        put32(frame, 20, sum.b);
    }
}

fn encode_frames(batch: Batch, image: const u8[:], prefix: const u8[:],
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
fn encode_frames(tx: const ChangeSet&, image: const u8[:], prefix: const u8[:],
                 out: u8[>..]&) -> const u8[:] {
    if image != tx.db.image { return "stale write snapshot"; }
    return append_frames(tx,prefix,out);
}
