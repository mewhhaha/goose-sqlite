// Local rowid edits on a locked Window. Preserve encoded sibling payloads
// (including overflow pointers) and separator bounds outside this neighborhood.
namespace pager_linux;
import sqlite.window;
import sqlite.window_tree;
import sqlite.live_write;
import sqlite.kv;
import sqlite.cache;
import linux.shared;
import binary;
import std;

root struct Cells {
    bytes: u8[>..] = [],
    ends: i64[>..] = [],
    ids: i64[>..] = [],
}

// locate validated the old row and its complete chain. Release those
// pages into this private edit before allocating the replacement. Reserve
// in forward order so new pages reach the WAL in dense extent order.
fn cache_chain(w: Window&, old: i64, suffix: const u8[:]) -> i64 {
    var n = old;
    while n != 0 {
        let data = fetch(w,n);
        if data.len != 4096 { return -1; }
        let link = binary::u32be(data,0);
        if !retire_page(w,n) { return -1; }
        n = link;
    }
    if suffix.len == 0 { return 0; }
    var pages: i64[>..] = [];
    for i in sqlite::spill_pages(suffix.len) {
        let page = take_page(w);
        if page == 0 { return -1; }
        pages.push(page);
    }
    for page,i in pages {
        var data: u8[4096] = [0;4096];
        let link = if i+1 == pages.len { 0 } else { pages[i+1] };
        sqlite::fill_spill(data[..],link,suffix,i);
        if !stage_page(w,page,data[..]) { return -1; }
    }
    return pages[0];
}

fn add_cell(c: Cells&, id: i64, record: const u8[:], chain: i64) {
    sqlite::write_varint(c.bytes,record.len);
    sqlite::write_varint(c.bytes,id);
    c.bytes.append(record[..sqlite::local_size(4096,record.len)]);
    if chain != 0 {
        var link: u8[4] = [0;4];
        sqlite::put32(link[..],0,chain);
        c.bytes.append(link[..]);
    }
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
        if n <= sqlite::root_count(w.target) || n > w.pages+w.added || n == loc.parent { return false; }
        list.push(sqlite::Child { n,high });
    }
    return list[loc.child].number == loc.leaf;
}

fn gather(w: Window&, loc: Location, c: Cells&, list: const sqlite::Child[:], lo: i64, hi: i64,
          record: const u8[:], adding: bool, chain: i64) -> bool {
    var previous = if lo == 0 { 0 } else { list[lo-1].maximum };
    var found = false;
    for j in lo..hi {
        let data = fetch(w,list[j].number);
        let count = node_count(data,true);
        if count < 0 || (count == 0 && loc.rows.depth > 0) || data[0] != 13 { return false; }
        for i in count {
            let off = cell_offset(data,true,i);
            if off < 0 { return false; }
            var pos = off;
            let size,ok = sqlite::read_varint(data,pos);
            let id,valid = sqlite::read_varint(data,pos);
            if !ok || !valid || size <= 0 || size > record_limit(w)
                || id <= previous || id > list[j].maximum { return false; }
            previous = id;
            let local = sqlite::local_size(4096,size);
            let end = pos+local+(if local == size { 0 } else { 4 });
            if end > 4096 { return false; }
            if id == loc.id {
                if adding || (local != size && w.target != sqlite::Target.Cache) || j != loc.child || i != loc.slot { return false; }
                found = true;
                if record.len != 0 { add_cell(c,id,record,chain); }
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
        if hi != list.len || loc.child != hi-1 || loc.id != (if c.ids.len == 0 { 1 } else { c.ids[c.ids.len-1]+1 }) { return false; }
        add_cell(c,loc.id,record,chain);
        return true;
    }
    return found;
}

// Combine encoded rows under one parent. Preserve the old range bound
// at the right edge, even when stock left a gap after deleting a key.
fn balance(w: Window&, loc: Location, record: const u8[:], adding: bool, chain: i64) -> bool {
    var list: sqlite::Child[>..] = [];
    let root = loc.rows.depth == 0;
    if root { list.push(sqlite::Child { loc.leaf,9223372036854775807 }); }
    else if !siblings(w,loc,list) { return false; }
    let lo = max(0,min(loc.child-1,list.len-3));
    let hi = min(list.len,lo+3);
    var c = Cells {};
    if !gather(w,loc,c,list[..],lo,hi,record,adding,chain) { return false; }
    var data: u8[4096] = [0;4096];
    var start = 0;
    var index = 0;
    var children: sqlite::Child[>..] = [];
    let outer = list[hi-1].maximum;
    loop {
        sqlite::clear_leaf(data[..],13);
        let first = index;
        while index < c.ids.len {
            let end = c.ends[index];
            if sqlite::insert_encoded(data[..],0,index-first,c.bytes[start..end],"").len != 0 { break; }
            start = end;
            index += 1;
        }
        let done = index == c.ids.len;
        if done && first == 0 && lo == 0 && hi == list.len && loc.rows.depth <= 1 {
            if !root {
                for old in list { if !retire_page(w,old.number) { return false; } }
            }
            return stage_page(w,loc.table,data[..]);
        }
        if first == index || children.len >= 5 { return false; }
        let slot = lo+children.len;
        let number = if !root && slot < hi { list[slot].number } else { take_page(w) };
        if number == 0 || !stage_page(w,number,data[..]) { return false; }
        children.push(sqlite::Child { number,if done { outer } else { c.ids[index-1] } });
        if done { break; }
    }
    if !root && lo+children.len < hi {
        for i in (lo+children.len)..hi { if !retire_page(w,list[i].number) { return false; } }
    }
    // Repacking a stock branch can change cell offsets and unused
    // bytes even when every child and divider is identical. Preserve
    // the original (possibly already staged) parent in that case.
    if !root && children.len == hi-lo {
        var same = true;
        for child,i in children {
            let old = list[lo+i];
            if child.number != old.number || child.maximum != old.maximum { same = false; break; }
        }
        if same { return true; }
    }
    var node = Node { kind: 5, .. };
    var prior = 0;
    let total = list.len-(hi-lo)+children.len;
    for i in total {
        let part = if i < lo { list[i] } else if i < lo+children.len { children[i-lo] }
            else { list[i-children.len+hi-lo] };
        node.links.push(part.number);
        if i+1 < total {
            if part.maximum <= prior { return false; }
            sqlite::write_varint(node.data,part.maximum);
            node.ends.push(node.data.len);
            prior = part.maximum;
        }
    }
    var none = Promotion {};
    return repair(w,loc.rows,max(0,loc.rows.depth-1),node,total < list.len,none);
}

fn edit_index(w: Window&, loc: Location&, key: sqlite::IndexKey, adding: bool) -> bool {
    var node = Node {};
    var replacement = Promotion {};
    var n = loc.index;
    if !adding {
        let data = fetch(w,n);
        if data.len != 4096 { return false; }
        if data[0] == 2 {
            replacement.depth = loc.keys.depth;
            let ptr = cell_offset(data,false,loc.key_slot);
            if ptr < 0 { return false; }
            n = binary::u32be(data,ptr);
            loop {
                if n <= sqlite::root_count(w.target) || loc.keys.depth+1 >= 32 { return false; }
                let child = fetch(w,n);
                if child.len != 4096 || (child[0] != 2 && child[0] != 10) { return false; }
                let count = node_count(child,child[0] == 10);
                if count < 1 { return false; }
                loc.keys.depth += 1;
                loc.keys.pages[loc.keys.depth] = n;
                loc.keys.slots[loc.keys.depth] = count;
                if child[0] == 10 { break; }
                n = binary::u32be(child,8);
            }
        }
    }
    if !load_node(w,n,10,node) { return false; }
    if adding {
        var record: u8[>..] = [];
        var item = key;
        item.rowid = loc.id;
        sqlite::index_record(record,item);
        if record.len > 1002 { return false; }
        var encoded: u8[>..] = [];
        sqlite::write_varint(encoded,record.len);
        encoded.append(record[..]);
        splice(node,loc.key_slot,false,encoded[..],0);
    } else {
        let at = if replacement.depth < 0 { loc.key_slot } else { node.ends.len-1 };
        if at < 0 || at >= node.ends.len { return false; }
        if replacement.depth >= 0 { replacement.key.append(cell(node,at)); }
        splice(node,at,true,"",0);
    }
    return repair(w,loc.keys,loc.keys.depth,node,!adding,replacement);
}

var edit_rec_buf: u8[4096] = [0;4096];

inline fn put_varint(buf: u8[:], pos: i64&, value: i64) {
    var v = value as! u64;
    if v < 128 {
        buf[pos] = v as! u8;
        pos += 1;
        return;
    }
    if v < 16384 {
        buf[pos] = ((v >> 7) | 128) as! u8;
        buf[pos + 1] = (v & 127) as! u8;
        pos += 2;
        return;
    }
    var tmp: u8[9] = [0; 9];
    var n = 0;
    if (v >> 56) != 0 {
        tmp[0] = (v & 255) as! u8;
        v >>= 8;
        n = 1;
        for _ in 8 {
            tmp[n] = ((v & 127) | 128) as! u8;
            v >>= 7;
            n += 1;
        }
    } else {
        tmp[0] = (v & 127) as! u8;
        v >>= 7;
        n = 1;
        while v != 0 {
            tmp[n] = ((v & 127) | 128) as! u8;
            v >>= 7;
            n += 1;
        }
    }
    var k = n - 1;
    while k >= 0 {
        buf[pos] = tmp[k];
        pos += 1;
        k -= 1;
    }
}

// Fast path for single-leaf non-overflow UPDATEs: overwrite exact-size
// cell in place or repack only this leaf when no sibling merge is needed.
// Returns 1 on success, 0 to fall back to balance(), -1 on error.
fn update_leaf_fast(w: Window&, loc: Location, record: const u8[:]) -> i64 {
    let data = fetch(w,loc.leaf);
    let count = node_count(data,true);
    if count < 1 || data[0] != 13 || loc.slot < 0 || loc.slot >= count { return -1; }
    let off = cell_offset(data,true,loc.slot);
    if off < 0 { return -1; }
    var pos = off;
    let old_size,ok = sqlite::read_varint(data,pos);
    let old_id,valid = sqlite::read_varint(data,pos);
    if !ok || !valid || old_id != loc.id || old_size <= 0 || old_size > record_limit(w) { return -1; }
    let old_local = sqlite::local_size(4096,old_size);
    if old_local != old_size { return 0; }
    let end = pos + old_local;
    if end > 4096 { return -1; }
    if record.len > 4061 { return 0; }
    var elen = 0;
    put_varint(edit_rec_buf[..], elen, record.len);
    put_varint(edit_rec_buf[..], elen, loc.id);
    edit_rec_buf[elen..elen + record.len].move_from(record);
    elen += record.len;
    let encoded = edit_rec_buf[..elen];
    if encoded.len == end - off {
        scratch_page[..].move_from(data);
        scratch_page[off..end].move_from(encoded);
        return if stage_page(w,loc.leaf,scratch_page[..]) { 1 } else { -1 };
    }
    // Only skip sibling rebalancing when not shrinking a non-root leaf below half full.
    let shrink = encoded.len < end - off;
    scratch_page[..].move_from(ZERO_BLOCK[..4096]);
    sqlite::clear_leaf(scratch_page[..],13);
    var prev = 0;
    var total_cell_bytes = 0;
    for i in count {
        if i == loc.slot {
            if loc.id <= prev { return -1; }
            prev = loc.id;
            total_cell_bytes += encoded.len;
            if sqlite::insert_encoded(scratch_page[..],0,i,encoded,"").len != 0 { return 0; }
        } else {
            let coff = cell_offset(data,true,i);
            if coff < 0 { return -1; }
            var cpos = coff;
            let csize,cok = sqlite::read_varint(data,cpos);
            let cid,cvalid = sqlite::read_varint(data,cpos);
            if !cok || !cvalid || csize <= 0 || csize > record_limit(w) || cid <= prev { return -1; }
            prev = cid;
            let clocal = sqlite::local_size(4096,csize);
            let cend = cpos + clocal + (if clocal == csize { 0 } else { 4 });
            if cend > 4096 { return -1; }
            total_cell_bytes += cend - coff;
            if sqlite::insert_encoded(scratch_page[..],0,i,data[coff..cend],"").len != 0 { return 0; }
        }
    }
    if shrink && loc.rows.depth > 0 && total_cell_bytes < 1500 { return 0; }
    return if stage_page(w,loc.leaf,scratch_page[..]) { 1 } else { -1 };
}

fn mutate_window(w: Window&, key: sqlite::IndexKey, record: const u8[:],
                 expiry: bool, cutoff: i64) -> i64 {
    w.operation += 1;
    var loc = Location {};
    // Zero-allocation fast path for local non-overflow worker_kv UPDATEs.
    if w.target == sqlite::Target.Shard && record.len > 0 && record.len <= 4061 && key.arity == 3 {
        let hit = index_seek(w,key,loc);
        if hit < 0 { return -1; }
        if hit == 1 {
            if !table_seek(w,loc,false) { return -1; }
            let data = fetch(w,loc.leaf);
            let count = node_count(data,true);
            if count < 1 || data[0] != 13 || loc.slot < 0 || loc.slot >= count { return -1; }
            let off = cell_offset(data,true,loc.slot);
            if off < 0 { return -1; }
            var pos = off;
            let old_size,ok = sqlite::read_varint(data,pos);
            let old_id,valid = sqlite::read_varint(data,pos);
            if !ok || !valid || old_id != loc.id || old_size <= 0 || old_size > record_limit(w) { return -1; }
            let old_local = sqlite::local_size(4096,old_size);
            if old_local == old_size && pos + old_local <= 4096 {
                let payload = data[pos..pos+old_size];
                var vals: sqlite::Value[7] = [sqlite::Value {}; 7];
                if sqlite::decode_fixed(payload,vals[..]) != 7
                    || !sqlite::valid_record(3,vals[..],9223372036854775807,false)
                    || vals[3].end - vals[3].start > sqlite::MAX_BLOB { return -1; }
                for i in 3 {
                    if payload[vals[i].start..vals[i].end] != key.parts[i] { return -1; }
                }
                let fast = update_leaf_fast(w,loc,record);
                if fast < 0 { return -1; }
                if fast == 1 { return 1; }
                return if balance(w,loc,record,false,0) { 1 } else { -1 };
            }
            // Existing row has overflow; validate via full window_row before updating.
            var orow = sqlite::Row {};
            if !window_row(w,loc.leaf,loc.slot,orow) || orow.rowid != loc.id
                || !sqlite::valid_record(3,orow.values[..],9223372036854775807,false)
                || sqlite::bytes(orow,orow.values[3]).len > sqlite::MAX_BLOB { return -1; }
            for i in 3 { if sqlite::bytes(orow,orow.values[i]) != key.parts[i] { return -1; } }
            return if balance(w,loc,record,false,0) { 1 } else { -1 };
        }
        // Key absent: insert path.
        if !table_seek(w,loc,true) { return -1; }
        if !balance(w,loc,record,true,0) { return -1; }
        if !edit_index(w,loc,key,true) { return -1; }
        return 1;
    }
    var row = sqlite::Row {};
    let hit = locate(w,key,loc,row);
    if hit < 0 { return -1; }
    if record.len == 0 {
        if hit == 0 || (expiry && (row.values[6].kind != sqlite::Kind.Integer
            || row.values[6].integer > cutoff)) { return 0; }
    } else if hit == 0 && !table_seek(w,loc,true) { return -1; }
    var chain = 0;
    if w.target == sqlite::Target.Cache {
        if record.len > sqlite::MAX_CACHE_RECORD { return -1; }
        let local = sqlite::local_size(4096,record.len);
        chain = cache_chain(w,row.overflow,record[local..]);
        if chain < 0 { return -1; }
    } else if record.len > 4061 { return -1; }
    if hit == 1 && record.len > 0 && chain == 0 && row.overflow == 0 {
        let fast = update_leaf_fast(w,loc,record);
        if fast < 0 { return -1; }
        if fast == 1 { return 1; }
    }
    if !balance(w,loc,record,hit == 0,chain) { return -1; }
    if (hit == 0 || record.len == 0) && !edit_index(w,loc,key,hit == 0) { return -1; }
    return 1;
}

fn publish_window<S>(w: Window&, r: WalReader&, dir: const linux::Directory&,
                     observer: S&) -> sqlite::Outcome {
    var reader = ByteChecksum {};
    return publish_window_reader(w,r,dir,observer,reader);
}

fn publish_window_reader<S,R>(w: Window&, r: WalReader&, dir: const linux::Directory&,
                              observer: S&, reader: R&,
                              known_wal_size: i64 = -1, known_shm_size: i64 = -1,
                              known_separate: bool = false) -> sqlite::Outcome {
    return publish_window_buf(w,r,dir,observer,reader,w.region,known_wal_size,known_shm_size,known_separate);
}

fn publish_window_buf<S,R>(w: Window&, r: WalReader&, dir: const linux::Directory&,
                           observer: S&, reader: R&, region_buf: u8[>..]&,
                           known_wal_size: i64 = -1, known_shm_size: i64 = -1,
                           known_separate: bool = false) -> sqlite::Outcome {
    if !seal_space(w) || w.numbers.len >= w.budget { return sqlite::Outcome.Rejected; }
    let db,err = sqlite::parse_geometry(fetch(w,1),w.pages*4096,true);
    if err.len != 0 { return sqlite::Outcome.Rejected; }
    // Append page one last. Nothing may grow or mutate the staged
    // payloads between extent validation and the single commit seal.
    append_slot(w,1,db.image);
    let header = staged_payload(w,w.numbers.len-1);
    sqlite::stamp_generation(header,w.pages+w.added);
    if w.ownership.len != 0 {
        sqlite::put32(header,32,w.free_head);
        sqlite::put32(header,36,w.free_left);
    }
    let pages = sqlite::prepared_extent(db,w.added,w.numbers[..],w.frames[..],24,w.target == sqlite::Target.Cache);
    if pages == 0 { return sqlite::Outcome.Rejected; }
    if !confirm_slot(r,true) || w.mx != binary::u32le(r.header[..],16) { return sqlite::Outcome.Busy; }
    var physical: i64 = -1;
    if w.mx == 0 {
        let empty = if known_wal_size >= 0 && known_shm_size >= 0 {
            known_shm_size >= SHM_SIZE && known_shm_size <= sqlite::LIVE_INDEX_LIMIT
                && known_shm_size%4096 == 0 && known_wal_size == 0
        } else { empty_extent(r) };
        if r.slot != 0 || !empty || (!known_separate && !separate_files(r.db,r.shm)) { return sqlite::Outcome.RecoveryRequired; }
        var salts: u8[8] = [0;8];
        if !random_bytes(salts[..]) || salts[..] == r.header[32..40] { return sqlite::Outcome.Failed; }
        sqlite::generation_header(w.head[..],salts[..]);
        w.a = binary::u32be(w.head[..],24);
        w.b = binary::u32be(w.head[..],28);
    } else {
        let prior = linux::load_acquire(r.region,96);
        let end = 32+w.mx*sqlite::FRAME_SIZE;
        if known_wal_size == end && known_shm_size >= sqlite::index_bytes(w.mx)
            && known_shm_size <= sqlite::LIVE_INDEX_LIMIT && known_shm_size%4096 == 0 {
            physical = known_wal_size;
        } else {
            physical = append_extent(r,w.mx);
        }
        if prior < 0 || prior > w.mx || linux::load_acquire(r.region,128) < prior
            || physical < 0 { return sqlite::Outcome.RecoveryRequired; }
    }
    var sum = sqlite::WalSum { a: w.a as u32, b: w.b as u32, big: (w.head[3]&1) != 0 };
    let count = w.numbers.len;
    for number, i in w.numbers {
        let frame = w.frames[i*sqlite::FRAME_SIZE..(i+1)*sqlite::FRAME_SIZE];
        sqlite::put32(frame,0,number);
        sqlite::put32(frame,4,if i+1 == count { pages } else { 0 });
        frame[8..16].move_from(w.head[16..24]);
        sqlite::accumulate(sum,frame[..8]);
        reader.checksum_page(sum,frame[24..]);
        sqlite::put32(frame,16,sum.a);
        sqlite::put32(frame,20,sum.b);
    }
    let old_mx = w.mx;
    let outcome = if old_mx == 0 { publish_generation_reader(r,dir,w.head[..],w.frames[..],observer,region_buf,reader) }
        else { publish_suffix_reader(r,old_mx,w.frames[..],region_buf,observer,reader,physical,known_shm_size) };
    if outcome == sqlite::Outcome.Committed {
        if r.slot >= 0 {
            // Reflect committed frames in w so caller can refresh connection WAL cache.
            w.mx = old_mx + count;
            w.pages = pages;
            w.a = sum.a;
            w.b = sum.b;
            for i in count { w.latest.push(w.numbers[i]*FRAME_UNIT+(old_mx+i+1)); }
            finish_map(w);
        } else {
            w.mx = 0;
            region_buf.clear();
            w.latest.clear();
        }
    }
    return outcome;
}
