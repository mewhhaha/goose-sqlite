// Exercise sqlite::create beyond the kernel's argument length limit.
import sqlite;
import os;
import std;

fn main() {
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
