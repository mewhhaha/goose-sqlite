namespace sqlite;
import sqlite;
import sqlite.dd;
import sqlite.trigger;
import sqlite.index;
import std;
import binary;

struct Key {
    worker: const u8[:],
    binding: const u8[:],
    key: const u8[:],
}

fn key_header(record: u8[>..]&, k: Key) {
    record.push(0);
    write_varint(record, 13 + 2 * k.worker.len);
    write_varint(record, 13 + 2 * k.binding.len);
    write_varint(record, 13 + 2 * k.key.len);
}

fn key_body(record: u8[>..]&, k: Key) {
    record[0] = record.len as u8;
    record.append(k.worker);
    record.append(k.binding);
    record.append(k.key);
}

// Validate the catalog by record, independent of the page's freeblocks and
// cell packing. In particular, reject unknown triggers or PK collations.
fn shard_layout(db: Database) -> bool {
    return state_size(db.pages) && mutable_layout(db,false);
}

fn cache_layout(db: Database) -> bool {
    return db.pages >= 3 && db.pages <= MAX_PAGER_PAGES && mutable_layout(db,true);
}

const MAX_SOURCE: i64 = 12288;
const MAX_HISTORY_RECORD: i64 = 16384;
const CONTROL_ROOTS: i64 = 8;

// Keep the fixed catalog separate from the extent. History may grow
// past the size of a shard, so a page count cannot identify the schema.
fn history_leaves(db: Database, leaves: i64[>..]&) -> bool {
    var seen: u8[MAX_PAGER_PAGES] = [0; MAX_PAGER_PAGES];
    return table_children(db,2,seen[..],leaves,CONTROL_ROOTS,MAX_HISTORY_RECORD);
}

fn prefix_index(db: Database, number: i64, control: bool = true) -> bool {
    var cursor = Cursor { db: db, .. };
    var row = Row {};
    var keys: IndexKey[>..] = [];
    var hashes: IndexKey[>..] = [];
    var arena: u8[>..] = [];
    if start(cursor,number).len != 0 { return false; }
    // Only the completed history tree may own additional pages.
    let history = control && number == 2 && db.pages >= CONTROL_ROOTS;
    if control {
        for i in 1..db.pages {
            if !history || i < CONTROL_ROOTS { cursor.seen[i] = 1; }
        }
    }
    loop {
        let more, err = next(cursor,row);
        if err.len != 0 { return false; }
        if !more { break; }
        if row.rowid <= 0 || !valid_edit(control,number,row.values[..],9223372036854775807,false) { return false; }
        if history && (row.payload.len > MAX_HISTORY_RECORD
            || bytes(row,row.values[2]).len > MAX_SOURCE) { return false; }
        let pos = arena.len;
        arena.append(row.payload[..]);
        keys.push(pk(arena[pos..],row.values[..],number,row.rowid,keys.len,control));
        if control && number == 6 {
            hashes.push(pk(arena[pos..],row.values[2..],number,row.rowid,hashes.len,true));
        }
    }
    if control && number == 4 && keys.len > 2048/9 { return false; }
    if history {
        for visited in cursor.seen { if visited == 0 { return false; } }
    }
    sort(keys[..]) { a,b => index_less(a,b) };
    var layout = TreeLayout {};
    if !control && (number == 2 || number == 3 || number == 5) && !mutable_children(db,number,layout) { return false; }
    if control && number == 6 {
        sort(hashes[..]) { a,b => index_less(a,b) };
        if !check_index(db,8,layout.runs[..],hashes[..]) { return false; }
    }
    return check_index(db,number+1,layout.runs[..],keys[..]);
}

// Token tables and their two indexes are opaque to the writer. Require
// local cells so a history allocation cannot alias their overflow pages.
fn local_cells(data: const u8[:]) -> bool {
    let count: i64 = binary::u16be(data,3);
    let first: i64 = binary::u16be(data,5);
    if first < 8+count*2 || first > PAGE_SIZE { return false; }
    let table = data[0] == 13;
    for i in count {
        var pos: i64 = binary::u16be(data,8+2*i);
        if pos < first { return false; }
        let size,ok = read_varint(data,pos);
        if !ok || size <= 0 || size > (if table { PAGE_SIZE-35 } else { 1002 }) { return false; }
        if table {
            let _,good = read_varint(data,pos);
            if !good { return false; }
        }
        if size > PAGE_SIZE-pos { return false; }
    }
    return true;
}

fn control_layout(db: Database) -> bool {
    if db.pages < CONTROL_ROOTS || db.pages > MAX_PAGER_PAGES
        || db.page_size != PAGE_SIZE || db.usable != PAGE_SIZE || page(db,3)[0] != 10 { return false; }
    let first = page(db,1);
    for i in [32,36,52,64] { if binary::u32be(first,i) != 0 { return false; } }
    var ref: u8[>..] = [];
    var leaves: i64[>..] = [];
    if control_catalog(ref).len != 0 || !matches_catalog(db,ref[..]) || !history_leaves(db,leaves) { return false; }
    for i in 6..9 { if !local_cells(page(db,i)) { return false; } }
    return prefix_index(db,2) && prefix_index(db,4);
}

fn fixed_layout(db: Database) -> bool {
    return shard_layout(db) || cache_layout(db);
}

// Roots describe a schema, not the file extent. One ownership bitmap
// covers the mutable table, its overflow chains, index leaves and freelist.
fn mutable_layout(db: Database, cache: bool) -> bool {
    if db.page_size != PAGE_SIZE || db.usable != PAGE_SIZE { return false; }
    let header = page(db,1);
    if binary::u32be(header,52) != 0 || binary::u32be(header,64) != 0 { return false; }
    var reference: u8[>..] = [];
    let why = if cache { create_cache(reference) } else { create_shard(reference) };
    if why.len != 0 || !matches_catalog(db,reference[..],cache) { return false; }
    let roots = if cache { 3 } else { 12 };
    let table = if cache { 2 } else { 3 };
    var free = FreePages {};
    if !collect_free(db,roots,free) { return false; }
    if db.pages == roots { return local_cells(page(db,table)) && (cache || local_cells(page(db,5))); }
    var seen: u8[MAX_PAGER_PAGES] = [0;MAX_PAGER_PAGES];
    for i in roots { seen[i] = 1; }
    for i in free.count { seen[free.slots[i]-1] = 1; }
    if !cache {
        for n in [2,7,8,9,10,11,12] { if !local_cells(page(db,n)) { return false; } }
        if !claim_tree(db,5,4,seen[..db.pages]) { return false; }
    }
    if !claim_tree(db,table,if cache { 4 } else { 3 },seen[..db.pages]) { return false; }
    for i in db.pages { if seen[i] == 0 { return false; } }
    return true;
}

// Share ownership across KV, Memory, their indexes and the freelist.
// The cursor claims table children and overflow chains as it reads them.
fn claim_tree(db: Database, table: i64, blob: i64, seen: u8[:]) -> bool {
    var layout = TreeLayout {};
    var cur = Cursor { db: db, .. };
    if !mutable_children(db,table,layout) || start(cur,table).len != 0 { return false; }
    copy_from(cur.seen[..],seen);
    for n in layout.indexes { if !claim(cur,n) { return false; } }
    var row = Row {};
    loop {
        let more,err = next(cur,row);
        if err.len != 0 { return false; }
        if !more { break; }
        if row.payload.len > (if table == 2 { MAX_CACHE_RECORD } else { MAX_MUTABLE_RECORD }) || !valid_record(table,row.values[..],9223372036854775807,false)
            || bytes(row,row.values[blob]).len > (if table == 2 { MAX_CACHE_BODY } else { MAX_BLOB }) { return false; }
    }
    copy_from(seen,cur.seen[..]);
    return true;
}

fn matches_catalog(db: Database, reference: const u8[:], cache: bool = false) -> bool {
    let expected, err = open(reference);
    if err.len != 0 || db.pages < expected.pages { return false; }
    for i in 1..(expected.pages+1) {
        if expected.pages == 12 && db.pages > 12 && i >= 3 && i <= 6 { continue; }
        if cache && db.pages > 3 && (i == 2 || i == 3) { continue; }
        if expected.pages == CONTROL_ROOTS && i == 2 { continue; }
        let h = if i == 1 { 100 } else { 0 };
        if page(db, i)[h] != page(expected, i)[h] { return false; }
    }
    return matches_schema(db,expected);
}

// A window owns only the sqlite_schema leaf. Disallow overflow into
// any root and compare each decoded row to the writer's canonical bytes.
// No expected database, borrowed payload or validation survives this call.
fn matches_shard_leaf(db: Database) -> bool {
    if db.pages != 12 { return false; }
    var source = Cursor { db: db, .. };
    var row = Row {};
    var record: u8[>..] = [];
    if schema(source).len != 0 { return false; }
    for i in 1..db.pages { source.seen[i] = 1; }
    for number in 2..13 {
        let more,err = next(source,row);
        if err.len != 0 || !more || row.rowid != number-1 { return false; }
        let def = shard_root(number);
        root_record(record,number,def.name,def.sql);
        if row.payload[..] != record[..] { return false; }
    }
    loop {
        let more,err = next(source,row);
        if err.len != 0 { return false; }
        if !more { return true; }
        if outbox_trigger(row,"") == TriggerResult.Unsupported { return false; }
    }
}

fn matches_schema(db: Database, expected: Database) -> bool {
    var a = Cursor { db: db, .. };
    var b = Cursor { db: expected, .. };
    var left = Row {};
    var right = Row {};
    if schema(a).len != 0 || schema(b).len != 0 { return false; }
    for i in 1..db.pages { a.seen[i] = 1; }
    loop {
        let x, xe = next(a, left);
        let y, ye = next(b, right);
        if xe.len != 0 || ye.len != 0 { return false; }
        if !x { return !y; }
        if !y {
            if expected.pages != 12 || outbox_trigger(left,"") == TriggerResult.Unsupported { return false; }
            continue;
        }
        if left.rowid != right.rowid || left.payload[..] != right.payload[..] { return false; }
    }
}

// DD also consults these maxima on restart. Refuse a regressed floor instead
// of issuing a version that could already have been used by Memory.
fn floor_covers(db: Database, root_page: i64, column: i64, floor: i64) -> bool {
    let highest = max_revision(db,root_page,column);
    return highest >= 0 && highest <= floor;
}

fn max_revision(db: Database, root_page: i64, column: i64) -> i64 {
    var c = Cursor { db: db, .. };
    var row = Row {};
    var highest: i64 = 0;
    if start(c, root_page).len != 0 { return -1; }
    loop {
        let more, err = next(c, row);
        if err.len != 0 { return -1; }
        if !more { return highest; }
        if row.values.len <= column || row.values[column].kind != Kind.Integer
            || row.values[column].integer < 0 { return -1; }
        highest = max(highest,row.values[column].integer);
    }
}

struct Cell {
    rowid: i64,
    overflow: i64,
    payload: const u8[:],
}

fn persisted_floor(db: Database) -> i64 {
    var cur = Cursor { db: db, .. };
    var row = Row {};
    if start(cur, 2).len != 0 || binary::u16be(page(db, 2), 3) != 1 { return -1; }
    let found, why = next(cur, row);
    if !found || why.len != 0 || row.rowid != 1 || row.values.len != 2
        || row.values[0].kind != Kind.Null || row.values[1].kind != Kind.Integer {
        return -1;
    }
    return row.values[1].integer;
}

fn reserve_versions(tx: ChangeSet&, hint: i64, count: i64, exact: bool, base: i64&) -> const u8[:] {
    if count < 1 { return "invalid version count"; }
    let db = tx.db;
    if !shard_layout(db) { return "unsupported shard layout"; }
    let expected = persisted_floor(db);
    if expected < 0 { return "bad floor"; }
    if hint < 0 || (exact && expected != hint) {
        return "stale floor";
    }
    base = max(expected, hint);
    if base > 9223372036854775807 - count { return "version exhausted"; }
    if !floor_covers(db, 5, 7, base) || !floor_covers(db, 7, 3, base) {
        return "floor behind Memory";
    }
    let version = base + count;
    var record: u8[>..] = [3, 0, positive_type(version)];
    positive_body(record, version);
    let floor_page = edit(tx, 2);
    clear_leaf(floor_page, 13);
    let floor_err = insert_leaf(floor_page, 0, 1, record[..]);
    if floor_err.len != 0 { return floor_err; }

    if !floor_covers(db, 3, 6, base) { return "invalid KV record or version"; }
    return "";
}

// Typed row edits on DD's rowid tables. Remove carries the encoded key only.
enum Action { Upsert, Insert, Remove }
struct Revision { start: i64, end: i64, action: Action }
root struct Revisions {
    buf: u8[>..] = [],
    entries: Revision[>..] = [],
}

fn append_change(changes: Revisions&, record: const u8[:], action: Action, limit: i64 = PAGE_SIZE-35) -> bool {
    if record.len < 1 || record.len > limit || changes.entries.len >= 256 { return false; }
    let start = changes.buf.len;
    changes.buf.append(record);
    changes.entries.push(Revision { start, changes.buf.len, action });
    return true;
}

fn key_arity(root_page: i64) -> i64 {
    return match root_page { 2 => 2, 3, 7 => 3, _ => 4 };
}

fn valid_record(root_page: i64, v: const Value[:], ceiling: i64, remove: bool) -> bool {
    let arity = key_arity(root_page);
    if v.len < arity { return false; }
    for i in arity { if v[i].kind != Kind.Text { return false; } }
    if remove { return v.len == arity && (root_page == 5 || root_page == 2); }
    if root_page == 2 {
        return v.len == 8 && v[2].kind == Kind.Integer && v[3].kind == Kind.Text
            && v[4].kind == Kind.Blob && v[5].kind == Kind.Text
            && (v[6].kind == Kind.Integer || v[6].kind == Kind.Null) && v[7].kind == Kind.Integer;
    }
    let version = match root_page { 3 => 6, 5 => 7, 7 => 3, 9 => 5, 11 => 4, _ => -1 };
    if version < 0 || v.len <= version || v[version].kind != Kind.Integer
        || v[version].integer < 0 || v[version].integer > ceiling { return false; }
    if root_page == 3 || root_page == 5 {
        return v.len == arity + 4 && v[arity].kind == Kind.Blob && v[arity+1].kind == Kind.Text
            && v[arity+2].kind == Kind.Integer && v[arity+2].integer >= 0 && v[arity+2].integer <= 1;
    }
    if root_page == 7 { return v.len == 5 && v[4].kind == Kind.Integer; }
    if root_page == 9 { return v.len == 6 && v[4].kind == Kind.Blob; }
    return v.len == 11 && v[5].kind == Kind.Integer && v[6].kind == Kind.Text
        && v[7].kind == Kind.Blob && v[8].kind == Kind.Text
        && v[9].kind == Kind.Integer && v[10].kind == Kind.Integer;
}

fn control_record(number: i64, v: const Value[:]) -> bool {
    if number == 6 {
        if v.len != 9 || v[0].kind != Kind.Text || v[2].kind != Kind.Text || v[8].kind != Kind.Text
            || (v[1].kind != Kind.Text && v[1].kind != Kind.Null) { return false; }
        for i in 3..8 {
            if v[i].kind == Kind.Null && i != 3 && i != 6 { continue; }
            if v[i].kind != Kind.Integer || v[i].integer < 0 { return false; }
        }
        return true;
    }
    if number == 4 {
        return v.len == 3 && v[0].kind == Kind.Text && v[1].kind == Kind.Text
            && v[2].kind == Kind.Integer && v[2].integer >= 0;
    }
    if number != 2 || v.len != 10 { return false; }
    for i in 6 { if v[i].kind != Kind.Text { return false; } }
    return (v[6].kind == Kind.Text || v[6].kind == Kind.Null)
        && v[7].kind == Kind.Integer && v[7].integer >= 0
        && v[8].kind == Kind.Integer && v[8].integer >= 0 && v[8].integer <= 1
        && (v[9].kind == Kind.Null || (v[9].kind == Kind.Integer && v[9].integer >= 0));
}

fn valid_edit(control: bool, number: i64, v: const Value[:], ceiling: i64, remove: bool) -> bool {
    if control { return (!remove || number == 4 || number == 6) && control_record(number,v); }
    return valid_record(number,v,ceiling,remove);
}

fn pk(payload: const u8[:], v: const Value[:], root_page: i64, id: i64, slot: i64, control: bool = false) -> IndexKey {
    let n = if control { 1 } else { key_arity(root_page) };
    let a = payload[v[0].start..v[0].end];
    let b = if n > 1 { payload[v[1].start..v[1].end] } else { "" };
    let c = if n > 2 { payload[v[2].start..v[2].end] } else { "" };
    let d = if n > 3 { payload[v[3].start..v[3].end] } else { "" };
    return IndexKey { parts: [a,b,c,d], arity: n, rowid: id, slot: slot };
}

// Read the original table and verify every PK cell once. Preserve existing
// rowids on upsert. Deleting the highest rowid permits SQLite-style reuse.
fn stage_rows(tx: ChangeSet&, number: i64, changes: const Revisions&, ceiling: i64, cache: bool = false) -> const u8[:] {
    if changes.entries.len == 0 { return ""; }
    // Token statements edit one row. Use increments preserve both keys.
    if number == 6 && changes.entries.len != 1 { return "expected one token mutation"; }
    let control = number == 4 || number == 6 || (number == 2 && !cache);
    let mutable = cache || number == 3 || number == 5;
    let history = control && number == 2;
    if control {
        if !control_layout(tx.db) || (number == 6 && !prefix_index(tx.db,6)) { return "invalid control root"; }
    } else if (cache && number != 2)
        || (number != 2 && (!state_size(tx.db.pages) || number < 3 || number > 11 || number % 2 == 0)) {
        return "invalid table root";
    }
    if mutable && !collect_free(tx.db,if cache { 3 } else { 12 },tx.free) { return "invalid freelist"; }
    for n in tx.numbers { if n == number { return "duplicate table edit"; } }
    let db = tx.db;
    let _ = edit(tx, number);
    var cur = Cursor { db: db, .. };
    var row = Row {};
    var arena: u8[>..] = [];
    var keys: IndexKey[>..] = [];
    var cells: Cell[>..] = [];
    var last = 0;
    if start(cur, number).len != 0 { return "bad table root"; }
    loop {
        let more, issue = next(cur, row);
        if issue.len != 0 { return issue; }
        if !more { break; }
        if row.rowid <= 0 || (!history && !mutable && row.payload.len > PAGE_SIZE - 35)
            || !valid_edit(control, number, row.values[..], ceiling, false) {
            return "invalid record or version";
        }
        last = row.rowid;
        let p = arena.len;
        arena.append(row.payload[..]);
        keys.push(pk(arena[p..], row.values[..], number, last, cells.len, control));
        cells.push(Cell { rowid: last, overflow: row.overflow, payload: arena[p..] });
    }
    sort(keys[..]) { a, b => index_less(a, b) };
    var layout = TreeLayout {};
    if mutable && !mutable_children(db,number,layout) { return "unsupported shard layout"; }
    if !check_index(db, number+1, layout.runs[..], keys[..]) {
        return if number == 3 { "inconsistent KV index" } else { "inconsistent primary index" };
    }
    var rebuild = false;
    for change in changes.entries {
        let payload = changes.buf[change.start..change.end];
        row.payload.clear();
        row.payload.append(payload);
        if decode(row).len != 0 || !valid_edit(control, number, row.values[..], 9223372036854775807,
            change.action == Action.Remove) { return "invalid staged row"; }
        if number == 11 && !accepts_effect(db,bytes(row,row.values[6])) {
            return "outbox insert aborted";
        }
        if history && (change.action != Action.Insert || payload.len > MAX_HISTORY_RECORD
            || bytes(row,row.values[2]).len > MAX_SOURCE) { return "invalid history insert"; }
        var item = pk(payload, row.values[..], number, 0, cells.len, control);
        let pos = lower_bound(keys[..], item);
        let exists = pos < keys.len && !index_less(item, keys[pos]);
        if exists && mutable {
            let slot = keys[pos].slot;
            var n = cells[slot].overflow;
            while n != 0 {
                if !retire(tx.free,n) { return "duplicate retired page"; }
                n = binary::u32be(page(db,n),0);
            }
            cells[slot].overflow = 0;
        }
        if change.action == Action.Remove {
            if !exists { continue; }
            cells[keys[pos].slot].payload = "";
            for j in pos..(keys.len-1) { keys[j] = keys[j+1]; }
            let _ = keys.pop();
            last = 0;
            for entry in keys { last = max(last, entry.rowid); }
            rebuild = true;
            continue;
        }
        if exists {
            if change.action == Action.Insert { return "duplicate primary key"; }
            cells[keys[pos].slot].payload = payload;
            continue;
        }
        if last == 9223372036854775807 { return "rowid exhausted"; }
        last += 1;
        item.rowid = last;
        if mutable && layout.indexes.len != 0 { rebuild = true; }
        if !rebuild {
            let issue = insert_index(edit(tx, number+1), keys[..], item, pos);
            if mutable && issue == LEAF_FULL { rebuild = true; }
            else if issue.len != 0 { return issue; }
        }
        keys.push(item);
        var j = keys.len - 1;
        while j > pos { keys[j] = keys[j-1]; j -= 1; }
        keys[pos] = item;
        cells.push(Cell { rowid: last, overflow: 0, payload: payload });
    }
    if history {
        if !history_leaves(db,layout.tables) { return "invalid history tree"; }
        return pack_table(tx,number,cells[..],layout.tables[..]);
    }
    if number == 3 {
        let err = pack_table(tx,number,cells[..],layout.tables[..]);
        if err.len != 0 || !rebuild { return err; }
        return pack_index(tx,number+1,keys[..],layout.indexes[..]);
    }
    if cache || number == 5 {
        // Repartition both trees from one private page pool on membership
        // changes. A value-only refresh preserves every index page.
        for n in layout.tables { if !retire(tx.free,n) { return "invalid mutable child"; } }
        if rebuild {
            for n in layout.indexes { if !retire(tx.free,n) { return "invalid index child"; } }
        }
        var kept: Cell[>..] = [];
        for cell in cells { if cell.payload.len != 0 { kept.push(cell); } }
        let err = pack_table(tx,number,kept[..],NO_CHANGES[..]);
        if err.len != 0 || !rebuild { return err; }
        return pack_index(tx,number+1,keys[..],NO_CHANGES[..]);
    } else {
        let data = edit(tx, number);
        clear_leaf(data, 13);
        for cell in cells {
            if cell.payload.len == 0 { continue; }
            let err = insert_leaf(data, 0, cell.rowid, cell.payload);
            if err.len != 0 { return err; }
        }
    }
    if rebuild {
        let issue = rewrite_unique(edit(tx,number+1),keys[..]);
        if issue.len != 0 { return issue; }
    }
    if number == 6 && (rebuild || changes.entries[0].action == Action.Insert) {
        // The secondary UNIQUE index has its own BINARY ordering. Build
        // from final rows so both constraints cover the same rowids.
        var hashes: IndexKey[>..] = [];
        for cell in cells {
            if cell.payload.len == 0 { continue; }
            if decode_fields(cell.payload,row.values).len != 0 || row.values.len != 9 { return "bad token"; }
            hashes.push(pk(cell.payload,row.values[2..],6,cell.rowid,hashes.len,true));
        }
        sort(hashes[..]) { a,b => index_less(a,b) };
        return rewrite_unique(edit(tx,8),hashes[..]);
    }
    return "";
}

fn rewrite_unique(idx: u8[:], keys: const IndexKey[:]) -> const u8[:] {
    clear_leaf(idx,10);
    var record: u8[>..] = [];
    for item,i in keys {
        if i > 0 && !index_less(keys[i-1],item) { return "duplicate unique key"; }
        record.clear();
        index_record(record,item);
        let err = insert_leaf(idx,0,0,record[..]);
        if err.len != 0 { return err; }
    }
    return "";
}

// SQLite encodes the full payload size even for an overflow cell.
// Repacking may relocate a cell without changing an immutable chain.
fn place_cell(data: u8[:], cell: Cell, first: i64) -> const u8[:] {
    if first == 0 { return insert_leaf(data,0,cell.rowid,cell.payload); }
    let size = cell.payload.len;
    let local = local_size(PAGE_SIZE,size);
    if local == size { return "unexpected overflow"; }
    var prefix: u8[>..] = [];
    write_varint(prefix,size);
    write_varint(prefix,cell.rowid);
    prefix.append(cell.payload[..local]);
    var link: u8[4] = [0;4];
    put32(link[..],0,first);
    return insert_encoded(data,0,binary::u16be(data,3),prefix[..],link[..]);
}

// KV upserts, tombstones and history inserts preserve the root and
// the PK index. Reuse existing leaves before growing the file. Reserve one
// row per remaining old leaf so smaller replacements never orphan pages.
fn pack_table(tx: ChangeSet&, root_page: i64, cells: const Cell[:], leaves: const i64[:]) -> const u8[:] {
    let old = leaves.len;
    if cells.len < old { return "cannot retire KV pages"; }
    var leaf = if old == 0 { root_page } else { leaves[0] };
    clear_leaf(edit(tx, leaf), 13);
    var nodes: Child[>..] = [];
    for cell, i in cells {
        var first = cell.overflow;
        let local = local_size(PAGE_SIZE,cell.payload.len);
        if local < cell.payload.len && first == 0 {
            first = allocate_chain(tx,cell.payload[local..]);
            if first == 0 { return "overflow page limit"; }
        }
        let reserve = i > 0 && cells.len-i == old-nodes.len-1;
        let err = if reserve { LEAF_FULL } else {
            place_cell(edit(tx,leaf),cell,first)
        };
        if err.len == 0 { continue; }
        if err != LEAF_FULL || i == 0 { return err; }
        if leaf == root_page {
            leaf = allocate_page(tx);
            if leaf == 0 { return "KV page limit"; }
            copy_from(edit(tx, leaf), edit(tx, root_page));
        }
        nodes.push(Child { number: leaf, maximum: cells[i-1].rowid });
        leaf = if nodes.len < old { leaves[nodes.len] } else { allocate_page(tx) };
        if leaf == 0 { return "KV page limit"; }
        let data = edit(tx, leaf);
        clear_leaf(data, 13);
        let why = place_cell(data,cell,first);
        if why.len != 0 { return why; }
    }
    if nodes.len != 0 {
        nodes.push(Child { number: leaf, maximum: cells[cells.len-1].rowid });
        if !table_interior(edit(tx, root_page), nodes[..]) { return "invalid KV branch"; }
    }
    return "";
}
