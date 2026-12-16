// Test-only view on matched fixture copies. Leave both files untouched.
import sqlite.wal;
import os;
import std;

fn main() {
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    if !read_file("database.copy", base) || !read_file("wal.copy", log) {
        abort("expected a frozen database.copy and wal.copy");
    }
    var end = sqlite::WalBoundary {};
    let err = sqlite::wal_snapshot(base[..], log[..], image, end);
    if err.len != 0 { write_stderr(err); abort("snapshot rejected"); }
    var summary: u8[>..] = [];
    format(summary, end.frames, " ", end.commit, " ", end.tail, "\n");
    write_stderr(summary[..]);
    write_stdout(image[..]);
}
