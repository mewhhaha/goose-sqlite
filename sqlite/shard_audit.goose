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

// Check cell boundaries and free blocks before following any child.
// Use the same local payload rule as the pager and reject index overflow.
// Packed (start<<16)|end interval sort verifies exact non-overlap, gap<4,
// and total fragment byte count identically to a 4096-byte bitmap.
fn audit_node(data: const u8[:], table: bool, root_node: bool, spans: u32[:]) -> bool {
    if data.len != PAGE_SIZE { return false; }
    let leaf = data[0] == (if table { 13 } else { 10 });
    if !leaf && data[0] != (if table { 5 } else { 2 }) { return false; }
    let ptr = if leaf { 8 } else { 12 };
    let count: i64 = binary::u16be(data,3);
    let first: i64 = binary::u16be(data,5);
    if first < ptr+2*count || first > PAGE_SIZE || (count == 0 && (!leaf || !root_node)) { return false; }
    var nspans: i64 = 0;
    var sorted = true;
    var last_span: u32 = 0;
    // Walk cells in reverse slot order so descending-offset SQLite cells
    // arrive already sorted ascending (O(N) zero-swap fast path).
    var j = count - 1;
    while j >= 0 {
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
        if pos <= off || pos > PAGE_SIZE || nspans >= 1024 { return false; }
        let sp = ((off as! u32) << 16) | (pos as! u32);
        if nspans > 0 && sp < last_span { sorted = false; }
        last_span = sp;
        spans[nspans] = sp;
        nspans += 1;
        j -= 1;
    }
    var free: i64 = binary::u16be(data,1);
    while free > 0 {
        if free < first || free > PAGE_SIZE-4 { return false; }
        let size: i64 = binary::u16be(data,free+2);
        let next: i64 = binary::u16be(data,free);
        let fend = free+size;
        if size < 4 || fend > PAGE_SIZE || (next > 0 && next < fend) || nspans >= 1024 { return false; }
        let sp = ((free as! u32) << 16) | (fend as! u32);
        if nspans > 0 && sp < last_span { sorted = false; }
        last_span = sp;
        spans[nspans] = sp;
        nspans += 1;
        free = next;
    }
    if !sorted {
        for i in 1..nspans {
            let key = spans[i];
            var k = i - 1;
            while k >= 0 && spans[k] > key {
                spans[k + 1] = spans[k];
                k -= 1;
            }
            spans[k + 1] = key;
        }
    }
    var prev = first;
    var fragments = 0;
    for i in nspans {
        let s = (spans[i] >> 16) as i64;
        let e = (spans[i] & 0xffff) as i64;
        if s < prev { return false; }
        let gap = s - prev;
        if gap >= 4 { return false; }
        fragments += gap;
        prev = e;
    }
    let tail_gap = PAGE_SIZE - prev;
    if tail_gap >= 4 { return false; }
    fragments += tail_gap;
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

inline fn audit_ascii(s: const u8[:]) -> bool {
    var i: i64 = 0;
    let n = s.len;
    while i + 8 <= n {
        if (binary::u64le(s, i) & 0x8080808080808080) != 0 { return false; }
        i += 8;
    }
    while i < n {
        if s[i] >= 128 { return false; }
        i += 1;
    }
    return true;
}

inline fn match_local_prefix(rec: const u8[:], arity: i64, idx_payload: const u8[:], idx_vals: const Value[:]) -> bool {
    var hpos = 0;
    let header, ok = read_varint(rec, hpos);
    if !ok || header < hpos || header > rec.len { return false; }
    var body = header;
    for i in arity {
        if hpos >= header || idx_vals[i].kind != Kind.Text { return false; }
        var code: i64 = rec[hpos];
        if code < 128 { hpos += 1; }
        else {
            let wide, complete = read_varint(rec[..header], hpos);
            if !complete || wide < 0 { return false; }
            code = wide;
        }
        if code < 13 || (code & 1) == 0 { return false; }
        let flen = (code - 13) >> 1;
        if flen > rec.len - body { return false; }
        if idx_payload[idx_vals[i].start..idx_vals[i].end] != rec[body..body + flen] { return false; }
        body += flen;
    }
    return true;
}

fn audit_lookup_match<S>(s: S&, a: Audit&, id: i64, arity: i64, idx_payload: const u8[:], idx_vals: const Value[:],
                         tbl_page: u8[:], tbl_num: i64&, tbl_leaf_idx: i64&, tbl_slot: i64&, row: Row&) -> bool {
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
        tbl_slot = -1;
    }
    tbl_leaf_idx = lo;
    let data = tbl_page;
    var blo = 0;
    var bhi: i64 = binary::u16be(data,3);
    // O(1) sequential probe for index-ordered keys that track rowid order.
    var found_mid: i64 = -1;
    var found_pos: i64 = 0;
    var found_size: i64 = 0;
    let guess = tbl_slot + 1;
    if guess >= 0 && guess < bhi {
        var gpos: i64 = binary::u16be(data,8+2*guess);
        let gsize,gok = read_varint(data,gpos);
        let gkey,gvalid = read_varint(data,gpos);
        if !gok || !gvalid { return false; }
        if gkey == id {
            found_mid = guess;
            found_pos = gpos;
            found_size = gsize;
        } else if gkey < id {
            blo = guess + 1;
        } else {
            bhi = guess;
        }
    }
    while found_mid < 0 && blo < bhi {
        let mid = (blo+bhi)/2;
        var pos: i64 = binary::u16be(data,8+2*mid);
        let size,ok = read_varint(data,pos);
        let key,valid = read_varint(data,pos);
        if !ok || !valid { return false; }
        if key == id {
            found_mid = mid;
            found_pos = pos;
            found_size = size;
            break;
        }
        if key < id { blo = mid+1; } else { bhi = mid; }
    }
    if found_mid < 0 { return false; }
    tbl_slot = found_mid;
    if found_size <= 0 || found_size > MAX_MUTABLE_RECORD { return false; }
    let local = local_size(PAGE_SIZE,found_size);
    if local == found_size && found_size <= PAGE_SIZE-found_pos {
        return match_local_prefix(data[found_pos..found_pos+found_size],arity,idx_payload,idx_vals);
    }
    if !audit_row(s,a,n,found_mid,row,false) || row.rowid != id || row.values.len < arity { return false; }
    for i in arity {
        if idx_vals[i].kind != Kind.Text || row.values[i].kind != Kind.Text
            || idx_payload[idx_vals[i].start..idx_vals[i].end] != bytes(row,row.values[i]) { return false; }
    }
    return true;
}

// Decode an index record's exact arity Text fields + positive Integer rowid.
// Exact byte equality against the Pass-1 UTF-8-validated table row in
// audit_lookup_match proves every Text column is valid UTF-8.
inline fn decode_index_key(rec: const u8[:], arity: i64, fields: Value[:]) -> i64 {
    var pos = 0;
    let header, ok = read_varint(rec, pos);
    if !ok || header < pos || header > rec.len { return -1; }
    var body = header;
    for i in arity {
        if pos >= header { return -1; }
        var code: i64 = rec[pos];
        if code < 128 { pos += 1; }
        else {
            let wide, complete = read_varint(rec[..header], pos);
            if !complete || wide < 0 { return -1; }
            code = wide;
        }
        if code < 13 || (code & 1) == 0 { return -1; }
        let flen = (code - 13) >> 1;
        if flen > rec.len - body { return -1; }
        fields[i] = Value { kind: Kind.Text, start: body, end: body + flen, .. };
        body += flen;
    }
    if pos >= header { return -1; }
    var rcode: i64 = rec[pos];
    if rcode < 128 { pos += 1; }
    else {
        let wide, complete = read_varint(rec[..header], pos);
        if !complete || wide < 0 { return -1; }
        rcode = wide;
    }
    if pos != header { return -1; }
    var id: i64 = 0;
    if rcode == 8 || rcode == 9 {
        id = rcode - 8;
    } else if rcode >= 1 && rcode <= 6 {
        let rlen = if rcode <= 4 { rcode } else if rcode == 5 { 6 } else { 8 };
        if rlen > rec.len - body { return -1; }
        id = signed_integer(rec[body..body + rlen]);
        body += rlen;
    } else {
        return -1;
    }
    if body != rec.len || id <= 0 { return -1; }
    fields[arity] = Value { kind: Kind.Integer, integer: id, .. };
    return id;
}

inline fn audit_key_less(a: const u8[:], av: const Value[:], b: const u8[:], bv: const Value[:], arity: i64) -> bool {
    for i in arity {
        let la = a[av[i].start..av[i].end];
        let lb = b[bv[i].start..bv[i].end];
        let n = min(la.len, lb.len);
        for k in n {
            if la[k] != lb[k] { return la[k] < lb[k]; }
        }
        if la.len != lb.len { return la.len < lb.len; }
    }
    return false;
}

// Traverse table leaves and inclusive separators, then the actual index
// records including promoted dividers. Strict BINARY order and equal counts
// plus an exact rowid/key match prove a one-to-one correspondence.
fn audit_walk<S>(s: S&, a: Audit&, root_page: i64, table: bool, spans: u32[:],
                 idx_page: u8[:], tbl_page: u8[:], prev_idx: u8[:]) -> bool {
    var pages: i64[32] = [0;32];
    var slots: i64[32] = [0;32];
    pages[0] = if table { root_page } else { root_page+1 };
    var depth = 0;
    var level = -1;
    var row = Row {};
    var tbl_num: i64 = 0;
    var tbl_leaf_idx: i64 = -1;
    var tbl_slot: i64 = -1;
    var prev_len: i64 = 0;
    var prev_iv: Value[6] = [Value {}; 6];
    var cur_iv: Value[6] = [Value {}; 6];
    var has_last = false;
    let arity = key_arity(root_page);
    var tvals: Value[12] = [Value {}; 12];
    // Serial-header layout memoization for local worker_kv / memory_state rows.
    // Every text field UTF-8, deleted flag (0..1), and nonnegative version is
    // still verified from THIS row's bytes.
    var prev_hdr: u8[32] = [0; 32];
    var prev_hdr_len: i64 = 0;
    var prev_size: i64 = 0;
    var prev_vals: Value[12] = [Value {}; 12];
    while depth >= 0 {
        let n = pages[depth];
        let data = s.fetch(n);
        let step = slots[depth];
        if data.len != PAGE_SIZE || (step == 0 && !audit_node(data,table,depth == 0,spans)) { return false; }
        let leaf = data[0] == 13 || data[0] == 10;
        let count: i64 = binary::u16be(data,3);
        if leaf {
            if level < 0 { level = depth; }
            if depth != level { return false; }
            if table {
                var page = data;
                for s_idx in count {
                    var pos: i64 = binary::u16be(page,8+2*s_idx);
                    let size,ok = read_varint(page,pos);
                    let id,valid = read_varint(page,pos);
                    if !ok || !valid || id <= a.prior || size <= 0 || size > MAX_MUTABLE_RECORD { return false; }
                    let local = local_size(PAGE_SIZE,size);
                    if local == size && size <= PAGE_SIZE-pos {
                        let rec = page[pos..pos+size];
                        if (root_page == 3 || root_page == 5) && size == prev_size && prev_hdr_len > 0
                            && rec[..prev_hdr_len] == prev_hdr[..prev_hdr_len] {
                            let key_slice = rec[prev_vals[0].start..prev_vals[arity-1].end];
                            if !audit_ascii(key_slice) {
                                for ki in arity {
                                    if !valid_utf8(rec[prev_vals[ki].start..prev_vals[ki].end]) { return false; }
                                }
                            }
                            let enc_slice = rec[prev_vals[arity+1].start..prev_vals[arity+1].end];
                            if !audit_ascii(enc_slice) && !valid_utf8(enc_slice) { return false; }
                            let dv = prev_vals[arity+2];
                            if dv.start != dv.end {
                                let del = signed_integer(rec[dv.start..dv.end]);
                                if del < 0 || del > 1 { return false; }
                            }
                            let vv = prev_vals[arity+3];
                            if vv.start != vv.end {
                                if signed_integer(rec[vv.start..vv.end]) < 0 { return false; }
                            }
                        } else {
                            let tcnt = decode_fixed(rec,tvals[..]);
                            if tcnt < 0 || !valid_record(root_page,tvals[..tcnt],9223372036854775807,false) { return false; }
                            if (root_page == 3 || root_page == 5) && tvals[0].start <= 32 {
                                prev_hdr_len = tvals[0].start;
                                prev_hdr[..prev_hdr_len].move_from(rec[..prev_hdr_len]);
                                prev_size = size;
                                for vi in tcnt { prev_vals[vi] = tvals[vi]; }
                            }
                        }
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
                let irec = idx_page[pos..pos+size];
                let id = decode_index_key(irec,arity,cur_iv[..]);
                if id <= 0 || !audit_lookup_match(s,a,id,arity,irec,cur_iv[..arity+1],tbl_page,tbl_num,tbl_leaf_idx,tbl_slot,row) { return false; }
                if has_last && !audit_key_less(prev_idx[..prev_len],prev_iv[..],irec,cur_iv[..],arity) { return false; }
                prev_idx[..size].move_from(irec);
                prev_len = size;
                for vi in arity+1 { prev_iv[vi] = cur_iv[vi]; }
                has_last = true;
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
            idx_page[..size].move_from(data[pos..pos+size]);
            let irec = idx_page[..size];
            let id = decode_index_key(irec,arity,cur_iv[..]);
            if id <= 0 || !audit_lookup_match(s,a,id,arity,irec,cur_iv[..arity+1],tbl_page,tbl_num,tbl_leaf_idx,tbl_slot,row) { return false; }
            if has_last && !audit_key_less(prev_idx[..prev_len],prev_iv[..],irec,cur_iv[..],arity) { return false; }
            prev_idx[..size].move_from(irec);
            prev_len = size;
            for vi in arity+1 { prev_iv[vi] = cur_iv[vi]; }
            has_last = true;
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
    var spans: u32[1024] = [0; 1024];
    var idx_page: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    var tbl_page: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    var prev_idx: u8[1024] = [0; 1024];
    if !audit_free(s,a) { return false; }
    let floor = s.fetch(2);
    if !audit_node(floor,true,true,spans[..]) || floor[0] != 13 || binary::u16be(floor,3) != 1 || !local_cells(floor) { return false; }
    for root_page in [3,5,7,9,11] {
        a.leaves.clear();
        a.prior = 0;
        if !audit_walk(s,a,root_page,true,spans[..],idx_page[..],tbl_page[..],prev_idx[..])
            || !audit_walk(s,a,root_page,false,spans[..],idx_page[..],tbl_page[..],prev_idx[..]) { return false; }
    }
    for i in 12..pages { if a.seen[i] == 0 { return false; } }
    return true;
}
