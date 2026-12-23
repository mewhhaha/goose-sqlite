// Read admission for complete shards with independently split rowid and
// primary-key trees. Source pages are borrowed until the next fetch.
namespace sqlite;
import sqlite.leaf;
import std;
import binary;

struct ImageSource { db: Database }
fn fetch(s: ImageSource&, n: i64) -> const u8[:] { return page(s.db,n); }

const AUDIT_KEY_CAP: i64 = 262144;
const AUDIT_ROW_CAP: i64 = 16384;

// Module-scope scratch tables for the serialized single-threaded worker's
// audit_shard() call (each DD worker runs in its own isolated Wasm memory).
// Bounded by audit_kcount / audit_klen and reset before every table walk.
var audit_rowids: i64[AUDIT_ROW_CAP] = [0; AUDIT_ROW_CAP];
var audit_kcodes: u32[AUDIT_ROW_CAP] = [0; AUDIT_ROW_CAP];
var audit_koffs: u32[AUDIT_ROW_CAP + 1] = [0; AUDIT_ROW_CAP + 1];
var audit_kbytes: u8[AUDIT_KEY_CAP] = [0; AUDIT_KEY_CAP];
var audit_kcount: i64 = 0;
var audit_klen: i64 = 0;
// Zeroed after every audit_node call by clearing only the nspans written slots.
var audit_span_end: u16[4096] = [0; 4096];

root struct Audit {
    seen: u8[>..] = [],
    // At most one fence per physical table leaf. Never retain row payloads.
    leaves: Child[>..] = [],
    key_ready: bool = false,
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
    // O(nspans) non-overlapping interval verification via audit_span_end[start] = end.
    // Every written slot is cleared before returning on both success and failure paths.
    var nspans: i64 = 0;
    var ok_spans = true;
    var j = count - 1;
    while j >= 0 {
        let off: i64 = binary::u16be(data,ptr+2*j);
        var pos = off+(if leaf { 0 } else { 4 });
        if off < first || pos >= PAGE_SIZE { ok_spans = false; break; }
        var word: i64 = data[pos];
        if word < 128 { pos += 1; }
        else if pos + 1 < PAGE_SIZE && data[pos + 1] < 128 {
            word = ((word & 127) << 7) | (data[pos + 1] as i64);
            pos += 2;
        } else {
            let w,valid = read_varint(data,pos);
            if !valid { ok_spans = false; break; }
            word = w;
        }
        if word <= 0 { ok_spans = false; break; }
        if table && leaf {
            if pos >= PAGE_SIZE { ok_spans = false; break; }
            var id: i64 = data[pos];
            if id < 128 { pos += 1; }
            else if pos + 1 < PAGE_SIZE && data[pos + 1] < 128 {
                id = ((id & 127) << 7) | (data[pos + 1] as i64);
                pos += 2;
            } else {
                let v,ok = read_varint(data,pos);
                if !ok { ok_spans = false; break; }
                id = v;
            }
            if id <= 0 || word > MAX_MUTABLE_RECORD { ok_spans = false; break; }
            if word <= PAGE_SIZE - 35 {
                pos += word;
            } else {
                let local = local_size(PAGE_SIZE,word);
                pos += local+(if local < word { 4 } else { 0 });
            }
        } else if !table {
            if word > 1002 { ok_spans = false; break; }
            pos += word;
        }
        if pos <= off || pos > PAGE_SIZE || nspans >= 1024 || audit_span_end[off] != 0 { ok_spans = false; break; }
        audit_span_end[off] = pos as! u16;
        spans[nspans] = off as! u32;
        nspans += 1;
        j -= 1;
    }
    while ok_spans && free > 0 {
        if free < first || free > PAGE_SIZE-4 { ok_spans = false; break; }
        let size: i64 = binary::u16be(data,free+2);
        let next: i64 = binary::u16be(data,free);
        let fend = free+size;
        if size < 4 || fend > PAGE_SIZE || (next > 0 && next < fend) || nspans >= 1024 || audit_span_end[free] != 0 {
            ok_spans = false;
            break;
        }
        audit_span_end[free] = fend as! u16;
        spans[nspans] = free as! u32;
        nspans += 1;
        free = next;
    }
    var valid_page = false;
    if ok_spans {
        var cur = first;
        var fragments = 0;
        var visited = 0;
        var walk_ok = true;
        while cur < PAGE_SIZE {
            var e = audit_span_end[cur] as i64;
            if e == 0 {
                if cur + 1 < PAGE_SIZE && audit_span_end[cur + 1] != 0 { fragments += 1; cur += 1; e = audit_span_end[cur] as i64; }
                else if cur + 2 < PAGE_SIZE && audit_span_end[cur + 2] != 0 { fragments += 2; cur += 2; e = audit_span_end[cur] as i64; }
                else if cur + 3 < PAGE_SIZE && audit_span_end[cur + 3] != 0 { fragments += 3; cur += 3; e = audit_span_end[cur] as i64; }
                else {
                    let tail = PAGE_SIZE - cur;
                    if tail >= 4 { walk_ok = false; break; }
                    fragments += tail;
                    cur = PAGE_SIZE;
                    break;
                }
            }
            visited += 1;
            cur = e;
        }
        valid_page = walk_ok && visited == nspans && fragments <= 60 && fragments == (data[7] as i64);
    }
    for i in nspans {
        audit_span_end[spans[i] as i64] = 0;
    }
    return valid_page;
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

// Cached table-row serial header layout across consecutive uniform rows.
// Every text byte (UTF-8), deleted flag (0..1), and version (>= 0) is still
// verified from THIS row's bytes.
struct TableHdrCache {
    prev_hdr: u8[32] = [0; 32],
    prev_hdr_len: i64 = 0,
    prev_hdr0: u64 = 0,
    prev_hdr1: u64 = 0,
    prev_size: i64 = 0,
    prev_vals: Value[12] = [Value {}; 12],
    prev_key_codes: u32 = 0,
    prev_simple_key: bool = false,
    h_key_s: i64 = 0,
    h_key_e: i64 = 0,
    h_enc_s: i64 = 0,
    h_enc_e: i64 = 0,
    h_dv_s: i64 = 0,
    h_dv_e: i64 = 0,
    h_vv_s: i64 = 0,
    h_vv_e: i64 = 0,
}

// Compact register-pinned table leaf validator: fuses freeblock-free cell
// span verification with row decoding and verbatim key-index capture.
fn audit_table_leaf<S>(s: S&, a: Audit&, n: i64, root_page: i64, root_node: bool, arity: i64,
                       spans: u32[:], hc: TableHdrCache&, tvals: Value[:], row: Row&) -> bool {
    var page = s.fetch(n);
    if page.len != PAGE_SIZE || page[0] != 13 { return false; }
    let count: i64 = binary::u16be(page, 3);
    let first: i64 = binary::u16be(page, 5);
    if first < 8 + 2 * count || first > PAGE_SIZE || (count == 0 && !root_node) { return false; }
    let free: i64 = binary::u16be(page, 1);
    var contig_ok = free == 0;
    if !contig_ok && !audit_node(page, true, root_node, spans) { return false; }
    var next_end: i64 = PAGE_SIZE;
    var fragments: i64 = 0;
    var prior = a.prior;
    let fast_tbl = root_page == 3 || root_page == 5;
    for s_idx in count {
        let off: i64 = binary::u16be(page, 8 + 2 * s_idx);
        if off < first || off >= PAGE_SIZE { return false; }
        var pos = off;
        var size: i64 = page[pos];
        if size < 128 { pos += 1; }
        else if pos + 1 < PAGE_SIZE && page[pos + 1] < 128 {
            size = ((size & 127) << 7) | (page[pos + 1] as i64);
            pos += 2;
        } else {
            let sv, ok = read_varint(page, pos);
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
            let iv, valid = read_varint(page, pos);
            if !valid { return false; }
            id = iv;
        }
        if id <= prior || size <= 0 || size > MAX_MUTABLE_RECORD { return false; }
        if size <= PAGE_SIZE - 35 {
            let cend = pos + size;
            if cend > PAGE_SIZE { return false; }
            if contig_ok {
                let gap = next_end - cend;
                if gap >= 0 && gap < 4 {
                    fragments += gap;
                    next_end = off;
                } else {
                    contig_ok = false;
                }
            }
            var hdr_hit = false;
            if fast_tbl && size == hc.prev_size && hc.prev_hdr_len > 0 {
                if hc.prev_hdr_len >= 8 && hc.prev_hdr_len <= 16 {
                    hdr_hit = binary::u64le(page, pos) == hc.prev_hdr0
                        && binary::u64le(page, pos + hc.prev_hdr_len - 8) == hc.prev_hdr1;
                } else {
                    hdr_hit = audit_eq(page[pos..pos + hc.prev_hdr_len], hc.prev_hdr[..hc.prev_hdr_len]);
                }
            }
            if hdr_hit {
                let ks = pos + hc.h_key_s;
                let ke = pos + hc.h_key_e;
                let klen = ke - ks;
                let key_ascii = if klen >= 8 && klen <= 16 {
                    ((binary::u64le(page, ks) | binary::u64le(page, ke - 8)) & 0x8080808080808080) == 0
                } else {
                    audit_ascii(page[ks..ke])
                };
                if !key_ascii {
                    for ki in arity {
                        if !valid_utf8(page[pos + hc.prev_vals[ki].start..pos + hc.prev_vals[ki].end]) { return false; }
                    }
                }
                let es = pos + hc.h_enc_s;
                let ee = pos + hc.h_enc_e;
                let enc_ascii = if ee - es == 4 {
                    (binary::u32le(page, es) & 0x80808080) == 0
                } else {
                    audit_ascii(page[es..ee])
                };
                if !enc_ascii && !valid_utf8(page[es..ee]) { return false; }
                if hc.h_dv_s != hc.h_dv_e {
                    let del = signed_integer(page[pos + hc.h_dv_s..pos + hc.h_dv_e]);
                    if del < 0 || del > 1 { return false; }
                }
                if hc.h_vv_s != hc.h_vv_e {
                    if signed_integer(page[pos + hc.h_vv_s..pos + hc.h_vv_e]) < 0 { return false; }
                }
                if a.key_ready {
                    let kc = audit_kcount;
                    let kp = audit_klen;
                    if hc.prev_simple_key && kc < AUDIT_ROW_CAP && kp + klen <= AUDIT_KEY_CAP {
                        audit_rowids[kc] = id;
                        audit_kcodes[kc] = hc.prev_key_codes;
                        audit_kbytes[kp..kp + klen].move_from(page[ks..ke]);
                        let np = kp + klen;
                        audit_koffs[kc + 1] = np as! u32;
                        audit_kcount = kc + 1;
                        audit_klen = np;
                    } else {
                        a.key_ready = false;
                    }
                }
            } else {
                let rec = page[pos..cend];
                let tcnt = decode_fixed(rec, tvals);
                if tcnt < 0 || !valid_record(root_page, tvals[..tcnt], 9223372036854775807, false) { return false; }
                var simple_key = false;
                var kcodes: u32 = 0;
                let kstart = tvals[0].start;
                let kend = tvals[arity - 1].end;
                let klen = kend - kstart;
                if (arity == 3 || arity == 4) && rec[0] < 128 && 1 + arity <= (rec[0] as i64) && kstart == (rec[0] as i64) {
                    var ok_c = true;
                    for ci in arity {
                        let c: i64 = rec[1 + ci];
                        if c < 13 || c >= 128 || (c & 1) == 0 { ok_c = false; break; }
                    }
                    if ok_c {
                        simple_key = true;
                        kcodes = if arity == 3 { binary::u32le(rec, 0) >> 8 } else { binary::u32le(rec, 1) };
                    }
                }
                if a.key_ready {
                    let kc = audit_kcount;
                    let kp = audit_klen;
                    if simple_key && kc < AUDIT_ROW_CAP && kp + klen <= AUDIT_KEY_CAP {
                        audit_rowids[kc] = id;
                        audit_kcodes[kc] = kcodes;
                        audit_kbytes[kp..kp + klen].move_from(rec[kstart..kend]);
                        let np = kp + klen;
                        audit_koffs[kc + 1] = np as! u32;
                        audit_kcount = kc + 1;
                        audit_klen = np;
                    } else {
                        a.key_ready = false;
                    }
                }
                if fast_tbl && tvals[0].start <= 32 {
                    hc.prev_hdr_len = tvals[0].start;
                    hc.prev_hdr[..hc.prev_hdr_len].move_from(rec[..hc.prev_hdr_len]);
                    if hc.prev_hdr_len >= 8 && hc.prev_hdr_len <= 16 {
                        hc.prev_hdr0 = binary::u64le(hc.prev_hdr[..], 0);
                        hc.prev_hdr1 = binary::u64le(hc.prev_hdr[..], hc.prev_hdr_len - 8);
                    }
                    hc.prev_size = size;
                    hc.prev_key_codes = kcodes;
                    hc.prev_simple_key = simple_key;
                    for vi in tcnt { hc.prev_vals[vi] = tvals[vi]; }
                    hc.h_key_s = kstart;
                    hc.h_key_e = kend;
                    hc.h_enc_s = tvals[arity + 1].start;
                    hc.h_enc_e = tvals[arity + 1].end;
                    hc.h_dv_s = tvals[arity + 2].start;
                    hc.h_dv_e = tvals[arity + 2].end;
                    hc.h_vv_s = tvals[arity + 3].start;
                    hc.h_vv_e = tvals[arity + 3].end;
                }
            }
        } else {
            let local = local_size(PAGE_SIZE, size);
            let cend = pos + local + (if local < size { 4 } else { 0 });
            if cend > PAGE_SIZE { return false; }
            if contig_ok {
                let gap = next_end - cend;
                if gap >= 0 && gap < 4 {
                    fragments += gap;
                    next_end = off;
                } else {
                    contig_ok = false;
                }
            }
            a.key_ready = false;
            if !audit_row(s, a, n, s_idx, row, true) || row.rowid != id
                || !valid_record(root_page, row.values[..], 9223372036854775807, false) { return false; }
            if s_idx + 1 < count || (free == 0 && !contig_ok) {
                page = s.fetch(n);
                if page.len != PAGE_SIZE { return false; }
            }
        }
        prior = id;
    }
    if free == 0 {
        if contig_ok {
            let head_gap = next_end - first;
            if head_gap < 0 || head_gap >= 4 || fragments + head_gap > 60 || fragments + head_gap != (page[7] as i64) {
                if !audit_node(page, true, root_node, spans) { return false; }
            }
        } else if !audit_node(page, true, root_node, spans) {
            return false;
        }
    }
    a.prior = prior;
    a.count += count;
    a.leaves.push(Child { n, prior });
    return true;
}

// Inline 1-4 byte big-endian signed integer decode for index rowids.
inline fn fast_pos_rowid(rec: const u8[:], rcode: i64, rbody: i64, size: i64) -> i64 {
    if rcode == 9 && rbody == size { return 1; }
    if rcode == 1 && rbody + 1 == size {
        let b: i64 = rec[rbody];
        return if b < 128 { b } else { -1 };
    }
    if rcode == 2 && rbody + 2 == size {
        let v: i64 = ((rec[rbody] as i64) << 8) | (rec[rbody + 1] as i64);
        return if v < 32768 { v } else { -1 };
    }
    if rcode == 3 && rbody + 3 == size {
        let v: i64 = ((rec[rbody] as i64) << 16) | ((rec[rbody + 1] as i64) << 8) | (rec[rbody + 2] as i64);
        return if v < 8388608 { v } else { -1 };
    }
    if rcode >= 4 && rcode <= 6 {
        let rlen = if rcode == 4 { 4 } else if rcode == 5 { 6 } else { 8 };
        if rbody + rlen == size {
            let v = signed_integer(rec[rbody..size]);
            return if v > 0 { v } else { -1 };
        }
    }
    return -1;
}

// Verify an index key against the static exact-key table captured during the
// table walk (zero table-page re-reads, bit-for-bit identical serial-code and
// byte validation).
inline fn audit_key_cache_match(id: i64, kcodes: u32, key_slice: const u8[:],
                                row_cursor: i64&) -> bool {
    let total = audit_kcount;
    var idx: i64 = -1;
    let guess = row_cursor + 1;
    if guess >= 0 && guess < total && audit_rowids[guess] == id {
        idx = guess;
    } else {
        var lo: i64 = 0;
        var hi = total;
        while lo < hi {
            let mid = (lo + hi) >> 1;
            let rv = audit_rowids[mid];
            if rv < id { lo = mid + 1; } else { hi = mid; }
        }
        if lo < total && audit_rowids[lo] == id { idx = lo; }
    }
    if idx < 0 || audit_kcodes[idx] != kcodes { return false; }
    let ks = audit_koffs[idx] as i64;
    let ke = audit_koffs[idx + 1] as i64;
    let klen = key_slice.len;
    if ke - ks != klen { return false; }
    let eq_ok = if klen >= 8 && klen <= 16 {
        binary::u64le(audit_kbytes[..], ks) == binary::u64le(key_slice, 0)
            && binary::u64le(audit_kbytes[..], ke - 8) == binary::u64le(key_slice, klen - 8)
    } else {
        audit_eq(audit_kbytes[ks..ke], key_slice)
    };
    if !eq_ok { return false; }
    row_cursor = idx;
    return true;
}

struct IndexWalkState {
    tbl_num: i64 = 0,
    tbl_count: i64 = 0,
    tbl_leaf_idx: i64 = -1,
    tbl_slot: i64 = -1,
    row_cursor: i64 = -1,
    prev_len: i64 = 0,
    prev_off: i64[5] = [0; 5],
    prev_shdr: i64 = 0,
    prev_klen: i64 = 0,
    prev_codes: u32 = 0,
    prev_offs_ready: bool = false,
    has_last: bool = false,
}

// Tiny register-pinned fast path for index leaves already validated by
// audit_node when the table's exact-key cache is active and entries share
// uniform 1-byte headers (handles free != 0 leaves too, zero 4 KiB page copy).
// Returns 1 on complete verified leaf, 0 to fall back to general audit_index_leaf,
// or -1 on definite corruption.
fn audit_index_leaf_fast(data: const u8[:], arity: i64, st: IndexWalkState&,
                         prev_idx: u8[:], count: i64) -> i64 {
    if count <= 0 || !st.has_last { return 0; }
    let shdr = arity + 2;
    if st.prev_shdr != shdr { return 0; }
    let expected_codes = st.prev_codes;
    let klen = st.prev_klen;
    if klen != 8 && klen != 9 { return 0; }
    let kcodes: u32 = if arity == 3 { expected_codes >> 8 } else { expected_codes };
    var row_cursor = st.row_cursor;
    var prev_pos: i64 = -1;
    let total = audit_kcount;
    for s_idx in count {
        let off: i64 = binary::u16be(data, 8 + 2 * s_idx);
        var pos = off;
        let size: i64 = data[pos];
        if size < 128 { pos += 1; } else { return 0; }
        let cend = pos + size;
        if size <= shdr + klen || size > 1002 || cend > PAGE_SIZE { return 0; }
        if data[pos] != (shdr as! u8) { return 0; }
        let cword: u32 = if arity == 3 { binary::u32le(data, pos) } else { binary::u32le(data, pos + 1) };
        if cword != expected_codes { return 0; }
        let rcode: i64 = data[pos + 1 + arity];
        let rbody = pos + shdr + klen;
        let id = fast_pos_rowid(data, rcode, rbody, cend);
        if id <= 0 { return 0; }
        // Exact-key match against table cache (O(1) sequential or binary search).
        var idx = row_cursor + 1;
        if idx < 0 || idx >= total || audit_rowids[idx] != id {
            var lo: i64 = 0;
            var hi = total;
            while lo < hi {
                let mid = (lo + hi) >> 1;
                if audit_rowids[mid] < id { lo = mid + 1; } else { hi = mid; }
            }
            if lo >= total || audit_rowids[lo] != id { return -1; }
            idx = lo;
        }
        if audit_kcodes[idx] != kcodes { return -1; }
        let ks = audit_koffs[idx] as i64;
        let ke = audit_koffs[idx + 1] as i64;
        if ke - ks != klen { return -1; }
        let kb = pos + shdr;
        if binary::u64le(audit_kbytes[..], ks) != binary::u64le(data, kb)
            || (klen == 9 && audit_kbytes[ks + 8] != data[kb + 8]) { return -1; }
        row_cursor = idx;
        // Strict ascending BINARY key order check.
        let wb = binary::u64be(data, kb);
        if prev_pos >= 0 {
            let pa = prev_pos + shdr;
            let wa = binary::u64be(data, pa);
            if wa != wb { if wa > wb { return -1; } }
            else if klen == 8 || data[pa + 8] >= data[kb + 8] { return -1; }
        } else {
            let wa = binary::u64be(prev_idx, shdr);
            if wa != wb { if wa > wb { return -1; } }
            else if klen == 8 || prev_idx[shdr + 8] >= data[kb + 8] { return -1; }
        }
        prev_pos = pos;
    }
    let last_off: i64 = binary::u16be(data, 8 + 2 * (count - 1));
    let last_sz: i64 = data[last_off];
    let last_pos = last_off + 1;
    prev_idx[..last_sz].move_from(data[last_pos..last_pos + last_sz]);
    st.row_cursor = row_cursor;
    st.prev_len = last_sz;
    st.prev_offs_ready = false;
    return 1;
}

// Compact register-pinned index leaf validator.
fn audit_index_leaf<S>(s: S&, a: Audit&, arity: i64, st: IndexWalkState&,
                       idx_page: u8[:], tbl_page: u8[:], prev_idx: u8[:], row: Row&,
                       count: i64) -> bool {
    var cur_off: i64[5] = [0; 5];
    var prev_in_leaf: i64 = -1;
    let simple_hdr_expected = arity + 2;
    let use_kcache = a.key_ready;
    var row_cursor = st.row_cursor;
    var prev_len = st.prev_len;
    var prev_shdr = st.prev_shdr;
    var prev_klen = st.prev_klen;
    var prev_codes = st.prev_codes;
    var prev_offs_ready = st.prev_offs_ready;
    var has_last = st.has_last;
    var remaining = a.count;
    if count > remaining { return false; }
    for s_idx in count {
        var pos: i64 = binary::u16be(idx_page, 8 + 2 * s_idx);
        var size: i64 = idx_page[pos];
        if size < 128 { pos += 1; }
        else if pos + 1 < PAGE_SIZE && idx_page[pos + 1] < 128 {
            size = ((size & 127) << 7) | (idx_page[pos + 1] as i64);
            pos += 2;
        } else {
            let sv, ok = read_varint(idx_page, pos);
            if !ok { return false; }
            size = sv;
        }
        if size <= 0 || size > 1002 || size > PAGE_SIZE - pos { return false; }
        let irec = idx_page[pos..pos + size];
        var shdr: i64 = 0;
        var klen: i64 = 0;
        var id: i64 = -1;
        var cur_offs_ready = false;
        var same_prev_codes = false;
        var cur_codes: u32 = 0;
        if size > simple_hdr_expected && irec[0] == (simple_hdr_expected as! u8) {
            if prev_shdr == simple_hdr_expected && arity == 3 && binary::u32le(irec, 0) == prev_codes {
                cur_codes = prev_codes;
                same_prev_codes = true;
                let body = simple_hdr_expected + prev_klen;
                if body <= size {
                    let rid = fast_pos_rowid(irec, irec[4] as i64, body, size);
                    if rid > 0 { shdr = simple_hdr_expected; klen = prev_klen; id = rid; }
                }
            } else if prev_shdr == simple_hdr_expected && arity == 4 && binary::u32le(irec, 1) == prev_codes {
                cur_codes = prev_codes;
                same_prev_codes = true;
                let body = simple_hdr_expected + prev_klen;
                if body <= size {
                    let rid = fast_pos_rowid(irec, irec[5] as i64, body, size);
                    if rid > 0 { shdr = simple_hdr_expected; klen = prev_klen; id = rid; }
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
                    let rid = fast_pos_rowid(irec, irec[1 + arity] as i64, body, size);
                    if rid > 0 {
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
            id = decode_index_key(irec, arity, cur_off[..], shdr);
            if id <= 0 { return false; }
            cur_offs_ready = true;
            if shdr > 0 {
                klen = cur_off[arity] - shdr;
                if arity == 3 && size >= 4 { cur_codes = binary::u32le(irec, 0); }
                else if arity == 4 && size >= 5 { cur_codes = binary::u32le(irec, 1); }
            }
        }
        // Verify exact (rowid, serial_codes, key_bytes) correspondence with table.
        if use_kcache && shdr > 0 {
            let kcodes: u32 = if arity == 3 { cur_codes >> 8 } else { cur_codes };
            if !audit_key_cache_match(id, kcodes, irec[shdr..shdr + klen], row_cursor) { return false; }
        } else {
            var matched = false;
            let guess = st.tbl_slot + 1;
            if shdr > 0 && st.tbl_num != 0 && guess >= 0 && guess < st.tbl_count {
                var gpos: i64 = binary::u16be(tbl_page, 8 + 2 * guess);
                var gsize: i64 = tbl_page[gpos];
                if gsize < 128 { gpos += 1; }
                else if gpos + 1 < PAGE_SIZE && tbl_page[gpos + 1] < 128 {
                    gsize = ((gsize & 127) << 7) | (tbl_page[gpos + 1] as i64);
                    gpos += 2;
                } else {
                    let gv, gok = read_varint(tbl_page, gpos);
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
                    let gk, gok = read_varint(tbl_page, gpos);
                    if !gok { return false; }
                    gkey = gk;
                }
                if gkey == id && gsize > 0 && gsize <= PAGE_SIZE - 35 && gsize <= PAGE_SIZE - gpos {
                    let thdr: i64 = tbl_page[gpos];
                    if thdr < 128 && 1 + arity <= thdr && thdr + klen <= gsize {
                        var same_codes = false;
                        if arity == 3 {
                            same_codes = (binary::u32le(tbl_page, gpos) >> 8) == (cur_codes >> 8);
                        } else if arity == 4 {
                            same_codes = binary::u32le(tbl_page, gpos + 1) == cur_codes;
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
                                binary::u64le(idx_page, ikey_pos) == binary::u64le(tbl_page, tkey_pos)
                                    && binary::u64le(idx_page, ikey_pos + klen - 8) == binary::u64le(tbl_page, tkey_pos + klen - 8)
                            } else {
                                audit_eq(irec[shdr..shdr + klen], tbl_page[tkey_pos..tkey_pos + klen])
                            };
                            if !eq_ok { return false; }
                            st.tbl_slot = guess;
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
                if !audit_lookup_match(s, a, id, arity, irec, cur_off[..], shdr, tbl_page, st.tbl_num, st.tbl_leaf_idx, st.tbl_slot, row) { return false; }
                st.tbl_count = binary::u16be(tbl_page, 3);
            }
        }
        if has_last {
            var fast_less_done = false;
            if shdr > 0 && prev_shdr == shdr && klen == prev_klen && same_prev_codes && prev_in_leaf >= 0 {
                let pa = prev_in_leaf + shdr;
                let pb = pos + shdr;
                if klen == 9 {
                    let wa = binary::u64be(idx_page, pa);
                    let wb = binary::u64be(idx_page, pb);
                    if wa != wb { if wa > wb { return false; } }
                    else if idx_page[pa + 8] >= idx_page[pb + 8] { return false; }
                    fast_less_done = true;
                } else if klen == 8 {
                    if binary::u64be(idx_page, pa) >= binary::u64be(idx_page, pb) { return false; }
                    fast_less_done = true;
                }
            }
            if !fast_less_done {
                let prev_slice = if prev_in_leaf >= 0 { idx_page[prev_in_leaf..prev_in_leaf + prev_len] } else { prev_idx[..prev_len] };
                if shdr > 0 && prev_shdr == shdr && klen == prev_klen {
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
                            st.prev_off[ci] = body;
                            body += ((prev_slice[1 + ci] as i64) - 13) >> 1;
                        }
                        st.prev_off[arity] = body;
                        prev_offs_ready = true;
                    }
                    if !audit_key_less(prev_slice, st.prev_off[..], irec, cur_off[..], arity) { return false; }
                }
            }
        }
        prev_in_leaf = pos;
        prev_len = size;
        prev_shdr = shdr;
        prev_klen = klen;
        prev_codes = cur_codes;
        prev_offs_ready = cur_offs_ready;
        if cur_offs_ready {
            for vi in arity + 1 { st.prev_off[vi] = cur_off[vi]; }
        }
        has_last = true;
    }
    a.count = remaining - count;
    if prev_in_leaf >= 0 {
        let last_slice = idx_page[prev_in_leaf..prev_in_leaf + prev_len];
        prev_idx[..prev_len].move_from(last_slice);
        if !prev_offs_ready && prev_shdr > 0 {
            var body = prev_shdr;
            for ci in arity {
                st.prev_off[ci] = body;
                body += ((last_slice[1 + ci] as i64) - 13) >> 1;
            }
            st.prev_off[arity] = body;
            prev_offs_ready = true;
        }
    }
    st.row_cursor = row_cursor;
    st.prev_len = prev_len;
    st.prev_shdr = prev_shdr;
    st.prev_klen = prev_klen;
    st.prev_codes = prev_codes;
    st.prev_offs_ready = prev_offs_ready;
    st.has_last = has_last;
    return true;
}

// Traverse table leaves and inclusive separators, then the actual index
// records including promoted dividers. Strict BINARY order and equal counts
// plus an exact rowid/key match prove a one-to-one correspondence.
fn audit_walk<S>(s: S&, a: Audit&, root_page: i64, table: bool, spans: u32[:],
                 idx_page: u8[:], tbl_page: u8[:], prev_idx: u8[:], interior: u8[:]) -> bool {
    var pages: i64[32] = [0; 32];
    var slots: i64[32] = [0; 32];
    pages[0] = if table { root_page } else { root_page + 1 };
    var depth = 0;
    var level = -1;
    var row = Row {};
    var cur_off: i64[5] = [0; 5];
    let arity = key_arity(root_page);
    var tvals: Value[12] = [Value {}; 12];
    var hc = TableHdrCache {};
    var st = IndexWalkState {};
    while depth >= 0 {
        let n = pages[depth];
        let step = slots[depth];
        let use_cached = step > 0 && depth < 4;
        let data = if use_cached { interior[depth * PAGE_SIZE..(depth + 1) * PAGE_SIZE] } else { s.fetch(n) };
        if data.len != PAGE_SIZE { return false; }
        let leaf = data[0] == (if table { 13 } else { 10 });
        if leaf {
            if level < 0 { level = depth; }
            if depth != level { return false; }
            if table {
                if !audit_table_leaf(s, a, n, root_page, depth == 0, arity, spans, hc, tvals[..], row) { return false; }
                depth -= 1;
                continue;
            }
            if step == 0 && !audit_node(data, false, depth == 0, spans) { return false; }
            let count: i64 = binary::u16be(data, 3);
            if a.key_ready && count <= a.count {
                let fast_rc = audit_index_leaf_fast(data, arity, st, prev_idx, count);
                if fast_rc < 0 { return false; }
                if fast_rc == 1 {
                    a.count -= count;
                    depth -= 1;
                    continue;
                }
            }
            idx_page[..].move_from(data);
            if !audit_index_leaf(s, a, arity, st, idx_page, tbl_page, prev_idx, row, count) { return false; }
            depth -= 1;
            continue;
        }
        if step == 0 {
            if !audit_node(data, table, depth == 0, spans) { return false; }
            if depth < 4 {
                interior[depth * PAGE_SIZE..(depth + 1) * PAGE_SIZE].move_from(data);
            }
        }
        let count: i64 = binary::u16be(data, 3);
        let slot = step / 2;
        if step > 2 * count {
            depth -= 1;
            continue;
        }
        slots[depth] += 1;
        let off: i64 = if slot == count { 8 } else { binary::u16be(data, 12 + 2 * slot) };
        if step % 2 == 0 {
            let child: i64 = binary::u32be(data, off);
            if depth + 1 >= pages.len || !own(a, child) { return false; }
            depth += 1;
            pages[depth] = child;
            slots[depth] = 0;
        } else if table {
            var pos = off + 4;
            let bound, ok = read_varint(data, pos);
            if !ok || bound < a.prior { return false; }
            a.prior = bound;
        } else {
            var pos = off + 4;
            let size, ok = read_varint(data, pos);
            if !ok || size <= 0 || size > 1002 || size > PAGE_SIZE - pos || a.count <= 0 { return false; }
            idx_page[..size].move_from(data[pos..pos + size]);
            let irec = idx_page[..size];
            var shdr: i64 = 0;
            let id = decode_index_key(irec, arity, cur_off[..], shdr);
            if id <= 0 { return false; }
            if a.key_ready && shdr > 0 {
                let klen = cur_off[arity] - shdr;
                let kcodes: u32 = if arity == 3 { binary::u32le(irec, 0) >> 8 } else { binary::u32le(irec, 1) };
                if !audit_key_cache_match(id, kcodes, irec[shdr..shdr + klen], st.row_cursor) { return false; }
            } else {
                if !audit_lookup_match(s, a, id, arity, irec, cur_off[..], shdr, tbl_page, st.tbl_num, st.tbl_leaf_idx, st.tbl_slot, row) { return false; }
                st.tbl_count = binary::u16be(tbl_page, 3);
            }
            if st.has_last && !audit_key_less(prev_idx[..st.prev_len], st.prev_off[..], irec, cur_off[..], arity) { return false; }
            prev_idx[..size].move_from(irec);
            st.prev_len = size;
            st.prev_shdr = shdr;
            st.prev_klen = if shdr > 0 { cur_off[arity] - shdr } else { 0 };
            st.prev_codes = if shdr > 0 && arity == 3 && size >= 4 { binary::u32le(irec, 0) }
                else if shdr > 0 && arity == 4 && size >= 5 { binary::u32le(irec, 1) } else { 0 };
            st.prev_offs_ready = true;
            for vi in arity + 1 { st.prev_off[vi] = cur_off[vi]; }
            st.has_last = true;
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
    a.seen.resize(pages, 0);
    var spans: u32[1024] = [0; 1024];
    var idx_page: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    var tbl_page: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    var prev_idx: u8[1024] = [0; 1024];
    var interior: u8[4 * PAGE_SIZE] = [0; 4 * PAGE_SIZE];
    if !audit_free(s, a) { return false; }
    let floor = s.fetch(2);
    if !audit_node(floor, true, true, spans[..]) || floor[0] != 13 || binary::u16be(floor, 3) != 1 || !local_cells(floor) { return false; }
    for root_page in [3, 5, 7, 9, 11] {
        a.leaves.clear();
        audit_kcount = 0;
        audit_klen = 0;
        audit_koffs[0] = 0;
        a.key_ready = true;
        a.prior = 0;
        if !audit_walk(s, a, root_page, true, spans[..], idx_page[..], tbl_page[..], prev_idx[..], interior[..])
            || !audit_walk(s, a, root_page, false, spans[..], idx_page[..], tbl_page[..], prev_idx[..], interior[..]) { return false; }
    }
    for i in 12..pages { if a.seen[i] == 0 { return false; } }
    return true;
}
