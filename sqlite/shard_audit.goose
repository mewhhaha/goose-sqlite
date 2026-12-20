// Read admission for complete shards with independently split rowid and
// primary-key trees. Source pages are borrowed until the next fetch.
namespace sqlite;
import sqlite.leaf;
import std;
import binary;

struct ImageSource { db: Database }
fn fetch(s: ImageSource&, n: i64) -> const u8[:] { return page(s.db,n); }

root struct Audit {
    seen: u8[>..] = [],
    // At most one fence per physical table leaf. Never retain row payloads.
    leaves: Child[>..] = [],
    count: i64 = 0,
    prior: i64 = 0,
}

fn own(a: Audit&, n: i64) -> bool {
    if n <= 12 || n > a.seen.len || a.seen[n-1] != 0 { return false; }
    a.seen[n-1] = 1;
    return true;
}

fn audit_free<S>(s: S&, a: Audit&) -> bool {
    let h = s.fetch(1);
    if h.len != PAGE_SIZE { return false; }
    var next: i64 = binary::u32be(h,32);
    var left: i64 = binary::u32be(h,36);
    if left > a.seen.len-12 { return false; }
    while next > 0 {
        if !own(a,next) { return false; }
        let trunk = s.fetch(next);
        if trunk.len != PAGE_SIZE { return false; }
        let n: i64 = binary::u32be(trunk,4);
        if n > 1022 || n >= left { return false; }
        for i in n { if !own(a,binary::u32be(trunk,8+4*i)) { return false; } }
        next = binary::u32be(trunk,0);
        left -= n+1;
    }
    return left == 0;
}

fn claim_bytes(bits: u8[:], start: i64, end: i64) -> bool {
    if start < 0 || end <= start || end > PAGE_SIZE { return false; }
    for i in start..end {
        if bits[i] != 0 { return false; }
        bits[i] = 1;
    }
    return true;
}

// Check cell boundaries and free blocks before following any child.
// Use the same local payload rule as the pager and reject index overflow.
fn audit_node(data: const u8[:], table: bool, root_node: bool) -> bool {
    if data.len != PAGE_SIZE { return false; }
    let leaf = data[0] == (if table { 13 } else { 10 });
    if !leaf && data[0] != (if table { 5 } else { 2 }) { return false; }
    let ptr = if leaf { 8 } else { 12 };
    let count: i64 = binary::u16be(data,3);
    let first: i64 = binary::u16be(data,5);
    if first < ptr+2*count || first > PAGE_SIZE || (count == 0 && (!leaf || !root_node)) { return false; }
    var used: u8[PAGE_SIZE] = [0;PAGE_SIZE];
    var free: i64 = binary::u16be(data,1);
    while free > 0 {
        if free < first || free > PAGE_SIZE-4 { return false; }
        let size: i64 = binary::u16be(data,free+2);
        let next: i64 = binary::u16be(data,free);
        if size < 4 || (next > 0 && next < free+size) || !claim_bytes(used[..],free,free+size) { return false; }
        free = next;
    }
    for j in count {
        let off: i64 = binary::u16be(data,ptr+2*j);
        var pos = off+(if leaf { 0 } else { 4 });
        if off < first || pos >= PAGE_SIZE { return false; }
        let word,valid = read_varint(data,pos);
        if !valid || word <= 0 { return false; }
        if table && leaf {
            let id,ok = read_varint(data,pos);
            if !ok || id <= 0 || word > MAX_MUTABLE_RECORD { return false; }
            let local = local_size(PAGE_SIZE,word);
            pos += local+(if local < word { 4 } else { 0 });
        } else if !table {
            if word > 1002 { return false; }
            pos += word;
        }
        if !claim_bytes(used[..],off,pos) { return false; }
    }
    var fragments = 0;
    var gap = 0;
    for i in first..PAGE_SIZE {
        if used[i] == 0 {
            fragments += 1;
            gap += 1;
            if gap >= 4 { return false; }
        } else { gap = 0; }
    }
    return fragments <= 60 && fragments == data[7];
}

fn audit_row<S>(s: S&, a: Audit&, n: i64, slot: i64, row: Row&, visiting: bool) -> bool {
    let data = s.fetch(n);
    if data.len != PAGE_SIZE { return false; }
    var pos: i64 = binary::u16be(data,8+2*slot);
    let size,ok = read_varint(data,pos);
    let id,valid = read_varint(data,pos);
    if !ok || !valid || id <= 0 || size <= 0 || size > MAX_MUTABLE_RECORD { return false; }
    let local = local_size(PAGE_SIZE,size);
    if local+(if local < size { 4 } else { 0 }) > PAGE_SIZE-pos { return false; }
    row.rowid = id;
    row.payload.clear();
    row.payload.append(data[pos..pos+local]);
    var link: i64 = if local < size { binary::u32be(data,pos+local) } else { 0 };
    while row.payload.len < size {
        if link <= 12 || link > a.seen.len || (visiting && !own(a,link)) { return false; }
        let part = s.fetch(link);
        if part.len != PAGE_SIZE { return false; }
        let take = min(PAGE_SIZE-4,size-row.payload.len);
        row.payload.append(part[4..4+take]);
        link = binary::u32be(part,0);
    }
    return link == 0 && decode(row).len == 0;
}

fn audit_lookup_match<S>(s: S&, a: Audit&, id: i64, arity: i64, idx_payload: const u8[:], idx_vals: const Value[:],
                         tbl_page: u8[:], tbl_num: i64&, tbl_leaf_idx: i64&, row: Row&) -> bool {
    var lo = -1;
    if tbl_leaf_idx >= 0 && tbl_leaf_idx < a.leaves.len {
        if id <= a.leaves[tbl_leaf_idx].maximum && (tbl_leaf_idx == 0 || id > a.leaves[tbl_leaf_idx - 1].maximum) {
            lo = tbl_leaf_idx;
        } else if tbl_leaf_idx + 1 < a.leaves.len
            && id > a.leaves[tbl_leaf_idx].maximum && id <= a.leaves[tbl_leaf_idx + 1].maximum {
            lo = tbl_leaf_idx + 1;
        }
    }
    if lo < 0 {
        lo = 0;
        var hi = a.leaves.len;
        while lo < hi {
            let mid = (lo+hi)/2;
            if a.leaves[mid].maximum < id { lo = mid+1; } else { hi = mid; }
        }
        if lo == a.leaves.len { return false; }
    }
    let n = a.leaves[lo].number;
    if tbl_num != n {
        let fetched = s.fetch(n);
        if fetched.len != PAGE_SIZE { return false; }
        tbl_page[..].move_from(fetched);
        tbl_num = n;
    }
    tbl_leaf_idx = lo;
    let data = tbl_page;
    var blo = 0;
    var bhi: i64 = binary::u16be(data,3);
    while blo < bhi {
        let mid = (blo+bhi)/2;
        var pos: i64 = binary::u16be(data,8+2*mid);
        let size,ok = read_varint(data,pos);
        let key,valid = read_varint(data,pos);
        if !ok || !valid { return false; }
        if key == id {
            if size <= 0 || size > MAX_MUTABLE_RECORD { return false; }
            let local = local_size(PAGE_SIZE,size);
            if local == size && size <= PAGE_SIZE-pos {
                var vals: Value[12] = [Value {}; 12];
                let cnt = decode_fixed(data[pos..pos+size],vals[..]);
                if cnt < arity { return false; }
                for i in arity {
                    if idx_vals[i].kind != Kind.Text || vals[i].kind != Kind.Text
                        || idx_payload[idx_vals[i].start..idx_vals[i].end] != data[pos+vals[i].start..pos+vals[i].end] { return false; }
                }
                return true;
            }
            if !audit_row(s,a,n,mid,row,false) || row.rowid != id || row.values.len < arity { return false; }
            for i in arity {
                if idx_vals[i].kind != Kind.Text || row.values[i].kind != Kind.Text
                    || idx_payload[idx_vals[i].start..idx_vals[i].end] != bytes(row,row.values[i]) { return false; }
            }
            return true;
        }
        if key < id { blo = mid+1; } else { bhi = mid; }
    }
    return false;
}

// Traverse table leaves and inclusive separators, then the actual index
// records including promoted dividers. Strict BINARY order and equal counts
// plus an exact rowid/key match prove a one-to-one correspondence.
fn audit_walk<S>(s: S&, a: Audit&, root_page: i64, table: bool) -> bool {
    var pages: i64[32] = [0;32];
    var slots: i64[32] = [0;32];
    pages[0] = if table { root_page } else { root_page+1 };
    var depth = 0;
    var level = -1;
    var row = Row {};
    var idx_page: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    var tbl_page: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    var tbl_num: i64 = 0;
    var tbl_leaf_idx: i64 = -1;
    var idx0: u8[1024] = [0; 1024];
    var idx1: u8[1024] = [0; 1024];
    var vals0: Value[6] = [Value {}; 6];
    var vals1: Value[6] = [Value {}; 6];
    var len0: i64 = 0;
    var len1: i64 = 0;
    var cnt0: i64 = 0;
    var cnt1: i64 = 0;
    var use_one = false;
    var has_last = false;
    let arity = key_arity(root_page);
    while depth >= 0 {
        let n = pages[depth];
        let data = s.fetch(n);
        let step = slots[depth];
        if data.len != PAGE_SIZE || (step == 0 && !audit_node(data,table,depth == 0)) { return false; }
        let leaf = data[0] == 13 || data[0] == 10;
        let count: i64 = binary::u16be(data,3);
        if leaf {
            if level < 0 { level = depth; }
            if depth != level { return false; }
            if table {
                var page = data;
                var tvals: Value[12] = [Value {}; 12];
                for s_idx in count {
                    var pos: i64 = binary::u16be(page,8+2*s_idx);
                    let size,ok = read_varint(page,pos);
                    let id,valid = read_varint(page,pos);
                    if !ok || !valid || id <= a.prior || size <= 0 || size > MAX_MUTABLE_RECORD { return false; }
                    let local = local_size(PAGE_SIZE,size);
                    if local == size && size <= PAGE_SIZE-pos {
                        let tcnt = decode_fixed(page[pos..pos+size],tvals[..]);
                        if tcnt < 0 || !valid_record(root_page,tvals[..tcnt],9223372036854775807,false) { return false; }
                    } else {
                        if !audit_row(s,a,n,s_idx,row,true) || row.rowid != id
                            || !valid_record(root_page,row.values[..],9223372036854775807,false) { return false; }
                        if s_idx + 1 < count {
                            page = s.fetch(n);
                            if page.len != PAGE_SIZE { return false; }
                        }
                    }
                    a.prior = id;
                    a.count += 1;
                }
                a.leaves.push(Child { n,a.prior });
                depth -= 1;
                continue;
            }
            idx_page[..].move_from(data);
            for s_idx in count {
                var pos: i64 = binary::u16be(idx_page[..],8+2*s_idx);
                let size,ok = read_varint(idx_page[..],pos);
                if !ok || size <= 0 || size > 1002 || size > PAGE_SIZE-pos || a.count <= 0 { return false; }
                if !use_one {
                    idx0[..size].move_from(idx_page[pos..pos+size]);
                    len0 = size;
                    cnt0 = decode_fixed(idx0[..size],vals0[..]);
                    if cnt0 != arity+1 || vals0[arity].kind != Kind.Integer { return false; }
                    let id = vals0[arity].integer;
                    if id <= 0 || !audit_lookup_match(s,a,id,arity,idx0[..len0],vals0[..cnt0],tbl_page[..],tbl_num,tbl_leaf_idx,row) { return false; }
                    if has_last && !index_less(pk(idx1[..len1],vals1[..cnt1],root_page,0,0),
                        pk(idx0[..len0],vals0[..cnt0],root_page,0,0)) { return false; }
                    has_last = true;
                    use_one = true;
                } else {
                    idx1[..size].move_from(idx_page[pos..pos+size]);
                    len1 = size;
                    cnt1 = decode_fixed(idx1[..size],vals1[..]);
                    if cnt1 != arity+1 || vals1[arity].kind != Kind.Integer { return false; }
                    let id = vals1[arity].integer;
                    if id <= 0 || !audit_lookup_match(s,a,id,arity,idx1[..len1],vals1[..cnt1],tbl_page[..],tbl_num,tbl_leaf_idx,row) { return false; }
                    if !index_less(pk(idx0[..len0],vals0[..cnt0],root_page,0,0),
                        pk(idx1[..len1],vals1[..cnt1],root_page,0,0)) { return false; }
                    use_one = false;
                }
                a.count -= 1;
            }
            depth -= 1;
            continue;
        }
        let slot = step/2;
        if step > 2*count {
            depth -= 1;
            continue;
        }
        slots[depth] += 1;
        let off: i64 = if slot == count { 8 } else { binary::u16be(data,12+2*slot) };
        if step%2 == 0 {
            let child: i64 = binary::u32be(data,off);
            if depth+1 >= pages.len || !own(a,child) { return false; }
            depth += 1;
            pages[depth] = child;
            slots[depth] = 0;
        } else if table {
            var pos = off+4;
            let bound,ok = read_varint(data,pos);
            if !ok || bound < a.prior { return false; }
            a.prior = bound;
        } else {
            var pos = off+4;
            let size,ok = read_varint(data,pos);
            if !ok || size <= 0 || size > 1002 || size > PAGE_SIZE-pos || a.count <= 0 { return false; }
            if !use_one {
                idx0[..size].move_from(data[pos..pos+size]);
                len0 = size;
                cnt0 = decode_fixed(idx0[..size],vals0[..]);
                if cnt0 != arity+1 || vals0[arity].kind != Kind.Integer { return false; }
                let id = vals0[arity].integer;
                if id <= 0 || !audit_lookup_match(s,a,id,arity,idx0[..len0],vals0[..cnt0],tbl_page[..],tbl_num,tbl_leaf_idx,row) { return false; }
                if has_last && !index_less(pk(idx1[..len1],vals1[..cnt1],root_page,0,0),
                    pk(idx0[..len0],vals0[..cnt0],root_page,0,0)) { return false; }
                has_last = true;
                use_one = true;
            } else {
                idx1[..size].move_from(data[pos..pos+size]);
                len1 = size;
                cnt1 = decode_fixed(idx1[..size],vals1[..]);
                if cnt1 != arity+1 || vals1[arity].kind != Kind.Integer { return false; }
                let id = vals1[arity].integer;
                if id <= 0 || !audit_lookup_match(s,a,id,arity,idx1[..len1],vals1[..cnt1],tbl_page[..],tbl_num,tbl_leaf_idx,row) { return false; }
                if !index_less(pk(idx0[..len0],vals0[..cnt0],root_page,0,0),
                    pk(idx1[..len1],vals1[..cnt1],root_page,0,0)) { return false; }
                use_one = false;
            }
            a.count -= 1;
        }
    }
    return table || a.count == 0;
}

fn audit_shard<S>(s: S&, pages: i64) -> bool {
    // Full ownership proof also retains a directory of leaf boundaries.
    // Keep that exceptional operation below the pending byte.
    if pages < 12 || pages >= LOCK_PAGE { return false; }
    var a = Audit {};
    a.seen.resize(pages,0);
    if !audit_free(s,a) { return false; }
    let floor = s.fetch(2);
    if !audit_node(floor,true,true) || floor[0] != 13 || binary::u16be(floor,3) != 1 || !local_cells(floor) { return false; }
    for root_page in [3,5,7,9,11] {
        a.leaves.clear();
        a.prior = 0;
        if !audit_walk(s,a,root_page,true) || !audit_walk(s,a,root_page,false) { return false; }
    }
    for i in 12..pages { if a.seen[i] == 0 { return false; } }
    return true;
}
