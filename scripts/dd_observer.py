"""Stage only pinned DD code that executes in the serialized observer trace."""
import re
from pathlib import Path


def section(text, first, after):
    start = text.index(first)
    return text[start:text.index(after,start)]


def definition(text, start):
    match, = re.findall(r"^"+re.escape(start)+r".*?^}",text,re.S|re.M)
    return match+"\n"


def stage_observer(src, app):
    storage = (src/"dd_storage.goose").read_text()
    memo = (src/"dd_memo.goose").read_text()
    lane = (src/"scriptw/storage.goose").read_text()
    scheduler = (src/"dd_scheduler.goose").read_text()
    server = (src/"dd_server.goose").read_text()
    encoding = (src/"http_encoding.goose").read_text()
    host = (src/"scriptw/host.goose").read_text()
    follow = section(host,"            // The guest cannot supply a revision","        } else if op == 1 && read_local_kv")
    follow,n = re.subn(r'return wrt::host_error\("[^"]+"\);','return false;',follow)
    if n != 2:
        raise ValueError("lane rejection paths changed")
    cleanup = section(host,"    // A trap or deadline", "    var op: i64 = -2;")
    conn = (src/"dd_conn.goose").read_text()
    queue = section(scheduler,"    if op == 4 && job.memory_db < 0", "    job.state = FETCH_WAIT;")
    release_read = section(scheduler, "        // Only this lane's own read", "    if op < 0 || op == 5")
    unpin, = re.findall(r"^ +if reply.transfer.observer >= 0 .*?$",scheduler,re.M)
    mem_fail = 'if job.memory_db < 0 { submit_fetch(slot, 0, "", -3); return; }'
    if queue.count(mem_fail) != 1:
        raise ValueError("DD memory registration changed")
    queue = queue.replace(mem_fail,'if job.memory_db < 0 { abort("missing shard"); }')
    failure = 'if job.write_db < 0 { submit_fetch(slot, 0, "", -3); return; }'
    if queue.count(failure) != 1:
        raise ValueError("DD write registration changed")
    # The harness owns a pre-opened state shard. A failed lookup is fatal.
    queue = queue.replace(failure,'if job.write_db < 0 { abort("missing shard"); }')
    release = section(scheduler,"    g_fetch.jobs[slot].state = FETCH_JS;","    // Warm workers never memoize")
    grant = section(scheduler,"    var token = StorageToken {};","    var rc = dd_scriptw_submit(")
    capture = section(scheduler,"    // Capture before the read","    var batch: u8[>..] = [];")
    lookup, = re.findall(r'^ +sql_batch_add\(batch, "SELECT value FROM worker_kv .*?;$',scheduler,re.M)
    parts = [
        "import std;\nimport dd_floor;\nimport dd_common;\nimport sqlite.host;",
        "import json; import os; import linux.wakeup; import linux.poll; import linux.fd;",
        section(conn, "const CONN_HTTP:", "fn pool_add_conn("),
        definition(storage,"fn init_control_schema("),
        definition(storage,"fn storage_init("),
        definition(storage,"fn init_cache_schema("),
        definition(storage,"fn ctrl_insert_token("),
        definition(storage,"fn format_token_row_json("),
        definition(storage,"fn ctrl_list_tokens_json("),
        definition(storage,"fn ctrl_get_token_json("),
        definition(storage,"fn ctrl_delete_token("),
        definition(storage,"fn ctrl_find_token_by_hash("),
        definition(storage,"fn ctrl_consume_token("),
        definition(storage,"fn ctrl_undeploy("),
        definition(storage,"fn ctrl_expire_deployments("),
        definition(storage,"fn ctrl_rollback("),
        definition(storage,"fn now_unix_ms("),
        definition(storage,"fn ctrl_save_deployment("),
        definition(storage,"fn ctrl_list_deployments_json("),
        definition(storage,"fn ctrl_get_deployment_json("),
        definition(storage,"fn ctrl_load_active_deployments("),
        definition(storage,"fn state_mem_load_snapshot_json("),
        definition(storage,"fn memory_point("),
        definition(storage,"fn memory_items("),
        definition(storage,"fn state_mem_get_command("),
        definition(storage,"fn state_mem_commit_nodes("),
        definition(storage,"fn shard_bump_floor("),
        definition(storage,"fn apply_memory_nodes("),
        definition(storage,"fn memory_step("),
        definition(storage,"fn memory_replay("),
        section(storage,"struct SqlJob {","struct SqlDone {"),
        definition(storage,"fn add_memory_commit("),
        definition(storage,"fn apply_memory_group("),
        # Keep the original synchronous body including BEGIN and COMMIT.
        # The harness supplies the job and consumes its result instead of qput.
        "fn memory_worker(job: const SqlJob&, rows: u8[>..]&, memory: MemoryResult&) -> bool {\n"
        "        var ok = false;\n"+
        section(storage.split("thread_fn sql_worker()",1)[1],"        if job.memory {","        let token =")+
        "    return ok;\n}",
        definition(storage,"fn state_kv_get("),
        section(storage,"struct KeySpan {","// --- Keyed Memory"),
        definition(storage,"fn storage_checkpoint_json("),
        definition(scheduler,"fn end_memory("),
        definition(scheduler,"fn memory_blocked("),
        definition(scheduler,"fn next_waiter("),
        "fn scheduled_release(slot: i64) {\n"+release_read,
        definition(memo,"fn memo_init("),
        definition(memo,"fn memo_memory_point("),
        definition(memo,"fn memo_save_point("),
        section(storage,"const STATE_SHARDS:", "// --- Parameterized SQL"),
        definition(storage,"root struct DdStorage"),
        definition(storage,"fn init_state_shard_schema("),
        definition(storage,"fn ensure_state_shard("),
        "var g_storage = DdStorage {};",
        definition(encoding,"struct EncodingChoice"),
        section(scheduler,"const SCRIPTW_SLOTS:","fn init_fetches("),
        section(server,"root struct ServerState","var g_pool ="),
        section(memo,"const MEMO_COUNT:","fn memo_init("),
        definition(memo,"fn memo_version("),
        lane[lane.index("struct StorageToken"):],
        """fn trap(io: PointLane&) {
"""+cleanup+"""}
fn follow_up(io: PointLane&, buf: const u8[:], transfer: StorageToken&) -> bool {
    let ends = [1,2,buf.len];
    let memory = buf.len > ends[1];
    var local = false;
    if io.pinned {
"""+follow+"""    }
    return local || transfer.observer >= 0;
}""",
        """fn capture_read(slot: i64, shard: i64) {
    let slots = [slot];
    let write = false;
    g_fetch.jobs[slot] = FetchJob { shard: shard, op: 1, .. };
"""+capture+"""}
fn lookup_batch(batch: u8[>..]&, p: SqlParams&) {
"""+lookup+"\n}",

        """fn register_job(slot: i64, op: i64, shard: i64) {
    register(slot,op,shard,StorageToken {});
}
fn register(slot: i64, op: i64, shard: i64, transfer: StorageToken) {
    g_fetch.sequence += 1;
    var job = FetchJob { shard: shard, op: op, order: g_fetch.sequence, .. };
    if op == 4 {
        job.read_only = true;
        job.binding_len = 1;
        job.key_end = 2;
        pool_slot_append(g_pending,slot,"bk");
        if transfer.observer < 0 { pool_slot_append(g_pending,slot,"px"); }
        else { pool_slot_append(g_pending,slot,"gx"); }
    }
"""+queue+"""    job.state = FETCH_WAIT;
    g_fetch.jobs[slot] = job;
}
struct Delivery { transfer: StorageToken }
fn deliver_pin(reply: Delivery, shard: i64) {
    register(3,4,shard,reply.transfer);
"""+unpin+"""
}
fn before_submit(slot: i64, module_key: i64, status: i64) -> StorageToken {
"""+release+grant+"""    return token;
}""",
    ]
    from dd_cache_stage import cache_source
    parts.append(cache_source(src,storage,definition,section))
    parts.append((Path(__file__).resolve().parents[1]/"tests/dd/points.goose").read_text())
    (app/"dd_observer.goose").write_text("\n".join(parts))
