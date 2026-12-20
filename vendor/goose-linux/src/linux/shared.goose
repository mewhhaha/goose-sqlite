namespace linux;

import linux.file;

// Owned MAP_SHARED region. Do not copy. Serialize unmap with all users.
// Keep the backing file at least offset+length bytes long while mapped.
struct Region { token: i64 = 0 }

extern fn shared_op(op: i64, id: i64, offset: i64, length: i64, value: i64) -> i64 = "gl_shared";

fn map_shared(file: const File&, offset: i64, length: i64, writable: bool, region: Region&) -> i64 {
    if region.token != 0 { return -16; }
    let token = shared_op(0,file.handle-1,offset,length,if writable { 1 } else { 0 });
    if token < 0 { return token; }
    region.token = token;
    return 0;
}

fn unmap(region: Region&) -> i64 {
    let rc = shared_op(1,region.token,0,0,0);
    if rc == 0 { region.token = 0; }
    return rc;
}

// Native endian aligned 32-bit lanes. Offset is in bytes. A negative
// load is an errno, all uint32 values are returned losslessly.
inline fn load_acquire(region: const Region&, offset: i64) -> i64 {
    return shared_op(2,region.token,offset,0,0);
}

inline fn store_release(region: const Region&, offset: i64, value: u32) -> i64 {
    return shared_op(3,region.token,offset,0,value as i64);
}

inline fn shared_barrier() { let _ = shared_op(4,0,0,0,0); }

// Transfer up to 64 KiB. These ordered copies are not atomic. Use the
// consumer's lock and validation protocol for multiword data.
extern fn transfer_in(dst: u8[:], token: i64, offset: i64, write: i64) -> i64 = "gl_region_copy";
extern fn transfer_out(src: const u8[:], token: i64, offset: i64, write: i64) -> i64 = "gl_region_copy";

inline fn read_region(region: const Region&, offset: i64, dst: u8[:]) -> i64 {
    return transfer_in(dst,region.token,offset,0);
}

inline fn write_region(region: const Region&, offset: i64, src: const u8[:]) -> i64 {
    return transfer_out(src,region.token,offset,1);
}

extern fn wal_checksum_raw(data: const u8[:], s0: i64, s1: i64, big: i64) -> i64 = "gl_wal_checksum";
extern fn memeq_raw(a: const u8[:], b: const u8[:]) -> i64 = "gl_memeq";

// Cumulative SQLite WAL frame checksum over complete 8-byte word pairs.
inline fn wal_checksum(data: const u8[:], s0: i64, s1: i64, big: bool) -> i64, i64 {
    let packed = wal_checksum_raw(data, s0, s1, if big { 1 } else { 0 });
    return packed & 0xffffffff, (packed >> 32) & 0xffffffff;
}

// Non-secret byte equality (CPUID-gated AVX2/SSE2). Never use for MACs or tags.
inline fn memeq(a: const u8[:], b: const u8[:]) -> bool {
    return memeq_raw(a, b) != 0;
}
