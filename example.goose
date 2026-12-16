// Print the version floor from a synthetic DD shard. Compile from the repo root.
import sqlite;
import os;

fn floor_version(image: const u8[:]) -> i64, const u8[:] {
    let db, err = sqlite::open(image);
    if err.len != 0 { return 0, err; }
    var cursor = sqlite::Cursor { db: db, .. };
    let problem = sqlite::table(cursor, "state_floor");
    if problem.len != 0 { return 0, problem; }
    var row = sqlite::Row {};
    loop {
        let found, why = sqlite::next(cursor, row);
        if why.len != 0 { return 0, why; }
        if !found { return 0, "missing state_floor row"; }
        if row.rowid == 1 && row.values.len == 2 && row.values[1].kind == sqlite::Kind.Integer {
            return row.values[1].integer, "";
        }
    }
}

fn main() {
    var image: u8[>..] = [];
    while image.len <= sqlite::MAX_IMAGE && read_stdin(image, 65536) {}
    let version, err = floor_version(image[..]);
    if err.len != 0 {
        write_stderr(err);
        abort("cannot read shard version");
    }
    print(version);
}
