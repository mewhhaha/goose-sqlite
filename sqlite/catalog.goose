// One page set for initial creation, rollback-mode promotion and WAL growth.
// DD has no ALTER sequence. Only exact ordered catalog prefixes may grow.
namespace sqlite;
import sqlite.leaf;
import sqlite.wal_append;
import sqlite.journal;
import std;
import binary;

enum Target { None, Control, Cache, Shard }

fn prefix_index(db: Database, number: i64, control: bool = true) -> bool {
    var cursor = Cursor { db: db, .. };
    var row = Row {};
    var keys: IndexKey[>..] = [];
    var arena: u8[>..] = [];
    if start(cursor,number).len != 0 { return false; }
    loop {
        let more, err = next(cursor,row);
        if err.len != 0 { return false; }
        if !more { break; }
        if row.rowid <= 0 || !valid_edit(control,number,row.values[..],9223372036854775807,false) { return false; }
        let pos = arena.len;
        arena.append(row.payload[..]);
        keys.push(pk(arena[pos..],row.values[..],number,row.rowid,keys.len,control));
    }
    sort(keys[..]) { a,b => index_less(a,b) };
    var layout = KvLayout {};
    if number == 3 && db.pages > 12 && !kv_children(db,layout) { return false; }
    return check_index(db,number+1,layout.indexes[..],keys[..]);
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

// DD commits CREATE state_floor and the singleton insert separately.
// An empty leaf may be seeded. Never overwrite another singleton or a bad row.
fn missing_seed(db: Database) -> bool {
    return db.pages >= 2 && binary::u16be(page(db,2),3) == 0;
}

fn catalog_prefix(db: Database, target: Target) -> bool {
    if target == Target.None { return false; }
    if db.pages == 1 || target == Target.Control { return control_prefix(db); }
    if target == Target.Cache { return cache_layout(db) && prefix_index(db,2,false); }
    if db.page_size != PAGE_SIZE || db.usable != PAGE_SIZE || db.pages < 2
        || binary::u32be(db.image,32) != 0 || binary::u32be(db.image,36) != 0
        || binary::u32be(db.image,52) != 0 || binary::u32be(db.image,64) != 0 { return false; }
    var ref: u8[>..] = [];
    if db.pages >= 12 {
        if !shard_layout(db) { return false; }
    } else if create_shard(ref,db.pages).len != 0 || !matches_catalog(db,ref[..]) { return false; }
    if missing_seed(db) {
        // Only a pristine, empty table can be recovered as an interrupted seed.
        if db.pages != 2 { return false; }
        var empty: u8[PAGE_SIZE] = [0; PAGE_SIZE];
        init_leaf(empty[..],0);
        if page(db,2) != empty[..] { return false; }
    } else if persisted_floor(db) < 0 { return false; }
    for i in 5 {
        let root = 3 + 2*i;
        if root >= db.pages { break; }
        if !prefix_index(db,root,false) { return false; }
    }
    return true;
}

fn schema_count(target: Target, pages: i64) -> i64 {
    if pages < 2 { return 0; }
    if target == Target.Shard { return min(6,pages/2); }
    return min(3,pages/2);
}

fn root_count(target: Target) -> i64 {
    if target == Target.Control { return 8; }
    if target == Target.Cache { return 3; }
    return if target == Target.Shard { 12 } else { 0 };
}

fn catalog_base(image: const u8[:], target: Target) -> Database, bool {
    if image.len == 0 {
        return Database { image: image, page_size: PAGE_SIZE, usable: PAGE_SIZE, .. },target != Target.None;
    }
    if image.len < PAGE_SIZE || image.len > MAX_SHARD_PAGES*PAGE_SIZE { return Database { image: image, .. },false; }
    let db,err = parse_header(image,image[18] == 2,true);
    return db,err.len == 0 && catalog_prefix(db,target);
}

fn stage_catalog(tx: ChangeSet&, target: Target) -> bool {
    let old = tx.db.pages;
    let final_pages = root_count(target);
    if final_pages == 0 || tx.ready || tx.numbers.len != 0 || (old > 0 && !catalog_prefix(tx.db,target)) { return false; }
    if old >= final_pages && tx.db.image[18] == 2 { return false; }
    var ref: u8[>..] = [];
    let err = if target == Target.Shard { create_shard(ref) }
        else if target == Target.Cache { create_cache(ref) } else { control_catalog(ref) };
    if err.len != 0 { return false; }
    for i in old..final_pages {
        if allocate_page(tx) != i+1 { return false; }
        copy_from(edit(tx,i+1),ref[i*PAGE_SIZE..(i+1)*PAGE_SIZE]);
    }
    let header = edit(tx,1);
    if old != 0 && old < final_pages {
        copy_from(header[100..],ref[100..PAGE_SIZE]);
        put32(header,44,4);
        put32(header,56,1);
    }
    let added = schema_count(target,final_pages)-schema_count(target,old);
    let cookie: i64 = if old == 0 { 0 } else { binary::u32be(header,40) };
    put32(header,40,cookie+added);
    header[18] = 2;
    header[19] = 2;
    if old != 0 { bump_generation(tx); }
    if target == Target.Shard && missing_seed(tx.db) {
        copy_from(edit(tx,2),ref[PAGE_SIZE..2*PAGE_SIZE]);
    }
    tx.ready = true;
    return prepared_pages(tx) == max(final_pages,old);
}

struct Catalog { target: Target }
fn encode_frames(op: Catalog, image: const u8[:], prefix: const u8[:], out: u8[>..]&) -> const u8[:] {
    let db,ok = catalog_base(image,op.target);
    if !ok || db.pages < 1 || db.pages >= root_count(op.target) { return "unexpected migration source"; }
    var tx = ChangeSet { db: db, .. };
    if !stage_catalog(tx,op.target) { return "failed catalog migration"; }
    return append_frames(tx,prefix,out);
}

// Recognize only this pager's one-sector creation or one or two preimage conversion.
// Regenerate the expected SQLite journal and target before authorizing replay.
// The VFS owns the database EXCLUSIVE range and excludes WAL sidecars.
fn catalog_undo(current: const u8[:], log: const u8[:], target_kind: Target, prior: u8[>..]&) -> bool {
    if current.len > MAX_SHARD_PAGES*PAGE_SIZE || log.len > PAGE_SIZE+8208 || prior.len != 0 { return false; }
    let published = log.len >= 28 && log[..8] == JOURNAL_MAGIC
        && (binary::u32be(log,16) == 0 || binary::u32be(log,8) > 0);
    if published {
        if log.len < PAGE_SIZE { return false; }
        let pages: i64 = binary::u32be(log,16);
        if pages > MAX_SHARD_PAGES || pages*PAGE_SIZE > current.len { return false; }
        if pages != 0 {
            let records: i64 = binary::u32be(log,8);
            if records < 1 || records > min(pages,2) || log.len != PAGE_SIZE+records*4104 { return false; }
            for i in records {
                let pos = PAGE_SIZE+i*4104;
                if binary::u32be(log,pos) != i+1 { return false; }
                prior.append(log[pos+4..pos+4+PAGE_SIZE]);
            }
            prior.append(current[records*PAGE_SIZE..pages*PAGE_SIZE]);
        }
    } else {
        // Before the header is armed the main file must still be original.
        prior.append(current);
    }
    let db,ok = catalog_base(prior[..],target_kind);
    if !ok || (db.pages != 0 && prior[18] != 1) { return false; }
    var tx = ChangeSet { db: db, .. };
    if !stage_catalog(tx,target_kind) { return false; }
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
    if snapshot(tx,target).len != 0 || current.len > target.len { return false; }
    for b,i in current {
        if b != target[i] && (i >= prior.len || b != prior[i]) { return false; }
    }
    return true;
}
