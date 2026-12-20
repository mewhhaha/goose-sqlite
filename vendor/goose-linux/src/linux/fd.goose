namespace linux;

// Keep negative Linux errno results intact across the host boundary.
const INTR: i64 = -4;
const BAD_FD: i64 = -9;
const AGAIN: i64 = -11;
const INVALID: i64 = -22;

inline fn valid_fd(fd: i64) -> bool { (fd as! u64) <= 2147483647 }

extern fn control(fd: i64, op: i64, arg: i64) -> i64 = "wt_ctl";

// Linux can release an fd even when close fails. Never retry close.
fn close(fd: i64) -> i64 {
    if !valid_fd(fd) { return BAD_FD; }
    return control(fd, 0, 0);
}
