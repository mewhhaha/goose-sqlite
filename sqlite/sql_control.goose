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
    var record: u8[>..] = [0];
    for i in n {
        let tag = c.params[i].tag;
        if tag == 0 { record.push(0); }
        else if tag == 1 && c.params[i].number >= 0 { record.push(sqlite::positive_type(c.params[i].number)); }
        else if tag == 3 { sqlite::write_varint(record,13 + 2*c.params[i].length); }
        else { return -1; }
    }
    record[0] = record.len as u8;
    for i in n {
        if c.params[i].tag == 3 {
            let len = c.params[i].length;
            if len > c.params[i].text.len {
                if !history || i != 2 || len > sqlite::MAX_SOURCE { return -1; }
                record.append(tx.data[tx.data.len-len..]);
            } else { record.append(c.params[i].text[..len]); }
        }
        if c.params[i].tag == 1 { sqlite::positive_body(record,c.params[i].number); }
    }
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
    fields: Field[SNAPSHOT_FIELDS] = [Field {};SNAPSHOT_FIELDS],
    base: i64 = 0,
}

var results: Projection[>..] = [];

// The serialized owner materializes one statement at a time. Keep offsets
// across arena growth and out-of-order finish, never borrowed byte slices.
// Connections without a projected row consume no result bytes.
const MAX_RESULT_BYTES: i64 = 512*1024;
var result_bytes: u8[>..] = [];

fn release_result(slot: i64) {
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
    if out.count >= out.fields.len { return false; }
    let pos = out.count;
    out.count += 1;
    out.fields[pos] = Field {};
    if col < 0 { return true; }
    let v = row.values[col];
    if v.kind == sqlite::Kind.Null { return true; }
    if v.kind == sqlite::Kind.Integer {
        out.fields[pos] = Field { tag: 1, number: v.integer, .. };
        return true;
    }
    let text = sqlite::bytes(row,v);
    if (v.kind != sqlite::Kind.Text && v.kind != sqlite::Kind.Blob) || text.len > MAX_RESULT_BYTES-out.used { return false; }
    out.fields[pos] = Field { tag: if v.kind == sqlite::Kind.Blob { 4 } else { 3 }, start: out.used, length: text.len, .. };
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

// Six fields per entry. Sort only small references and preserve rowid
// scan order on equal timestamps, as in the pinned stock query plan.
struct HistoryOrder { created: i64, offset: i64 }

fn order_history(out: Projection&, entries: HistoryOrder[>..]&) {
    sort(entries[..]) { a,b => a.created > b.created || (a.created == b.created && a.offset < b.offset) };
    var fields: Field[>..] = [];
    for entry in entries { fields.append(out.fields[entry.offset..entry.offset+6]); }
    copy_from(out.fields[..out.count],fields[..]);
}

fn project_control(c: Connection&, db: sqlite::Database, out: Projection&) -> i64 {
    out.used = 0;
    out.offset = 0;
    out.count = 0;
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
            if order.len > 1 { order_history(out,order); }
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
            out.fields[out.count] = Field { tag: 1, number: hit, .. };
            out.count += 1;
            for col in [8,9] { if !project(out,row,col) { return -1; } }
            if listing { continue; }
            for col in [2,3,4,5,6] { if !project(out,row,col) { return -1; } }
        } else {
            if !project(out,row,0) || !deployment_fields(out,other,hit == 1) { return -1; }
        }
    }
}
