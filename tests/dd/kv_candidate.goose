import os;
import std;
import dd_storage;
import dd_crypto;
import kv_trace;

fn main() {
    var st = DdStorage {};
    var argv = args();
    if argv.len == 2 && argv[1] == "read" {
        var value: u8[>..] = [];
        var enc: u8[>..] = [];
        let rc = state_kv_get(st, "w", "b", "k", value, enc);
        if rc < 0 { exit(7); return; }
        write_stdout(value[..]);
        return;
    }
    if argv.len == 34 && argv[1] == "routes" {
        routes(st, argv[..]);
        print("DONE ", state_shard_index("w", "b", "k"));
        return;
    }
    if argv.len != 3 || argv[1] != "disposable" { abort("test fixture only"); }
    kv_trace(st, argv[2]);
    print("DONE ", state_shard_index("w", "b", "k"));
}
