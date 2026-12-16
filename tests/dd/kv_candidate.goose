import os;
import std;
import dd_storage;
import dd_crypto;
import kv_trace;

fn main() {
    var argv = args();
    if argv.len != 3 || argv[1] != "disposable" { abort("test fixture only"); }
    var st = DdStorage {};
    kv_trace(st, argv[2]);
    print("DONE ", state_shard_index("w", "b", "k"));
}
