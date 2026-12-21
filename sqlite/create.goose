namespace sqlite;
import binary;
import std;
import sqlite.record;

const MAX_PAYLOAD: i64 = 16 * 1024 * 1024;
const MAX_IMAGE: i64 = 128 * 1024 * 1024;
const PAGE_SIZE: i64 = 4096;
// Unsigned page numbers in the file format. Use signed 64-bit byte
// offsets throughout. SQLite skips the page containing PENDING_BYTE.
const LIVE_PAGE_LIMIT: i64 = 4294967294;
const LOCK_PAGE: i64 = 1073741824 / PAGE_SIZE + 1;

fn live_page(n: i64) -> bool {
    return n > 0 && n <= LIVE_PAGE_LIMIT && n != LOCK_PAGE;
}

fn next_page(n: i64) -> i64 {
    return if n+1 == LOCK_PAGE { n+2 } else { n+1 };
}

const LEAF_FULL: const u8[:] = "table leaf is full";
const ENTRIES_SQL: const u8[:] = "CREATE TABLE entries(id INTEGER PRIMARY KEY, label TEXT NOT NULL, data BLOB NOT NULL)";

struct Entry {
    id: i64,
    label: const u8[:],
    data: const u8[:],
}

// Varints above 56 bits (including every negative rowid) have an 8-bit
// final byte. All preceding groups contribute 7 bits, most significant first.
fn write_varint(dst: u8[>..]&, value: i64) {
    var bits = value as! u64;
    var buf: u8[9] = [0; 9];
    var i = 8;
    let wide = bits >> 56 != 0;
    if wide {
        buf[i] = bits as! u8;
        bits = bits >> 8;
    } else {
        buf[i] = (bits & 127) as u8;
        bits = bits >> 7;
    }
    // Nine-byte encoding needs all eight continuation groups, even a leading zero.
    while bits != 0 || (wide && i > 0) {
        i -= 1;
        buf[i] = (bits & 127) as u8 | 128;
        bits = bits >> 7;
    }
    dst.append(buf[i..]);
}

fn put32(buf: u8[:], offset: i64, value: i64) {
    for i in 4 { buf[offset + i] = (value >> (24 - 8*i)) as! u8; }
}

fn put16(buf: u8[:], offset: i64, n: i64) {
    buf[offset] = (n >> 8) as u8;
    buf[offset + 1] = n as! u8;
}

fn init_leaf(page: u8[:], h: i64) {
    page[h] = 13;
    put16(page, h + 5, PAGE_SIZE);
}

// SQLite file format §1.6. A table leaf keeps a prefix chosen to leave
// whole overflow pages when possible. Each overflow page spends 4 bytes
// on a link, including the final page whose link must be zero.
inline fn local_size(usable: i64, size: i64) -> i64 {
    let limit = usable - 35;
    if size <= limit { return size; }
    let minimum = (usable - 12) * 32 / 255 - 23;
    let candidate = minimum + (size - minimum) % (usable - 4);
    return if candidate <= limit { candidate } else { minimum };
}

// The pointer array grows forward and packed cells grow backward.
fn insert_leaf(page: u8[:], h: i64, id: i64, record: const u8[:]) -> const u8[:] {
    return insert_leaf_at(page, h, id, record, binary::u16be(page, h + 3));
}

// Shift only the pointer array when the central gap can accommodate the
// new cell. Existing cell and freeblock offsets remain page-relative.
fn insert_leaf_at(page: u8[:], h: i64, id: i64, record: const u8[:], slot: i64) -> const u8[:] {
    let index = page[h] == 10;
    let limit = if index { (PAGE_SIZE - 12) * 64 / 255 - 23 } else { PAGE_SIZE - 35 };
    if record.len > limit { return "record needs overflow pages"; }
    var prefix: u8[>..] = [];
    write_varint(prefix, record.len);
    if !index { write_varint(prefix, id); }
    return insert_encoded(page, h, slot, prefix[..], record);
}

fn insert_encoded(page: u8[:], h: i64, slot: i64, prefix: const u8[:], record: const u8[:]) -> const u8[:] {
    let count: i64 = binary::u16be(page, h + 3);
    let end: i64 = binary::u16be(page, h + 5);
    let start = end - prefix.len - record.len;
    let ptr = h + 8 + slot * 2;
    let tail = h + 8 + count * 2;
    if slot < 0 || slot > count || end > page.len { return "bad leaf slot"; }
    if start < tail + 2 { return LEAF_FULL; }
    var i = tail;
    while i > ptr {
        i -= 2;
        page[i + 2] = page[i];
        page[i + 3] = page[i + 1];
    }
    put16(page, h + 3, count + 1);
    put16(page, h + 5, start);
    put16(page, ptr, start);
    page[start..start + prefix.len].move_from(prefix[..]);
    page[start + prefix.len..end].move_from(record);
    return "";
}

fn init_schema(page: u8[:], pages: u8) {
    // The image is zero-filled, including the free list and reserved fields.
    // No SQLite library wrote this file, so leave its version number at zero.
    page[..15].move_from("SQLite format 3");
    put16(page, 16, PAGE_SIZE);
    page[18] = 1;
    page[19] = 1;
    page[21] = 64;
    page[22] = 32;
    page[23] = 32;
    page[27] = 1; // change counter
    page[31] = pages; // page count
    page[43] = 1; // schema cookie
    page[47] = 4; // schema format
    page[59] = 1; // UTF-8
    page[95] = 1; // version-valid-for counter

    init_leaf(page, 100);
}

// Add a root to a zero-filled image with a fixed layout. Each table has
// explicit DDL. An empty DDL denotes its first implicit primary-key index.
// Page numbers for both layouts fit in one positive signed byte.
fn add_root(image: u8[:], number: i64, table: const u8[:], ddl: const u8[:], suffix: const u8[:] = "_1") -> const u8[:] {
    if number < 2 || number > 127 || number * PAGE_SIZE > image.len { return "invalid root"; }
    let page = image[(number - 1) * PAGE_SIZE..number * PAGE_SIZE];
    init_leaf(page, 0);
    let index = ddl.len == 0;
    if index { page[0] = 10; }
    var record: u8[>..] = [];
    root_record(record,number,table,ddl,suffix);
    return insert_leaf(image[..PAGE_SIZE], 100, number - 1, record[..]);
}

// The same canonical payload is used for creation and read admission.
fn root_record(record: u8[>..]&, number: i64, table: const u8[:], ddl: const u8[:], suffix: const u8[:] = "_1") {
    let index = ddl.len == 0;
    var name: u8[>..] = [];
    if index {
        name.append("sqlite_autoindex_");
        name.append(table);
        name.append(suffix);
    } else {
        name.append(table);
    }
    // sqlite_schema(type, name, tbl_name, rootpage, sql)
    record.clear();
    record.push(0);
    record.push(23);
    write_varint(record, 13 + 2 * name.len);
    write_varint(record, 13 + 2 * table.len);
    record.push(1);
    if index { record.push(0); } else { write_varint(record, 13 + 2 * ddl.len); }
    record[0] = record.len as u8;
    if index { record.append("index"); } else { record.append("table"); }
    record.append(name[..]);
    record.append(table);
    record.push(number as u8);
    record.append(ddl);
}

// Every separator in a table interior page is the largest rowid of its
// left subtree. The final child is stored directly in the 12-byte header.
struct Child {
    number: i64,
    maximum: i64,
}

// Reserve for a full nine-byte signed varint plus a page number and pointer.
// This bound keeps every level balanced regardless of rowid magnitudes.
const TABLE_FANOUT: i64 = 1 + (PAGE_SIZE - 12) / (9 + 4 + 2);

fn table_interior(data: u8[:], children: const Child[:]) -> bool {
    if children.len < 2 || children.len > 1+(PAGE_SIZE-12)/7 || data.len != PAGE_SIZE { return false; }
    for i in data.len { data[i] = 0; }
    data[0] = 5;
    put16(data, 3, children.len - 1);
    put32(data, 8, children[children.len-1].number);
    var end = PAGE_SIZE;
    var key: u8[>..] = [];
    for i in (children.len-1) {
        if children[i].maximum >= children[i+1].maximum { return false; }
        key.clear();
        write_varint(key, children[i].maximum);
        end -= key.len + 4;
        if end < 12+2*(children.len-1) { return false; }
        put16(data, 12+2*i, end);
        put32(data, end, children[i].number);
        data[end+4..end+4+key.len].move_from(key[..]);
    }
    put16(data, 5, end);
    return true;
}

fn append_page(image: u8[>..]&) -> i64 {
    if image.len > MAX_IMAGE - PAGE_SIZE { return 0; }
    image.resize(image.len+PAGE_SIZE, 0);
    return image.len / PAGE_SIZE;
}

fn page_buffer(image: u8[:], n: i64) -> u8[:] {
    return image[(n-1)*PAGE_SIZE..n*PAGE_SIZE];
}

// Build parents from consecutive sibling ranges. Distribute children evenly
// so the final interior page never degenerates into a one-child branch.
fn finish_tree(image: u8[>..]&, root_page: i64, nodes: Child[>..]&) -> const u8[:] {
    var start = 0;
    while nodes.len - start > TABLE_FANOUT {
        let count = nodes.len - start;
        let parents = (count + TABLE_FANOUT - 1) / TABLE_FANOUT;
        let next = nodes.len;
        for i in parents {
            let left = start + i * count / parents;
            let right = start + (i+1) * count / parents;
            let number = append_page(image);
            if number == 0 { return "image too large"; }
            if !table_interior(page_buffer(image[..], number), nodes[left..right]) {
                return "invalid table branch";
            }
            let maximum = nodes[right-1].maximum;
            nodes.push(Child { number, maximum });
        }
        start = next;
    }
    if !table_interior(page_buffer(image[..], root_page), nodes[start..]) {
        return "invalid table root";
    }
    return "";
}

// Both allocators supply a contiguous, zero-filled run of new pages.
// The bytes are relative to the run, the links are absolute page numbers.
fn spill_pages(bytes: i64) -> i64 {
    return (bytes+PAGE_SIZE-5)/(PAGE_SIZE-4);
}

fn fill_spill(data: u8[:], link: i64, suffix: const u8[:], i: i64) {
    put32(data,0,link);
    let start = i*(PAGE_SIZE-4);
    let take = min(PAGE_SIZE-4,suffix.len-start);
    data[4..4+take].move_from(suffix[start..start+take]);
}

fn fill_chain(run: u8[:], first: i64, suffix: const u8[:]) {
    let count = spill_pages(suffix.len);
    for i in count {
        fill_spill(page_buffer(run,i+1),if i+1 < count { first+i+1 } else { 0 },suffix,i);
    }
}

// Reserve the entire chain before writing links. The record is scratch
// space. Replace its copied suffix with the first overflow page number.
// The leaf prefix still contains the full payload length across all pages.
fn spill_record(image: u8[>..]&, record: u8[:]) -> i64 {
    let local = local_size(PAGE_SIZE, record.len);
    if local == record.len { return local; }
    let count = spill_pages(record.len-local);
    if count > (MAX_IMAGE - image.len) / PAGE_SIZE { return 0; }
    let first = image.len / PAGE_SIZE + 1;
    image.resize(image.len + count * PAGE_SIZE, 0);
    fill_chain(image[(first-1)*PAGE_SIZE..],first,record[local..]);
    put32(record, local, first);
    return local+4;
}

// Only a complete new image is published. Errors leave the caller's buffer intact.
fn create(entries: const Entry[:], out: u8[>..]&) -> const u8[:] {
    if out.len != 0 { return "output must be empty"; }
    var image: u8[>..] = [];
    image.resize(2 * PAGE_SIZE, 0);
    init_schema(image[..PAGE_SIZE], 2);
    let err = add_root(image[..], 2, "entries", ENTRIES_SQL);
    if err.len != 0 { return err; }
    var leaf = 2;
    var nodes: Child[>..] = [];
    var record: u8[>..] = [];
    var prefix: u8[>..] = [];
    for entry, i in entries {
        if i > 0 && entry.id <= entries[i - 1].id { return "ids must strictly increase"; }
        if entry.label.len > MAX_PAYLOAD || entry.data.len > MAX_PAYLOAD {
            return "record too large";
        }
        if !valid_utf8(entry.label) { return "invalid UTF-8 label"; }
        record.clear();
        record.push(0); // header size, filled in below
        record.push(0); // INTEGER PRIMARY KEY alias
        write_varint(record, 13 + 2 * entry.label.len);
        write_varint(record, 12 + 2 * entry.data.len);
        record[0] = record.len as u8;
        if record.len + entry.label.len + entry.data.len > MAX_PAYLOAD { return "record too large"; }
        record.append(entry.label);
        record.append(entry.data);
        prefix.clear();
        write_varint(prefix, record.len);
        write_varint(prefix, entry.id);
        let used = spill_record(image, record[..]);
        if used == 0 { return "image too large"; }
        let slot = binary::u16be(page_buffer(image[..], leaf), 3);
        let problem = insert_encoded(page_buffer(image[..], leaf), 0, slot, prefix[..], record[..used]);
        if problem.len == 0 { continue; }
        if problem != LEAF_FULL || i == 0 { return problem; }
        if leaf == 2 {
            // Keep sqlite_schema's root reference stable across the first split.
            leaf = append_page(image);
            if leaf == 0 { return "image too large"; }
            page_buffer(image[..], leaf).move_from(page_buffer(image[..], 2));
        }
        nodes.push(Child { number: leaf, maximum: entries[i-1].id });
        leaf = append_page(image);
        if leaf == 0 { return "image too large"; }
        init_leaf(page_buffer(image[..], leaf), 0);
        let why = insert_encoded(page_buffer(image[..], leaf), 0, 0, prefix[..], record[..used]);
        if why.len != 0 { return why; }
    }
    if nodes.len != 0 {
        nodes.push(Child { number: leaf, maximum: entries[entries.len-1].id });
        let issue = finish_tree(image, 2, nodes);
        if issue.len != 0 { return issue; }
    }
    put32(image[..], 28, image.len / PAGE_SIZE);
    out.append(image[..]);
    return "";
}
