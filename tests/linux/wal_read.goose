// Pin first. The independent test process commits and checkpoints before
// allowing any database or WAL payload read.
import sqlite;
import sqlite.live_wal;
import linux.file;
import std;
import os;

fn main() {
    var argv = args();
    if argv.len != 3 || (argv[1] != "disposable" && argv[1] != "disposable-allocate") { exit(2); return; }
    var dir = linux::Directory {};
    var reader = pager_linux::WalReader {};
    if linux::directory(".", dir) != 0 { exit(2); }
    let status = pager_linux::begin_read(reader, dir, argv[2], argv[1] == "disposable-allocate");
    if status != pager_linux::Pin.Pinned {
        if linux::close(dir) != 0 { exit(4); }
        if status == pager_linux::Pin.Busy { write_stderr("busy\n"); exit(7); }
        write_stderr("refused\n");
        exit(3);
    }
    write_stderr("pinned\n");
    var line: u8[>..] = [];
    var image: u8[>..] = [];
    let ok = read_line(line) && line[..] == "read" && pager_linux::read_snapshot(reader, image);
    let released = pager_linux::end_read(reader);
    if linux::close(dir) != 0 || !released || !ok { exit(4); }
    let db, err = sqlite::parse_header(image[..], true);
    if err.len != 0 { exit(5); }
    var cursor = sqlite::Cursor { db: db, .. };
    if sqlite::table(cursor, "state_floor").len != 0 { exit(5); }
    var row = sqlite::Row {};
    let found, issue = sqlite::next(cursor, row);
    if !found || issue.len != 0 || row.rowid != 1 || row.values.len != 2
        || row.values[1].kind != sqlite::Kind.Integer { exit(5); }
    var floor: u8[>..] = [];
    format(floor, row.values[1].integer, "\n");
    write_stderr(floor[..]);
    write_stdout(image[..]);
}
