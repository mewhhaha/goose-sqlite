
// Trusted Linux sender queue tuning. Reuse the runner's typed setsockopt
// helper without exposing arbitrary options, pointers or lengths.
export fn gl_sndbuf(fd: i64, size: i64) -> i64 {
    if fd < 0 || fd > 2147483647 { return -9; }
    if size < 1 || size > 2147483647 { return -22; }
    var value: u32[1] = [size as u32];
    return sys_set_option(fd,1,7,value,4);
}
