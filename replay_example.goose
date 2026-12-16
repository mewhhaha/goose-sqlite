// Offline test entry point. Read two explicit fixture copies under a temporary
// directory grant. Never inspect a live sidecar or publish to a database path.
import sqlite.journal;
import sqlite.kv;
import os;

fn main() {
    var image: u8[>..] = [];
    var log: u8[>..] = [];
    var restored: u8[>..] = [];
    if !read_file("database.copy", image) || !read_file("journal.copy", log) {
        abort("expected database.copy and journal.copy in a granted directory");
    }
    let err = sqlite::restore_snapshot(image[..], log[..], restored);
    if err.len != 0 {
        write_stderr(err);
        abort("offline replay failed");
    }
    let db, why = sqlite::open(restored[..]);
    if why.len != 0 || !sqlite::shard_layout(db) { abort("unsupported restored layout"); }
    write_stdout(restored[..]);
}
