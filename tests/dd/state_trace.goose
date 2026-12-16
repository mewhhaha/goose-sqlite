// Run this exact synchronous trace in the two independent DD builds.
import dd_storage;
import dd_crypto;

fn kv_trace(st: DdStorage&, key: const u8[:]) {
    let idx = state_shard_index("w", "b", "k");
    if state_shard_index("w", "b", key) != idx { abort("different shards"); }
    var val: u8[>..] = [];
    var enc: u8[>..] = [];
    if state_kv_get(st, "w", "b", "k", val, enc) != 1
        || val[..] != "latest" || enc[..] != "text" { abort("initial value"); }
    val.clear();
    enc.clear();
    if !state_kv_delete(st, "w", "b", "k")
        || state_kv_get(st, "w", "b", "k", val, enc) != 0 { abort("delete"); }
    if !state_kv_put(st, "w", "b", "k", "temp", "text") { abort("replace"); }
    var group = kv_group_begin(st, idx);
    kv_group_write(st, group, "w", "b", key, "temp", "text", false);
    kv_group_write(st, group, "w", "b", "k", "latest", "text", false);
    kv_group_write(st, group, "w", "b", key, [255, 0], "raw", false);
    if !kv_group_finish(st, group) { abort("finish"); }
    if state_kv_get(st, "w", "b", key, val, enc) != 1
        || val.len != 2 || val[0] != 255 || val[1] != 0 || enc[..] != "raw" { abort("group"); }
    if st.committed_commands != 5 || st.group_commits != 1 || st.shard_versions[idx] != 9 { abort("counters"); }
}

// Keys arrive in target-shard order from an independent SHA-256 implementation.
// Include identities whose unframed concatenation would be ambiguous.
fn routes(st: DdStorage&, argv: u8[:][:]) {
    for idx in 32 {
        let worker = if idx % 2 == 0 { "ab" } else { "a" };
        let binding = if idx % 2 == 0 { "c" } else { "bc" };
        let key = argv[idx+2];
        if state_shard_index(worker, binding, key) != idx { abort("route"); }
        if !state_kv_put(st, worker, binding, key, key, "text") { abort("write"); }
        var val: u8[>..] = [];
        var enc: u8[>..] = [];
        if state_kv_get(st, worker, binding, key, val, enc) != 1
            || val[..] != key || enc[..] != "text" { abort("read"); }
    }
    if st.committed_commands != 32 { abort("command count"); }
}

// Start with the stock trace's version 4, existing item and saved command.
fn memory_trace(st: DdStorage&) {
    let effects = "[{\"kind\":\"log\",\"payload\":\"x\"},{\"kind\":\"send\",\"payload\":\"y\"}]";
    let ops = "[{\"op\":\"put\",\"k\":\"z\",\"v\":\"three\"},{\"op\":\"del\",\"k\":\"x\"},{\"op\":\"put\",\"k\":\"a\",\"v\":\"two\",\"e\":\"text\"}]";
    var replay: u8[>..] = [];
    if state_mem_commit(st, "w", "b", "k", ops, true, "id", "ignored", effects, replay, 0) != 2
        || replay[..] != "ok" { abort("existing replay"); }
    replay.clear();
    if state_mem_commit(st, "w", "b", "k", ops, false, "", "", effects, replay, 0) != -1 {
        abort("stale");
    }
    if state_mem_commit(st, "w", "b", "k", ops, true, "bad", "lost", "[{}]", replay, 4) != 0 {
        abort("late failure");
    }
    if state_mem_commit(st, "w", "b", "k", ops, true, "again", "accepted", effects, replay, 4) != 1 {
        abort("memory write");
    }
    if state_mem_commit(st, "w", "b", "k", ops, true, "again", "ignored", effects, replay, 4) != 2
        || replay[..] != "accepted" { abort("repeat"); }
    if st.committed_commands != 1 || st.shard_versions[state_shard_index("w","b","k")] != 5 {
        abort("memory counters");
    }
}

fn cache_trace(st: DdStorage&) {
    var out: u8[>..] = [];
    if cache_get_json(st, "ns", "live", out) != 1
        || out[..] != "{\"status\":200,\"headers\":[],\"body_b64\":\"Ym9keQ==\",\"vary\":\"\"}" {
        abort("non-expiring");
    }
    out.clear();
    if !cache_put(st, "ns", "old", 200, "[]", "expired", "", 1)
        || cache_get_json(st, "ns", "old", out) != 0 || out.len != 0 { abort("expired"); }
    if !cache_put(st, "alt", "live", 201, "[]", [255,0], "x", 4102444800000)
        || cache_get_json(st, "alt", "live", out) != 1
        || out[..] != "{\"status\":201,\"headers\":[],\"body_b64\":\"/wA=\",\"vary\":\"x\"}" {
        abort("future");
    }
    if !cache_put(st, "ns", "live", 202, "[]", "new", "", -1) { abort("renew"); }
    if !cache_put(st, "ns", "gone", 200, "[]", "", "", 0)
        || !cache_delete(st, "ns", "gone") || cache_delete(st, "ns", "gone") { abort("remove"); }
}

// Independently routed randomized composite identities. Each call spans one
// actual synchronous DD commit, including repeated keys and tombstones.
fn index_trace(st: DdStorage&, argv: u8[:][:]) {
    if argv.len < 6 || (argv.len-2)%4 != 0 { abort("expected index trace"); }
    let idx = state_shard_index("w", "b", "k");
    var group = kv_group_begin(st, idx);
    var i = 2;
    while i < argv.len {
        if state_shard_index(argv[i], argv[i+1], argv[i+2]) != idx { abort("wrong shard"); }
        let deleted = argv[i+3] == "-";
        let value = if deleted { "" } else { argv[i+3] };
        kv_group_write(st, group, argv[i], argv[i+1], argv[i+2], value,
            if deleted { "json" } else { "text" }, deleted);
        i += 4;
    }
    if !kv_group_finish(st, group) || st.committed_commands != (argv.len-2)/4 { abort("index group"); }
    var value: u8[>..] = [];
    var encoding: u8[>..] = [];
    let rc = state_kv_get(st, argv[i-4], argv[i-3], argv[i-2], value, encoding);
    if argv[i-1] == "-" {
        if rc != 0 { abort("tombstone"); }
    } else if rc != 1 || value[..] != argv[i-1] || encoding[..] != "text" { abort("index get"); }
}
