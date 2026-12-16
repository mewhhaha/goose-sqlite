namespace sqlite;
import sqlite;
import sqlite.dd;
import sqlite.pager;
import std;
import binary;

struct Key {
    worker: const u8[:],
    binding: const u8[:],
    key: const u8[:],
}

struct IndexKey {
    parts: (const u8[:])[4],
    arity: i64,
    rowid: i64,
    slot: i64,
}

fn byte_less(a: const u8[:], b: const u8[:]) -> bool {
    for i in 0..min(a.len, b.len) {
        if a[i] != b[i] { return a[i] < b[i]; }
    }
    return a.len < b.len;
}

fn index_less(left: IndexKey, right: IndexKey) -> bool {
    for i in min(left.arity, right.arity) {
        if left.parts[i] != right.parts[i] { return byte_less(left.parts[i], right.parts[i]); }
    }
    return left.arity < right.arity;
}

// SQLite format 4 stores the two small constants entirely in the header.
fn positive_type(n: i64) -> u8 {
    if n <= 1 { return (8 + n) as u8; }
    if n <= 127 { return 1; }
    if n <= 32767 { return 2; }
    if n <= 8388607 { return 3; }
    if n <= 2147483647 { return 4; }
    if n <= 140737488355327 { return 5; }
    return 6;
}

fn positive_body(record: u8[>..]&, n: i64) {
    let code = positive_type(n);
    let width: i64 = match code { 5 => 6, 6 => 8, 8, 9 => 0, _ => code };
    for i in width { record.push((n >> (8 * (width - i - 1))) as! u8); }
}

fn key_header(record: u8[>..]&, k: Key) {
    record.push(0);
    write_varint(record, 13 + 2 * k.worker.len);
    write_varint(record, 13 + 2 * k.binding.len);
    write_varint(record, 13 + 2 * k.key.len);
}

fn key_body(record: u8[>..]&, k: Key) {
    record[0] = record.len as u8;
    record.append(k.worker);
    record.append(k.binding);
    record.append(k.key);
}

fn index_record(record: u8[>..]&, item: IndexKey) {
    record.push(0);
    for i in item.arity { write_varint(record, 13 + 2 * item.parts[i].len); }
    record.push(positive_type(item.rowid));
    record[0] = record.len as u8;
    for i in item.arity { record.append(item.parts[i]); }
    positive_body(record, item.rowid);
}

// Validate the catalog by record, independent of the page's freeblocks and
// cell packing. In particular, reject triggers or different PK collations.
fn shard_layout(db: Database) -> bool {
    return state_size(db.pages) && fixed_layout(db);
}

fn cache_layout(db: Database) -> bool {
    return db.pages == 3 && fixed_layout(db);
}

// The only movable pages are the complete, dense set of KV children.
// Check ownership and each divider against the last rowid in its left leaf
// before reusing any page. Stock can number siblings out of rowid order.
fn kv_children(db: Database) -> bool {
    let root_page = page(db, 3);
    let count: i64 = binary::u16be(root_page, 3);
    let first: i64 = binary::u16be(root_page, 5);
    if root_page[0] != 5 || count+1 != db.pages-12 || first < 12+count*2 || first > PAGE_SIZE {
        return false;
    }
    var seen: bool[MAX_SHARD_PAGES] = [false; MAX_SHARD_PAGES];
    var previous = 0;
    for i in (count+1) {
        var n: i64 = binary::u32be(root_page, 8);
        var divider = 0;
        if i < count {
            let ptr: i64 = binary::u16be(root_page, 12+2*i);
            if ptr < first || ptr+4 >= PAGE_SIZE { return false; }
            n = binary::u32be(root_page, ptr);
            var offset = ptr+4;
            let key, ok = read_varint(root_page, offset);
            if !ok { return false; }
            divider = key;
        }
        if n <= 12 || n > db.pages || seen[n-1] { return false; }
        seen[n-1] = true;
        let leaf = page(db, n);
        let rows: i64 = binary::u16be(leaf, 3);
        let start: i64 = binary::u16be(leaf, 5);
        if leaf[0] != 13 || rows == 0 || start < 8+2*rows || start > PAGE_SIZE { return false; }
        for j in rows {
            var pos: i64 = binary::u16be(leaf, 8+2*j);
            if pos < start { return false; }
            let size, complete = read_varint(leaf, pos);
            let id, good = read_varint(leaf, pos);
            if !complete || !good || size < 1 || size > PAGE_SIZE-35 || size > PAGE_SIZE-pos
                || id <= previous { return false; }
            previous = id;
        }
        if i < count && divider != previous { return false; }
    }
    return true;
}

fn fixed_layout(db: Database) -> bool {
    if (!state_size(db.pages) && db.pages != 3) || db.page_size != PAGE_SIZE || db.usable != PAGE_SIZE
        || binary::u32be(page(db, 1), 32) != 0 || binary::u32be(page(db, 1), 36) != 0 || binary::u32be(page(db, 1), 52) != 0 {
        return false;
    }
    var reference: u8[>..] = [];
    let why = if db.pages >= 12 { create_shard(reference) } else { create_cache(reference) };
    if why.len != 0 { return false; }
    let expected, err = open(reference[..]);
    if err.len != 0 { return false; }
    for i in 1..(expected.pages+1) {
        if i == 3 && db.pages > 12 {
            if !kv_children(db) { return false; }
            continue;
        }
        let h = if i == 1 { 100 } else { 0 };
        if page(db, i)[h] != page(expected, i)[h] { return false; }
    }
    var a = Cursor { db: db, .. };
    var b = Cursor { db: expected, .. };
    var left = Row {};
    var right = Row {};
    if schema(a).len != 0 || schema(b).len != 0 { return false; }
    loop {
        let x, xe = next(a, left);
        let y, ye = next(b, right);
        if xe.len != 0 || ye.len != 0 || x != y { return false; }
        if !x { return true; }
        if left.rowid != right.rowid || left.payload[..] != right.payload[..] { return false; }
    }
}

fn clear_leaf(data: u8[:], kind: u8) {
    for i in data.len { data[i] = 0; }
    init_leaf(data, 0);
    data[0] = kind;
}

// Verify each current PK entry against the table before allowing a repack.
fn check_index(data: const u8[:], keys: const IndexKey[:]) -> bool {
    let count: i64 = binary::u16be(data, 3);
    let first: i64 = binary::u16be(data, 5);
    if count != keys.len || first < 8 + 2 * count || first > data.len { return false; }
    var record: u8[>..] = [];
    for item, i in keys {
        if i > 0 && !index_less(keys[i - 1], item) { return false; }
        var pos: i64 = binary::u16be(data, 8 + i * 2);
        if pos < first { return false; }
        let size, ok = read_varint(data, pos);
        if !ok || size < 1 || size > 1002 || size > data.len - pos { return false; }
        record.clear();
        index_record(record, item);
        if record[..] != data[pos..pos+size] { return false; }
    }
    return true;
}

// DD also consults these maxima on restart. Refuse a regressed floor instead
// of issuing a version that could already have been used by Memory.
fn floor_covers(db: Database, root_page: i64, column: i64, floor: i64) -> bool {
    var c = Cursor { db: db, .. };
    var row = Row {};
    if start(c, root_page).len != 0 { return false; }
    loop {
        let more, err = next(c, row);
        if err.len != 0 { return false; }
        if !more { return true; }
        if row.values.len <= column || row.values[column].kind != Kind.Integer
            || row.values[column].integer > floor { return false; }
    }
}

// The caller already verified the old index against the table. Locate one
// insertion point in that order. Repack only if the free space is fragmented.
fn lower_bound(keys: const IndexKey[:], target: IndexKey) -> i64 {
    var lo = 0;
    var hi = keys.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if index_less(keys[mid], target) { lo = mid + 1; }
        else { hi = mid; }
    }
    return lo;
}

fn insert_index(data: u8[:], keys: const IndexKey[:], item: IndexKey, lo: i64) -> const u8[:] {
    var record: u8[>..] = [];
    index_record(record, item);
    let err = insert_leaf_at(data, 0, 0, record[..], lo);
    if err != LEAF_FULL || (binary::u16be(data, 1) == 0 && data[7] == 0) {
        return err;
    }
    clear_leaf(data, 10);
    for i in 0..(keys.len + 1) {
        record.clear();
        if i == lo { index_record(record, item); }
        else if i < lo { index_record(record, keys[i]); }
        else { index_record(record, keys[i - 1]); }
        let why = insert_leaf(data, 0, 0, record[..]);
        if why.len != 0 { return why; }
    }
    return "";
}

struct Cell {
    rowid: i64,
    payload: const u8[:],
}

fn persisted_floor(db: Database) -> i64 {
    var cur = Cursor { db: db, .. };
    var row = Row {};
    if start(cur, 2).len != 0 || binary::u16be(page(db, 2), 3) != 1 { return -1; }
    let found, why = next(cur, row);
    if !found || why.len != 0 || row.rowid != 1 || row.values.len != 2
        || row.values[0].kind != Kind.Null || row.values[1].kind != Kind.Integer {
        return -1;
    }
    return row.values[1].integer;
}

fn reserve_versions(tx: ChangeSet&, hint: i64, count: i64, exact: bool, base: i64&) -> const u8[:] {
    if count < 1 { return "invalid version count"; }
    let db = tx.db;
    if !shard_layout(db) { return "unsupported shard layout"; }
    let expected = persisted_floor(db);
    if expected < 0 { return "bad floor"; }
    if hint < 0 || (exact && expected != hint) {
        return "stale floor";
    }
    base = max(expected, hint);
    if base > 9223372036854775807 - count { return "version exhausted"; }
    if !floor_covers(db, 5, 7, expected) || !floor_covers(db, 7, 3, expected) {
        return "floor behind Memory";
    }
    let version = base + count;
    var record: u8[>..] = [3, 0, positive_type(version)];
    positive_body(record, version);
    let floor_page = edit(tx, 2);
    clear_leaf(floor_page, 13);
    let floor_err = insert_leaf(floor_page, 0, 1, record[..]);
    if floor_err.len != 0 { return floor_err; }

    if !floor_covers(db, 3, 6, expected) { return "invalid KV record or version"; }
    return "";
}

// Typed row edits on DD's rowid tables. Remove carries the encoded key only.
enum Action { Upsert, Insert, Remove }
struct Revision { start: i64, end: i64, action: Action }
root struct Revisions {
    buf: u8[>..] = [],
    entries: Revision[>..] = [],
}

fn append_change(changes: Revisions&, record: const u8[:], action: Action) -> bool {
    if record.len < 1 || record.len > PAGE_SIZE - 35 || changes.entries.len >= 256 { return false; }
    let start = changes.buf.len;
    changes.buf.append(record);
    changes.entries.push(Revision { start, changes.buf.len, action });
    return true;
}

fn key_arity(root_page: i64) -> i64 {
    return match root_page { 2 => 2, 3, 7 => 3, _ => 4 };
}

fn valid_record(root_page: i64, v: const Value[:], ceiling: i64, remove: bool) -> bool {
    let arity = key_arity(root_page);
    if v.len < arity { return false; }
    for i in arity { if v[i].kind != Kind.Text { return false; } }
    if remove { return v.len == arity && (root_page == 5 || root_page == 2); }
    if root_page == 2 {
        return v.len == 8 && v[2].kind == Kind.Integer && v[3].kind == Kind.Text
            && v[4].kind == Kind.Blob && v[5].kind == Kind.Text
            && (v[6].kind == Kind.Integer || v[6].kind == Kind.Null) && v[7].kind == Kind.Integer;
    }
    let version = match root_page { 3 => 6, 5 => 7, 7 => 3, 9 => 5, 11 => 4, _ => -1 };
    if version < 0 || v.len <= version || v[version].kind != Kind.Integer
        || v[version].integer < 0 || v[version].integer > ceiling { return false; }
    if root_page == 3 || root_page == 5 {
        return v.len == arity + 4 && v[arity].kind == Kind.Blob && v[arity+1].kind == Kind.Text
            && v[arity+2].kind == Kind.Integer && v[arity+2].integer >= 0 && v[arity+2].integer <= 1;
    }
    if root_page == 7 { return v.len == 5 && v[4].kind == Kind.Integer; }
    if root_page == 9 { return v.len == 6 && v[4].kind == Kind.Blob; }
    return v.len == 11 && v[5].kind == Kind.Integer && v[6].kind == Kind.Text
        && v[7].kind == Kind.Blob && v[8].kind == Kind.Text
        && v[9].kind == Kind.Integer && v[10].kind == Kind.Integer;
}

fn pk(payload: const u8[:], v: const Value[:], root_page: i64, id: i64, slot: i64) -> IndexKey {
    let n = key_arity(root_page);
    let a = payload[v[0].start..v[0].end];
    let b = payload[v[1].start..v[1].end];
    let c = if n > 2 { payload[v[2].start..v[2].end] } else { "" };
    let d = if n > 3 { payload[v[3].start..v[3].end] } else { "" };
    return IndexKey { parts: [a,b,c,d], arity: n, rowid: id, slot: slot };
}

// Read the original table and verify every PK cell once. Preserve existing
// rowids on upsert. Deleting the highest rowid permits SQLite-style reuse.
fn stage_rows(tx: ChangeSet&, number: i64, changes: const Revisions&, ceiling: i64) -> const u8[:] {
    if changes.entries.len == 0 { return ""; }
    if (number == 2 && tx.db.pages != 3)
        || (number != 2 && (!state_size(tx.db.pages) || number < 3 || number > 11 || number % 2 == 0)) {
        return "invalid table root";
    }
    for n in tx.numbers { if n == number { return "duplicate table edit"; } }
    let db = tx.db;
    let _ = edit(tx, number);
    var cur = Cursor { db: db, .. };
    var row = Row {};
    var arena: u8[>..] = [];
    var keys: IndexKey[>..] = [];
    var cells: Cell[>..] = [];
    var last = 0;
    if start(cur, number).len != 0 { return "bad table root"; }
    loop {
        let more, issue = next(cur, row);
        if issue.len != 0 { return issue; }
        if !more { break; }
        if row.rowid <= 0 || row.payload.len > PAGE_SIZE - 35
            || !valid_record(number, row.values[..], ceiling, false) {
            return "invalid record or version";
        }
        last = row.rowid;
        let p = arena.len;
        arena.append(row.payload[..]);
        keys.push(pk(arena[p..], row.values[..], number, last, cells.len));
        cells.push(Cell { rowid: last, payload: arena[p..] });
    }
    sort(keys[..]) { a, b => index_less(a, b) };
    if !check_index(page(db, number+1), keys[..]) {
        return if number == 3 { "inconsistent KV index" } else { "inconsistent primary index" };
    }
    var rebuild = false;
    for change in changes.entries {
        let payload = changes.buf[change.start..change.end];
        row.payload.clear();
        row.payload.append(payload);
        if decode(row).len != 0 || !valid_record(number, row.values[..], 9223372036854775807,
            change.action == Action.Remove) { return "invalid staged row"; }
        var item = pk(payload, row.values[..], number, 0, cells.len);
        let pos = lower_bound(keys[..], item);
        let exists = pos < keys.len && !index_less(item, keys[pos]);
        if change.action == Action.Remove {
            if !exists { continue; }
            cells[keys[pos].slot].payload = "";
            for j in pos..(keys.len-1) { keys[j] = keys[j+1]; }
            let _ = keys.pop();
            last = 0;
            for entry in keys { last = max(last, entry.rowid); }
            rebuild = true;
            continue;
        }
        if exists {
            if change.action == Action.Insert { return "duplicate primary key"; }
            cells[keys[pos].slot].payload = payload;
            continue;
        }
        if last == 9223372036854775807 { return "rowid exhausted"; }
        last += 1;
        item.rowid = last;
        if !rebuild {
            let issue = insert_index(edit(tx, number+1), keys[..], item, pos);
            if issue.len != 0 { return issue; }
        }
        keys.push(item);
        var j = keys.len - 1;
        while j > pos { keys[j] = keys[j-1]; j -= 1; }
        keys[pos] = item;
        cells.push(Cell { rowid: last, payload: payload });
    }
    if number == 3 { return pack_kv(tx, cells[..]); }
    let data = edit(tx, number);
    clear_leaf(data, 13);
    for cell in cells {
        if cell.payload.len == 0 { continue; }
        let err = insert_leaf(data, 0, cell.rowid, cell.payload);
        if err.len != 0 { return err; }
    }
    if rebuild {
        let idx = edit(tx, number+1);
        clear_leaf(idx, 10);
        var record: u8[>..] = [];
        for item in keys {
            record.clear();
            index_record(record, item);
            let err = insert_leaf(idx, 0, 0, record[..]);
            if err.len != 0 { return err; }
        }
    }
    return "";
}

// KV edits are upserts or tombstones. Preserve each rowid, the root and
// the PK index. Reuse existing leaves before growing the file. Reserve one
// row per remaining old leaf so smaller replacements never orphan pages.
fn pack_kv(tx: ChangeSet&, cells: const Cell[:]) -> const u8[:] {
    let old = tx.db.pages - 12;
    if cells.len < old { return "cannot retire KV pages"; }
    var leaf = if old == 0 { 3 } else { 13 };
    clear_leaf(edit(tx, leaf), 13);
    var nodes: Child[>..] = [];
    for cell, i in cells {
        let reserve = i > 0 && cells.len-i == old-nodes.len-1;
        let err = if reserve { LEAF_FULL } else {
            insert_leaf(edit(tx, leaf), 0, cell.rowid, cell.payload)
        };
        if err.len == 0 { continue; }
        if err != LEAF_FULL || i == 0 { return err; }
        if leaf == 3 {
            leaf = allocate_page(tx);
            if leaf == 0 { return "KV page limit"; }
            copy_from(edit(tx, leaf), edit(tx, 3));
        }
        nodes.push(Child { number: leaf, maximum: cells[i-1].rowid });
        leaf = if nodes.len < old { 13 + nodes.len } else { allocate_page(tx) };
        if leaf == 0 { return "KV page limit"; }
        let data = edit(tx, leaf);
        clear_leaf(data, 13);
        let why = insert_leaf(data, 0, cell.rowid, cell.payload);
        if why.len != 0 { return why; }
    }
    if nodes.len != 0 {
        nodes.push(Child { number: leaf, maximum: cells[cells.len-1].rowid });
        if !table_interior(edit(tx, 3), nodes[..]) { return "invalid KV branch"; }
    }
    return "";
}
