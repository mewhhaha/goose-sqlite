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
    if tx.db.local || !tx.ready || tx.numbers.len == 0 || tx.db.page_size != 4096 || out.len != 0 {
        return "invalid journal request";
    }
    var added = 0;
    var header = false;
    if tx.dirty.len != tx.numbers.len * PAGE_SIZE { return "invalid dirty extent"; }
    for n in tx.numbers {
        if n < 1 { return "invalid page"; }
        if n == 1 { header = true; }
        if n > tx.db.pages {
            added += 1;
            if n != tx.db.pages + added { return "noncontiguous growth"; }
        }
    }
    if !header || added != tx.added || tx.db.pages + added > MAX_SHARD_PAGES {
        return "invalid journal extent";
    }
    out.append(JOURNAL_MAGIC);
    binary::write_u32be(out, (tx.numbers.len - added) as u32);
    binary::write_u32be(out, nonce);
    binary::write_u32be(out, tx.db.pages as u32);
    binary::write_u32be(out, 4096);
    binary::write_u32be(out, 4096);
    out.resize(4096, 0);
    for number in tx.numbers {
        if number > tx.db.pages { continue; }
        let base = (number - 1) * 4096;
        let original = tx.db.image[base..base + 4096];
        binary::write_u32be(out, number as u32);
        out.append(original);
        binary::write_u32be(out, journal_checksum(original, nonce));
    }
    return "";
}

// Replay only known, matching offline pairs. The caller is responsible for
// hot-journal detection and exclusion of live writers. There is no database
// identity in a rollback journal. Never select a journal by size alone.
fn restore_snapshot(image: const u8[:], log: const u8[:], out: u8[>..]&) -> const u8[:] {
    if out.len != 0 || log.len < 28 || image.len > MAX_SHARD_PAGES * PAGE_SIZE {
        return "unsupported recovery input";
    }
    // The interrupted file may end halfway through an appended page.
    let pages: i64 = binary::u32be(log, 16);
    if (pages == 3 && image.len != 3*PAGE_SIZE) || (pages != 3 && !state_size(pages))
        || image.len < pages*PAGE_SIZE { return "journal geometry mismatch"; }
    let sector: i64 = binary::u32be(log, 20);
    if sector < 512 || sector > 4096 || sector & (sector - 1) != 0 {
        return "unsupported sector size";
    }
    var restored: u8[>..] = [];
    restored.append(image[..pages*PAGE_SIZE]);
    var seen: bool[MAX_SHARD_PAGES] = [false; MAX_SHARD_PAGES];
    var pos = 0;
    while pos < log.len {
        if log.len - pos < sector { return "short journal header"; }
        let header = log[pos..pos+sector];
        let count: i64 = binary::u32be(header, 8);
        let nonce = binary::u32be(header, 12);
        if binary::u32be(header, 16) != pages || binary::u32be(header, 20) != sector
            || binary::u32be(header, 24) != 4096 { return "journal geometry mismatch"; }
        // With synchronous FULL, a spill can leave an unpublished next
        // segment. Its pages have not yet been sent to the database file.
        if pos > 0 && binary::u64be(header, 0) == 0 && count == 0 { break; }
        if header[..8] != JOURNAL_MAGIC || count < 1 || count > pages {
            return "invalid journal segment";
        }
        pos += sector;
        for i in count {
            if log.len - pos < 4104 { return "short journal record"; }
            let n: i64 = binary::u32be(log, pos);
            if n < 1 || n > pages || seen[n-1] { return "bad journal page"; }
            seen[n-1] = true;
            let original = log[pos+4..pos+4100];
            if journal_checksum(original, nonce) != binary::u32be(log, pos+4100) {
                return "journal checksum mismatch";
            }
            copy_from(restored[(n-1)*4096..n*4096], original);
            pos += 4104;
        }
        if pos == log.len { break; }
        let aligned = (pos + sector - 1) / sector * sector;
        if aligned > log.len { return "short journal padding"; }
        pos = aligned;
    }
    let db, err = open(restored[..]);
    if err.len != 0 || db.page_size != 4096 || db.pages != pages { return "invalid restored header"; }
    out.append(restored[..]);
    return "";
}
