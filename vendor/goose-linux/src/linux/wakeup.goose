namespace linux;

import linux.fd;

extern fn reactor(op: i64, ep: i64, fd: i64, arg: i64, data: u8[:]) -> i64 = "wt_reactor";

// A nonblocking eventfd makes queue notifications pollable. Signals may
// coalesce. Drain before checking the application-owned completion queue.
fn wakeup() -> i64 {
    var empty: u8[0] = [];
    return reactor(1, 0, 0, 0, empty);
}

fn notify(fd: i64) -> i64 {
    if !valid_fd(fd) { return BAD_FD; }
    var empty: u8[0] = [];
    return reactor(6, 0, fd, 0, empty);
}

fn drain(fd: i64) -> i64 {
    if !valid_fd(fd) { return BAD_FD; }
    var empty: u8[0] = [];
    return reactor(7, 0, fd, 0, empty);
}
