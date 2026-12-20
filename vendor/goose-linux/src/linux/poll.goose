namespace linux;

import binary;
import linux.fd;
import linux.socket;

const READ: i64 = 1;
const WRITE: i64 = 4;
const ERR: i64 = 8;
const HUP: i64 = 16;
const NVAL: i64 = 32;

root struct PollSet {
    records: u8[>..] = [],
}

fn reset(set: PollSet&) { set.records.clear(); }

// One Linux pollfd is i32 fd, i16 events, i16 revents. Keep the queue in
// the application and use this slot index to look up its corresponding item.
fn watch(set: PollSet&, fd: i64, events: i64) -> i64 {
    if !valid_fd(fd) { return BAD_FD; }
    if (events & (READ | WRITE)) != events { return INVALID; }
    let slot = set.records.len / 8;
    binary::write_u32le(set.records, fd as u32);
    binary::write_u16le(set.records, events as u16);
    binary::write_u16le(set.records, 0);
    return slot;
}

fn wait(set: PollSet&, timeout_ms: i64) -> i64 {
    if timeout_ms < -1 || timeout_ms > 2147483647 { return INVALID; }
    return linuxabi::socket(linuxabi::POLL, 0, timeout_ms, set.records);
}

fn ready(set: const PollSet&, slot: i64) -> i64 {
    if slot < 0 || slot >= set.records.len / 8 { return INVALID; }
    let flags, _ = binary::read_u16le(set.records, slot * 8 + 6);
    return flags as i64;
}

inline fn wait_one(fd: i64, events: i64, timeout_ms: i64) -> i64 {
    if !valid_fd(fd) { return BAD_FD; }
    if (events & (READ | WRITE)) != events { return INVALID; }
    if (timeout_ms as! u64) > 2147483647 && timeout_ms != -1 { return INVALID; }
    var rec: u8[8] = [0; 8];
    rec[0] = (fd & 255) as! u8;
    rec[1] = ((fd >> 8) & 255) as! u8;
    rec[2] = ((fd >> 16) & 255) as! u8;
    rec[3] = ((fd >> 24) & 255) as! u8;
    rec[4] = (events & 255) as! u8;
    rec[5] = ((events >> 8) & 255) as! u8;
    let rc = linuxabi::socket(linuxabi::POLL, 0, timeout_ms, rec);
    if rc <= 0 { return rc; }
    return (rec[6] as i64) | ((rec[7] as i64) << 8);
}

// Round up a monotonic deadline to milliseconds. Call again after EINTR
// instead of restarting a relative timeout. Long waits are capped to i32.
fn remaining_ms(deadline_ns: i64, now_ns: i64) -> i64 {
    if deadline_ns <= now_ns { return 0; }
    let ns = deadline_ns - now_ns;
    return if ns > 2147483647000000 { 2147483647 } else { 1 + (ns-1)/1000000 };
}
