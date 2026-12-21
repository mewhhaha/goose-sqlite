namespace sqlite;
import binary;

// The ninth byte contributes eight bits, including the low bit of a signed rowid.
inline fn read_varint(data: const u8[:], pos: i64&) -> i64, bool {
    if pos < data.len {
        let first: i64 = data[pos];
        if first < 128 {
            pos += 1;
            return first, true;
        }
        if pos+1 < data.len && data[pos+1] < 128 {
            pos += 2;
            return ((first & 127) << 7) | data[pos-1], true;
        }
    }
    var bits: u64 = 0;
    for i in 9 {
        if pos >= data.len { return 0, false; }
        let b = data[pos];
        pos += 1;
        if i == 8 { return ((bits << 8) | b) as! i64, true; }
        bits = (bits << 7) | (b & 127);
        if b < 128 { return bits as! i64, true; }
    }
    return 0, false;
}

enum Kind { Null, Integer, Real, Text, Blob }

struct Value {
    kind: Kind = Kind.Null,
    integer: i64 = 0,
    real: f64 = 0.0,
    start: i64 = 0,
    end: i64 = 0,
}

// Offsets into the current row's payload survive buffer growth.
root struct Row {
    rowid: i64 = 0,
    overflow: i64 = 0,
    values: Value[>..] = [],
    payload: u8[>..] = [],
}

fn bytes(row: const Row&, v: Value) -> const u8[:] {
    return row.payload[v.start..v.end];
}

// Keep malformed text out of the UTF-8 output while preserving embedded NULs.
// Fast 8-byte ASCII scan handles ordinary keys/encodings with 8x fewer loop steps.
fn valid_utf8(s: const u8[:]) -> bool {
    var i: i64 = 0;
    let n = s.len;
    while i + 8 <= n {
        if (binary::u64le(s, i) & 0x8080808080808080) != 0 { break; }
        i += 8;
    }
    while i < n {
        let b = s[i];
        i += 1;
        if b < 128 { continue; }
        if b < 0xc2 || b > 0xf4 { return false; }
        let k = if b < 0xe0 { 1 } else if b < 0xf0 { 2 } else { 3 };
        if k > n - i { return false; }
        let second = s[i];
        if (b == 0xe0 && second < 0xa0) || (b == 0xed && second >= 0xa0)
            || (b == 0xf0 && second < 0x90) || (b == 0xf4 && second >= 0x90) {
            return false;
        }
        for j in k {
            if (s[i + j] & 0xc0) != 0x80 { return false; }
        }
        i += k;
    }
    return true;
}

// Nonempty SQLite integer body of one to eight bytes.
inline fn signed_integer(data: const u8[:]) -> i64 {
    let n = data.len;
    if n == 1 {
        let b: i64 = data[0];
        return if b < 128 { b } else { b - 256 };
    }
    if n == 2 {
        let v: i64 = ((data[0] as i64) << 8) | (data[1] as i64);
        return if v < 32768 { v } else { v - 65536 };
    }
    if n == 4 {
        let v: i64 = binary::u32be(data, 0);
        return if v < 2147483648 { v } else { v - 4294967296 };
    }
    var bits: u64 = if data[0] < 128 { 0 } else { (-1) as! u64 };
    for b in data { bits = (bits << 8) | b; }
    return bits as! i64;
}

fn decode(row: Row&) -> const u8[:] {
    return decode_fields(row.payload[..],row.values);
}

fn decode_fields(data: const u8[:], fields: Value[>..]&) -> const u8[:] {
    fields.clear();
    var pos = 0;
    let header, ok = read_varint(data, pos);
    if !ok || header < pos || header > data.len { return "bad record header"; }
    var body = header;
    while pos < header {
        if fields.len >= 32767 { return "too many columns"; }
        var code: i64 = data[pos];
        if code < 128 { pos += 1; }
        else {
            let wide,complete = read_varint(data[..header],pos);
            if !complete || wide < 0 { return "bad serial type"; }
            code = wide;
        }
        if code == 10 || code == 11 { return "bad serial type"; }
        let size = if code >= 12 { (code-12)/2 } else if code <= 4 { code }
            else if code == 5 { 6 } else if code <= 7 { 8 } else { 0 };
        if size > data.len - body { return "short record body"; }
        var v = Value { start: body, end: body + size, .. };
        if code >= 12 {
            v.kind = if code % 2 == 0 { Kind.Blob } else { Kind.Text };
            if v.kind == Kind.Text && !valid_utf8(data[body..v.end]) { return "invalid UTF-8"; }
        } else if code == 7 {
            v.kind = Kind.Real;
            let bits = binary::u64be(data, body);
            if ((bits >> 52) & 2047) == 2047 { return "unsupported non-finite REAL"; }
            v.real = binary::f64_of_bits(bits);
        } else if code != 0 {
            v.kind = Kind.Integer;
            if code >= 8 {
                v.integer = code - 8;
            } else {
                v.integer = signed_integer(data[body..v.end]);
            }
        }
        fields.push(v);
        body += size;
    }
    if body != data.len { return "extra record bytes"; }
    return "";
}

// Stack-only record decoder for small fixed-arity lookups (e.g. index keys
// and the single-row state_floor table). Returns decoded field count or -1.
fn decode_fixed(data: const u8[:], fields: Value[:]) -> i64 {
    var pos = 0;
    let header, ok = read_varint(data, pos);
    if !ok || header < pos || header > data.len { return -1; }
    var body = header;
    var count = 0;
    while pos < header {
        if count >= fields.len { return -1; }
        var code: i64 = data[pos];
        if code < 128 { pos += 1; }
        else {
            let wide,complete = read_varint(data[..header],pos);
            if !complete || wide < 0 { return -1; }
            code = wide;
        }
        if code == 10 || code == 11 { return -1; }
        let size = if code >= 12 { (code-12)/2 } else if code <= 4 { code }
            else if code == 5 { 6 } else if code <= 7 { 8 } else { 0 };
        if size > data.len - body { return -1; }
        var v = Value { start: body, end: body + size, .. };
        if code >= 12 {
            v.kind = if code % 2 == 0 { Kind.Blob } else { Kind.Text };
            if v.kind == Kind.Text && !valid_utf8(data[body..v.end]) { return -1; }
        } else if code == 7 {
            v.kind = Kind.Real;
            let bits = binary::u64be(data, body);
            if ((bits >> 52) & 2047) == 2047 { return -1; }
            v.real = binary::f64_of_bits(bits);
        } else if code != 0 {
            v.kind = Kind.Integer;
            if code >= 8 {
                v.integer = code - 8;
            } else {
                v.integer = signed_integer(data[body..v.end]);
            }
        }
        fields[count] = v;
        count += 1;
        body += size;
    }
    if body != data.len { return -1; }
    return count;
}
