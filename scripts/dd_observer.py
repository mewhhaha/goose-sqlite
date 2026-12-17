"""Stage only pinned DD code that executes in the serialized observer trace."""
import re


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
    queue = section(scheduler,"    if (op == 2 || op == 3) && g_srv.script_idle_ms","    job.state = FETCH_WAIT;")
    failure = 'if job.write_db < 0 { submit_fetch(slot, 0, "", -3); return; }'
    if queue.count(failure) != 1:
        raise ValueError("DD write registration changed")
    # The harness owns a pre-opened state shard. A failed lookup is fatal.
    queue = queue.replace(failure,'if job.write_db < 0 { abort("missing shard"); }')
    release = section(scheduler,"    g_fetch.jobs[slot].state = FETCH_JS;","    if job.expected < 0 { end_memory(slot); }")
    grant = section(scheduler,"    var token = StorageToken {};","    var rc = dd_scriptw_submit(")
    capture = section(scheduler,"    // Capture before the read","    var batch: u8[>..] = [];")
    lookup, = re.findall(r'^ +sql_batch_add\(batch, "SELECT value FROM worker_kv .*?;$',scheduler,re.M)
    parts = [
        "import std;\nimport dd_floor;\nimport dd_common;\nimport sqlite.host;",
        section(storage,"const STATE_SHARDS:", "// --- Parameterized SQL"),
        definition(storage,"root struct DdStorage"),
        definition(storage,"fn init_state_shard_schema("),
        definition(storage,"fn ensure_state_shard("),
        "var g_storage = DdStorage {};",
        definition(encoding,"struct EncodingChoice"),
        section(scheduler,"const SCRIPTW_SLOTS:","var g_pending ="),
        section(server,"root struct ServerState","var g_pool ="),
        section(memo,"const MEMO_COUNT:","var g_results ="),
        definition(memo,"fn memo_version("),
        definition(lane,"struct StorageToken"),
        lane[lane.index("struct KvEntry {"):],
        """fn capture_read(slot: i64, shard: i64) {
    let slots = [slot];
    let write = false;
    g_fetch.jobs[slot] = FetchJob { shard: shard, op: 1, .. };
"""+capture+"""}
fn lookup_batch(batch: u8[>..]&, p: SqlParams&) {
"""+lookup+"\n}",

        """fn register_job(slot: i64, op: i64, shard: i64) {
    var job = FetchJob { shard: shard, op: op, .. };
"""+queue+"""    job.state = FETCH_WAIT;
    g_fetch.jobs[slot] = job;
}
fn before_submit(slot: i64, module_key: i64, status: i64) -> StorageToken {
"""+release+grant+"""    return token;
}""",
    ]
    (app/"dd_observer.goose").write_text("\n".join(parts))
