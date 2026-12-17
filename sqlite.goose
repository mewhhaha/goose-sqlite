namespace sqlite;
import std;
import binary;
import sqlite.record;
import sqlite.create;

const NO_CHANGES: i64[0] = [];

struct Database {
    image: const u8[:],
    // Immutable borrow of the outer write set during one command.
    local: bool = false,
    changed: const i64[:] = NO_CHANGES[..],
    staged: const u8[:] = "",
    page_size: i64 = 0,
    usable: i64 = 0,
    pages: i64 = 0,
}

fn open(image: const u8[:]) -> Database, const u8[:] {
    return parse_header(image, false);
}

// A reconstructed WAL view must retain its original format bytes. Only the
// WAL scanner should request this branch after resolving committed frames.
fn parse_header(image: const u8[:], wal: bool, allow_empty_schema: bool = false) -> Database, const u8[:] {
    return parse_geometry(image,image.len,wal,allow_empty_schema);
}

// A window may own just page one. The caller supplies the pinned extent.
fn parse_geometry(image: const u8[:], extent: i64, wal: bool, allow_empty_schema: bool = false) -> Database, const u8[:] {
    var db = Database { image: image, .. };
    if image.len < 100 || image[..15] != "SQLite format 3" || image[15] != 0 {
        return db, "bad SQLite header";
    }
    let window = wal && image.len == PAGE_SIZE && binary::u16be(image,16) == PAGE_SIZE;
    let limit = if window { LIVE_PAGE_LIMIT*PAGE_SIZE } else { MAX_IMAGE };
    if extent > limit || extent < image.len { return db, "image too large"; }
    let raw: i64 = binary::u16be(image, 16);
    let size = if raw == 1 { 65536 } else { raw };
    if size < 512 || (size & (size - 1)) != 0 || size - image[20] < 480 {
        return db, "bad page size";
    }
    let format: u8 = if wal { 2 } else { 1 };
    if image[18] != format || image[19] != format { return db, "WAL or unknown file version"; }
    if image[21] != 64 || image[22] != 32 || image[23] != 32 {
        return db, "bad payload fractions";
    }
    // A stock, newly initialized page one has no schema format yet.
    // Only the pager may accept it. No typed data is decoded in this state.
    let blank = allow_empty_schema && extent == 4096 && size == 4096
        && binary::u32be(image,44) == 0 && (binary::u32be(image,56) == 0 || binary::u32be(image,56) == 1)
        && image[100..108] == "\x0d\0\0\0\0\x10\0\0";
    if !blank && (binary::u32be(image, 44) != 4 || binary::u32be(image, 56) != 1) {
        return db, "expected schema format 4 and UTF-8";
    }
    let pages: i64 = binary::u32be(image, 28);
    if (window && !live_page(pages)) || extent % size != 0 || pages != extent / size
        || binary::u32be(image, 24) != binary::u32be(image, 92) {
        return db, "inconsistent database size or change counter";
    }
    db.page_size = size;
    db.usable = size - image[20];
    db.pages = pages;
    return db, "";
}

struct Frame {
    page: i64,
    leaf: bool,
    pointers: i64,
    content: i64,
    count: i64,
    index: i64 = 0,
}

root struct Cursor {
    db: Database,
    stack: Frame[>..] = [],
    depth: i64 = 0,
    seen: u8[>..] = [],
    last: i64 = 0,
    started: bool = false,
    schema: bool = false,
}

// A page may occur only once in the entire scan, including overflow chains.
fn claim(c: Cursor&, number: i64) -> bool {
    if number < 1 || number > c.seen.len || c.seen[number - 1] != 0 { return false; }
    c.seen[number - 1] = 1;
    return true;
}

fn page(db: Database, number: i64) -> const u8[:] {
    for n, i in db.changed {
        if n == number {
            let off = i * db.page_size;
            return db.staged[off..off+db.usable];
        }
    }
    let base = (number - 1) * db.page_size;
    return db.image[base..base + db.usable];
}

fn descend(c: Cursor&, number: i64) -> const u8[:] {
    let db = c.db;
    if c.depth >= 32 { return "tree too deep"; }
    if !claim(c, number) { return "bad or repeated tree page"; }
    let data = page(db, number);
    let h = if number == 1 { 100 } else { 0 };
    let leaf = data[h] == 13;
    if !leaf && data[h] != 5 { return "expected rowid table b-tree"; }
    let pointers = h + (if leaf { 8 } else { 12 });
    let count: i64 = binary::u16be(data, h + 3);
    let raw: i64 = binary::u16be(data, h + 5);
    let content = if raw == 0 { 65536 } else { raw };
    if pointers + count * 2 > content || content > db.usable { return "bad cell area"; }
    let frame = Frame { page: number, leaf: leaf, pointers: pointers,
        content: content, count: count, .. };
    if c.depth == c.stack.len { c.stack.push(frame); }
    else { c.stack[c.depth] = frame; }
    c.depth += 1;
    return "";
}

fn start(c: Cursor&, number: i64) -> const u8[:] {
    c.depth = 0;
    if c.db.pages < 1 { return "database not open"; }
    // A cursor is bound to one immutable database. Reset the visitation
    // bitmap in place so unrelated consumers need no shrinking borrows.
    if c.seen.len == 0 {
        for i in c.db.pages { c.seen.push(0); }
    } else {
        if c.seen.len != c.db.pages { return "cursor database changed"; }
        for i in c.seen.len { c.seen[i] = 0; }
    }
    c.started = false;
    c.schema = number == 1;
    if !c.schema { c.seen[0] = 1; }
    return descend(c, number);
}

fn schema(c: Cursor&) -> const u8[:] {
    return start(c, 1);
}

fn read_leaf(c: Cursor&, cell: const u8[:], row: Row&) -> const u8[:] {
    let db = c.db;
    var pos = 0;
    let size, ok = read_varint(cell, pos);
    let key, complete = read_varint(cell, pos);
    if !ok || !complete || size < 1 || size > MAX_PAYLOAD { return "bad or oversized cell"; }
    if c.started && key <= c.last { return "unordered rowids"; }
    c.started = true;
    c.last = key;
    row.rowid = key;
    row.payload.clear();
    row.overflow = 0;
    let local = local_size(db.usable, size);
    if local > cell.len - pos { return "short local payload"; }
    row.payload.append(cell[pos..pos + local]);
    if local < size {
        let first, present = binary::read_u32be(cell, pos + local);
        if !present { return "missing overflow pointer"; }
        row.overflow = first;
        var link: i64 = first;
        while row.payload.len < size {
            if !claim(c, link) { return "bad or repeated overflow page"; }
            let data = page(db, link);
            link = binary::u32be(data, 0);
            let take_bytes = min(size - row.payload.len, db.usable - 4);
            row.payload.append(data[4..4 + take_bytes]);
        }
        if link != 0 { return "long overflow chain"; }
    }
    return decode(row);
}

fn valid_schema(row: const Row&, pages: i64) -> bool {
    let v = row.values[..];
    if v.len != 5 || v[0].kind != Kind.Text || v[1].kind != Kind.Text
        || v[2].kind != Kind.Text || (v[4].kind != Kind.Text && v[4].kind != Kind.Null) {
        return false;
    }
    return v[3].kind == Kind.Null
        || (v[3].kind == Kind.Integer && v[3].integer >= 0 && v[3].integer <= pages);
}

// Depth-first traversal in pointer-array order. Interior cells carry a
// separator, not a row. Their rightmost child lives in the page header.
fn next(c: Cursor&, row: Row&) -> bool, const u8[:] {
    let db = c.db;
    while c.depth > 0 {
        let top = c.depth - 1;
        let f = c.stack[top];
        let data = page(db, f.page);
        if f.index > f.count || (f.leaf && f.index == f.count) {
            c.depth -= 1;
            continue;
        }
        c.stack[top].index += 1;
        if f.index == f.count {
            let err = descend(c, binary::u32be(data, f.pointers - 4));
            if err.len != 0 { return false, err; }
            continue;
        }
        let ptr: i64 = binary::u16be(data, f.pointers + f.index * 2);
        if ptr < f.content || ptr >= data.len { return false, "bad cell pointer"; }
        let cell = data[ptr..];
        if f.leaf {
            let err = read_leaf(c, cell, row);
            if err.len != 0 { return false, err; }
            if c.schema && !valid_schema(row, db.pages) { return false, "bad schema record"; }
            return true, "";
        }
        var pos = 4;
        let _, ok = read_varint(cell, pos);
        if !ok { return false, "short interior cell"; }
        let err = descend(c, binary::u32be(cell, 0));
        if err.len != 0 { return false, err; }
    }
    return false, "";
}

fn table(c: Cursor&, name: const u8[:]) -> const u8[:] {
    let err = schema(c);
    if err.len != 0 { return err; }
    var row = Row {};
    loop {
        let found, why = next(c, row);
        if why.len != 0 { return why; }
        if !found { return "table not found"; }
        if bytes(row, row.values[0]) == "table" && bytes(row, row.values[1]) == name {
            let number = row.values[3].integer;
            if number <= 1 { return "table has no valid root page"; }
            return start(c, number);
        }
    }
}
