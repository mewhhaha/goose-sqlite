namespace sqlite;
import sqlite;
import sqlite.pager;
import std;
import binary;

struct IndexKey {
    parts: (const u8[:])[4],
    arity: i64,
    rowid: i64,
    slot: i64,
}

fn byte_less(a: const u8[:], b: const u8[:]) -> bool {
    for i in 0..min(a.len, b.len) {
        if a[i] != b[i] { return a[i] < b[i]; }
    }
    return a.len < b.len;
}

fn index_less(left: IndexKey, right: IndexKey) -> bool {
    for i in min(left.arity, right.arity) {
        if left.parts[i] != right.parts[i] { return byte_less(left.parts[i], right.parts[i]); }
    }
    return left.arity < right.arity;
}

// SQLite format 4 stores the two small constants entirely in the header.
fn positive_type(n: i64) -> u8 {
    if n <= 1 { return (8 + n) as u8; }
    if n <= 127 { return 1; }
    if n <= 32767 { return 2; }
    if n <= 8388607 { return 3; }
    if n <= 2147483647 { return 4; }
    if n <= 140737488355327 { return 5; }
    return 6;
}

fn positive_body(record: u8[>..]&, n: i64) {
    let code = positive_type(n);
    let width: i64 = match code { 5 => 6, 6 => 8, 8, 9 => 0, _ => code };
    for i in width { record.push((n >> (8 * (width - i - 1))) as! u8); }
}

fn index_record(record: u8[>..]&, item: IndexKey) {
    record.push(0);
    for i in item.arity { write_varint(record, 13 + 2 * item.parts[i].len); }
    record.push(positive_type(item.rowid));
    record[0] = record.len as u8;
    for i in item.arity { record.append(item.parts[i]); }
    positive_body(record, item.rowid);
}

fn clear_leaf(data: u8[:], kind: u8) {
    for i in data.len { data[i] = 0; }
    init_leaf(data, 0);
    data[0] = kind;
}

// The caller already verified the old index against the table. Locate one
// insertion point in that order. Repack only if the free space is fragmented.
fn lower_bound(keys: const IndexKey[:], target: IndexKey) -> i64 {
    var lo = 0;
    var hi = keys.len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if index_less(keys[mid], target) { lo = mid + 1; }
        else { hi = mid; }
    }
    return lo;
}

fn insert_index(data: u8[:], keys: const IndexKey[:], item: IndexKey, lo: i64) -> const u8[:] {
    var record: u8[>..] = [];
    index_record(record, item);
    let err = insert_leaf_at(data, 0, 0, record[..], lo);
    if err != LEAF_FULL || (binary::u16be(data, 1) == 0 && data[7] == 0) {
        return err;
    }
    clear_leaf(data, 10);
    for i in 0..(keys.len + 1) {
        record.clear();
        if i == lo { index_record(record, item); }
        else if i < lo { index_record(record, keys[i]); }
        else { index_record(record, keys[i - 1]); }
        let why = insert_leaf(data, 0, 0, record[..]);
        if why.len != 0 { return why; }
    }
    return "";
}

// Sibling page numbers are independent of key order. A single ownership
// map covers table and index children, including stock interleaved layouts.
fn children(db: Database, root_number: i64, seen: u8[:], leaves: i64[>..]&,
            roots: i64, index: bool, payload_limit: i64 = PAGE_SIZE-35) -> bool {
    if db.pages > seen.len { return false; }
    let root_page = page(db, root_number);
    let kind: u8 = if index { 10 } else { 13 };
    if root_page[0] == kind { return true; }
    let branch: u8 = if index { 2 } else { 5 };
    let count: i64 = binary::u16be(root_page, 3);
    let first: i64 = binary::u16be(root_page, 5);
    if root_page[0] != branch || count == 0 || count+1 > db.pages-roots || first < 12+count*2 || first > PAGE_SIZE {
        return false;
    }
    var previous = 0;
    for i in (count+1) {
        var n: i64 = binary::u32be(root_page, 8);
        var divider = 0;
        if i < count {
            let ptr: i64 = binary::u16be(root_page, 12+2*i);
            if ptr < first || ptr+4 >= PAGE_SIZE { return false; }
            n = binary::u32be(root_page, ptr);
            var offset = ptr+4;
            let key, ok = read_varint(root_page, offset);
            if !ok { return false; }
            if index && (key < 1 || key > 1002 || key > PAGE_SIZE-offset) { return false; }
            divider = key;
        }
        if n <= roots || n > db.pages || seen[n-1] != 0 { return false; }
        seen[n-1] = 1;
        leaves.push(n);
        let leaf = page(db, n);
        let rows: i64 = binary::u16be(leaf, 3);
        let start: i64 = binary::u16be(leaf, 5);
        if leaf[0] != kind || rows == 0 || start < 8+2*rows || start > PAGE_SIZE { return false; }
        for j in rows {
            var pos: i64 = binary::u16be(leaf, 8+2*j);
            if pos < start { return false; }
            let size, complete = read_varint(leaf, pos);
            if index {
                if !complete || size < 1 || size > 1002 || size > PAGE_SIZE-pos { return false; }
                continue;
            }
            let id, good = read_varint(leaf, pos);
            if !complete || !good || size < 1 || size > payload_limit || id <= previous { return false; }
            let local = local_size(PAGE_SIZE,size);
            if local + (if size > local { 4 } else { 0 }) > PAGE_SIZE-pos { return false; }
            previous = id;
        }
        if !index && i < count {
            // A stock deletion can leave the former largest rowid as
            // separator. It is an inclusive bound for this child and
            // strictly below the first key of the following child.
            if divider < previous { return false; }
            previous = divider;
        }
    }
    return true;
}

root struct TreeLayout {
    tables: i64[>..] = [],
    indexes: i64[>..] = [],
}

fn mutable_children(db: Database, table: i64, layout: TreeLayout&) -> bool {
    let roots = if table == 2 { 3 } else { 12 };
    var seen: u8[MAX_PAGER_PAGES] = [0; MAX_PAGER_PAGES];
    return children(db,table,seen[..],layout.tables,roots,false,MAX_MUTABLE_RECORD)
        && children(db,table+1,seen[..],layout.indexes,roots,true);
}

// In-order traversal must consume every sorted key/rowid exactly once.
// Index interior cells contain real entries, unlike rowid table dividers.
fn matches_index(data: const u8[:], offset: i64, item: IndexKey, record: u8[>..]&) -> bool {
    var pos = offset;
    let size, ok = read_varint(data, pos);
    if !ok || size < 1 || size > 1002 || size > data.len-pos { return false; }
    record.clear();
    index_record(record, item);
    return record[..] == data[pos..pos+size];
}

fn check_index(db: Database, number: i64, leaves: const i64[:], keys: const IndexKey[:]) -> bool {
    for i in 1..keys.len {
        if !index_less(keys[i-1], keys[i]) { return false; }
    }
    let root_page = page(db, number);
    var record: u8[>..] = [];
    var next_key = 0;
    for i in max(1, leaves.len) {
        let data = if leaves.len == 0 { root_page } else { page(db, leaves[i]) };
        let count: i64 = binary::u16be(data, 3);
        let first: i64 = binary::u16be(data, 5);
        if data[0] != 10 || first < 8+2*count || first > PAGE_SIZE || count > keys.len-next_key {
            return false;
        }
        for j in count {
            let ptr: i64 = binary::u16be(data, 8+2*j);
            if ptr < first || !matches_index(data, ptr, keys[next_key], record) { return false; }
            next_key += 1;
        }
        if i+1 < leaves.len {
            let ptr: i64 = binary::u16be(root_page, 12+2*i);
            if next_key >= keys.len || !matches_index(root_page, ptr+4, keys[next_key], record) {
                return false;
            }
            next_key += 1;
        }
    }
    return next_key == keys.len;
}

// Prefix sums count the cell, payload-length varint and two-byte pointer.
// For k leaves and j records, pick a promoted record i followed by a
// nonempty final leaf (i,j). The preceding k-1 leaves own [0,i).
// Minimize root bytes so a few long text keys cannot force an avoidable
// overflow. Maintain a sliding minimum over the feasible divider range.
fn partition_index(prefix: const i64[:], minimum: i64, limit: i64, cuts: i64[>..]&) -> bool {
    let n = prefix.len-1;
    if limit < 2 || n < 3 { return false; }
    let stride = n+1;
    var cost: i64[>..] = [];
    var parent: i64[>..] = [];
    var queue: i64[>..] = [];
    // Only the preceding level contributes to the next cost. Retain
    // predecessor rows only for attempted levels, independent of unused
    // space in the file. k leaves require at least 2*k-1 entries.
    cost.resize(2*stride, PAGE_SIZE+1);
    queue.resize(stride, 0);
    for j in 1..stride {
        if prefix[j] <= PAGE_SIZE-8 { cost[stride+j] = 12; }
    }
    let levels = min(limit,(n+1)/2);
    for k in 2..(levels+1) {
        parent.resize((k-1)*stride,0);
        let current = (k%2)*stride;
        for j in stride { cost[current+j] = PAGE_SIZE+1; }
        var head = 0;
        var tail = 0;
        let prev = stride-current;
        for j in 3..stride {
            let i = j-2;
            let candidate = cost[prev+i]+4+prefix[i+1]-prefix[i];
            if candidate <= PAGE_SIZE {
                while tail > head {
                    let last = queue[tail-1];
                    if cost[prev+last]+4+prefix[last+1]-prefix[last] <= candidate { break; }
                    tail -= 1;
                }
                queue[tail] = i;
                tail += 1;
            }
            while head < tail && prefix[j]-prefix[queue[head]+1] > PAGE_SIZE-8 { head += 1; }
            if head < tail {
                let best = queue[head];
                cost[current+j] = cost[prev+best]+4+prefix[best+1]-prefix[best];
                parent[(k-2)*stride+j] = best;
            }
        }
        if k >= minimum && cost[current+n] <= PAGE_SIZE {
            cuts.resize(k, n);
            var level = k;
            while level > 1 {
                cuts[level-2] = parent[(level-2)*stride+cuts[level-1]];
                level -= 1;
            }
            return true;
        }
    }
    return false;
}

fn pack_index(tx: ChangeSet&, root_page: i64, keys: const IndexKey[:], leaves: const i64[:]) -> const u8[:] {
    var prefix: i64[>..] = [0];
    var record: u8[>..] = [];
    for key in keys {
        record.clear();
        index_record(record, key);
        if record.len > 1002 { return "record needs overflow pages"; }
        let width = record.len + (if record.len < 128 { 3 } else { 4 });
        let total = prefix[prefix.len-1] + width;
        prefix.push(total);
    }
    // With no reserved siblings a merge can collapse the entire index.
    if leaves.len == 0 && prefix[keys.len] <= PAGE_SIZE-8 {
        let root_data = edit(tx,root_page);
        clear_leaf(root_data,10);
        for key in keys {
            record.clear();
            index_record(record,key);
            let err = insert_leaf(root_data,0,0,record[..]);
            if err.len != 0 { return err; }
        }
        return "";
    }
    var cuts: i64[>..] = [];
    let limit = leaves.len + MAX_PAGER_PAGES - tx.db.pages - tx.added + tx.free.count;
    if !partition_index(prefix[..], leaves.len, limit, cuts) { return if root_page == 4 { "KV index page limit" } else { "cache index page limit" }; }
    // Build the interior page separately so allocation cannot invalidate a
    // borrowed dirty-page slice. Each divider is absent from both leaves.
    var branch: u8[PAGE_SIZE] = [0; PAGE_SIZE];
    branch[0] = 2;
    put16(branch[..], 3, cuts.len-1);
    var end = PAGE_SIZE;
    var start = 0;
    var size: u8[>..] = [];
    for stop, i in cuts {
        let n = if i < leaves.len { leaves[i] } else { allocate_page(tx) };
        if n == 0 || stop <= start { return "invalid index leaf"; }
        let data = edit(tx, n);
        clear_leaf(data, 10);
        for j in start..stop {
            record.clear();
            index_record(record, keys[j]);
            let err = insert_leaf(data, 0, 0, record[..]);
            if err.len != 0 { return err; }
        }
        if stop == keys.len {
            put32(branch[..], 8, n);
        } else {
            record.clear();
            index_record(record, keys[stop]);
            size.clear();
            write_varint(size, record.len);
            end -= 4+size.len+record.len;
            if end < 12+2*(cuts.len-1) { return "index root full"; }
            put16(branch[..], 12+2*i, end);
            put32(branch[..], end, n);
            copy_from(branch[end+4..end+4+size.len], size[..]);
            copy_from(branch[end+4+size.len..end+4+size.len+record.len], record[..]);
        }
        start = stop+1;
    }
    put16(branch[..], 5, end);
    copy_from(edit(tx,root_page),branch[..]);
    return "";
}
