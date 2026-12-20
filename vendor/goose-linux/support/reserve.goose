
// Fixed x86-64 msghdr, iovec, SCM_RIGHTS and PID in trusted memory only.
// No caller-selected pointers, lengths, flags or descriptor payload.
extern fn gl_frame_address(frame: i64[13]&) -> i64;
extern fn sys_gl_sendmsg(fd: i64, frame: i64[13]&, flags: i64) -> i64;
extern fn sys_gl_recvmsg(fd: i64, frame: i64[13]&, flags: i64) -> i64;

fn gl_frame(frame: i64[13]&) {
    let base = gl_frame_address(frame);
    frame[2] = base+56;
    frame[3] = 1;
    frame[4] = base+72;
    frame[5] = 24;
    frame[7] = base+96;
    frame[8] = 8;
}

// Last word of the shared header, outside worker slots and interrupt
// lines. CLONE_PARENT_SETTID writes the sibling PID before clone returns,
// even if the launcher dies before sending the SCM_RIGHTS message.
fn gl_supply_slot() -> i64 { return gl_state()+4088; }

export fn gl_abandoned() -> i64 {
    let slot = gl_supply_slot();
    let pid = buffer_get(slot);
    buffer_set(slot,0);
    return pid;
}

export fn gl_supply(fd: i64) -> i64 {
    let owner = sys_getppid();
    if fd < 0 || fd > 2147483647 || owner <= 0 { host_fail(); }
    var pair: u8[8] = [0;8];
    var pid = sys_socketpair(1,0x80005,0,pair);
    var left = -1;
    if pid == 0 {
        left = 0;
        var right = 0;
        for i in 4 {
            left |= (pair[i] as i64) << (8*i);
            right |= (pair[i+4] as i64) << (8*i);
        }
        // CLONE_PARENT. The event loop joins this sibling by its exact
        // PID using the same __WCLONE contract as wt_request_worker.
        let slot = gl_supply_slot();
        if buffer_get(slot) != 0 { host_fail(); }
        pid = sys_clone(0x108000,0,slot,0,0);
        if pid == 0 {
            let _ = sys_close(left);
            let _ = sys_close(fd);
            if sys_prctl(1,9,0,0,0) < 0 || sys_getppid() != owner { host_fail(); }
            return right;
        }
        let _ = sys_close(right);
    }
    var frame: i64[13] = [0;13];
    gl_frame(frame);
    frame[12] = pid;
    if pid > 0 {
        frame[9] = 20;
        frame[10] = 0x100000001;
        frame[11] = left;
    } else { frame[5] = 0; }
    loop {
        let rc = sys_gl_sendmsg(fd,frame,0x4000);
        if rc == -4 { continue; }
        if left >= 0 { let _ = sys_close(left); }
        if rc != 8 { host_fail(); }
        return -1;
    }
}

export fn gl_receive(fd: i64) -> i64 {
    if fd < 0 || fd > 2147483647 { host_fail(); }
    var frame: i64[13] = [0;13];
    loop {
        gl_frame(frame);
        let rc = sys_gl_recvmsg(fd,frame,0x40000000);
        if rc == -4 { continue; }
        if rc == 0 || rc == -104 { return -32; }
        if rc != 8 || (frame[6] & 40) != 0 { host_fail(); }
        break;
    }
    let pid = frame[12];
    if pid < 0 && frame[5] == 0 { return pid; }
    if pid <= 0 || pid > 2147483647 || frame[5] != 24 || frame[9] != 20 ||
        frame[10] != 0x100000001 || frame[11] < 0 || frame[11] > 2147483647 { host_fail(); }
    if gl_abandoned() != pid { host_fail(); }
    return (pid << 32) | frame[11];
}
