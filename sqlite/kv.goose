namespace sqlite;
import sqlite.leaf;

struct Mutation {
    identity: Key,
    value: const u8[:],
    encoding: const u8[:],
    deleted: bool = false,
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

// A compare-and-swap uses an exact persisted floor. DD reservations use
// max(cached, persisted) under the writer lock and may skip rolled back IDs.
struct Batch {
    ops: const Mutation[:],
    floor: i64,
    exact: bool = false,
    // DD can coalesce adjacent mutations while reserving every revision.
    // Positions are one-based offsets from the pre-reservation floor.
    positions: const i64[:] = NO_CHANGES[..],
}

fn stage_kv(tx: ChangeSet&, expected: i64, op: Mutation) -> const u8[:] {
    let ops = [op];
    var reserved = 0;
    return stage_batch(tx, Batch { ops: ops[..], floor: expected, exact: true, .. }, reserved);
}

fn stage_batch(tx: ChangeSet&, batch: Batch, reserved: i64&) -> const u8[:] {
    if tx.ready || tx.numbers.len != 0 { return "change set already used"; }
    let err = prepare_batch(tx, batch, reserved);
    if err.len != 0 { return err; }
    bump_generation(tx);
    if !shard_layout(local_view(tx)) { return "invalid staged shard"; }
    tx.ready = true;
    return "";
}

fn validate_mutation(op: Mutation) -> const u8[:] {
    let k = op.identity;
    if k.worker.len > 4096 || k.binding.len > 4096 || k.key.len > 4096
        || op.value.len > MAX_BLOB || op.encoding.len > 4096 { return "oversized field"; }
    if !valid_utf8(k.worker) || !valid_utf8(k.binding) || !valid_utf8(k.key)
        || !valid_utf8(op.encoding) { return "invalid UTF-8"; }
    return "";
}

fn prepare_batch(tx: ChangeSet&, batch: Batch, reserved: i64&) -> const u8[:] {
    if batch.ops.len == 0 || batch.ops.len > 256 { return "invalid batch size"; }
    var count = batch.ops.len;
    if batch.positions.len != 0 {
        if batch.positions.len != count { return "wrong revision count"; }
        count = 0;
        for position in batch.positions {
            if position <= count || position > 256 { return "invalid revision order"; }
            count = position;
        }
    }
    var base = 0;
    let err = reserve_versions(tx, batch.floor, count, batch.exact, base);
    if err.len != 0 { return err; }
    var changes = Revisions {};
    var record: u8[>..] = [];
    for op, i in batch.ops {
        let invalid = validate_mutation(op);
        if invalid.len != 0 { return invalid; }
        record.clear();
        let position = if batch.positions.len == 0 { i + 1 } else { batch.positions[i] };
        kv_record(record, op, base + position);
        if !append_change(changes, record[..], Action.Upsert,MAX_MUTABLE_RECORD) { return "record needs overflow pages"; }
    }
    let issue = stage_rows(tx, 3, changes, base);
    if issue.len == 0 { reserved = base + count; }
    return issue;
}

// The mutable shard gate bounds this scan to 24 table leaves.
fn get_kv(db: Database, key: Key, value: u8[>..]&, encoding: u8[>..]&) -> i64 {
    var version = 0;
    return read_kv(db,key,value,encoding,version);
}

fn read_kv(db: Database, key: Key, value: u8[>..]&, encoding: u8[>..]&, version: i64&) -> i64 {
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
            version = v[6].integer;
            value.append(bytes(row, v[3]));
            encoding.append(bytes(row, v[4]));
            return 1;
        }
    }
}
