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

inline fn audit_eq(a: const u8[:], b: const u8[:]) -> bool {
    let n = a.len;
    if n != b.len { return false; }
    var i: i64 = 0;
    while i + 8 <= n {
        if binary::u64le(a, i) != binary::u64le(b, i) { return false; }
        i += 8;
    }
    if i + 4 <= n {
        if binary::u32le(a, i) != binary::u32le(b, i) { return false; }
        i += 4;
    }
    while i < n {
        if a[i] != b[i] { return false; }
        i += 1;
    }
    return true;
}

// Check cell boundaries and free blocks before following any child.
// Use the same local payload rule as the pager and reject index overflow.
// Fast single-pass path handles freeblock-free contiguous SQLite pages with
// zero span writes; falls back to packed (start<<16)|end interval sort otherwise.
fn audit_node(data: const u8[:], table: bool, root_node: bool, spans: u32[:]) -> bool {
    if data.len != PAGE_SIZE { return false; }
    let leaf = data[0] == (if table { 13 } else { 10 });
    if !leaf && data[0] != (if table { 5 } else { 2 }) { return false; }
    let ptr = if leaf { 8 } else { 12 };
    let count: i64 = binary::u16be(data,3);
    let first: i64 = binary::u16be(data,5);
    if first < ptr+2*count || first > PAGE_SIZE || (count == 0 && (!leaf || !root_node)) { return false; }
    var free: i64 = binary::u16be(data,1);
    if free == 0 && leaf {
        var prev = first;
        var fragments = 0;
        var fast_ok = true;
        var j = count - 1;
        if table {
            while j >= 0 {
                let off: i64 = binary::u16be(data,8+2*j);
                var pos = off;
                if off < first || pos >= PAGE_SIZE { return false; }
                var word: i64 = data[pos];
                if word < 128 { pos += 1; }
                else if pos + 1 < PAGE_SIZE && data[pos + 1] < 128 {
                    word = ((word & 127) << 7) | (data[pos + 1] as i64);
                    pos += 2;
                } else {
                    let w,valid = read_varint(data,pos);
                    if !valid { return false; }
                    word = w;
                }
                if word <= 0 || word > MAX_MUTABLE_RECORD || pos >= PAGE_SIZE { return false; }
                var id: i64 = data[pos];
                if id < 128 { pos += 1; }
                else if pos + 1 < PAGE_SIZE && data[pos + 1] < 128 {
                    id = ((id & 127) << 7) | (data[pos + 1] as i64);
                    pos += 2;
                } else {
                    let v,ok = read_varint(data,pos);
                    if !ok { return false; }
                    id = v;
                }
                if id <= 0 { return false; }
                if word <= PAGE_SIZE - 35 {
                    pos += word;
                } else {
                    let local = local_size(PAGE_SIZE,word);
                    pos += local+(if local < word { 4 } else { 0 });
                }
                if pos <= off || pos > PAGE_SIZE { return false; }
                let gap = off - prev;
                if gap < 0 || gap >= 4 {
                    fast_ok = false;
                    break;
                }
                fragments += gap;
                prev = pos;
                j -= 1;
            }
        } else {
            while j >= 0 {
                let off: i64 = binary::u16be(data,8+2*j);
                var pos = off;
                if off < first || pos >= PAGE_SIZE { return false; }
                var word: i64 = data[pos];
                if word < 128 { pos += 1; }
                else if pos + 1 < PAGE_SIZE && data[pos + 1] < 128 {
                    word = ((word & 127) << 7) | (data[pos + 1] as i64);
                    pos += 2;
                } else {
                    let w,valid = read_varint(data,pos);
                    if !valid { return false; }
                    word = w;
                }
                if word <= 0 || word > 1002 { return false; }
                pos += word;
                if pos <= off || pos > PAGE_SIZE { return false; }
                let gap = off - prev;
                if gap < 0 || gap >= 4 {
                    fast_ok = false;
                    break;
                }
                fragments += gap;
                prev = pos;
                j -= 1;
            }
        }
        if fast_ok {
            let tail_gap = PAGE_SIZE - prev;
            if tail_gap < 0 || tail_gap >= 4 { return false; }
            fragments += tail_gap;
            return fragments <= 60 && fragments == data[7];
        }
    }
    var nspans: i64 = 0;
    var sorted = true;
    var last_span: u32 = 0;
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
    if i + 4 <= n {
        if (binary::u32le(s, i) & 0x80808080) != 0 { return false; }
        i += 4;
    }
    while i < n {
        if s[i] >= 128 { return false; }
        i += 1;
    }
    return true;
}

inline fn match_local_prefix(rec: const u8[:], arity: i64, idx_payload: const u8[:],
                             idx_offs: const i64[:], idx_hdr: i64) -> bool {
    if idx_hdr > 0 && rec.len > 1 + arity && rec[0] < 128 {
        let thdr: i64 = rec[0];
        if 1 + arity <= thdr && thdr <= rec.len {
            var same_codes = true;
            for i in arity {
                if rec[1 + i] != idx_payload[1 + i] { same_codes = false; break; }
            }
            if same_codes {
                let klen = idx_offs[arity] - idx_hdr;
                if klen <= rec.len - thdr {
                    return audit_eq(idx_payload[idx_hdr..idx_hdr + klen], rec[thdr..thdr + klen]);
                }
            }
        }
    }
    var hpos = 0;
    let header, ok = read_varint(rec, hpos);
    if !ok || header < hpos || header > rec.len { return false; }
    var body = header;
    for i in arity {
        if hpos >= header { return false; }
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
        if !audit_eq(idx_payload[idx_offs[i]..idx_offs[i + 1]], rec[body..body + flen]) { return false; }
        body += flen;
    }
    return true;
}

fn audit_lookup_match<S>(s: S&, a: Audit&, id: i64, arity: i64, idx_payload: const u8[:],
                         idx_offs: const i64[:], idx_hdr: i64,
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
        return match_local_prefix(data[found_pos..found_pos+found_size],arity,idx_payload,idx_offs,idx_hdr);
    }
    if !audit_row(s,a,n,found_mid,row,false) || row.rowid != id || row.values.len < arity { return false; }
    for i in arity {
        if row.values[i].kind != Kind.Text
            || !audit_eq(idx_payload[idx_offs[i]..idx_offs[i+1]], bytes(row,row.values[i])) { return false; }
    }
    return true;
}

// Decode an index record's exact arity Text fields (storing compact start/end
// offsets in offs[0..arity+1]) plus positive Integer rowid. Sets simple_hdr to
// header (> 0) iff the header varint and all arity text serial codes are 1-byte
// (< 128), enabling direct contiguous key comparison against the table row.
inline fn decode_index_key(rec: const u8[:], arity: i64, offs: i64[:], simple_hdr: i64&) -> i64 {
    simple_hdr = 0;
    var pos = 0;
    let header, ok = read_varint(rec, pos);
    if !ok || header < pos || header > rec.len { return -1; }
    var simple = pos == 1;
    var body = header;
    for i in arity {
        if pos >= header { return -1; }
        var code: i64 = rec[pos];
        if code < 128 { pos += 1; }
        else {
            simple = false;
            let wide, complete = read_varint(rec[..header], pos);
            if !complete || wide < 0 { return -1; }
            code = wide;
        }
        if code < 13 || (code & 1) == 0 { return -1; }
        let flen = (code - 13) >> 1;
        if flen > rec.len - body { return -1; }
        offs[i] = body;
        body += flen;
    }
    offs[arity] = body;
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
    if simple { simple_hdr = header; }
    return id;
}

inline fn audit_key_less(a: const u8[:], ao: const i64[:], b: const u8[:], bo: const i64[:], arity: i64) -> bool {
    for i in arity {
        let a0 = ao[i];
        let a1 = ao[i + 1];
        let b0 = bo[i];
        let b1 = bo[i + 1];
        let alen = a1 - a0;
        let blen = b1 - b0;
        if alen == 1 && blen == 1 {
            if a[a0] != b[b0] { return a[a0] < b[b0]; }
            continue;
        }
        let n = min(alen, blen);
        var k: i64 = 0;
        while k + 8 <= n && binary::u64le(a, a0 + k) == binary::u64le(b, b0 + k) {
            k += 8;
        }
        while k < n {
            if a[a0 + k] != b[b0 + k] { return a[a0 + k] < b[b0 + k]; }
            k += 1;
        }
        if alen != blen { return alen < blen; }
    }
    return false;
}

// Traverse table leaves and inclusive separators, then the actual index
// records including promoted dividers. Strict BINARY order and equal counts
// plus an exact rowid/key match prove a one-to-one correspondence.
fn audit_walk<S>(s: S&, a: Audit&, root_page: i64, table: bool, spans: u32[:],
                 idx_page: u8[:], tbl_page: u8[:], prev_idx: u8[:], interior: u8[:]) -> bool {
    var pages: i64[32] = [0;32];
    var slots: i64[32] = [0;32];
    pages[0] = if table { root_page } else { root_page+1 };
    var depth = 0;
    var level = -1;
    var row = Row {};
    var tbl_num: i64 = 0;
    var tbl_count: i64 = 0;
    var tbl_leaf_idx: i64 = -1;
    var tbl_slot: i64 = -1;
    var prev_len: i64 = 0;
    var prev_off: i64[5] = [0; 5];
    var cur_off: i64[5] = [0; 5];
    var prev_shdr: i64 = 0;
    var prev_klen: i64 = 0;
    var prev_codes: u32 = 0;
    var prev_offs_ready = false;
    var has_last = false;
    let arity = key_arity(root_page);
    var tvals: Value[12] = [Value {}; 12];
    // Serial-header layout memoization for local worker_kv / memory_state rows.
    // Every text field UTF-8, deleted flag (0..1), and nonnegative version is
    // still verified from THIS row's bytes.
    var prev_hdr: u8[32] = [0; 32];
    var prev_hdr_len: i64 = 0;
    var prev_hdr0: u64 = 0;
    var prev_hdr1: u64 = 0;
    var prev_size: i64 = 0;
    var prev_vals: Value[12] = [Value {}; 12];
    var h_key_s: i64 = 0;
    var h_key_e: i64 = 0;
    var h_enc_s: i64 = 0;
    var h_enc_e: i64 = 0;
    var h_dv_s: i64 = 0;
    var h_dv_e: i64 = 0;
    var h_vv_s: i64 = 0;
    var h_vv_e: i64 = 0;
    while depth >= 0 {
        let n = pages[depth];
        let step = slots[depth];
        let use_cached = step > 0 && depth < 4;
        let data = if use_cached { interior[depth*PAGE_SIZE..(depth+1)*PAGE_SIZE] } else { s.fetch(n) };
        if data.len != PAGE_SIZE || (step == 0 && !audit_node(data,table,depth == 0,spans)) { return false; }
        let leaf = data[0] == 13 || data[0] == 10;
        if step == 0 && !leaf && depth < 4 {
            interior[depth*PAGE_SIZE..(depth+1)*PAGE_SIZE].move_from(data);
        }
        let count: i64 = binary::u16be(data,3);
        if leaf {
            if level < 0 { level = depth; }
            if depth != level { return false; }
            if table {
                var page = data;
                for s_idx in count {
                    var pos: i64 = binary::u16be(page,8+2*s_idx);
                    var size: i64 = page[pos];
                    if size < 128 { pos += 1; }
                    else if pos + 1 < PAGE_SIZE && page[pos + 1] < 128 {
                        size = ((size & 127) << 7) | (page[pos + 1] as i64);
                        pos += 2;
                    } else {
                        let sv,ok = read_varint(page,pos);
                        if !ok { return false; }
                        size = sv;
                    }
                    if pos >= PAGE_SIZE { return false; }
                    var id: i64 = page[pos];
                    if id < 128 { pos += 1; }
                    else if pos + 1 < PAGE_SIZE && page[pos + 1] < 128 {
                        id = ((id & 127) << 7) | (page[pos + 1] as i64);
                        pos += 2;
                    } else {
                        let iv,valid = read_varint(page,pos);
                        if !valid { return false; }
                        id = iv;
                    }
                    if id <= a.prior || size <= 0 || size > MAX_MUTABLE_RECORD { return false; }
                    if size <= PAGE_SIZE - 35 && size <= PAGE_SIZE-pos {
                        let rec = page[pos..pos+size];
                        var hdr_hit = false;
                        if (root_page == 3 || root_page == 5) && size == prev_size && prev_hdr_len > 0 {
                            if prev_hdr_len >= 8 && prev_hdr_len <= 16 {
                                hdr_hit = binary::u64le(page, pos) == prev_hdr0
                                    && binary::u64le(page, pos + prev_hdr_len - 8) == prev_hdr1;
                            } else {
                                hdr_hit = audit_eq(rec[..prev_hdr_len], prev_hdr[..prev_hdr_len]);
                            }
                        }
                        if hdr_hit {
                            let ks = pos + h_key_s;
                            let ke = pos + h_key_e;
                            let klen = ke - ks;
                            let key_ascii = if klen >= 8 && klen <= 16 {
                                ((binary::u64le(page, ks) | binary::u64le(page, ke - 8)) & 0x8080808080808080) == 0
                            } else {
                                audit_ascii(rec[h_key_s..h_key_e])
                            };
                            if !key_ascii {
                                for ki in arity {
                                    if !valid_utf8(rec[prev_vals[ki].start..prev_vals[ki].end]) { return false; }
                                }
                            }
                            let es = pos + h_enc_s;
                            let ee = pos + h_enc_e;
                            let enc_ascii = if ee - es == 4 {
                                (binary::u32le(page, es) & 0x80808080) == 0
                            } else {
                                audit_ascii(rec[h_enc_s..h_enc_e])
                            };
                            if !enc_ascii && !valid_utf8(rec[h_enc_s..h_enc_e]) { return false; }
                            if h_dv_s != h_dv_e {
                                let del = signed_integer(rec[h_dv_s..h_dv_e]);
                                if del < 0 || del > 1 { return false; }
                            }
                            if h_vv_s != h_vv_e {
                                if signed_integer(rec[h_vv_s..h_vv_e]) < 0 { return false; }
                            }
                        } else {
                            let tcnt = decode_fixed(rec,tvals[..]);
                            if tcnt < 0 || !valid_record(root_page,tvals[..tcnt],9223372036854775807,false) { return false; }
                            if (root_page == 3 || root_page == 5) && tvals[0].start <= 32 {
                                prev_hdr_len = tvals[0].start;
                                prev_hdr[..prev_hdr_len].move_from(rec[..prev_hdr_len]);
                                if prev_hdr_len >= 8 && prev_hdr_len <= 16 {
                                    prev_hdr0 = binary::u64le(prev_hdr[..], 0);
                                    prev_hdr1 = binary::u64le(prev_hdr[..], prev_hdr_len - 8);
                                }
                                prev_size = size;
                                for vi in tcnt { prev_vals[vi] = tvals[vi]; }
                                h_key_s = tvals[0].start;
                                h_key_e = tvals[arity-1].end;
                                h_enc_s = tvals[arity+1].start;
                                h_enc_e = tvals[arity+1].end;
                                h_dv_s = tvals[arity+2].start;
                                h_dv_e = tvals[arity+2].end;
                                h_vv_s = tvals[arity+3].start;
                                h_vv_e = tvals[arity+3].end;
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
            var prev_in_leaf: i64 = -1;
            let simple_hdr_expected = arity + 2;
            for s_idx in count {
                var pos: i64 = binary::u16be(idx_page[..],8+2*s_idx);
                var size: i64 = idx_page[pos];
                if size < 128 { pos += 1; }
                else if pos + 1 < PAGE_SIZE && idx_page[pos + 1] < 128 {
                    size = ((size & 127) << 7) | (idx_page[pos + 1] as i64);
                    pos += 2;
                } else {
                    let sv,ok = read_varint(idx_page[..],pos);
                    if !ok { return false; }
                    size = sv;
                }
                if size <= 0 || size > 1002 || size > PAGE_SIZE-pos || a.count <= 0 { return false; }
                let irec = idx_page[pos..pos+size];
                var shdr: i64 = 0;
                var klen: i64 = 0;
                var id: i64 = -1;
                var cur_offs_ready = false;
                // Ultra-fast 1-byte-header + 1-byte-serial-codes index record decode.
                var same_prev_codes = false;
                var cur_codes: u32 = 0;
                if size > simple_hdr_expected && irec[0] == (simple_hdr_expected as! u8) {
                    if prev_shdr == simple_hdr_expected && arity == 3 && binary::u32le(irec, 0) == prev_codes {
                        cur_codes = prev_codes;
                        same_prev_codes = true;
                        let body = simple_hdr_expected + prev_klen;
                        if body <= size {
                            let rcode: i64 = irec[4];
                            var rid: i64 = -1;
                            var rbody = body;
                            if rcode == 8 || rcode == 9 { rid = rcode - 8; }
                            else if rcode >= 1 && rcode <= 6 {
                                let rlen = if rcode <= 4 { rcode } else if rcode == 5 { 6 } else { 8 };
                                if rlen == size - rbody {
                                    rid = signed_integer(irec[rbody..rbody + rlen]);
                                    rbody += rlen;
                                }
                            }
                            if rbody == size && rid > 0 {
                                shdr = simple_hdr_expected;
                                klen = prev_klen;
                                id = rid;
                            }
                        }
                    } else if prev_shdr == simple_hdr_expected && arity == 4 && binary::u32le(irec, 1) == prev_codes {
                        cur_codes = prev_codes;
                        same_prev_codes = true;
                        let body = simple_hdr_expected + prev_klen;
                        if body <= size {
                            let rcode: i64 = irec[5];
                            var rid: i64 = -1;
                            var rbody = body;
                            if rcode == 8 || rcode == 9 { rid = rcode - 8; }
                            else if rcode >= 1 && rcode <= 6 {
                                let rlen = if rcode <= 4 { rcode } else if rcode == 5 { 6 } else { 8 };
                                if rlen == size - rbody {
                                    rid = signed_integer(irec[rbody..rbody + rlen]);
                                    rbody += rlen;
                                }
                            }
                            if rbody == size && rid > 0 {
                                shdr = simple_hdr_expected;
                                klen = prev_klen;
                                id = rid;
                            }
                        }
                    } else {
                        var ok_fast = true;
                        var body = simple_hdr_expected;
                        for ci in arity {
                            let code: i64 = irec[1 + ci];
                            if code < 13 || code >= 128 || (code & 1) == 0 { ok_fast = false; break; }
                            body += (code - 13) >> 1;
                        }
                        if ok_fast && body <= size {
                            let rcode: i64 = irec[1 + arity];
                            var rid: i64 = -1;
                            var rbody = body;
                            if rcode == 8 || rcode == 9 {
                                rid = rcode - 8;
                            } else if rcode >= 1 && rcode <= 6 {
                                let rlen = if rcode <= 4 { rcode } else if rcode == 5 { 6 } else { 8 };
                                if rlen == size - rbody {
                                    rid = signed_integer(irec[rbody..rbody + rlen]);
                                    rbody += rlen;
                                }
                            }
                            if rbody == size && rid > 0 {
                                shdr = simple_hdr_expected;
                                klen = body - simple_hdr_expected;
                                id = rid;
                                if arity == 3 { cur_codes = binary::u32le(irec, 0); }
                                else if arity == 4 { cur_codes = binary::u32le(irec, 1); }
                            }
                        }
                    }
                }
                if shdr == 0 {
                    id = decode_index_key(irec,arity,cur_off[..],shdr);
                    if id <= 0 { return false; }
                    cur_offs_ready = true;
                    if shdr > 0 {
                        klen = cur_off[arity] - shdr;
                        if arity == 3 && size >= 4 { cur_codes = binary::u32le(irec, 0); }
                        else if arity == 4 && size >= 5 { cur_codes = binary::u32le(irec, 1); }
                    }
                }
                // Inline O(1) sequential table-leaf hit (99.98% of rows).
                var matched = false;
                let guess = tbl_slot + 1;
                if shdr > 0 && tbl_num != 0 && guess >= 0 && guess < tbl_count {
                    var gpos: i64 = binary::u16be(tbl_page[..],8+2*guess);
                    var gsize: i64 = tbl_page[gpos];
                    if gsize < 128 { gpos += 1; }
                    else if gpos + 1 < PAGE_SIZE && tbl_page[gpos + 1] < 128 {
                        gsize = ((gsize & 127) << 7) | (tbl_page[gpos + 1] as i64);
                        gpos += 2;
                    } else {
                        let gv,gok = read_varint(tbl_page[..],gpos);
                        if !gok { return false; }
                        gsize = gv;
                    }
                    if gpos >= PAGE_SIZE { return false; }
                    var gkey: i64 = tbl_page[gpos];
                    if gkey < 128 { gpos += 1; }
                    else if gpos + 1 < PAGE_SIZE && tbl_page[gpos + 1] < 128 {
                        gkey = ((gkey & 127) << 7) | (tbl_page[gpos + 1] as i64);
                        gpos += 2;
                    } else {
                        let gk,gok = read_varint(tbl_page[..],gpos);
                        if !gok { return false; }
                        gkey = gk;
                    }
                    if gkey == id && gsize > 0 && gsize <= PAGE_SIZE - 35 && gsize <= PAGE_SIZE - gpos {
                        let thdr: i64 = tbl_page[gpos];
                        if thdr < 128 && 1 + arity <= thdr && thdr + klen <= gsize {
                            var same_codes = false;
                            if arity == 3 {
                                same_codes = (binary::u32le(tbl_page[..], gpos) >> 8) == (cur_codes >> 8);
                            } else if arity == 4 {
                                same_codes = binary::u32le(tbl_page[..], gpos + 1) == cur_codes;
                            } else {
                                same_codes = true;
                                for ci in arity {
                                    if tbl_page[gpos + 1 + ci] != irec[1 + ci] { same_codes = false; break; }
                                }
                            }
                            if same_codes {
                                let tkey_pos = gpos + thdr;
                                let ikey_pos = pos + shdr;
                                let eq_ok = if klen >= 8 && klen <= 16 {
                                    binary::u64le(idx_page[..], ikey_pos) == binary::u64le(tbl_page[..], tkey_pos)
                                        && binary::u64le(idx_page[..], ikey_pos + klen - 8) == binary::u64le(tbl_page[..], tkey_pos + klen - 8)
                                } else {
                                    audit_eq(irec[shdr..shdr + klen], tbl_page[tkey_pos..tkey_pos + klen])
                                };
                                if !eq_ok { return false; }
                                tbl_slot = guess;
                                matched = true;
                            }
                        }
                    }
                }
                if !matched {
                    if !cur_offs_ready {
                        var body = shdr;
                        for ci in arity {
                            cur_off[ci] = body;
                            body += ((irec[1 + ci] as i64) - 13) >> 1;
                        }
                        cur_off[arity] = body;
                        cur_offs_ready = true;
                    }
                    if !audit_lookup_match(s,a,id,arity,irec,cur_off[..],shdr,tbl_page,tbl_num,tbl_leaf_idx,tbl_slot,row) { return false; }
                    tbl_count = binary::u16be(tbl_page[..],3);
                }
                if has_last {
                    let prev_slice = if prev_in_leaf >= 0 { idx_page[prev_in_leaf..prev_in_leaf+prev_len] } else { prev_idx[..prev_len] };
                    var fast_less_done = false;
                    if shdr > 0 && prev_shdr == shdr && klen == prev_klen {
                        // Equal 1-byte serial codes across all arity text columns mean identical
                        // field widths, so multi-column BINARY order equals contiguous byte order.
                        var same_widths = same_prev_codes;
                        if !same_widths {
                            same_widths = true;
                            for ci in arity {
                                if prev_slice[1 + ci] != irec[1 + ci] { same_widths = false; break; }
                            }
                        }
                        if same_widths {
                            var ki: i64 = 0;
                            var less = false;
                            while ki + 8 <= klen {
                                let wa = binary::u64be(prev_slice, shdr + ki);
                                let wb = binary::u64be(irec, shdr + ki);
                                if wa != wb { less = wa < wb; ki = klen; break; }
                                ki += 8;
                            }
                            while ki < klen {
                                let ba = prev_slice[shdr + ki];
                                let bb = irec[shdr + ki];
                                if ba != bb { less = ba < bb; break; }
                                ki += 1;
                            }
                            if !less { return false; }
                            fast_less_done = true;
                        }
                    }
                    if !fast_less_done {
                        if !cur_offs_ready {
                            var body = shdr;
                            for ci in arity {
                                cur_off[ci] = body;
                                body += ((irec[1 + ci] as i64) - 13) >> 1;
                            }
                            cur_off[arity] = body;
                            cur_offs_ready = true;
                        }
                        if !prev_offs_ready {
                            var body = prev_shdr;
                            for ci in arity {
                                prev_off[ci] = body;
                                body += ((prev_slice[1 + ci] as i64) - 13) >> 1;
                            }
                            prev_off[arity] = body;
                            prev_offs_ready = true;
                        }
                        if !audit_key_less(prev_slice,prev_off[..],irec,cur_off[..],arity) { return false; }
                    }
                }
                prev_in_leaf = pos;
                prev_len = size;
                prev_shdr = shdr;
                prev_klen = klen;
                prev_codes = cur_codes;
                prev_offs_ready = cur_offs_ready;
                if cur_offs_ready {
                    for vi in arity+1 { prev_off[vi] = cur_off[vi]; }
                }
                has_last = true;
                a.count -= 1;
            }
            if prev_in_leaf >= 0 {
                let last_slice = idx_page[prev_in_leaf..prev_in_leaf+prev_len];
                prev_idx[..prev_len].move_from(last_slice);
                if !prev_offs_ready && prev_shdr > 0 {
                    var body = prev_shdr;
                    for ci in arity {
                        prev_off[ci] = body;
                        body += ((last_slice[1 + ci] as i64) - 13) >> 1;
                    }
                    prev_off[arity] = body;
                    prev_offs_ready = true;
                }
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
            var shdr: i64 = 0;
            let id = decode_index_key(irec,arity,cur_off[..],shdr);
            if id <= 0 || !audit_lookup_match(s,a,id,arity,irec,cur_off[..],shdr,tbl_page,tbl_num,tbl_leaf_idx,tbl_slot,row) { return false; }
            tbl_count = binary::u16be(tbl_page[..],3);
            if has_last && !audit_key_less(prev_idx[..prev_len],prev_off[..],irec,cur_off[..],arity) { return false; }
            prev_idx[..size].move_from(irec);
            prev_len = size;
            prev_shdr = shdr;
            prev_klen = if shdr > 0 { cur_off[arity] - shdr } else { 0 };
            prev_codes = if shdr > 0 && arity == 3 && size >= 4 { binary::u32le(irec, 0) }
                else if shdr > 0 && arity == 4 && size >= 5 { binary::u32le(irec, 1) } else { 0 };
            prev_offs_ready = true;
            for vi in arity+1 { prev_off[vi] = cur_off[vi]; }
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
    var interior: u8[4 * PAGE_SIZE] = [0; 4 * PAGE_SIZE];
    if !audit_free(s,a) { return false; }
    let floor = s.fetch(2);
    if !audit_node(floor,true,true,spans[..]) || floor[0] != 13 || binary::u16be(floor,3) != 1 || !local_cells(floor) { return false; }
    for root_page in [3,5,7,9,11] {
        a.leaves.clear();
        a.prior = 0;
        if !audit_walk(s,a,root_page,true,spans[..],idx_page[..],tbl_page[..],prev_idx[..],interior[..])
            || !audit_walk(s,a,root_page,false,spans[..],idx_page[..],tbl_page[..],prev_idx[..],interior[..]) { return false; }
    }
    for i in 12..pages { if a.seen[i] == 0 { return false; } }
    return true;
}
