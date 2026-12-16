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
