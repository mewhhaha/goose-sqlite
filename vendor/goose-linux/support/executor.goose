
// DD's eight interrupt words occupy separate cache lines between the
// worker table and queue staging. gl_state() is shared across worker forks,
// private to the generation, and allocated before any worker sees a lane.
fn gl_lane_word(lane: i64) -> i64 {
    if lane < 0 || lane >= 8 { host_fail(); }
    return gl_state()+GL_WORKERS*32+lane*64;
}

export fn gl_expire(lane: i64, expired: i64) {
    if lane < 0 || lane >= 8 { return; }
    let value: u64 = if expired == 0 { 0 } else { 0x7fff0002 };
    let _ = wt_view_atomic(gl_lane_word(lane),0,4,1,value,0);
}

// Match DD's ordinal in the calling task's current CPU_SETSIZE mask.
// Kernel CPU numbers can have gaps. Reject unsupported larger masks.
extern fn sys_gl_pin(pid: i64, size: i64, mask: u8[128]&) -> i64;
export fn gl_pin_cpu(index: i64) -> i64 {
    if index < 0 || index >= 1024 { return -1; }
    var allowed: u8[1024] = [0;1024];
    let n = sys_affinity(0,128,allowed);
    if n <= 0 || n > 128 { return -1; }
    var ordinal = index;
    for i in n {
        for bit in 8 {
            let flag = (1 as u8) << (bit as u8);
            if (allowed[i] & flag) == 0 { continue; }
            if ordinal == 0 {
                var selected: u8[128] = [0;128];
                selected[i] = flag;
                return if sys_gl_pin(0,128,selected) == 0 { 0 } else { -1 };
            }
            ordinal -= 1;
        }
    }
    return -1;
}

// Standalone DD commands do not run wtime's CLI root setup. Ignore
// SIGPIPE explicitly without granting any filesystem preopens.
export fn gl_ignore_pipe() -> i64 {
    var action: i64[4] = [1,0,0,0];
    var old: i64[4] = [0;4];
    return sys_sigaction(13,action,old,8);
}

// Exclusive standalone host. All its direct children use clone with
// exit_signal=0. Linux changes an adopted orphan's signal to SIGCHLD.
// Do not consume the WAIT_CLONE statuses used by the normal join path.
export fn gl_adopt() -> i64 {
    // All clean launchers must inherit this same single-credit mapping.
    let _ = gl_state();
    return sys_prctl(36,1,0,0,0);
}
export fn gl_reap_adopted() -> i64 {
    var status: i32[1] = [0];
    return sys_wait4(-1,status,1,0);
}
