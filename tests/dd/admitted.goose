// Test entry in the full DD executable. The external D33 supervisor owns
// signature verification, authority, anti-rollback and the generation watch.
import binary;
import guest.http_owner;
import guest.worker_host;
import guest.dd_conn;
import guest.dd_scheduler;
import guest.dd_worker;
import guest.dd_storage;
import guest.dd_wasm;
import guest.dd_encoding;
import guest.http_encoding;

fn generation_live() -> bool {
    return ddhttp::armed && linux::wait_one(ddhost::generation_watch(),linux::READ,0) == 0;
}

fn admitted_storage() {
    var grant: u8[>..] = [];
    if !read_stdin(grant,40) || grant.len != 40 { return; }
    let epoch,valid = binary::read_i64le(grant[..],0);
    if !valid || !ddhttp::configure(epoch,grant[8..]) || !generation_live() { return; }
    executor::init(1);
    let fd = tcp::completion_fd();
    assert(fd >= 3);
    print("admitted");
    var mode: u8[>..] = [];
    if !read_line(mode) || !generation_live() { return; }
    if mode[..] == "overlap" || mode[..] == "recover" {
        socket_test(fd,mode[..]);
    } else if mode[..] == "start" {
        compiled_memory(fd,mode[..],"","");
    } else if mode[..] == "restart" {
        var first: u8[>..] = [];
        var second: u8[>..] = [];
        if !read_line(first) || !read_line(second) || !generation_live() { return; }
        compiled_memory(fd,mode[..],first[..],second[..]);
    } else { abort("unknown fixture"); }
}
