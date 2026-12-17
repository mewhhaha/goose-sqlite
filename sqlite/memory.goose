// DD's typed Memory transaction. The caller owns RESERVED throughout.
namespace sqlite;
import sqlite.leaf;
import std;

struct Command {
    entity: Key,
    expected: i64,
    token: const u8[:],
    result: const u8[:],
}

enum Decision { Apply, Replay, Stale, Reject }

// Compare text by BINARY collation across all table leaves.
fn memory_lookup(db: Database, number: i64, k: Key, token: const u8[:], matched: Row&) -> i64 {
    if matched.payload.len != 0 || matched.values.len != 0 { return -1; }
    var row = Row {};
    var cur = Cursor { db: db, .. };
    if start(cur, number).len != 0 { return -1; }
    loop {
        let more, issue = next(cur, row);
        if issue.len != 0 { return -1; }
        if !more { return 0; }
        let v = row.values[..];
        if !valid_record(number, v, 9223372036854775807, false) { return -1; }
        if bytes(row, v[0]) == k.worker && bytes(row, v[1]) == k.binding
            && bytes(row, v[2]) == k.key && (number == 7 || bytes(row, v[3]) == token) {
            matched.rowid = row.rowid;
            matched.payload.append(row.payload[..]);
            matched.values.append(row.values[..]);
            return 1;
        }
    }
}

// A replay wins over a stale revision and reserves no version.
fn begin_memory(tx: ChangeSet&, cmd: Command, hint: i64, replay: u8[>..]&,
        version: i64&, epoch: i64&) -> Decision {
    if tx.ready || tx.numbers.len != 0 || !shard_layout(tx.db) { return Decision.Reject; }
    var row = Row {};
    if cmd.token.len > 0 {
        let hit = memory_lookup(tx.db, 9, cmd.entity, cmd.token, row);
        if hit < 0 { return Decision.Reject; }
        if hit == 1 {
            replay.append(bytes(row, row.values[4]));
            return Decision.Replay;
        }
    }
    let meta = memory_lookup(tx.db, 7, cmd.entity, "", row);
    if meta < 0 { return Decision.Reject; }
    let actual = if meta == 0 { 0 } else { row.values[3].integer };
    if cmd.expected >= 0 && cmd.expected != actual { return Decision.Stale; }
    epoch = if meta == 0 { 1 } else { row.values[4].integer };
    if epoch < 0 { return Decision.Reject; }
    var base = 0;
    if reserve_versions(tx, hint, 1, false, base).len != 0 { return Decision.Reject; }
    version = base + 1;
    return Decision.Apply;
}

fn add_item(changes: Revisions&, entity: Key, item: const u8[:], value: const u8[:],
        encoding: const u8[:], remove: bool, version: i64) -> bool {
    var record: u8[>..] = [];
    key_header(record, entity);
    write_varint(record, 13 + 2 * item.len);
    if remove {
        key_body(record, entity);
        record.append(item);
        return append_change(changes, record[..], Action.Remove);
    }
    write_varint(record, 12 + 2 * value.len);
    write_varint(record, 13 + 2 * encoding.len);
    record.push(8);
    record.push(positive_type(version));
    key_body(record, entity);
    record.append(item);
    record.append(value);
    record.append(encoding);
    positive_body(record, version);
    return value.len <= MAX_BLOB && append_change(changes, record[..], Action.Upsert,MAX_MUTABLE_RECORD);
}

fn stage_command(tx: ChangeSet&, cmd: Command, items: const Revisions&, version: i64, epoch: i64) -> bool {
    if stage_rows(tx, 5, items, version-1).len != 0 { return false; }
    return stage_meta(tx,cmd.entity,version,epoch) && stage_receipt(tx,cmd,version);
}

fn stage_meta(tx: ChangeSet&, entity: Key, version: i64, epoch: i64) -> bool {
    var meta = Revisions {};
    var record: u8[>..] = [];
    key_header(record, entity);
    record.push(positive_type(version));
    record.push(positive_type(epoch));
    key_body(record, entity);
    positive_body(record, version);
    positive_body(record, epoch);
    return append_change(meta, record[..], Action.Upsert)
        && stage_rows(tx, 7, meta, version-1).len == 0;
}

fn stage_receipt(tx: ChangeSet&, cmd: Command, version: i64) -> bool {
    if cmd.token.len == 0 { return true; }
    var commands = Revisions {};
    var record: u8[>..] = [];
    key_header(record, cmd.entity);
    write_varint(record, 13 + 2 * cmd.token.len);
    write_varint(record, 12 + 2 * cmd.result.len);
    record.push(positive_type(version));
    key_body(record, cmd.entity);
    record.append(cmd.token);
    record.append(cmd.result);
    positive_body(record, version);
    return append_change(commands, record[..], Action.Insert)
        && stage_rows(tx, 9, commands, version-1).len == 0;
}

fn add_effect(changes: Revisions&, entity: Key, version: i64, kind: const u8[:],
        payload: const u8[:], now_ms: i64) -> bool {
    return add_effect_at(changes,entity,version,kind,payload,now_ms,changes.entries.len);
}

fn add_effect_at(changes: Revisions&, entity: Key, version: i64, kind: const u8[:],
        payload: const u8[:], now_ms: i64, ordinal: i64) -> bool {
    if now_ms < 0 || kind.len == 0 || ordinal < 0 { return false; }
    var id: u8[>..] = [];
    format_int(id, version);
    id.push(':');
    format_int(id, ordinal);
    var record: u8[>..] = [];
    key_header(record, entity);
    write_varint(record, 13 + 2 * id.len);
    record.push(positive_type(version));
    record.push(positive_type(ordinal));
    write_varint(record, 13 + 2 * kind.len);
    write_varint(record, 12 + 2 * payload.len);
    record.push(27); // TEXT "pending"
    record.push(8);
    record.push(positive_type(now_ms));
    key_body(record, entity);
    record.append(id[..]);
    positive_body(record, version);
    positive_body(record, ordinal);
    record.append(kind);
    record.append(payload);
    record.append("pending");
    positive_body(record, now_ms);
    return append_change(changes, record[..], Action.Insert);
}

fn stage_effects(tx: ChangeSet&, effects: const Revisions&, version: i64) -> bool {
    if stage_rows(tx, 11, effects, version-1).len != 0 { return false; }
    return true;
}
