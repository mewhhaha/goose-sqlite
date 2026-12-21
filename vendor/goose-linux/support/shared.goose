
// Private trusted host only. The application receives a generation-checked
// token, never a native address. One private metadata page per owning runner,
// inherited copy-on-write across fork. A busy registry never spins.
extern fn gl_slot() -> i64;
extern fn sys_gl_map(base: i64, len: i64, prot: i64, flags: i64, fd: i64, offset: i64) -> i64;

fn gl_registry() -> i64 {
    let at = gl_slot();
    let live = buffer_get(at);
    if live != 0 { return live; }
    let page = alloc_buffer(4096);
    if page < 0 { return page; }
    let winner = buffer_cas(at,0,page as u64);
    if winner == 0 { return page; }
    let _ = free_buffer(page,4096);
    return winner as i64;
}

// Reserve the first slot for the lock. Each entry holds token, base,
// mapped length and access mode. Never recycle a generation.
fn gl_open(reg: i64, fd: i64, offset: i64, length: i64, write: i64) -> i64 {
    if fd < 0 || fd > 2147483647 { return -9; }
    if length <= 0 || length > 1073741824 || offset < 0 || offset > 9223372036854775807-length ||
        ((length|offset)&4095) != 0 || (write != 0 && write != 1) { return -22; }
    var stat: i64[18] = [0;18];
    let rc = sys_fstat(fd,stat);
    if rc < 0 { return rc; }
    if (stat[3]&0xf000) != 0x8000 || offset+length > stat[6] { return -22; }
    for i in 1..128 {
        let p = reg+32*i;
        if buffer_get(p+8) != 0 { continue; }
        let old = buffer_get(p);
        if old > 9223372036854775679 { continue; }
        let token = if old == 0 { i } else { old+128 };
        let base = sys_gl_map(0,length,1+2*write,1,fd,offset); // MAP_SHARED
        if base < 0 { return base; }
        if base <= 4096 { let _ = free_buffer(base,length); return -12; }
        buffer_set(p,token);
        buffer_set(p+8,base);
        buffer_set(p+16,length);
        buffer_set(p+24,write);
        let rwlen = length | (if write == 1 { length << 32 } else { 0 });
        buffer_set(reg+24,0);
        buffer_set(reg+16,base);
        buffer_set(reg+8,token);
        buffer_set(reg+24,rwlen);
        return token;
    }
    return -24;
}

fn gl_entry(reg: i64, token: i64) -> i64 {
    if token <= 0 || (token&127) == 0 { return 0; }
    let p = reg+32*(token&127);
    if buffer_get(p+8) == 0 || buffer_get(p) != token { return 0; }
    return p;
}

fn gl_access(reg: i64, op: i64, token: i64, offset: i64, value: i64) -> i64 {
    let p = gl_entry(reg,token);
    if p == 0 { return -9; }
    let base = buffer_get(p+8);
    let length = buffer_get(p+16);
    if op == 1 {
        if buffer_get(reg+8) == token {
            buffer_set(reg+24,0);
            buffer_set(reg+8,0);
            buffer_set(reg+16,0);
        }
        let rc = free_buffer(base,length);
        if rc == 0 { buffer_set(p+8,0); }
        return rc;
    }
    if offset < 0 || offset > length-4 || (offset&3) != 0 { return -22; }
    if op == 2 {
        let v = wt_view_atomic(base,offset as u64,4,0,0,0);
        view_fence();
        return v as i64;
    }
    if op != 3 || value < 0 || value > 4294967295 { return -22; }
    if buffer_get(p+24) == 0 { return -13; }
    view_fence();
    let _ = wt_view_atomic(base,offset as u64,4,1,value as u64,0);
    return 0;
}

export fn gl_shared(op: i64, id: i64, offset: i64, size: i64, value: i64) -> i64 {
    if op == 4 { view_fence(); return 0; }
    let reg = gl_registry();
    if reg < 0 { return reg; }
    if buffer_cas(reg,0,1) != 0 { return -16; }
    let rc = if op == 0 { gl_open(reg,id,offset,size,value) } else { gl_access(reg,op,id,offset,value) };
    let _ = buffer_cas(reg,1,0);
    return rc;
}

// A bounded byte copy is ordered but need not be atomic. The caller owns
// the file lock protocol and retries inconsistent multiword snapshots.
fn gl_copy_locked(reg: i64, ptr: i64, size: i64, token: i64, offset: i64, write: i64) -> i64 {
    let p = gl_entry(reg,token);
    if p == 0 { return -9; }
    let base = buffer_get(p+8);
    let length = buffer_get(p+16);
    if offset < 0 || size < 0 || size > 65536 || offset > length-size { return -22; }
    if write != 0 && write != 1 { return -22; }
    if write == 1 && buffer_get(p+24) == 0 { return -13; }
    if size == 0 { return 0; }
    if write == 1 { view_fence(); }
    let rc = wt_store_sync_page(ptr,size,base+offset,write);
    if write == 0 { view_fence(); }
    return rc;
}

export fn gl_region_copy(ptr: i64, size: i64, token: i64, offset: i64, write: i64) -> i64 {
    let reg = gl_registry();
    if reg < 0 { return reg; }
    if buffer_cas(reg,0,1) != 0 { return -16; }
    let rc = gl_copy_locked(reg,ptr,size,token,offset,write);
    let _ = buffer_cas(reg,1,0);
    return rc;
}

// Portable runner fallbacks for gl_wal_checksum and gl_memeq (x64 uses direct gl_fast_call).
export fn gl_wal_checksum(ptr: i64, size: i64, s0: i64, s1: i64, big: i64) -> i64 {
    guest_check(ptr, size);
    var a: i64 = s0 & 0xffffffff;
    var b: i64 = s1 & 0xffffffff;
    var buf: u8[4096] = [0; 4096];
    var off: i64 = 0;
    let limit = size & ~7;
    while off < limit {
        let rem = limit - off;
        let take = if rem < 4096 { rem } else { 4096 };
        guest_copy(ptr + off, buf[..take]);
        var p: i64 = 0;
        if big == 0 {
            while p < take {
                let x = (buf[p] as i64) | ((buf[p + 1] as i64) << 8) | ((buf[p + 2] as i64) << 16) | ((buf[p + 3] as i64) << 24);
                let y = (buf[p + 4] as i64) | ((buf[p + 5] as i64) << 8) | ((buf[p + 6] as i64) << 16) | ((buf[p + 7] as i64) << 24);
                a = (a + b + x) & 0xffffffff;
                b = (b + a + y) & 0xffffffff;
                p += 8;
            }
        } else {
            while p < take {
                let x = (buf[p + 3] as i64) | ((buf[p + 2] as i64) << 8) | ((buf[p + 1] as i64) << 16) | ((buf[p] as i64) << 24);
                let y = (buf[p + 7] as i64) | ((buf[p + 6] as i64) << 8) | ((buf[p + 5] as i64) << 16) | ((buf[p + 4] as i64) << 24);
                a = (a + b + x) & 0xffffffff;
                b = (b + a + y) & 0xffffffff;
                p += 8;
            }
        }
        off += take;
    }
    return a | (b << 32);
}

export fn gl_memeq(ap: i64, al: i64, bp: i64, bl: i64) -> i64 {
    if al != bl { return 0; }
    if al == 0 { return 1; }
    guest_check(ap, al);
    guest_check(bp, bl);
    if ap == bp { return 1; }
    var ba: u8[4096] = [0; 4096];
    var bb: u8[4096] = [0; 4096];
    var off: i64 = 0;
    while off < al {
        let rem = al - off;
        let take = if rem < 4096 { rem } else { 4096 };
        guest_copy(ap + off, ba[..take]);
        guest_copy(bp + off, bb[..take]);
        for i in take {
            if ba[i] != bb[i] { return 0; }
        }
        off += take;
    }
    return 1;
}
