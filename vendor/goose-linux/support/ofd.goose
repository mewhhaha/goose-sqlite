
// Included only in the trusted runner's private Wasm support module.
// On Linux x64 struct flock is 32 bytes. l_type is the low i16, whence
// is SEEK_SET, and pid must be zero for OFD operations. Do not accept
// arbitrary commands or a caller-supplied pointer here.
extern fn sys_ofd_fcntl(fd: i64, cmd: i64, data: i64[4]&) -> i64;

export fn gl_ofd(fd: i64, start: i64, size: i64, op: i64) -> i64 {
    if fd < 0 || fd > 2147483647 { return -9; }
    if start < 0 || size <= 0 || start > 9223372036854775807-size { return -22; }
    if op < 0 || op > 3 { return -22; }
    var data: i64[4] = [if op == 3 { 1 } else { op }, start, size, 0];
    if op != 3 { return sys_ofd_fcntl(fd, 37, data); } // F_OFD_SETLK
    let rc = sys_ofd_fcntl(fd, 36, data); // F_OFD_GETLK for a write lock
    if rc < 0 { return rc; }
    return if (data[0] & 65535) == 2 { 0 } else { 1 };
}
