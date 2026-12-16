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

// Called only after checking the physical layout and page numbers.
fn edit(tx: ChangeSet&, number: i64) -> u8[:] {
    let width = tx.db.page_size;
    for existing, i in tx.numbers {
        if existing == number { return tx.dirty[i * width..(i+1) * width]; }
    }
    let start = tx.dirty.len;
    tx.numbers.push(number);
    // All writable layouts have zero reserved tail. A savepoint starts from
    // the most recently released version, even for an incremental PK edit.
    tx.dirty.append(page(tx.db, number));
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


// A DD command has one nested page set. It can read earlier accepted items,
// but cannot affect the enclosing group unless release_item succeeds. Dropping
// the child is ROLLBACK TO followed by RELEASE. No full-file clone or undo I/O.
fn local_view(tx: const ChangeSet&) -> Database {
    var db = tx.db;
    db.local = true;
    db.changed = tx.numbers[..];
    db.staged = tx.dirty[..];
    return db;
}

fn release_item(tx: ChangeSet&, item: const ChangeSet&) -> bool {
    if tx.ready || tx.db.local || !item.db.local || item.ready { return false; }
    let width = tx.db.page_size;
    if width != item.db.page_size || item.dirty.len != item.numbers.len * width { return false; }
    for n in item.numbers {
        if n <= 1 || n > tx.db.pages { return false; }
    }
    for n, i in item.numbers {
        copy_from(edit(tx, n), item.dirty[i*width..(i+1)*width]);
    }
    return true;
}

// Seal only the enclosing transaction. A replay-only group needs no writes.
fn seal_group(tx: ChangeSet&) -> bool {
    if tx.db.local || tx.ready || tx.numbers.len == 0 { return false; }
    bump_generation(tx);
    tx.ready = true;
    return true;
}
