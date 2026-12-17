// One page set for initial creation, rollback-mode promotion and WAL growth.
// DD has no ALTER sequence. Only an exact prefix of its three tables may grow.
namespace sqlite;
import sqlite.leaf;
import sqlite.wal_append;
import sqlite.journal;
import std;
import binary;

fn prefix_index(db: Database, number: i64) -> bool {
    var cursor = Cursor { db: db, .. };
    var row = Row {};
    var keys: IndexKey[>..] = [];
    var arena: u8[>..] = [];
    if start(cursor,number).len != 0 { return false; }
    loop {
        let more, err = next(cursor,row);
        if err.len != 0 { return false; }
        if !more { break; }
        if row.rowid <= 0 || !control_record(number,row.values[..]) { return false; }
        let pos = arena.len;
        arena.append(row.payload[..]);
        keys.push(pk(arena[pos..],row.values[..],number,row.rowid,keys.len,true));
    }
    sort(keys[..]) { a,b => index_less(a,b) };
    return check_index(db,number+1,NO_CHANGES[..],keys[..]);
}

fn control_prefix(db: Database) -> bool {
    if db.pages == 8 { return control_layout(db); }
    if db.pages != 1 && db.pages != 3 && db.pages != 5 { return false; }
    if db.page_size != PAGE_SIZE || db.usable != PAGE_SIZE || binary::u32be(db.image,32) != 0
        || binary::u32be(db.image,36) != 0 || binary::u32be(db.image,52) != 0
        || binary::u32be(db.image,64) != 0 { return false; }
    var ref: u8[>..] = [];
    if control_catalog(ref,db.pages).len != 0 || !matches_catalog(db,ref[..]) { return false; }
    if db.pages == 1 { return db.image[100..108] == ref[100..108]; }
    if !prefix_index(db,2) { return false; }
    return db.pages == 3 || prefix_index(db,4);
}

fn catalog_base(image: const u8[:]) -> Database, bool {
    if image.len == 0 {
        return Database { image: image, page_size: PAGE_SIZE, usable: PAGE_SIZE, .. },true;
    }
    if image.len < PAGE_SIZE || image.len > 8*PAGE_SIZE { return Database { image: image, .. },false; }
    let db,err = parse_header(image,image[18] == 2,true);
    return db,err.len == 0 && control_prefix(db);
}

fn stage_catalog(tx: ChangeSet&) -> bool {
    let old = tx.db.pages;
    if tx.ready || tx.numbers.len != 0 || (old > 0 && !control_prefix(tx.db)) { return false; }
    if old == 8 && tx.db.image[18] == 2 { return false; }
    var ref: u8[>..] = [];
    if control_catalog(ref).len != 0 { return false; }
    // All existing data and index leaves keep their root page and rowids.
    for i in old..8 {
        if allocate_page(tx) != i+1 { return false; }
        copy_from(edit(tx,i+1),ref[i*PAGE_SIZE..(i+1)*PAGE_SIZE]);
    }
    let header = edit(tx,1);
    if old != 0 && old < 8 {
        copy_from(header[100..],ref[100..PAGE_SIZE]);
        put32(header,44,4);
        put32(header,56,1);
    }
    let added: i64 = match old { 0,1 => 3, 3 => 2, 5 => 1, _ => 0 };
    let cookie: i64 = if old == 0 { 0 } else { binary::u32be(header,40) };
    put32(header,40,cookie+added);
    header[18] = 2;
    header[19] = 2;
    if old != 0 { bump_generation(tx); }
    tx.ready = true;
    return prepared_pages(tx) == 8;
}

struct Catalog {}
fn encode_frames(op: Catalog, image: const u8[:], prefix: const u8[:], out: u8[>..]&) -> const u8[:] {
    let db,ok = catalog_base(image);
    if !ok || db.pages < 1 || db.pages == 8 { return "unexpected migration source"; }
    var tx = ChangeSet { db: db, .. };
    if !stage_catalog(tx) { return "failed catalog migration"; }
    return append_frames(tx,prefix,out);
}

// Recognize only this pager's one-sector creation or one-preimage conversion.
// Regenerate the expected SQLite journal and target before authorizing replay.
// The VFS owns the database EXCLUSIVE range and excludes WAL sidecars.
fn catalog_undo(current: const u8[:], log: const u8[:], prior: u8[>..]&) -> bool {
    if current.len > 8*PAGE_SIZE || log.len > PAGE_SIZE+4104 || prior.len != 0 { return false; }
    let published = log.len >= 28 && log[..8] == JOURNAL_MAGIC
        && (binary::u32be(log,16) == 0 || binary::u32be(log,8) == 1);
    if published {
        if log.len < PAGE_SIZE { return false; }
        let pages: i64 = binary::u32be(log,16);
        if pages > 8 || pages*PAGE_SIZE > current.len { return false; }
        if pages != 0 {
            if log.len != PAGE_SIZE+4104 { return false; }
            prior.append(log[PAGE_SIZE+4..2*PAGE_SIZE+4]);
            prior.append(current[PAGE_SIZE..pages*PAGE_SIZE]);
        }
    } else {
        // Before the header is armed the main file must still be original.
        prior.append(current);
    }
    let db,ok = catalog_base(prior[..]);
    if !ok || (db.pages != 0 && prior[18] != 1) { return false; }
    var tx = ChangeSet { db: db, .. };
    if !stage_catalog(tx) { return false; }
    var expected: u8[>..] = [];
    let nonce: u32 = if log.len >= 16 { binary::u32be(log,12) } else { 0 };
    if journal(tx,nonce,expected).len != 0 || log.len > expected.len { return false; }
    if !published {
        // A torn first write can stop in the randomly chosen nonce.
        if log.len > 12 && log.len < 16 { for i in 12..log.len { expected[i] = log[i]; } }
        var zero = false;
        for i in min(12,log.len) {
            if log[i] == 0 { zero = true; }
            if zero { expected[i] = 0; }
        }
        return log == expected[..log.len];
    }
    if log != expected[..] { return false; }
    // Even a well-formed journal must not erase an unrelated database.
    var target: u8[>..] = [];
    if snapshot(tx,target).len != 0 { return false; }
    for b,i in current {
        if b != target[i] && (i >= prior.len || b != prior[i]) { return false; }
    }
    return true;
}
