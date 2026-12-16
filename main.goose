import sqlite;
import os;
import json;

fn format_value(out: u8[>..]&, row: sqlite::Row&, v: sqlite::Value) {
    match v.kind {
        Null => { out.append("null"); },
        Integer => { format(out, v.integer); },
        Real => { json::format_number(out, v.real); },
        Text => { json::format_string(out, row.payload[v.start..v.end]); },
        Blob => {
            out.append("{\"blob\":\"");
            for b in row.payload[v.start..v.end] {
                out.push("0123456789ABCDEF"[b >> 4]);
                out.push("0123456789ABCDEF"[b & 15]);
            }
            out.append("\"}");
        }
    }
}

fn inspect() -> const u8[:] {
    var cmd: u8[>..] = [];
    var name: u8[>..] = [];
    if arg_count() >= 2 { arg(1, cmd); }
    if cmd[..] == "rows" && arg_count() == 3 { arg(2, name); }
    else if cmd[..] != "schema" || arg_count() != 2 {
        return "usage: goose-sqlite schema | rows TABLE < snapshot.db";
    }
    var image: u8[>..] = [];
    while image.len <= sqlite::MAX_IMAGE && read_stdin(image, 65536) {}
    let db, err = sqlite::open(image[..]);
    if err.len != 0 { return err; }
    var c = sqlite::Cursor { db: db, .. };
    let why = if cmd[..] == "schema" { sqlite::schema(c) } else { sqlite::table(c, name[..]) };
    if why.len != 0 { return why; }
    var row = sqlite::Row {};
    var out: u8[>..] = [];
    loop {
        let found, problem = sqlite::next(c, row);
        if !found { return problem; }
        out.clear();
        format(out, "{\"rowid\":", row.rowid, ",\"values\":[");
        for v, i in row.values {
            if i != 0 { out.push(','); }
            format_value(out, row, v);
        }
        out.append("]}\n");
        write_stdout(out[..]);
    }
}

fn main() {
    let err = inspect();
    if err.len != 0 {
        write_stderr("goose-sqlite: ");
        write_stderr(err);
        write_stderr("\n");
        abort("inspection failed");
    }
}
