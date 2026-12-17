namespace sqlite;
import sqlite;
import binary;
import std;

// Bound the mutable working set independently of the offline reader. All
// clients validate ownership of every page beyond their fixed catalog roots.
const MAX_SHARD_PAGES: i64 = 36;

fn state_size(n: i64) -> bool {
    return n == 12 || (n >= 14 && n <= MAX_SHARD_PAGES);
}

// A transaction owns only the changed pages. The pinned base supplies unchanged
// pages and journal preimages. An error must never make partial edits publishable.
root struct ChangeSet {
    db: Database,
    numbers: i64[>..] = [],
    dirty: u8[>..] = [],
    added: i64 = 0,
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

// New pages form a dense suffix, private until publication. They have no
// preimage. Recovery discards them by restoring the journal's original size.
fn allocate_page(tx: ChangeSet&) -> i64 {
    if tx.db.local || tx.ready || tx.db.pages + tx.added >= MAX_SHARD_PAGES { return 0; }
    tx.added += 1;
    let n = tx.db.pages + tx.added;
    tx.numbers.push(n);
    var blank: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    tx.dirty.append(blank[..]);
    return n;
}

// Allocate the entire suffix before lending any dirty slice. A split
// may retry cell insertion, but must never allocate its overflow twice.
fn allocate_chain(tx: ChangeSet&, suffix: const u8[:]) -> i64 {
    if tx.db.page_size != PAGE_SIZE || tx.db.usable != PAGE_SIZE || suffix.len == 0 { return 0; }
    let count = spill_pages(suffix.len);
    let first = tx.db.pages+tx.added+1;
    if count > MAX_SHARD_PAGES-first+1 { return 0; }
    let offset = tx.dirty.len;
    for i in count { if allocate_page(tx) != first+i { return 0; } }
    fill_chain(tx.dirty[offset..],first,suffix);
    return first;
}

fn bump_generation(tx: ChangeSet&) {
    let header = edit(tx, 1);
    let counter: i64 = binary::u32be(header, 24);
    put32(header, 24, counter + 1);
    put32(header, 28, tx.db.pages + tx.added);
    put32(header, 92, counter + 1);
    put32(header, 96, 0);
}

// Both journal policies publish the same dense change set. Validate the
// final length before either policy begins I/O. Every added page must be
// supplied once in allocation order, and page one must name the new end.
fn prepared_pages(tx: const ChangeSet&) -> i64 {
    let count = tx.numbers.len;
    if !tx.ready || tx.db.local || tx.db.page_size != PAGE_SIZE || count < 1
        || tx.db.pages < 0 || (tx.db.pages == 0 && (tx.db.image.len != 0 || tx.added == 0))
        || tx.db.pages > MAX_SHARD_PAGES || count > MAX_SHARD_PAGES
        || tx.added < 0 || tx.added > MAX_SHARD_PAGES-tx.db.pages
        || tx.dirty.len != count*PAGE_SIZE { return 0; }
    let pages = tx.db.pages+tx.added;
    var seen: u8[MAX_SHARD_PAGES] = [0; MAX_SHARD_PAGES];
    var extent = tx.db.pages;
    for number,i in tx.numbers {
        if number < 1 || number > pages || seen[number-1] != 0 { return 0; }
        seen[number-1] = 1;
        if number > extent {
            if number != extent+1 { return 0; }
            extent = number;
        }
        if number == 1 && binary::u32be(tx.dirty[..],i*PAGE_SIZE+28) != pages { return 0; }
    }
    if seen[0] == 0 || extent != pages { return 0; }
    return pages;
}

// Export to a fresh buffer. Publication to a live file requires the VFS protocol.
fn snapshot(tx: const ChangeSet&, out: u8[>..]&) -> const u8[:] {
    if !tx.ready || out.len != 0 { return "no prepared image or nonempty output"; }
    let width = tx.db.page_size;
    out.append(tx.db.image);
    out.resize((tx.db.pages + tx.added) * width, 0);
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
    db.pages += tx.added;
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
