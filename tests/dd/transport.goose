// Test-only transport. Use DD's SQL strings and framed parameters unchanged.
// The separate stock SQLite process owns all files and returns DD result frames.
import std;
import os;
import base64;
import dd_common;

fn exchange(op: u8, db: i64, sql: const u8[:], params: const u8[:], out: u8[>..]&) -> i64 {
    var line: u8[>..] = [];
    line.push(op);
    format(line, " ", db, " ");
    base64::encode(line, sql);
    line.push(' ');
    base64::encode(line, params);
    line.push('\n');
    write_stdout(line[..]);
    flush_stdout();
    line.clear();
    if !read_line(line) { abort("no oracle response"); }
    var pos = 0;
    while pos < line.len && line[pos] != ' ' { pos += 1; }
    let rc, ok = parse_int(line[..pos]);
    if !ok { abort("invalid oracle status"); }
    if pos < line.len && !base64::decode(out, line[pos+1..]) { abort("invalid oracle frame"); }
    return rc;
}

fn sql_open(path: const u8[:]) -> i64 {
    var out: u8[>..] = [];
    return exchange('O', 0, path, "", out);
}

fn dd_db_exec(db: i64, sql: const u8[:], params: const u8[:]) -> i64 {
    var out: u8[>..] = [];
    return exchange('E', db, sql, params, out);
}

fn dd_db_query(db: i64, sql: const u8[:], params: const u8[:], out: u8[>..]&) -> i64 {
    return exchange('Q', db, sql, params, out);
}

fn dd_db_close(db: i64) {
    var out: u8[>..] = [];
    let _ = exchange('C', db, "", "", out);
}

fn dd_db_checkpoint(db: i64) -> i64 { abort("checkpoint outside oracle scope"); return -1; }
