namespace sqlite;
import sqlite;
import binary;
import std;

// Bound the mutable working set independently of the offline reader. All
// clients validate ownership of every page beyond their fixed catalog roots.
const MAX_PAGER_PAGES: i64 = 128;
// One slot is always reserved for the final commit-size page one.
// KV writer, exclusive suffix recovery and live reconciliation share
// this bound. A buffered cache response can require 131 overflow pages,
// plus tree repair, freelist and commit frames.
const WINDOW_DIRTY: i64 = 64;
const CACHE_DIRTY: i64 = 160;
const MAX_CACHE_BODY: i64 = 512*1024;
// Headers, variant, local PK and record header are separate from the body.
const MAX_CACHE_RECORD: i64 = MAX_CACHE_BODY + 12*1024;
// At most one 4096-byte sector header per preimage, plus a final
// unpublished sector. Stock FULL synchronization can spill many segments.
const MAX_JOURNAL_BYTES: i64 = PAGE_SIZE + MAX_PAGER_PAGES*(2*PAGE_SIZE+8);

fn state_size(n: i64) -> bool {
    return n >= 12 && n <= MAX_PAGER_PAGES;
}

const MAX_BLOB: i64 = 12288;
const MAX_MUTABLE_RECORD: i64 = 16384;

// The bounded pager can enumerate all free pages in one SQLite trunk.
// Import stock chains with any number of trunks, including empty trunks.
// Never follow a leaf as a trunk or lend pages until ownership is checked.
struct FreePages {
    slots: i64[MAX_PAGER_PAGES] = [0;MAX_PAGER_PAGES],
    count: i64 = 0,
    changed: bool = false,
}

fn collect_free(db: Database, roots: i64, slots: FreePages&) -> bool {
    let header = page(db,1);
    let total: i64 = binary::u32be(header,36);
    var head: i64 = binary::u32be(header,32);
    if db.pages > MAX_PAGER_PAGES || total > db.pages-roots || slots.count != 0 { return false; }
    var seen: u8[MAX_PAGER_PAGES] = [0;MAX_PAGER_PAGES];
    while head != 0 {
        if head <= roots || head > db.pages || slots.count >= total { return false; }
        let trunk = page(db,head);
        let leaves: i64 = binary::u32be(trunk,4);
        if leaves > (PAGE_SIZE-8)/4 || leaves >= total-slots.count { return false; }
        for i in (leaves+1) {
            let n: i64 = if i == 0 { head } else { binary::u32be(trunk,4+i*4) };
            if n <= roots || n > db.pages || seen[n-1] != 0 { return false; }
            seen[n-1] = 1;
            slots.slots[slots.count] = n;
            slots.count += 1;
        }
        head = binary::u32be(trunk,0);
    }
    return slots.count == total;
}

fn retire(slots: FreePages&, n: i64) -> bool {
    if n <= 0 || slots.count >= MAX_PAGER_PAGES { return false; }
    for i in slots.count { if slots.slots[i] == n { return false; } }
    slots.slots[slots.count] = n;
    slots.count += 1;
    slots.changed = true;
    return true;
}

// A transaction owns only the changed pages. The pinned base supplies unchanged
// pages and journal preimages. An error must never make partial edits publishable.
root struct ChangeSet {
    db: Database,
    numbers: i64[>..] = [],
    dirty: u8[>..] = [],
    added: i64 = 0,
    free: FreePages = FreePages {},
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
    if tx.ready { return 0; }
    if tx.free.count > 0 {
        tx.free.count -= 1;
        tx.free.changed = true;
        let n = tx.free.slots[tx.free.count];
        let data = edit(tx,n);
        for i in data.len { data[i] = 0; }
        return n;
    }
    if tx.db.pages + tx.added >= MAX_PAGER_PAGES { return 0; }
    tx.added += 1;
    let n = tx.db.pages + tx.added;
    tx.numbers.push(n);
    var blank: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    tx.dirty.append(blank[..]);
    return n;
}

// Reserve once per cell, even across a split retry. Pages returned by a
// stock freelist need not be adjacent. Never hold edit() views across growth.
fn allocate_chain(tx: ChangeSet&, suffix: const u8[:]) -> i64 {
    if tx.db.page_size != PAGE_SIZE || tx.db.usable != PAGE_SIZE || suffix.len == 0 { return 0; }
    let count = spill_pages(suffix.len);
    if count > MAX_PAGER_PAGES-tx.db.pages-tx.added+tx.free.count { return 0; }
    var chain: i64[>..] = [];
    chain.resize(count,0);
    for i in count {
        chain[i] = allocate_page(tx);
        if chain[i] == 0 { return 0; }
    }
    for i in count {
        let link = if i+1 < count { chain[i+1] } else { 0 };
        fill_spill(edit(tx,chain[i]),link,suffix,i);
    }
    return chain[0];
}

// Only the trunk and header describe free space. Other free pages are
// opaque until allocated, then fully initialized via the normal dirty set.
fn stage_free(tx: ChangeSet&) {
    let count = tx.free.count;
    let head = if count > 0 { tx.free.slots[0] } else { 0 };
    if head != 0 {
        let trunk = edit(tx,head);
        for i in trunk.len { trunk[i] = 0; }
        put32(trunk,4,count-1);
        for i in 1..count { put32(trunk,4+i*4,tx.free.slots[i]); }
    }
    let header = edit(tx, 1);
    put32(header,32,head);
    put32(header,36,count);
}

fn bump_generation(tx: ChangeSet&) {
    if tx.free.changed { stage_free(tx); }
    stamp_generation(edit(tx,1),tx.db.pages+tx.added);
}

fn stamp_generation(header: u8[:], pages: i64) {
    let counter: i64 = binary::u32be(header, 24);
    put32(header, 24, counter + 1);
    put32(header, 28, pages);
    put32(header, 92, counter + 1);
    put32(header, 96, 0);
}

// Both journal policies publish the same dense change set. Validate the
// final length before either policy begins I/O. Every added page must be
// supplied once in allocation order, and page one must name the new end.
fn prepared_pages(tx: const ChangeSet&) -> i64 {
    if !tx.ready { return 0; }
    return prepared_extent(tx.db,tx.added,tx.numbers[..],tx.dirty[..],0);
}

// A compact journal stores consecutive pages. A live window leaves a
// private 24-byte header before each image for in-place WAL publication.
fn prepared_extent(db: Database, added: i64, numbers: const i64[:], images: const u8[:], prefix: i64, cache: bool = false) -> i64 {
    if prefix != 0 && prefix != 24 { return 0; }
    let window = prefix == 24;
    let limit = if window { LIVE_PAGE_LIMIT } else { MAX_PAGER_PAGES };
    // Only a verified cache catalog may use the larger response budget.
    let budget = if cache { CACHE_DIRTY } else { WINDOW_DIRTY };
    if window && (db.image.len != PAGE_SIZE || numbers.len > budget) { return 0; }
    let count = numbers.len;
    let width = PAGE_SIZE+prefix;
    if db.local || db.page_size != PAGE_SIZE || count < 1
        || db.pages < 0 || (db.pages == 0 && (db.image.len != 0 || added == 0))
        || db.pages > limit || (!window && count > MAX_PAGER_PAGES)
        || added < 0 || added > limit-db.pages
        || images.len != count*width { return 0; }
    let pages = db.pages+added;
    var has_header = false;
    var extent = db.pages;
    for number,i in numbers {
        if !live_page(number) || number > pages { return 0; }
        for j in i { if numbers[j] == number { return 0; } }
        if number == 1 {
            if binary::u32be(images,i*width+prefix+28) != pages { return 0; }
            has_header = true;
        }
        if number > extent {
            if number != next_page(extent) { return 0; }
            extent = number;
        }
    }
    if !has_header || extent != pages { return 0; }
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
    var extent = tx.db.pages+tx.added;
    if item.db.pages != extent { return false; }
    for n in item.numbers {
        if n < 1 || n > extent+1 || n > MAX_PAGER_PAGES { return false; }
        extent = max(n,extent);
    }
    if extent != item.db.pages+item.added { return false; }
    for n, i in item.numbers {
        let data = item.dirty[i*width..(i+1)*width];
        if n > tx.db.pages+tx.added {
            tx.numbers.push(n);
            tx.dirty.append(data);
            tx.added += 1;
        } else {
            copy_from(edit(tx, n), data);
        }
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
