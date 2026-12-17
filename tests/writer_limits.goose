// Exercise sqlite::create beyond the kernel's argument length limit.
import sqlite;
import sqlite.pager;
import os;
import std;

// Check commit arithmetic at boundaries without allocating a file-sized
// buffer. The live file tests separately verify physical page transfers.
fn growth(before: i64, number: i64, after: i64) -> i64 {
    var one: u8[4096] = [0;4096];
    var tx = sqlite::ChangeSet {
        db: sqlite::Database { image: one[..], page_size: 4096, pages: before, .. },
        added: after-before, ready: true, ..
    };
    tx.numbers.push(number);
    tx.numbers.push(1);
    tx.dirty.resize(8192,0);
    sqlite::put32(tx.dirty[..],4096+28,after);
    return sqlite::prepared_pages(tx,true);
}

fn geometry() {
    let before = 262144;
    let last = 4294967294;
    if growth(before,before+2,before+2) != before+2
        || growth(before,before+1,before+1) != 0
        || growth(before,before+3,before+3) != 0
        || growth(last-1,last,last) != last
        || growth(last,last+1,last+1) != 0 {
        abort("live page number or lock page boundary");
    }
}

fn main() {
    geometry();
    var data: u8[>..] = [];
    // 1 header length, 1 rowid alias, 1 empty label and 4 blob serial bytes.
    let length = sqlite::MAX_PAYLOAD - 7;
    data.resize(length+1, 165);
    data[0] = 0;
    data[length-1] = 255;
    var entries: sqlite::Entry[>..] = [];
    var image: u8[>..] = [];
    entries.push(sqlite::Entry { id: 1, label: "", data: data[..] });
    if sqlite::create(entries[..], image) != "record too large" || image.len != 0 {
        abort("accepted oversized record or leaked partial output");
    }
    entries.clear();
    for i in 8 {
        entries.push(sqlite::Entry { id: i, label: "", data: data[..length] });
    }
    if sqlite::create(entries[..], image) != "image too large" || image.len != 0 {
        abort("accepted oversized image or leaked partial output");
    }
    let err = sqlite::create(entries[..1], image);
    if err.len != 0 { abort(err); }
    write_stdout(image[..]);
}
