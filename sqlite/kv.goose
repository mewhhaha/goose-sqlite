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

struct Mutation {
    identity: Key,
    value: const u8[:],
    encoding: const u8[:],
    deleted: bool = false,
}

struct IndexKey {
    identity: Key,
    rowid: i64,
    slot: i64,
}

fn byte_less(a: const u8[:], b: const u8[:]) -> bool {
    for i in 0..min(a.len, b.len) {
        if a[i] != b[i] { return a[i] < b[i]; }
    }
    return a.len < b.len;
}

fn key_less(a: Key, b: Key) -> bool {
    if a.worker != b.worker { return byte_less(a.worker, b.worker); }
    if a.binding != b.binding { return byte_less(a.binding, b.binding); }
    return byte_less(a.key, b.key);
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
    key_header(record, item.identity);
    record.push(positive_type(item.rowid));
    key_body(record, item.identity);
    positive_body(record, item.rowid);
}

fn kv_record(record: u8[>..]&, op: Mutation, version: i64) {
    key_header(record, op.identity);
    write_varint(record, 12 + 2 * op.value.len);
    write_varint(record, 13 + 2 * op.encoding.len);
    record.push(if op.deleted { 9 } else { 8 });
    record.push(positive_type(version));
    key_body(record, op.identity);
    record.append(op.value);
    record.append(op.encoding);
    positive_body(record, version);
}

// Validate the catalog by record, independent of the page's freeblocks and
// cell packing. In particular, reject triggers or different PK collations.
fn shard_layout(db: Database) -> bool {
    if db.pages != 12 || db.page_size != PAGE_SIZE || db.usable != PAGE_SIZE
        || binary::u32be(db.image, 36) != 0 || binary::u32be(db.image, 52) != 0 {
        return false;
    }
    var reference: u8[>..] = [];
    if create_shard(reference).len != 0 { return false; }
    let expected, err = open(reference[..]);
    if err.len != 0 { return false; }
    for i in 1..13 {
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
        if i > 0 && !key_less(keys[i - 1].identity, item.identity) { return false; }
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
fn lower_bound(keys: const IndexKey[:], target: Key) -> i64 {
    var lo = 0;
    var hi = keys.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if key_less(keys[mid].identity, target) { lo = mid + 1; }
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

// A compare-and-swap uses an exact persisted floor. DD reservations use
// max(cached, persisted) under the writer lock and may skip rolled back IDs.
struct Batch {
    ops: const Mutation[:],
    floor: i64,
    exact: bool = false,
}

struct Cell {
    rowid: i64,
    payload: const u8[:],
}

fn stage_kv(tx: ChangeSet&, expected: i64, op: Mutation) -> const u8[:] {
    let ops = [op];
    var reserved = 0;
    return stage_batch(tx, Batch { ops: ops[..], floor: expected, exact: true }, reserved);
}

fn stage_batch(tx: ChangeSet&, batch: Batch, reserved: i64&) -> const u8[:] {
    if tx.ready || tx.numbers.len != 0 { return "discard previous changes first"; }
    let err = prepare_batch(tx, batch, reserved);
    if err.len != 0 { discard(tx); return err; }
    bump_generation(tx);
    tx.ready = true;
    return "";
}

fn validate_mutation(op: Mutation) -> const u8[:] {
    let k = op.identity;
    if k.worker.len > 4096 || k.binding.len > 4096 || k.key.len > 4096
        || op.value.len > 4096 || op.encoding.len > 4096 { return "oversized field"; }
    if !valid_utf8(k.worker) || !valid_utf8(k.binding) || !valid_utf8(k.key)
        || !valid_utf8(op.encoding) { return "invalid UTF-8"; }
    return "";
}

fn prepare_batch(tx: ChangeSet&, batch: Batch, reserved: i64&) -> const u8[:] {
    if batch.ops.len == 0 || batch.ops.len > 256 { return "invalid batch size"; }
    let db = tx.db;
    if !shard_layout(db) { return "unsupported shard layout"; }
    var cur = Cursor { db: db, .. };
    var row = Row {};
    if start(cur, 2).len != 0 || binary::u16be(page(db, 2), 3) != 1 { return "bad floor"; }
    let found, why = next(cur, row);
    if !found || why.len != 0 || row.rowid != 1 || row.values.len != 2
        || row.values[0].kind != Kind.Null || row.values[1].kind != Kind.Integer {
        return "bad floor";
    }
    let expected = row.values[1].integer;
    if expected < 0 || batch.floor < 0 || (batch.exact && expected != batch.floor) {
        return "stale floor";
    }
    let base = max(expected, batch.floor);
    if base > 9223372036854775807 - batch.ops.len { return "version exhausted"; }
    if !floor_covers(db, 5, 7, expected) || !floor_covers(db, 7, 3, expected) {
        return "floor behind Memory";
    }
    let version = base + batch.ops.len;
    var record: u8[>..] = [3, 0, positive_type(version)];
    positive_body(record, version);
    let floor_page = edit(tx, 2);
    clear_leaf(floor_page, 13);
    let floor_err = insert_leaf(floor_page, 0, 1, record[..]);
    if floor_err.len != 0 { return floor_err; }

    let _ = edit(tx, 3);
    var arena: u8[>..] = [];
    var keys: IndexKey[>..] = [];
    var last = 0;
    var cells: Cell[>..] = [];
    if start(cur, 3).len != 0 { return "bad KV root"; }
    loop {
        let more, issue = next(cur, row);
        if issue.len != 0 { return issue; }
        if !more { break; }
        let v = row.values[..];
        if row.rowid <= 0 || row.payload.len > PAGE_SIZE - 35 || v.len != 7
            || v[0].kind != Kind.Text || v[1].kind != Kind.Text || v[2].kind != Kind.Text
            || v[3].kind != Kind.Blob || v[4].kind != Kind.Text || v[5].kind != Kind.Integer
            || v[5].integer < 0 || v[5].integer > 1
            || v[6].kind != Kind.Integer || v[6].integer > expected || v[6].integer < 0 {
            return "invalid KV record or version";
        }
        last = row.rowid;
        let p = arena.len;
        arena.append(row.payload[..]);
        let id = Key { worker: arena[p+v[0].start..p+v[0].end],
            binding: arena[p+v[1].start..p+v[1].end], key: arena[p+v[2].start..p+v[2].end] };
        keys.push(IndexKey { identity: id, rowid: last, slot: cells.len });
        cells.push(Cell { rowid: last, payload: arena[p..] });
    }
    sort(keys[..]) { a, b => key_less(a.identity, b.identity) };
    if !check_index(page(db, 4), keys[..]) { return "inconsistent KV index"; }

    // Preserve rowids across repeated writes. Each successful operation
    // consumes a version, including tombstones later overwritten in this group.
    for op, i in batch.ops {
        let invalid = validate_mutation(op);
        if invalid.len != 0 { return invalid; }
        let k = op.identity;
        let pos = lower_bound(keys[..], k);
        if pos == keys.len || key_less(k, keys[pos].identity) {
            if last == 9223372036854775807 { return "rowid exhausted"; }
            last += 1;
            let item = IndexKey { identity: k, rowid: last, slot: cells.len };
            let issue = insert_index(edit(tx, 4), keys[..], item, pos);
            if issue.len != 0 { return issue; }
            keys.push(item);
            var j = keys.len - 1;
            while j > pos { keys[j] = keys[j-1]; j -= 1; }
            keys[pos] = item;
            cells.push(Cell { rowid: last, payload: "" });
        }
        record.clear();
        kv_record(record, op, base + i + 1);
        if record.len > PAGE_SIZE - 35 { return "record needs overflow pages"; }
        let off = arena.len;
        arena.append(record[..]);
        cells[keys[pos].slot].payload = arena[off..];
    }
    let data = edit(tx, 3);
    clear_leaf(data, 13);
    for cell in cells {
        let err = insert_leaf(data, 0, cell.rowid, cell.payload);
        if err.len != 0 { return err; }
    }
    reserved = version;
    return "";
}

// The fixed-layout gate bounds this scan to one table leaf.
fn get_kv(db: Database, key: Key, value: u8[>..]&, encoding: u8[>..]&) -> i64 {
    if !shard_layout(db) { return -1; }
    var cur = Cursor { db: db, .. };
    var row = Row {};
    if start(cur, 3).len != 0 { return -1; }
    loop {
        let more, err = next(cur, row);
        if err.len != 0 { return -1; }
        if !more { return 0; }
        let v = row.values[..];
        if v.len != 7 || v[0].kind != Kind.Text || v[1].kind != Kind.Text
            || v[2].kind != Kind.Text || v[3].kind != Kind.Blob || v[4].kind != Kind.Text
            || v[5].kind != Kind.Integer || v[6].kind != Kind.Integer { return -1; }
        if bytes(row, v[0]) == key.worker && bytes(row, v[1]) == key.binding
            && bytes(row, v[2]) == key.key {
            if v[5].integer != 0 { return 0; }
            value.append(bytes(row, v[3]));
            encoding.append(bytes(row, v[4]));
            return 1;
        }
    }
}
