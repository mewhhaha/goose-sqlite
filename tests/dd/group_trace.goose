// The same envelope and result format run against stock DD and the test adapter.
import dd_storage;
import dd_crypto;
import os;
import std;
import base64;

fn add_command(job: SqlJob&, expected: i64, request: const u8[:]) {
    var args: u8[>..] = [];
    args.append("bk");
    args.append(request);
    add_memory_commit(job.batch, "w", args[..], 1, 2, expected);
    job.group_count += 1;
}

fn fill_group(job: SqlJob&, mode: const u8[:]) {
    let replay = "c{\"ops\":[],\"idem_key\":\"g1\",\"idem_result\":\"ignored\",\"actions\":[\"must not fire\"]}";
    let stale = "c{\"ops\":[],\"idem_key\":\"stale\",\"idem_result\":\"unused\"}";
    if mode == "replay-group" {
        add_command(job, 0, replay);
        add_command(job, 4, stale);
        return;
    }
    add_command(job, 4, "c{\"ops\":[{\"op\":\"put\",\"k\":\"x\",\"v\":\"two\"},{\"op\":\"put\",\"k\":\"y\",\"v\":\"transient\"}],\"idem_key\":\"g1\",\"idem_result\":\"saved\",\"actions\":[{\"seq\":1}],\"outbox\":[{\"kind\":\"log\",\"payload\":\"A\"},{\"kind\":\"send\",\"payload\":\"B\"}]}");
    // The missing payload rejects this item after state, floor, metadata and
    // command staging. Its token and version must remain available to item 3.
    add_command(job, 5, "c{\"ops\":[{\"op\":\"put\",\"k\":\"lost\",\"v\":\"lost\"}],\"idem_key\":\"g2\",\"idem_result\":\"lost\",\"actions\":[\"lost\"],\"outbox\":[{\"kind\":\"log\",\"payload\":\"lost\"},{\"kind\":\"broken\"}]}");
    add_command(job, 5, "c{\"ops\":[{\"op\":\"del\",\"k\":\"y\"},{\"op\":\"put\",\"k\":\"x\",\"v\":\"three\"},{\"op\":\"put\",\"k\":\"x\",\"v\":\"final\"}],\"idem_key\":\"g2\",\"idem_result\":\"second\",\"actions\":[\"next\"],\"outbox\":[{\"kind\":\"log\",\"payload\":\"C\"}]}");
    add_command(job, 4, replay);
    add_command(job, 6, "c{\"ops\":[{\"op\":\"put\",\"k\":\"z\",\"v\":\"last\"}],\"idem_key\":\"g3\",\"idem_result\":\"third\",\"outbox\":[{\"kind\":\"log\",\"payload\":\"D\"}]}");
}

fn publish_group(result: MemoryResult, rows: const u8[:]) {
    var encoded: u8[>..] = [];
    base64::encode(encoded, rows);
    print("GROUP ", result.floor, " ", result.committed, " ", encoded[..]);
    print("DONE ", state_shard_index("w", "b", "k"));
}
