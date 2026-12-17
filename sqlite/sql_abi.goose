// Exact memory64 scalar entry points. Addresses live only for this call.
namespace ddsql;
import sqlite.sql_owner;
import std;
extern fn address(data: const u8[:]) -> i64 = "dd_address";
extern fn copy_in(dst: u8[:], ptr: i64) = "dd_copy_in";
extern fn copy_out(ptr: i64, src: const u8[:]) = "dd_copy_out";

export fn owned_sql_open(ptr: i64, n: i64) -> i64 {
    if n < 1 || n > 247 { return -1; }
    var buf: u8[247] = [0;247];
    copy_in(buf[..n],ptr);
    return open(buf[..n]);
}

export fn owned_dd_db_close(db: i64) { close(db); }

export fn owned_sql_prepare(db: i64, ptr: i64, n: i64) -> i64 {
    if n < 1 || n > 512 { return -1; }
    var buf: u8[512] = [0;512];
    copy_in(buf[..n],ptr);
    return prepare(db,buf[..n]);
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

export fn owned_sql_bind_number(stmt: i64, index: i64, tag: i64, v: i64) -> i64 {
    let i = parameter_slot(stmt,index);
    if i < 0 || (tag != 0 && tag != 1) { return -1; }
    var param = Parameter { tag: tag, number: v, .. };
    if tag == 1 && (pool[i].plan == Plan.MemoryVersion || pool[i].plan == Plan.KvValue) {
        var text: u8[>..] = [];
        format(text,v);
        for b,j in text { param.text[j] = b; }
        param.length = text.len;
    }
    pool[i].params[index-1] = param;
    return 0;
}

export fn owned_sql_bind_bytes(stmt: i64, index: i64, tag: i64, ptr: i64, n: i64) -> i64 {
    let i = parameter_slot(stmt,index);
    if i < 0 || (tag != 3 && tag != 4) || n < 0 || n > 4096 { return -1; }
    if n > 256 && pool[i].plan == Plan.MemoryVersion { return -1; }
    var param = Parameter { tag: tag, length: n, .. };
    if n > 0 { copy_in(param.text[..n],ptr); }
    if tag == 3 && !sqlite::valid_utf8(param.text[..n]) { return -1; }
    pool[i].params[index-1] = param;
    return 0;
}

export fn owned_sql_columns(stmt: i64) -> i64 {
    let i = borrower(stmt);
    if i < 0 { return -1; }
    let p = pool[i].plan;
    return if p == Plan.Floor || p == Plan.KvValue || p == Plan.MemoryVersion || p == Plan.Wal || p == Plan.Full || p == Plan.Foreign { 1 } else { 0 };
}

export fn owned_sql_next(stmt: i64) -> i64 {
    let i = borrower(stmt);
    if i < 0 { return -1; }
    return advance(pool[i]);
}

export fn owned_sql_type(stmt: i64, col: i64) -> i64 {
    let i = row(stmt,col);
    if i < 0 { return -1; }
    if pool[i].plan == Plan.KvValue { return 4; }
    return if pool[i].plan == Plan.Wal { 3 } else { 1 };
}

export fn owned_sql_number(stmt: i64, col: i64) -> i64 {
    let i = row(stmt,col);
    if i < 0 { return -1; }
    if pool[i].plan == Plan.KvValue { return -1; }
    return pool[i].value;
}

export fn owned_sql_size(stmt: i64, col: i64) -> i64 {
    let i = row(stmt,col);
    if i < 0 { return -1; }
    if pool[i].plan == Plan.KvValue { return pool[i].blob_len; }
    var buf: u8[20] = [0;20];
    return bytes(i,buf[..]);
}

export fn owned_sql_copy(stmt: i64, col: i64, ptr: i64, n: i64) -> i64 {
    let i = row(stmt,col);
    if i < 0 { return -1; }
    if pool[i].plan == Plan.KvValue {
        if n != pool[i].blob_len { return -1; }
        if n > 0 { copy_out(ptr,pool[i].blob[..n]); }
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
