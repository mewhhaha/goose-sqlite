namespace sqlite;
import sqlite;
import binary;
import std;

// A transaction owns only the changed pages. The pinned base supplies unchanged
// pages and journal preimages. An error must never make partial edits publishable.
root struct ChangeSet {
    db: Database,
    numbers: i64[>..] = [],
    dirty: u8[>..] = [],
    ready: bool = false,
}

fn discard(tx: ChangeSet&) {
    tx.ready = false;
    tx.numbers.clear();
    tx.dirty.clear();
}

// Called only after checking the physical layout and page numbers.
fn edit(tx: ChangeSet&, number: i64) -> u8[:] {
    let width = tx.db.page_size;
    for existing, i in tx.numbers {
        if existing == number { return tx.dirty[i * width..(i+1) * width]; }
    }
    let start = tx.dirty.len;
    tx.numbers.push(number);
    tx.dirty.append(tx.db.image[(number - 1) * width..number * width]);
    return tx.dirty[start..];
}

fn put32(buf: u8[:], offset: i64, value: i64) {
    for i in 4 { buf[offset + i] = (value >> (24 - 8*i)) as! u8; }
}

fn bump_generation(tx: ChangeSet&) {
    let header = edit(tx, 1);
    let counter: i64 = binary::u32be(header, 24);
    put32(header, 24, counter + 1);
    put32(header, 92, counter + 1);
    put32(header, 96, 0);
}

// Export to a fresh buffer. Publication to a live file requires the VFS protocol.
fn snapshot(tx: const ChangeSet&, out: u8[>..]&) -> const u8[:] {
    if !tx.ready || out.len != 0 { return "no prepared image or nonempty output"; }
    let width = tx.db.page_size;
    out.append(tx.db.image);
    for number, i in tx.numbers {
        copy_from(out[(number-1)*width..number*width], tx.dirty[i*width..(i+1)*width]);
    }
    return "";
}
