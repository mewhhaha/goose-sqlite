import os;
import base64;
import std;
import dd_storage;
import dd_crypto;
import state_trace;
import group_trace;
import sqlite.host;

// All KV and Memory operations use the same length-prefixed identity so the
// exact six-table shard is populated through DD's own routing and SQL paths.
fn main() {
    var argv = args();
    if argv.len == 3 && argv[1] == "kv-batch" {
        var line: u8[>..] = [];
        var batch: u8[>..] = [];
        var rows: u8[>..] = [];
        if !read_line(line) || !base64::decode(batch,line[..]) { abort("batch input"); }
        let db = dd_db_open(argv[2]);
        if db <= 0 || !run_job(BatchJob { db: db, write: true, batch: batch[..] },rows) { abort("batch commit"); }
        line.clear();
        line.append("COMMIT ");
        base64::encode(line,rows[..]);
        line.push(10);
        write_stdout(line[..]);
        flush_stdout();
        return;
    }
    var st = DdStorage {};
    if !storage_init(st, "fixture", false) { abort("init"); }
    if argv.len > 2 && argv[1] == "index" {
        index_trace(st, argv[..]);
        print("DONE ", state_shard_index("w", "b", "k"));
        return;
    }
    if argv.len == 2 && argv[1] == "guest-replay" {
        let idx = state_shard_index("w","M","73");
        var rows: u8[>..] = [];
        for i in 2 {
            var expected: i64 = -1;
            var reply: u8[>..] = [];
            assert(memory_step(st,"w","M",if i == 0 { "73" } else { "86" },
                if i == 0 { "bfirst" } else { "bsecond" },expected,reply));
            assert(expected == -1);
            put_u32_le(rows,reply.len as! u32);
            rows.append(reply[..]);
        }
        publish_group(MemoryResult { floor: st.shard_versions[idx], .. },rows[..]);
        return;
    }
    let guest_group = argv.len == 4 && argv[1] == "guest-group";
    if guest_group || (argv.len == 2 && (argv[1] == "group" || argv[1] == "replay-group")) {
        let idx = state_shard_index("w", "b", "k");
        let db = ensure_state_shard(st, idx);
        if db < 0 { abort("open group"); }
        var job = SqlJob { db: db, token: idx, write: true, floor: st.shard_versions[idx], batch: [], .. };
        if guest_group {
            for i in 2 {
                var args: u8[>..] = [];
                args.append(if i == 0 { "M73c" } else { "M86c" });
                args.append(argv[i+2]);
                assert(state_shard_index("w",args[..1],args[1..3]) == idx);
                add_memory_commit(job.batch,"w",args[..],1,3,4-i);
                job.group_count += 1;
            }
        } else { fill_group(job, argv[1]); }
        var result = MemoryResult {};
        var rows: u8[>..] = [];
        if dd_db_exec(db, "BEGIN IMMEDIATE", "") < 0 { abort("begin group"); }
        if !apply_memory_group(job, result, rows) || dd_db_exec(db, "COMMIT", "") < 0 {
            let _ = dd_db_exec(db, "ROLLBACK", "");
            abort("commit group");
        }
        publish_group(result, rows[..]);
        return;
    }
    if argv.len == 2 && argv[1] == "cache-reopen" {
        var body: u8[>..] = [];
        if cache_get_json(st, "ns", "old", body) != 0 || cache_get_json(st, "ns", "live", body) != 1
            || body[..] != "{\"status\":202,\"headers\":[],\"body_b64\":\"bmV3\",\"vary\":\"\"}" { abort("legacy cache reopen"); }
        print("DONE ", state_shard_index("w", "b", "k"));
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
    if argv.len == 34 && argv[1] == "routes" {
        routes(st, argv[..]);
        print("DONE ", state_shard_index("w", "b", "k"));
        return;
    }
    if argv.len == 3 && argv[1] == "kv" {
        kv_trace(st, argv[2]);
        print("DONE ", state_shard_index("w", "b", "k"));
        return;
    }
    if arg_count() >= 2 {
        var saved: u8[>..] = [];
        var encoding: u8[>..] = [];
        if arg_count() == 3 {
            var key: u8[>..] = [];
            arg(2, key);
            if state_kv_get(st, "w", "b", key[..], saved, encoding) != 1
                || saved.len != 2 || saved[0] != 255 || saved[1] != 0 || encoding[..] != "raw" { abort("staged record"); }
            saved.clear();
            encoding.clear();
        }
        if state_kv_get(st, "w", "b", "k", saved, encoding) != 1 || saved[..] != "latest" {
            abort("reopen kv");
        }
        saved.clear();
        if state_mem_get_command(st, "w", "b", "k", "id", saved) != 1 || saved[..] != "ok" {
            abort("reopen replay");
        }
        if !state_kv_put(st, "w", "b", "k", "after restart", "text") { abort("restart put"); }
        print("DONE ", state_shard_index("w", "b", "k"));
        return;
    }
    if !state_kv_put(st, "w", "b", "k", "first", "text") { abort("put"); }
    if !state_kv_delete(st, "w", "b", "k") { abort("delete"); }
    var value: u8[>..] = [];
    var enc: u8[>..] = [];
    if state_kv_get(st, "w", "b", "k", value, enc) != 0 { abort("tombstone"); }
    if !state_kv_put(st, "w", "b", "k", "latest", "text") { abort("overwrite"); }
    if state_kv_get(st, "w", "b", "k", value, enc) != 1 || value[..] != "latest" {
        abort("read");
    }
    let ops = "[{\"op\":\"put\",\"k\":\"x\",\"v\":\"one\"}]";
    let effects = "[{\"kind\":\"log\",\"payload\":\"a\"},{\"kind\":\"log\",\"payload\":\"b\"}]";
    var replay: u8[>..] = [];
    if state_mem_commit(st, "w", "b", "k", ops, true, "id", "ok", effects, replay, 0) != 1 {
        abort("commit");
    }
    if state_mem_commit(st, "w", "b", "k", ops, true, "id", "ignored", effects, replay, 0) != 2
        || replay[..] != "ok" { abort("idempotency"); }
    if state_mem_commit(st, "w", "b", "k", ops, false, "", "", effects, replay, 0) != -1 {
        abort("stale revision");
    }
    // Fail after staging the state, metadata and command. Nothing can leak.
    let change = "[{\"op\":\"put\",\"k\":\"x\",\"v\":\"lost\"}]";
    if state_mem_commit(st, "w", "b", "k", change, true, "bad", "lost", "[{}]", replay, 4) != 0 {
        abort("invalid outbox");
    }
    if !cache_put(st, "ns", "old", 200, "[]", "test", "", 1) { abort("cache put"); }
    if cache_get_json(st, "ns", "old", value) != 0 { abort("expiry"); }
    if !cache_put(st, "ns", "live", 200, "[]", "body", "", 0) { abort("cache put"); }
    if cache_get_json(st, "ns", "live", value) != 1 { abort("cache get"); }
    print("DONE ", state_shard_index("w", "b", "k"));
}
