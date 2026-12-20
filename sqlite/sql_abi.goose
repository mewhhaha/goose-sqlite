// Exact memory64 scalar entry points. Addresses live only for this call.
namespace ddsql;
import sqlite.sql_owner;
import sqlite.sql_control;
import sqlite.sql_checkpoint;
import std;
import sqlite.wal;
extern fn address(data: const u8[:]) -> i64 = "dd_address";
extern fn copy_in(dst: u8[:], ptr: i64) = "dd_copy_in";
extern fn copy_out(ptr: i64, src: const u8[:]) = "dd_copy_out";

// Same memory64 address lowering as address(), for a mutable word
// buffer. WebAssembly memory is little endian. No address outlives copy.
extern fn word_address(words: u64[:]) -> i64 = "dd_word_address";
struct WordChecksum {
    words: u64[512] = [0;512],
    other: u64[512] = [0;512],
}
var word_reader = WordChecksum {};
var prep_buf: u8[512] = [0;512];

// Fast 64-bit word comparison via memory.copy into aligned u64[512] buffers.
fn equal_bytes(reader: WordChecksum&, a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var pos: i64 = 0;
    let n = a.len;
    while n - pos >= 4096 {
        copy_out(word_address(reader.words[..]),a[pos..pos+4096]);
        copy_out(word_address(reader.other[..]),b[pos..pos+4096]);
        var i: i64 = 0;
        while i < 512 {
            if ((reader.words[i] ^ reader.other[i]) | (reader.words[i+1] ^ reader.other[i+1])
                | (reader.words[i+2] ^ reader.other[i+2]) | (reader.words[i+3] ^ reader.other[i+3])) != 0 {
                return false;
            }
            i += 4;
        }
        pos += 4096;
    }
    let rem = n - pos;
    let q = rem / 8;
    if q > 0 {
        let bytes = q * 8;
        copy_out(word_address(reader.words[..q]),a[pos..pos+bytes]);
        copy_out(word_address(reader.other[..q]),b[pos..pos+bytes]);
        var i: i64 = 0;
        while i + 4 <= q {
            if ((reader.words[i] ^ reader.other[i]) | (reader.words[i+1] ^ reader.other[i+1])
                | (reader.words[i+2] ^ reader.other[i+2]) | (reader.words[i+3] ^ reader.other[i+3])) != 0 {
                return false;
            }
            i += 4;
        }
        while i < q {
            if reader.words[i] != reader.other[i] { return false; }
            i += 1;
        }
        pos += bytes;
    }
    while pos < n {
        if a[pos] != b[pos] { return false; }
        pos += 1;
    }
    return true;
}

fn equal_leaf(reader: WordChecksum&, a: const u8[:], b: const u8[:]) -> bool {
    return a.len == 3996 && b.len == 3996 && equal_bytes(reader,a,b);
}

fn checksum_page(reader: WordChecksum&, sum: sqlite::WalSum&, data: const u8[:]) {
    if sum.big || data.len != reader.words.len*8 {
        sqlite::accumulate(sum,data);
        return;
    }
    copy_out(word_address(reader.words[..]),data);
    var a: i64 = sum.a;
    var b: i64 = sum.b;
    // Eight pairs at a time. Modulo 2^32 commutes with addition.
    // Starting below 2^32, each update is at most three times the
    // preceding maximum, so even 16 updates stay below 2^58.
    for i in 64 {
        let k = i*8;
        let pair0 = reader.words[k];
        let pair1 = reader.words[k+1];
        let pair2 = reader.words[k+2];
        let pair3 = reader.words[k+3];
        let pair4 = reader.words[k+4];
        let pair5 = reader.words[k+5];
        let pair6 = reader.words[k+6];
        let pair7 = reader.words[k+7];
        if (pair0|pair1|pair2|pair3|pair4|pair5|pair6|pair7) == 0 {
            // All sixteen input words were read and are zero. Apply
            // [[1,1],[1,2]]^8 to the carry from the preceding block.
            let prior = a;
            a = 610*a+987*b;
            b = 987*prior+1597*b;
        } else {
            a = a+b+(pair0 as! u32);
            b = b+a+((pair0 >> 32) as u32);
            a = a+b+(pair1 as! u32);
            b = b+a+((pair1 >> 32) as u32);
            a = a+b+(pair2 as! u32);
            b = b+a+((pair2 >> 32) as u32);
            a = a+b+(pair3 as! u32);
            b = b+a+((pair3 >> 32) as u32);
            a = a+b+(pair4 as! u32);
            b = b+a+((pair4 >> 32) as u32);
            a = a+b+(pair5 as! u32);
            b = b+a+((pair5 >> 32) as u32);
            a = a+b+(pair6 as! u32);
            b = b+a+((pair6 >> 32) as u32);
            a = a+b+(pair7 as! u32);
            b = b+a+((pair7 >> 32) as u32);
        }
        a = a & 0xffffffff;
        b = b & 0xffffffff;
    }
    sum.a = a as u32;
    sum.b = b as u32;
}

export fn owned_sql_open(ptr: i64, n: i64) -> i64 {
    if n < 1 || n > 247 { return -1; }
    var buf: u8[247] = [0;247];
    copy_in(buf[..n],ptr);
    return open(buf[..n]);
}

export fn owned_dd_db_checkpoint(db: i64) -> i64 {
    let i = owner(db);
    if i < 0 { return -1; }
    return checkpoint_owner(pool[i]);
}

export fn owned_dd_db_close(db: i64) { close(db); }

export fn owned_sql_prepare(db: i64, ptr: i64, n: i64) -> i64 {
    if n < 1 || n > 512 { return -1; }
    copy_in(prep_buf[..n],ptr);
    return prepare(db,prep_buf[..n]);
}

export fn owned_sql_finish(stmt: i64) {
    let i = borrower(stmt);
    if i >= 0 { let _ = finish_on(pool[i].db,stmt); }
}

export fn owned_sql_parameters(stmt: i64) -> i64 {
    let i = borrower(stmt);
    if i < 0 { return -1; }
    return parameters(pool[i].plan);
}

fn clear_param_tail(p: Parameter&, keep: i64) {
    let old = p.length;
    if old > keep && old <= 4096 {
        let lo = if keep > 0 { keep } else { 0 };
        p.text[lo..old].move_from(pager_linux::ZERO_BLOCK[..old-lo]);
    }
}

export fn owned_sql_bind_number(stmt: i64, index: i64, tag: i64, v: i64) -> i64 {
    let i = parameter_slot(stmt,index);
    if i < 0 || (tag != 0 && tag != 1) { return -1; }
    let slot = index - 1;
    var n: i64 = -1;
    if tag == 1 && (pool[i].plan == Plan.MemoryVersion || pool[i].plan == Plan.Point || pool[i].plan == Plan.Get || pool[i].plan == Plan.Prefix || pool[i].plan == Plan.KvValue) {
        var text: u8[>..] = [];
        format(text,v);
        n = text.len;
        if n > 0 { pool[i].params[slot].text[..n].move_from(text[..]); }
    }
    clear_param_tail(pool[i].params[slot],n);
    pool[i].params[slot].tag = tag;
    pool[i].params[slot].number = v;
    pool[i].params[slot].length = n;
    return 0;
}

export fn owned_sql_bind_bytes(stmt: i64, index: i64, tag: i64, ptr: i64, n: i64) -> i64 {
    let i = parameter_slot(stmt,index);
    if i < 0 || (tag != 3 && tag != 4) || n < 0 { return -1; }
    let slot = index - 1;
    // Cache writes return no fields. Borrow their statement arena for the
    // body, without reserving half a MiB on every shard connection.
    if tag == 4 && pool[i].plan == Plan.CachePut && index == 5 && n > pool[i].blob.len {
        if n > sqlite::MAX_CACHE_BODY { return -1; }
        let rslot = pool[i].projection;
        release_bytes(rslot);
        let start = result_bytes.len;
        results[rslot].base = start;
        results[rslot].used = n;
        result_bytes.resize(start+n,0);
        copy_in(result_bytes[start..],ptr);
        clear_param_tail(pool[i].params[slot],0);
        pool[i].params[slot].tag = tag;
        pool[i].params[slot].number = 0;
        pool[i].params[slot].length = n;
        return 0;
    }
    // These write plans bind exactly one BLOB and return no rows. Use
    // the statement-owned result buffer until step copies the input.
    if tag == 4 && ((pool[i].plan == Plan.Upsert && index == 4)
        || ((pool[i].plan == Plan.CachePut || pool[i].plan == Plan.StatePut) && index == 5)) {
        if n > pool[i].blob.len { return -1; }
        if n > 0 { copy_in(pool[i].blob[..n],ptr); }
        clear_param_tail(pool[i].params[slot],0);
        pool[i].params[slot].tag = tag;
        pool[i].params[slot].number = 0;
        pool[i].params[slot].length = n;
        return 0;
    }
    // History owns the empty transaction arena until the encoded row
    // is materialized. Borrow its tail only for a large source binding.
    if n > 4096 {
        if pool[i].plan != Plan.History || tag != 3 || index != 3 || n > sqlite::MAX_SOURCE
            || pool[i].write_slot < 0 || writes[pool[i].write_slot].used != 0 { return -1; }
        let start = writes[pool[i].write_slot].data.len-n;
        var source: u8[>..] = [];
        source.resize(n,0);
        copy_in(source[..],ptr);
        if !sqlite::valid_utf8(source[..]) { return -1; }
        writes[pool[i].write_slot].data[start..].move_from(source[..]);
        writes[pool[i].write_slot].scratch = max(n,writes[pool[i].write_slot].scratch);
        clear_param_tail(pool[i].params[slot],0);
        pool[i].params[slot].tag = tag;
        pool[i].params[slot].number = 0;
        pool[i].params[slot].length = n;
        return 0;
    }
    if n > 256 && pool[i].plan == Plan.MemoryVersion { return -1; }
    let old = pool[i].params[slot].length;
    if n > 0 { copy_in(pool[i].params[slot].text[..n],ptr); }
    if tag == 3 && !sqlite::valid_utf8(pool[i].params[slot].text[..n]) {
        // Restore cleanliness of overwritten bytes before rejecting.
        let wipe = if old > n && old <= 4096 { old } else { n };
        if wipe > 0 { pool[i].params[slot].text[..wipe].move_from(pager_linux::ZERO_BLOCK[..wipe]); }
        pool[i].params[slot].length = -1;
        pool[i].params[slot].tag = -1;
        return -1;
    }
    clear_param_tail(pool[i].params[slot],n);
    pool[i].params[slot].tag = tag;
    pool[i].params[slot].number = 0;
    pool[i].params[slot].length = n;
    return 0;
}

export fn owned_sql_columns(stmt: i64) -> i64 {
    let i = borrower(stmt);
    if i < 0 { return -1; }
    let p = pool[i].plan;
    if pool[i].width != 0 { return pool[i].width; }
    if p == Plan.Point || p == Plan.Get { return 2; }
    return if maximum(p) || p == Plan.Increment || p == Plan.Floor || p == Plan.KvValue || p == Plan.MemoryVersion || p == Plan.Wal || p == Plan.Full || p == Plan.Foreign { 1 } else { 0 };
}

export fn owned_sql_next(stmt: i64) -> i64 {
    let i = borrower(stmt);
    if i < 0 { return -1; }
    return advance(pool[i]);
}

export fn owned_sql_type(stmt: i64, col: i64) -> i64 {
    let i = row(stmt,col);
    if i < 0 { return -1; }
    if pool[i].width != 0 {
        let slot = pool[i].projection;
        let field = results[slot].fields[results[slot].offset+col];
        return field.tag;
    }
    if col == 1 { return if pool[i].blob_len < 0 { 0 } else { 4 }; }
    if pool[i].plan == Plan.KvValue { return 4; }
    return if pool[i].plan == Plan.Wal || pool[i].plan == Plan.Get { 3 } else { 1 };
}

export fn owned_sql_number(stmt: i64, col: i64) -> i64 {
    let i = row(stmt,col);
    if i < 0 { return -1; }
    if pool[i].width != 0 {
        let slot = pool[i].projection;
        let field = results[slot].fields[results[slot].offset+col];
        return if field.tag == 1 { field.number } else { -1 };
    }
    if col == 1 || pool[i].plan == Plan.KvValue || pool[i].plan == Plan.Get { return -1; }
    return pool[i].value;
}

export fn owned_sql_size(stmt: i64, col: i64) -> i64 {
    let i = row(stmt,col);
    if i < 0 { return -1; }
    if pool[i].width != 0 {
        let slot = pool[i].projection;
        let field = results[slot].fields[results[slot].offset+col];
        return field.length;
    }
    if col == 1 || pool[i].plan == Plan.KvValue { return pool[i].blob_len; }
    if pool[i].plan == Plan.Get { return pool[i].params[3].length; }
    var buf: u8[20] = [0;20];
    return bytes(i,buf[..]);
}

export fn owned_sql_copy(stmt: i64, col: i64, ptr: i64, n: i64) -> i64 {
    let i = row(stmt,col);
    if i < 0 { return -1; }
    if pool[i].width != 0 {
        let slot = pool[i].projection;
        let field = results[slot].fields[results[slot].offset+col];
        if n < 0 || n != field.length { return -1; }
        if n > 0 { copy_out(ptr,field_data(results[slot],field)); }
        return 0;
    }
    if col == 1 || pool[i].plan == Plan.KvValue {
        if n < 0 || n != pool[i].blob_len { return -1; }
        if n > 0 { copy_out(ptr,pool[i].blob[..n]); }
        return 0;
    }
    if pool[i].plan == Plan.Get {
        if n < 0 || n != pool[i].params[3].length { return -1; }
        if n > 0 { copy_out(ptr,pool[i].params[3].text[..n]); }
        return 0;
    }
    var buf: u8[20] = [0;20];
    if n != bytes(i,buf[..]) { return -1; }
    copy_out(ptr,buf[..n]);
    return 0;
}

export fn owned_sql_changes(stmt: i64) -> i64 {
    let i = borrower(stmt);
    return if i < 0 { -1 } else { pool[i].changes };
}

export fn owned_sql_observer(db: i64) -> i64 {
    let i = owner(db);
    if i < 0 { return -1; }
    let ok = observe(pool[i].observer,pool[i].reader,pool[i].dir,pool[i].name[..pool[i].name_len]);
    return if ok { db } else { -1 };
}

export fn owned_sql_pending_write(db: i64, delta: i64) {
    let i = owner(db);
    if i >= 0 { register_write(pool[i].observer,delta); }
}

export fn owned_sql_version(observer: i64) -> i64 {
    let i = owner(observer);
    if i < 0 { return -1; }
    return sample(pool[i].observer);
}

// DD's single executor linearizes these transitions. The low bit is
// lent to one local point reader. The scheduler registers its callback
// (+2) before releasing a transferred bit so nobody can jump the queue.
export fn owned_sql_memory_pending(db: i64, delta: i64) {
    let i = owner(db);
    if i < 0 { return; }
    let n = pool[i].memory;
    if delta == 1 && n >= 0 && n < 2147483646 { pool[i].memory = n+2; return; }
    if delta == -1 && n >= 2 { pool[i].memory = n-2; return; }
    // The void ABI cannot report a broken registration sequence.
    // Refuse local pins and callback admission until this ID is retired.
    pool[i].memory = -1;
}

export fn owned_sql_memory_pinned(db: i64) -> i64 {
    let i = owner(db);
    if i < 0 || pool[i].memory < 0 { return 1; }
    return pool[i].memory & 1;
}

export fn owned_sql_memory_try_pin(db: i64) -> i64 {
    let i = owner(db);
    if i < 0 || pool[i].memory != 0 || pool[i].observer.failed { return 0; }
    pool[i].memory = 1;
    return 1;
}

export fn owned_sql_memory_unpin(db: i64) -> i64 {
    let i = owner(db);
    if i < 0 { return 0; }
    let n = pool[i].memory;
    if n < 1 || (n & 1) == 0 { pool[i].memory = -1; return 0; }
    pool[i].memory = n-1;
    return if n > 1 { 1 } else { 0 };
}
