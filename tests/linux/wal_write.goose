import sqlite.wal_append;
import std;
import os;

fn encode(op: sqlite::Mutation) {
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var suffix: u8[>..] = [];
    var end = sqlite::WalBoundary {};
    if !read_file("database.copy", base) || !read_file("wal.copy", log)
        || sqlite::wal_snapshot(base[..], log[..], image, end).len != 0
        || sqlite::kv_frames(image[..], log[..], 4, op, suffix).len != 0 { exit(3); }
    write_stdout(suffix[..]);
}

fn main() {
    var argv = args();
    let op = sqlite::Mutation { identity: sqlite::Key { worker: "w", binding: "b", key: "73" },
                                value: "a\0b", encoding: "binary", .. };
    if argv.len == 2 && argv[1] == "encode" { encode(op); return; }
    exit(2);
}
