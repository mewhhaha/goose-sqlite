import sqlite;
import sqlite.dd;
import os;
import std;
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

fn create_image() -> const u8[:] {
    if (arg_count() - 2) % 3 != 0 { return "usage: goose-sqlite create [ID LABEL HEX]..."; }
    var argv = args();
    var blobs: u8[>..] = [];
    var entries: sqlite::Entry[>..] = [];
    var i = 2;
    while i < argv.len {
        let id, ok = parse_int(argv[i]);
        if !ok { return "invalid signed 64-bit id"; }
        let hex = argv[i + 2];
        if hex.len % 2 != 0 { return "expected an even number of hex digits"; }
        let start = blobs.len;
        for j in 0..(hex.len / 2) {
            let hi = parse_digit(hex[j * 2], 16);
            let lo = parse_digit(hex[j * 2 + 1], 16);
            if hi < 0 || lo < 0 { return "invalid hex digit"; }
            blobs.push((16 * hi + lo) as u8);
        }
        entries.push(sqlite::Entry { id: id, label: argv[i + 1], data: blobs[start..] });
        i += 3;
    }
    var image: u8[>..] = [];
    let err = sqlite::create(entries[..], image);
    if err.len == 0 { write_stdout(image[..]); }
    return err;
}

fn run() -> const u8[:] {
    var cmd: u8[>..] = [];
    var name: u8[>..] = [];
    if arg_count() >= 2 { arg(1, cmd); }
    if cmd[..] == "create-shard" && arg_count() == 2 {
        var shard: u8[>..] = [];
        let problem = sqlite::create_shard(shard);
        if problem.len == 0 { write_stdout(shard[..]); }
        return problem;
    }
    if cmd[..] == "create" { return create_image(); }
    if cmd[..] == "rows" && arg_count() == 3 { arg(2, name); }
    else if cmd[..] != "schema" || arg_count() != 2 {
        return "usage: goose-sqlite schema | rows TABLE | create [ID LABEL HEX]... | create-shard";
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
    let err = run();
    if err.len != 0 {
        write_stderr("goose-sqlite: ");
        write_stderr(err);
        write_stderr("\n");
        abort("command failed");
    }
}
