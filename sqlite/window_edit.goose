// Local rowid edits on a locked Window. Preserve encoded sibling payloads
// (including overflow pointers) and separator bounds outside this neighborhood.
namespace pager_linux;
import sqlite.window;
import sqlite.live_write;
import sqlite.kv;
import sqlite.cache;
import linux.shared;
import binary;
import std;

fn stage_page(w: Window&, tx: sqlite::ChangeSet&, n: i64, data: const u8[:]) -> bool {
    if n <= 1 || n > w.pages+tx.added || data.len != 4096 || tx.numbers.len >= 11 { return false; }
    for old in tx.numbers { if old == n { return false; } }
    if n <= w.pages {
        let before = fetch(w,n);
        if before.len != 4096 { return false; }
        if before == data { return true; }
    }
    tx.numbers.push(n);
    tx.dirty.append(data);
    return true;
}

root struct Cells {
    bytes: u8[>..] = [],
    ends: i64[>..] = [],
    ids: i64[>..] = [],
}

fn add_cell(c: Cells&, id: i64, record: const u8[:]) {
    sqlite::write_varint(c.bytes,record.len);
    sqlite::write_varint(c.bytes,id);
    c.bytes.append(record);
    c.ends.push(c.bytes.len);
    c.ids.push(id);
}

fn siblings(w: Window&, loc: Location, list: sqlite::Child[>..]&) -> bool {
    let data = fetch(w,loc.parent);
    let count = node_count(data,false);
    if count < 1 || data[0] != 5 || loc.child > count { return false; }
    for i in (count+1) {
        var high = 9223372036854775807;
        let off = if i == count { 8 } else { cell_offset(data,false,i) };
        if off < 0 { return false; }
        if i < count {
            var pos = off+4;
            let id,ok = sqlite::read_varint(data,pos);
            if !ok || id < 1 || (i > 0 && id <= list[i-1].maximum) { return false; }
            high = id;
        }
        let n: i64 = binary::u32be(data,off);
        if n <= sqlite::root_count(w.target) || n > w.pages || n == loc.parent { return false; }
        list.push(sqlite::Child { n,high });
    }
    return list[loc.child].number == loc.leaf;
}

fn gather(w: Window&, loc: Location, c: Cells&, list: const sqlite::Child[:], lo: i64, hi: i64,
          record: const u8[:], adding: bool) -> bool {
    var previous = if lo == 0 { 0 } else { list[lo-1].maximum };
    var found = false;
    for j in lo..hi {
        let data = fetch(w,list[j].number);
        let count = node_count(data,true);
        if count < 1 || data[0] != 13 { return false; }
        for i in count {
            let off = cell_offset(data,true,i);
            if off < 0 { return false; }
            var pos = off;
            let size,ok = sqlite::read_varint(data,pos);
            let id,valid = sqlite::read_varint(data,pos);
            if !ok || !valid || size <= 0 || size > sqlite::MAX_MUTABLE_RECORD
                || id <= previous || id > list[j].maximum { return false; }
            previous = id;
            let local = sqlite::local_size(4096,size);
            let end = pos+local+(if local == size { 0 } else { 4 });
            if end > 4096 { return false; }
            if id == loc.id {
                if adding || local != size || j != loc.child || i != loc.slot { return false; }
                found = true;
                if record.len != 0 { add_cell(c,id,record); }
            } else {
                if end-off > 4*4096-c.bytes.len { return false; }
                c.bytes.append(data[off..end]);
                c.ends.push(c.bytes.len);
                c.ids.push(id);
            }
        }
        previous = list[j].maximum;
    }
    if adding {
        if hi != list.len || loc.child != hi-1 || c.ids.len == 0 || loc.id != c.ids[c.ids.len-1]+1 { return false; }
        add_cell(c,loc.id,record);
        return true;
    }
    return found;
}

// Use existing leaves first. A split appends one dense page under the
// same parent. Reject an overfull parent before emitting any frames.
fn balance(w: Window&, tx: sqlite::ChangeSet&, loc: Location, record: const u8[:], adding: bool) -> bool {
    var list: sqlite::Child[>..] = [];
    if record.len > 4061 || !siblings(w,loc,list) { return false; }
    let lo = max(0,min(loc.child-1,list.len-3));
    let hi = min(list.len,lo+3);
    var c = Cells {};
    if !gather(w,loc,c,list[..],lo,hi,record,adding) || c.ids.len < hi-lo { return false; }
    var data: u8[4096] = [0;4096];
    var start = 0;
    var index = 0;
    let outer = list[hi-1].maximum;
    for j in lo..(hi+1) {
        if j == hi {
            if w.pages+tx.added >= WINDOW_LIMIT { return false; }
            tx.added += 1;
            list.push(sqlite::Child { w.pages+tx.added,outer });
            var i = list.len-1;
            while i > hi { list[i] = list[i-1]; i -= 1; }
            list[hi].number = w.pages+tx.added;
        }
        sqlite::clear_leaf(data[..],13);
        let first = index;
        let stop = c.ids.len-max(0,hi-j-1);
        while index < stop {
            let end = c.ends[index];
            if sqlite::insert_encoded(data[..],0,index-first,c.bytes[start..end],"").len != 0 { break; }
            start = end;
            index += 1;
        }
        if index == first || !stage_page(w,tx,list[j].number,data[..]) { return false; }
        if index == c.ids.len {
            list[j].maximum = outer;
            if !sqlite::table_interior(data[..],list[..]) { return false; }
            return stage_page(w,tx,loc.parent,data[..]);
        }
        list[j].maximum = c.ids[index-1];
    }
    return false;
}

// A changed key must fit a nonempty leaf. Promoted keys can still be
// refreshed, since their index entries are unchanged.
fn edit_index(w: Window&, tx: sqlite::ChangeSet&, loc: Location, key: sqlite::IndexKey, adding: bool) -> bool {
    let src = fetch(w,loc.index);
    let count = node_count(src,true);
    if count < 0 || src[0] != 10 || (!adding && count <= 1) { return false; }
    var dst: u8[4096] = [0;4096];
    sqlite::clear_leaf(dst[..],10);
    for i in (count+1) {
        if i == loc.key_slot {
            if !adding { continue; }
            var record: u8[>..] = [];
            var item = key;
            item.rowid = loc.id;
            sqlite::index_record(record,item);
            if sqlite::insert_leaf(dst[..],0,0,record[..]).len != 0 { return false; }
        }
        if i == count { break; }
        var pos = cell_offset(src,true,i);
        if pos < 0 { return false; }
        let size,ok = sqlite::read_varint(src,pos);
        if !ok || size < 1 || size > min(1002,4096-pos)
            || sqlite::insert_leaf(dst[..],0,0,src[pos..pos+size]).len != 0 { return false; }
    }
    return stage_page(w,tx,loc.index,dst[..]);
}

fn mutate_window(w: Window&, tx: sqlite::ChangeSet&, key: sqlite::IndexKey, record: const u8[:],
                 expiry: bool, cutoff: i64) -> i64 {
    var loc = Location {};
    var row = sqlite::Row {};
    let hit = locate(w,key,loc,row);
    if hit < 0 { return -1; }
    if record.len == 0 {
        if hit == 0 || (expiry && (row.values[6].kind != sqlite::Kind.Integer
            || row.values[6].integer > cutoff)) { return 0; }
    } else if hit == 0 && !table_seek(w,loc,true) { return -1; }
    if !balance(w,tx,loc,record,hit == 0) { return -1; }
    if (hit == 0 || record.len == 0) && !edit_index(w,tx,loc,key,hit == 0) { return -1; }
    return 1;
}

fn publish_window<S>(w: Window&, tx: sqlite::ChangeSet&, r: WalReader&, dir: const linux::Directory&,
                     observer: S&) -> sqlite::Outcome {
    let db,err = sqlite::parse_geometry(fetch(w,1),w.pages*4096,true);
    if err.len != 0 { return sqlite::Outcome.Rejected; }
    tx.db = db;
    sqlite::bump_generation(tx);
    tx.ready = true;
    let pages = sqlite::prepared_pages(tx,true);
    if pages == 0 || w.mx+tx.numbers.len > sqlite::LIVE_FRAMES { return sqlite::Outcome.Rejected; }
    if !confirm_slot(r) || w.mx != binary::u32le(r.header[..],16) { return sqlite::Outcome.Busy; }
    if w.mx == 0 {
        if r.slot != 0 || !empty_extent(r) || !separate_files(r.db,r.shm) { return sqlite::Outcome.RecoveryRequired; }
        var salts: u8[8] = [0;8];
        if !random_bytes(salts[..]) || salts[..] == r.header[32..40] { return sqlite::Outcome.Failed; }
        sqlite::generation_header(w.head[..],salts[..]);
        w.a = binary::u32be(w.head[..],24);
        w.b = binary::u32be(w.head[..],28);
    } else {
        let prior = linux::load_acquire(r.region,96);
        if prior < 0 || prior >= w.mx || linux::load_acquire(r.region,128) < prior
            || !exact_length(r,w.mx) { return sqlite::Outcome.RecoveryRequired; }
    }
    var sum = sqlite::WalSum { a: w.a as u32, b: w.b as u32, big: (w.head[3]&1) != 0 };
    var frames: u8[>..] = [];
    sqlite::encode_suffix(tx,pages,w.head[16..24],sum,frames);
    if w.mx == 0 { return publish_generation(r,dir,w.head[..],frames[..],observer); }
    return publish_suffix(r,w.mx,frames[..],w.region,observer);
}
