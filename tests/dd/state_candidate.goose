import os;
import std;
import dd_storage;
import dd_crypto;
import state_trace;
import group_trace;

fn main() {
    var st = DdStorage {};
    var argv = args();
    if argv.len > 2 && argv[1] == "index" {
        index_trace(st, argv[..]);
        print("DONE ", state_shard_index("w", "b", "k"));
        return;
    }
    if argv.len == 2 && (argv[1] == "group" || argv[1] == "replay-group") {
        let idx = state_shard_index("w", "b", "k");
        var job = SqlJob { db: idx, token: idx, write: true, batch: [], .. };
        fill_group(job, argv[1]);
        var result = MemoryResult {};
        var rows: u8[>..] = [];
        if !execute_group(job, result, rows) {
            if result.committed != 0 || rows.len != 0 { abort("leaked actions"); }
            exit(8);
            return;
        }
        publish_group(result, rows[..]);
        return;
    }
    if argv.len == 2 && (argv[1] == "kv-spill" || argv[1] == "kv-drop"
        || argv[1] == "cache-spill" || argv[1] == "cache-drop") {
        var body: u8[>..] = [];
        body.resize(12288,'Z');
        let ok = if argv[1] == "kv-spill" { state_kv_put(st,"w","b","k",body[..],"raw") }
            else if argv[1] == "kv-drop" { state_kv_delete(st,"w","b","k") }
            else if argv[1] == "cache-spill" { cache_put(st,"ns","spill",200,"{}",body[..],"",0) }
            else { cache_delete(st,"ns","spill") };
        if !ok { exit(7); }
        return;
    }
    if argv.len == 2 && argv[1] == "expire" {
        var body: u8[>..] = [];
        if cache_get_json(st, "ns", "old", body) != 0 || body.len != 0 { abort("expected miss"); }
        return;
    }
    if argv.len == 2 && argv[1] == "cache" {
        cache_trace(st);
        print("DONE ", state_shard_index("w", "b", "k"));
        return;
    }
    if argv.len == 2 && argv[1] == "memory" {
        memory_trace(st);
        print("DONE ", state_shard_index("w", "b", "k"));
        return;
    }
    if argv.len == 2 && argv[1] == "put" {
        if !state_kv_put(st, "w", "b", "k", "winner", "text") { exit(7); }
        return;
    }
    if argv.len == 2 && argv[1] == "hold" {
        let idx = state_shard_index("w", "b", "k");
        var group = kv_group_begin(st, idx);
        if group.failed { abort("reserve"); }
        write_stdout("reserved\n");
        flush_stdout();
        var line: u8[>..] = [];
        if !read_line(line) { abort("lost test parent"); }
        kv_group_write(st, group, "w", "b", "k", "winner", "text", false);
        if !kv_group_finish(st, group) { abort("upgrade"); }
        return;
    }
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
