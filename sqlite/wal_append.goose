// Append to an existing, fully committed generation. The publisher owns the
// snapshot and must keep the writer lock through synchronization and release.
namespace sqlite;
import sqlite.wal;
import sqlite.kv;
import binary;
import std;

const FIRST_REGION_FRAMES: i64 = 4062;
const FRAME_SIZE: i64 = 4120;

fn append_frames(tx: const ChangeSet&, prefix: const u8[:], out: u8[>..]&) -> const u8[:] {
    let count = tx.numbers.len;
    if !tx.ready || tx.db.local || tx.db.page_size != 4096 || tx.added != 0
        || tx.db.image[18] != 2 || tx.db.image[19] != 2
        || count == 0 || tx.dirty.len != count*4096 || out.len != 0 {
        return "expected a prepared fixed-size WAL transaction";
    }
    var end = WalBoundary {};
    let issue = scan_wal(prefix, end);
    if issue.len != 0 { return issue; }
    if end.width != 4096 || end.pages != tx.db.pages || end.commit == 0
        || end.frames != end.commit || end.tail != 0 || end.frames + count > FIRST_REGION_FRAMES {
        return "unsupported WAL append boundary";
    }
    for number in tx.numbers {
        if number < 1 || number > end.pages { return "invalid frame page"; }
    }
    let seed = prefix.len - 4096 - 8;
    var sum = WalSum { a: binary::u32be(prefix, seed), b: binary::u32be(prefix, seed+4),
                       big: (prefix[3] & 1) != 0 };
    out.resize(count * FRAME_SIZE, 0);
    for number, i in tx.numbers {
        let frame = out[i*FRAME_SIZE..(i+1)*FRAME_SIZE];
        put32(frame, 0, number);
        if i+1 == count { put32(frame, 4, end.pages); }
        copy_from(frame[8..16], prefix[16..24]);
        copy_from(frame[24..], tx.dirty[i*4096..(i+1)*4096]);
        accumulate(sum, frame[..8]);
        accumulate(sum, frame[24..]);
        put32(frame, 16, sum.a);
        put32(frame, 20, sum.b);
    }
    return "";
}

fn kv_frames(image: const u8[:], prefix: const u8[:], expected: i64, op: Mutation,
             out: u8[>..]&) -> const u8[:] {
    let db, err = parse_header(image, true);
    if err.len != 0 { return err; }
    var tx = ChangeSet { db: db, .. };
    let issue = stage_kv(tx, expected, op);
    if issue.len != 0 { return issue; }
    return append_frames(tx, prefix, out);
}
