// Exact DD control statements. Build records from owned parameters and
// materialize bounded result bytes while the statement owns the snapshot.
namespace ddsql;
import sqlite.sql_owner;
import sqlite.sql_write;
import sqlite.deployment;
import std;

fn bind_deployment(c: Connection&, tx: Pending&) -> i64 {
    let history = c.plan == Plan.History;
    if history {
        if tx.used != 0 { return -1; }
    } else if c.plan != Plan.Activate || (!tx.reactivate && tx.history_end == 0) || tx.used != tx.history_end { return -1; }
    let n = parameters(c.plan);
    var fields: ControlField[10] = [ControlField {};10];
    for i in n {
        fields[i].tag = c.params[i].tag;
        fields[i].number = c.params[i].number;
        if c.params[i].tag == 3 {
            let len = c.params[i].length;
            if len > c.params[i].text.len {
                if !history || i != 2 || len > sqlite::MAX_SOURCE { return -1; }
                fields[i].text = tx.data[tx.data.len-len..];
            } else { fields[i].text = c.params[i].text[..len]; }
        }
    }
    var record: u8[>..] = [];
    if !encode_control(record,fields[..n]) { return -1; }
    let limit = if history { sqlite::MAX_HISTORY_RECORD } else { 4061 };
    if record.len > limit || record.len > tx.data.len-tx.used { return -1; }
    var row = sqlite::Row {};
    row.payload.append(record[..]);
    if sqlite::decode(row).len != 0
        || !sqlite::control_record(if history { 2 } else { 4 },row.values[..]) { return -1; }
    copy_from(tx.data[tx.used..tx.used+record.len],record[..]);
    tx.used += record.len;
    if history { tx.history_end = tx.used; }
    c.changes = 1;
    return 0;
}

struct Field {
    tag: i64 = 0,
    number: i64 = 0,
    start: i64 = 0,
    length: i64 = -1,
}

const MAX_SNAPSHOT_ITEMS: i64 = 1024;
const SNAPSHOT_FIELDS: i64 = 3*(MAX_SNAPSHOT_ITEMS+1);

struct Projection {
    offset: i64 = 0,
    count: i64 = 0,
    used: i64 = 0,
    first: i64 = 0,
    base: i64 = 0,
}

var results: Projection[>..] = [];

// The serialized owner materializes one statement at a time. Keep offsets
// across arena growth and out-of-order finish, never borrowed byte slices.
// Connections without a projected row consume no result bytes.
const MAX_RESULT_BYTES: i64 = 512*1024;
var result_bytes: u8[>..] = [];
// Allocate descriptors only as rows are materialized. At most one result
// per connection, each bounded by SNAPSHOT_FIELDS, including partial rows
// left by failed statements. Never keep a slice across growth or finish.
var result_fields: Field[>..] = [];

fn start_projection(out: Projection&) -> bool {
    if out.count != 0 || out.used != 0 { return false; }
    out.offset = 0;
    return true;
}

fn add_field(out: Projection&, field: Field) -> bool {
    if out.count >= SNAPSHOT_FIELDS { return false; }
    if out.count == 0 { out.first = result_fields.len; }
    if out.first+out.count != result_fields.len { return false; }
    result_fields.push(field);
    out.count += 1;
    return true;
}

fn release_result(slot: i64) {
    let count = results[slot].count;
    if count > 0 {
        let pos = results[slot].first;
        let limit = result_fields.len-count;
        for i in pos..limit { result_fields[i] = result_fields[i+count]; }
        result_fields.resize(limit,Field {});
        results[slot].count = 0;
        if pos < limit {
            for i in results.len {
                if results[i].count != 0 && results[i].first > pos { results[i].first -= count; }
            }
        }
    }
    let used = results[slot].used;
    if used == 0 { return; }
    let first = results[slot].base;
    let end = result_bytes.len-used;
    for i in first..end { result_bytes[i] = result_bytes[i+used]; }
    result_bytes.resize(end,0);
    results[slot].used = 0;
    for i in results.len {
        if results[i].used != 0 && results[i].base > first { results[i].base -= used; }
    }
}

fn field_data(out: const Projection&, f: Field) -> const u8[:] {
    let start = out.base+f.start;
    return result_bytes[start..start+f.length];
}

fn projection_width(p: Plan) -> i64 {
    if p == Plan.TokenList || p == Plan.TokenGet { return 8; }
    if p == Plan.TokenFind { return 5; }
    if p == Plan.KvList { return 1; }
    if p == Plan.Snapshot { return 3; }
    if p == Plan.KvTuple { return 3; }
    if p == Plan.Items || p == Plan.Prefix { return 2; }
    if p == Plan.Saved { return 1; }
    if p == Plan.CacheRead { return 5; }
    if p == Plan.Restore || p == Plan.RollbackSource { return 9; }
    if p == Plan.Match { return 1; }
    if p == Plan.Detail { return 11; }
    if p == Plan.ListAll || p == Plan.ListWorker { return 6; }
    return 0;
}

fn project(out: Projection&, row: const sqlite::Row&, col: i64) -> bool {
    if col < 0 { return add_field(out,Field {}); }
    let v = row.values[col];
    if v.kind == sqlite::Kind.Null { return add_field(out,Field {}); }
    if v.kind == sqlite::Kind.Integer {
        return add_field(out,Field { tag: 1, number: v.integer, .. });
    }
    let text = sqlite::bytes(row,v);
    if (v.kind != sqlite::Kind.Text && v.kind != sqlite::Kind.Blob) || text.len > MAX_RESULT_BYTES-out.used { return false; }
    if !add_field(out,Field { tag: if v.kind == sqlite::Kind.Blob { 4 } else { 3 }, start: out.used, length: text.len, .. }) { return false; }
    if out.used == 0 { out.base = result_bytes.len; }
    if out.base+out.used != result_bytes.len { return false; }
    result_bytes.append(text);
    out.used += text.len;
    return true;
}

// The restore join and rt_rollback use the same eight columns after
// worker_name. Only restore projects a dangling active pointer as NULL.
fn deployment_fields(out: Projection&, row: const sqlite::Row&, present: bool) -> bool {
    for col in [0,2,3,4,5,6,8,9] {
        if !project(out,row,if present { col } else { -1 }) { return false; }
    }
    return true;
}

// Sort only small references and preserve rowid
// scan order on equal timestamps, as in the pinned stock query plan.
struct HistoryOrder { created: i64, offset: i64 }

fn order_history(out: Projection&, entries: HistoryOrder[>..]&, width: i64) {
    sort(entries[..]) { a,b => a.created > b.created || (a.created == b.created && a.offset < b.offset) };
    var fields: Field[>..] = [];
    for entry in entries { fields.append(result_fields[out.first+entry.offset..out.first+entry.offset+width]); }
    copy_from(result_fields[out.first..out.first+out.count],fields[..]);
}

fn project_control(c: Connection&, db: sqlite::Database, out: Projection&) -> i64 {
    if !start_projection(out) { return -1; }
    if c.plan == Plan.TokenList || c.plan == Plan.TokenGet || c.plan == Plan.TokenFind {
        return project_tokens(c,db,out);
    }
    let detail = c.plan == Plan.Detail || c.plan == Plan.Match || c.plan == Plan.RollbackSource;
    if c.plan == Plan.Match && c.params[1].tag != 3 { return -1; }
    if detail && c.params[0].tag != 3 { return -1; }
    let listing = c.plan == Plan.ListWorker || c.plan == Plan.ListAll;
    if c.plan == Plan.ListWorker && c.params[0].tag != 3 { return -1; }
    if !listing && !detail && c.plan != Plan.Restore { return -1; }
    var order: HistoryOrder[>..] = [];
    let root = if detail || listing { 2 } else { 4 };
    var cur = sqlite::Cursor { db: db, .. };
    var row = sqlite::Row {};
    var other = sqlite::Row {};
    if sqlite::start(cur,root).len != 0 { return -1; }
    loop {
        let more,err = sqlite::next(cur,row);
        if err.len != 0 { return -1; }
        if !more {
            if order.len > 1 { order_history(out,order,6); }
            return if out.count > 0 { 1 } else { 0 };
        }
        if !sqlite::control_record(root,row.values[..]) { return -1; }
        if detail && sqlite::bytes(row,row.values[0]) != c.params[0].text[..c.params[0].length] { continue; }
        if c.plan == Plan.ListWorker && sqlite::bytes(row,row.values[1]) != c.params[0].text[..c.params[0].length] { continue; }
        if projection_width(c.plan) > 2048-out.count { return -1; }
        if c.plan == Plan.Match {
            if sqlite::bytes(row,row.values[1]) == c.params[1].text[..c.params[1].length]
                && !project(out,row,0) { return -1; }
            continue;
        }
        if c.plan == Plan.RollbackSource {
            if !project(out,row,1) || !deployment_fields(out,row,true) { return -1; }
            continue;
        }
        let hit = sqlite::deployment_join(db,row,other,detail || listing);
        if hit < 0 { return -1; }
        if detail || listing {
            if listing { order.push(HistoryOrder { row.values[7].integer, out.count }); }
            for col in [1,0,7] { if !project(out,row,col) { return -1; } }
            if !add_field(out,Field { tag: 1, number: hit, .. }) { return -1; }
            for col in [8,9] { if !project(out,row,col) { return -1; } }
            if listing { continue; }
            for col in [2,3,4,5,6] { if !project(out,row,col) { return -1; } }
        } else {
            if !project(out,row,0) || !deployment_fields(out,other,hit == 1) { return -1; }
        }
    }
}

// Only the six pinned DD statements are admitted. The caller interprets
// expiry and capabilities. SQL owns the atomic max_uses predicate.
fn token_write(p: Plan) -> bool {
    return p == Plan.TokenInsert || p == Plan.TokenUse || p == Plan.TokenDelete;
}

fn project_tokens(c: Connection&, db: sqlite::Database, out: Projection&) -> i64 {
    let listing = c.plan == Plan.TokenList;
    let by_hash = c.plan == Plan.TokenFind;
    if (!listing && c.params[0].tag != 3) || !sqlite::prefix_index(db,6) { return -1; }
    var cur = sqlite::Cursor { db: db, .. };
    var order: HistoryOrder[>..] = [];
    var row = sqlite::Row {};
    if sqlite::start(cur,6).len != 0 { return -1; }
    loop {
        let more,err = sqlite::next(cur,row);
        if err.len != 0 { return -1; }
        if !more { break; }
        if !listing && sqlite::bytes(row,row.values[if by_hash { 2 } else { 0 }])
            != c.params[0].text[..c.params[0].length] { continue; }
        if projection_width(c.plan) > 2048-out.count { return -1; }
        if by_hash {
            for col in [0,4,5,6,8] { if !project(out,row,col) { return -1; } }
        } else {
            if listing { order.push(HistoryOrder { row.values[3].integer,out.count }); }
            for col in [0,1,3,4,5,6,7,8] { if !project(out,row,col) { return -1; } }
        }
    }
    if order.len > 1 { order_history(out,order,8); }
    return if out.count == 0 { 0 } else { 1 };
}

// Text is borrowed from owned parameters or the old row only until the
// record is encoded. Re-encode the two numeric fields on each increment.
struct ControlField {
    tag: i64 = 0,
    number: i64 = 0,
    text: const u8[:] = "",
}

fn encode_control(record: u8[>..]&, fields: const ControlField[:]) -> bool {
    record.push(0);
    for field in fields {
        if field.tag == 0 { record.push(0); }
        else if field.tag == 1 && field.number >= 0 { record.push(sqlite::positive_type(field.number)); }
        else if field.tag == 3 { sqlite::write_varint(record,13+2*field.text.len); }
        else { return false; }
    }
    if record.len >= 128 { return false; }
    record[0] = record.len as u8;
    for field in fields {
        if field.tag == 1 { sqlite::positive_body(record,field.number); }
        if field.tag == 3 { record.append(field.text); }
    }
    return true;
}

fn mutate_token(c: Connection&, tx: sqlite::ChangeSet&) -> i64 {
    let db = tx.db;
    if !sqlite::control_layout(db) || !sqlite::prefix_index(db,6) { return -1; }
    var row = sqlite::Row {};
    var fields: ControlField[9] = [ControlField {};9];
    var record: u8[>..] = [];
    var action = sqlite::Action.Insert;
    if c.plan == Plan.TokenInsert {
        for col,i in [0,1,2,3,4,5,8] {
            if c.params[i].length > c.params[i].text.len { return -1; }
            fields[col].tag = c.params[i].tag;
            fields[col].number = c.params[i].number;
            if c.params[i].tag == 3 { fields[col].text = c.params[i].text[..c.params[i].length]; }
        }
        fields[6].tag = 1;
    } else {
        let remove = c.plan == Plan.TokenDelete;
        let key = if remove { 0 } else { 1 };
        if c.params[key].tag != 3 || (!remove && (c.params[0].tag != 1 || c.params[0].number < 0)) { return -1; }
        var cur = sqlite::Cursor { db: db, .. };
        if sqlite::start(cur,6).len != 0 { return -1; }
        loop {
            let more,err = sqlite::next(cur,row);
            if err.len != 0 { return -1; }
            if !more { return 0; }
            if sqlite::bytes(row,row.values[0]) == c.params[key].text[..c.params[key].length] { break; }
        }
        if remove {
            action = sqlite::Action.Remove;
            record.append(row.payload[..]);
        } else {
            let uses = row.values[6].integer;
            if row.values[5].kind == sqlite::Kind.Integer && uses >= row.values[5].integer { return 0; }
            if uses == 9223372036854775807 { return -1; }
            for v,i in row.values {
                if v.kind == sqlite::Kind.Text { fields[i] = ControlField { tag: 3, text: sqlite::bytes(row,v), .. }; }
                if v.kind == sqlite::Kind.Integer { fields[i] = ControlField { tag: 1, number: v.integer, .. }; }
            }
            fields[6].number += 1;
            fields[7] = ControlField { tag: 1, number: c.params[0].number, .. };
            action = sqlite::Action.Upsert;
        }
    }
    if action != sqlite::Action.Remove && !encode_control(record,fields[..]) { return -1; }
    var changes = sqlite::Revisions {};
    if !sqlite::append_change(changes,record[..],action)
        || sqlite::stage_rows(tx,6,changes,0).len != 0 { return -1; }
    let prospective = sqlite::local_view(tx);
    if !sqlite::control_layout(prospective) || !sqlite::prefix_index(prospective,6) { return -1; }
    sqlite::bump_generation(tx);
    tx.ready = true;
    return 1;
}
