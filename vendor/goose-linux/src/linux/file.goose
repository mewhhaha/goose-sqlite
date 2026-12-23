namespace linux;

import binary;
import linux.fd;

// An owned descriptor is encoded as fd+1 so the default value is closed.
// Never copy owners. Consume each successful open with close, even on error.
struct Directory { handle: i64 = 0 }
struct File { handle: i64 = 0 }
struct FileStat {
    device: u64 = 0,
    inode: u64 = 0,
    size: i64 = 0,
    io_block: i64 = 0, // preferred I/O size, not an atomic sector guarantee
}

extern fn preopen(path: const u8[:]) -> i64 = "wt_preopen";
extern fn open_at(name: const u8[:], dir: i64, flags: i64) -> i64 = "wt_open";
extern fn mutate_at(name: const u8[:], dest: const u8[:], dir: i64, other: i64, op: i64) -> i64 = "wt_mutate";
extern fn read_at_op(dst: u8[:], fd: i64, offset: i64, op: i64) -> i64 = "wt_read";
extern fn write_at_op(src: const u8[:], fd: i64, offset: i64, op: i64) -> i64 = "wt_write";

fn directory(path: const u8[:], dir: Directory&) -> i64 {
    if dir.handle != 0 { return INVALID; }
    let fd = preopen(path);
    if fd < 0 { return fd; }
    dir.handle = fd + 1;
    return 0;
}

fn close(dir: Directory&) -> i64 {
    let fd = dir.handle - 1;
    dir.handle = 0;
    return close(fd);
}

fn close(file: File&) -> i64 {
    let fd = file.handle - 1;
    file.handle = 0;
    return close(fd);
}

fn leaf(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 255 || name == "." || name == ".." { return false; }
    for c in name { if c == 0 || c == '/' || c == 92 { return false; } }
    return true;
}

fn stat(file: const File&, info: FileStat&) -> i64 {
    if file.handle == 0 { return BAD_FD; }
    var buf: u8[144] = [0; 144];
    let n = read_at_op(buf, file.handle-1, 0, 3);
    if n < 0 { return n; }
    if n != buf.len { return -5; }
    let mode, _ = binary::read_u32le(buf, 24);
    if (mode & 0xf000) != 0x8000 { return INVALID; }
    let device, _ = binary::read_u64le(buf, 0);
    let inode, _ = binary::read_u64le(buf, 8);
    let size, _ = binary::read_i64le(buf, 48);
    let block_size, _ = binary::read_i64le(buf, 56);
    info = FileStat { device, inode, size, block_size };
    return 0;
}

// Read/write existing or create exclusively. O_NOFOLLOW | O_NONBLOCK rejects
// symlinks and avoids waiting on a FIFO before checking for a regular inode.
fn open_file(dir: const Directory&, name: const u8[:], file: File&, create: bool = false) -> i64 {
    return acquire_file(dir, name, file, if create { 0x208c2 } else { 0x20802 });
}

fn open_readonly(dir: const Directory&, name: const u8[:], file: File&) -> i64 {
    return acquire_file(dir, name, file, 0x20800);
}

fn acquire_file(dir: const Directory&, name: const u8[:], file: File&, flags: i64) -> i64 {
    if dir.handle == 0 { return BAD_FD; }
    if file.handle != 0 || !leaf(name) { return INVALID; }
    let fd = open_at(name, dir.handle-1, flags);
    if fd < 0 { return fd; }
    file.handle = fd + 1;
    var info = FileStat {};
    let rc = stat(file, info);
    if rc < 0 { let _ = close(file); }
    return rc;
}

fn unlink(dir: const Directory&, name: const u8[:]) -> i64 {
    if dir.handle == 0 { return BAD_FD; }
    if !leaf(name) { return INVALID; }
    return mutate_at(name, "", dir.handle-1, -1, 2);
}

fn sync(dir: const Directory&) -> i64 {
    if dir.handle == 0 { return BAD_FD; }
    return control(dir.handle-1, 3, 0);
}

fn sync(file: const File&) -> i64 {
    if file.handle == 0 { return BAD_FD; }
    return control(file.handle-1, 3, 0);
}

fn truncate(file: const File&, size: i64) -> i64 {
    if file.handle == 0 { return BAD_FD; }
    if size < 0 { return INVALID; }
    return control(file.handle-1, 2, size);
}

fn valid_extent(offset: i64, size: i64) -> bool {
    return offset >= 0 && size >= 0 && offset <= 9223372036854775807-size;
}

// Return (bytes transferred, negative errno or zero). A short read with zero
// errno is EOF. Keep progress on errors including EINTR. Never retry a sync.
fn read_at(file: const File&, offset: i64, dst: u8[:]) -> i64, i64 {
    if file.handle == 0 { return 0, BAD_FD; }
    if !valid_extent(offset, dst.len) { return 0, INVALID; }
    if dst.len == 0 { return 0, 0; }
    let first = read_at_op(dst, file.handle-1, offset, 0);
    if first == dst.len { return first, 0; }
    if first < 0 { return 0, first; }
    if first == 0 { return 0, 0; }
    var done: i64 = first;
    while done < dst.len {
        let n = read_at_op(dst[done..], file.handle-1, offset+done, 0);
        if n < 0 { return done, n; }
        if n == 0 { break; }
        done += n;
    }
    return done, 0;
}

fn write_at(file: const File&, offset: i64, src: const u8[:]) -> i64, i64 {
    if file.handle == 0 { return 0, BAD_FD; }
    if !valid_extent(offset, src.len) { return 0, INVALID; }
    if src.len == 0 { return 0, 0; }
    let first = write_at_op(src, file.handle-1, offset, 0);
    if first == src.len { return first, 0; }
    if first < 0 { return 0, first; }
    if first == 0 { return 0, -5; }
    var done: i64 = first;
    while done < src.len {
        let n = write_at_op(src[done..], file.handle-1, offset+done, 0);
        if n < 0 { return done, n; }
        if n == 0 { return done, -5; }
        done += n;
    }
    return done, 0;
}
