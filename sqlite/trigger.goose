// The DD catalog permits one form of assertion on new outbox rows.
// Parse the entire stored definition, including the body. Never ignore
// another action just because its WHEN condition did not match.
namespace sqlite;
import sqlite;
import binary;

const SHARD_SCHEMA_ROWS: i64 = 11;
const SINGLE_QUOTE: u8 = 39;
const DOUBLE_QUOTE: u8 = 34;

struct TriggerSql {
    sql: const u8[:],
    pos: i64 = 0,
}

fn skip_space(s: TriggerSql&) {
    while s.pos < s.sql.len {
        let c = s.sql[s.pos];
        if c != 32 && c != 9 && c != 10 && c != 12 && c != 13 { break; }
        s.pos += 1;
    }
}

fn name_byte(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9') || c == '_' || c == '$' || c >= 128;
}

// Keywords and punctuation are ASCII. Require a whole token for words.
fn token(s: TriggerSql&, text: const u8[:]) -> bool {
    skip_space(s);
    if s.pos+text.len > s.sql.len { return false; }
    for b in text {
        let c = s.sql[s.pos];
        if (if c >= 'A' && c <= 'Z' { c+32 } else { c }) != b { return false; }
        s.pos += 1;
    }
    return !name_byte(text[0]) || s.pos == s.sql.len || !name_byte(s.sql[s.pos]);
}

fn quoted(s: TriggerSql&, delimiter: u8, out: u8[>..]&) -> bool {
    skip_space(s);
    if s.pos == s.sql.len || s.sql[s.pos] != delimiter { return false; }
    s.pos += 1;
    while s.pos < s.sql.len {
        let c = s.sql[s.pos];
        s.pos += 1;
        if c == delimiter {
            if s.pos == s.sql.len || s.sql[s.pos] != delimiter { return true; }
            s.pos += 1;
        }
        out.push(c);
    }
    return false;
}

fn trigger_name(s: TriggerSql&, name: const u8[:]) -> bool {
    skip_space(s);
    if s.pos == s.sql.len || name.len == 0 { return false; }
    if s.sql[s.pos] == DOUBLE_QUOTE {
        var id: u8[>..] = [];
        return quoted(s,DOUBLE_QUOTE,id) && id[..] == name;
    }
    let start = s.pos;
    while s.pos < s.sql.len && name_byte(s.sql[s.pos]) { s.pos += 1; }
    return s.sql[start..s.pos] == name;
}

enum TriggerResult { Unsupported, Allow, Abort }

// next() has checked all five sqlite_schema column types.
fn outbox_trigger(row: const Row&, kind: const u8[:]) -> TriggerResult {
    let v = row.values[..];
    if bytes(row,v[0]) != "trigger" || bytes(row,v[2]) != "memory_outbox"
        || v[3].kind != Kind.Integer || v[3].integer != 0 || v[4].kind != Kind.Text {
        return TriggerResult.Unsupported;
    }
    var s = TriggerSql { sql: bytes(row,v[4]), .. };
    var value: u8[>..] = [];
    var message: u8[>..] = [];
    if !token(s,"create") || !token(s,"trigger") || !trigger_name(s,bytes(row,v[1]))
        || !token(s,"before") || !token(s,"insert") || !token(s,"on") || !token(s,"memory_outbox")
        || !token(s,"when") || !token(s,"new") || !token(s,".") || !token(s,"kind")
        || !token(s,"=") || !quoted(s,SINGLE_QUOTE,value) || !token(s,"begin") || !token(s,"select")
        || !token(s,"raise") || !token(s,"(") || !token(s,"abort") || !token(s,",")
        || !quoted(s,SINGLE_QUOTE,message) || !token(s,")") || !token(s,";") || !token(s,"end") {
        return TriggerResult.Unsupported;
    }
    skip_space(s);
    if s.pos != s.sql.len { return TriggerResult.Unsupported; }
    return if value[..] == kind { TriggerResult.Abort } else { TriggerResult.Allow };
}

// Use the writer's own snapshot. An ordinary shard has six tables and
// five indexes and needs no trigger cursor. Admission checked that prefix.
fn accepts_effect(db: Database, kind: const u8[:]) -> bool {
    let head = page(db,1);
    if head[100] != 13 { return false; }
    let count = binary::u16be(head,103);
    if count <= SHARD_SCHEMA_ROWS { return count == SHARD_SCHEMA_ROWS; }
    var c = Cursor { db: db, .. };
    var row = Row {};
    if schema(c).len != 0 { return false; }
    c.stack[0].index = SHARD_SCHEMA_ROWS;
    for i in SHARD_SCHEMA_ROWS..count {
        let more,err = next(c,row);
        if !more || err.len != 0 || outbox_trigger(row,kind) != TriggerResult.Allow { return false; }
    }
    return true;
}
