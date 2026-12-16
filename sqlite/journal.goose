namespace sqlite;
import sqlite.pager;
import binary;
import std;

const JOURNAL_MAGIC: u8[8] = [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7];

// SQLite rollback journal §3. This sparse checksum is for incomplete writes,
// not authentication. Each transaction must use a fresh random 32-bit nonce.
fn journal_checksum(data: const u8[:], nonce: u32) -> u32 {
    var sum: i64 = nonce;
    var i = data.len - 200;
    while i >= 0 {
        sum += data[i];
        i -= 200;
    }
    return sum as! u32;
}

// Emit the finalized representation of one sector-aligned segment, without
// claiming it has been synchronized. A VFS must publish the header last.
fn journal(tx: const ChangeSet&, nonce: u32, out: u8[>..]&) -> const u8[:] {
    if !tx.ready || tx.numbers.len == 0 || tx.db.page_size != 4096 || out.len != 0 {
        return "invalid journal request";
    }
    out.append(JOURNAL_MAGIC);
    binary::write_u32be(out, tx.numbers.len as u32);
    binary::write_u32be(out, nonce);
    binary::write_u32be(out, tx.db.pages as u32);
    binary::write_u32be(out, 4096);
    binary::write_u32be(out, 4096);
    out.resize(4096, 0);
    for number in tx.numbers {
        let base = (number - 1) * 4096;
        let original = tx.db.image[base..base + 4096];
        binary::write_u32be(out, number as u32);
        out.append(original);
        binary::write_u32be(out, journal_checksum(original, nonce));
    }
    return "";
}
