"""Bind only in Linux's disposable full native server build."""
from pathlib import Path
from dd_observer import section, definition


def install(tree, server):
    from event_loop import HERE, replace
    import socket_dispatch
    root = Path(__file__).resolve().parents[1]/"tests/dd"
    scheduler = (server/"dd_scheduler.goose").read_text()
    query = section(scheduler, '"SELECT value FROM worker_kv WHERE', '", p);')
    storage = (server/"dd_storage.goose").read_text()
    # Use L59's actual socket and dispatch selector. Reuse the full
    # scheduler, connection table, request compiler and encoding service
    # already linked into this server instead of embedding probe copies.
    selected = socket_dispatch.select(server,storage,query,"","")
    imports = selected[:selected.index("fn main()")]
    selected = selected[selected.index("fn commit_step("):]
    selected = selected.replace(definition(scheduler,"fn pending_commit("),"")
    selected = selected[:selected.index("const CONN_HTTP:")] + selected[selected.index("fn dispatch_writes("):]
    selected = replace(selected,"import guest.dd_encoder_service;","")
    owner = (HERE/"shard_owner.goose").read_text()
    lanes = (root/"native_lanes.goose").read_text()
    module = "\n".join((imports, (root/"admitted.goose").read_text(),
        'const LOOKUP: const u8[:] = '+query+'";',
        section(owner,"struct Ticket","struct Dispatch"),definition(owner,"fn same_ticket("),
        "import sqlite.lane;\nimport sqlite.sql_owner;",
        definition(lanes,"fn incoming("),definition(lanes,"fn terminal("),
        definition(lanes,"fn stop_generation("),selected,(root/"callbacks.goose").read_text()))
    dest = tree/"src/guest"
    (dest/"dd_persistence.goose").write_text(module)
    app = dest/"dd_host.goose"
    app.write_text("import guest.dd_persistence;\n"+replace(app.read_text(),"fn main() {",'''fn main() {
    if arg_count() == 26 {
        var marker: u8[>..] = [];
        arg(8,marker);
        assert(marker[..] == "dd-storage-v1");
        admitted_storage();
        return;
    }'''))

    # Fork before any SQL connection or listener exists. Route only
    # shard numbers over the DD queue, never a parent registry handle.
    anchor = "    let initialized = rt_init(g_srv.data_dir[..],false,false);"
    app.write_text(replace(app.read_text(),anchor,'''    assert(tcp::completion_fd() >= 3 && ddsql::pool.len == 0);
    serving_deployment = true;
    start_local_sql_pool();
'''+anchor))
    entry = dest/"dd_scheduler.goose"
    text = replace(entry.read_text(),"SqlJob { db: db, token: shard,","SqlJob { db: shard+1, token: shard,")
    entry.write_text(replace(text,"dd_db_submit(db, shard,","dd_db_submit(shard+1, shard,"))
    store = dest/"dd_storage.goose"
    anchor = "    let db = dd_db_open(path[..]);"
    store.write_text("import sqlite.sql_abi;\n"+replace(store.read_text(),anchor,'''    if st.memory_mode || st.data_dir.len != 0 { return -1; }
    ddsql::allow_storage_init = true;
    ddsql::allow_writes = true;
    ddsql::allow_checkpoints = true;
    let db = dd_db_open(path[..]);
    ddsql::allow_checkpoints = false;
    ddsql::allow_writes = false;
    ddsql::allow_storage_init = false;'''))

    # Wtime observes dead children during timed queue reads. Polling
    # only completion_fd can hang forever after an unacknowledged exit.
    # Share the same private health queue as the Linux socket adapter.
    health = section(module,"struct HealthTick", "fn await_worker(")
    persistence = dest/"dd_persistence.goose"
    persistence.write_text(replace(module,health,""))
    store.write_text(store.read_text()+"\n"+health+"""
fn check_sql_workers() {
    let now = clock_ns();
    if now-checked_at >= 25000000 {
        checked_at = now;
        let _,got = qget<HealthTick>(1);
        assert(!got);
    }
}
""")
    app.write_text(replace(app.read_text(),"        let n = tcp::wait(poll, wait_ms);","""        let n = tcp::wait(poll, if wait_ms < 0 { 25 } else { min(wait_ms,25) });
        check_sql_workers();"""))
    entry.write_text(replace(entry.read_text(),"        let _n = tcp::wait(poll, fetch_wait_ms(250));",
                             """        let _n = tcp::wait(poll, fetch_wait_ms(25));
        check_sql_workers();"""))

    # Only the disposable full native test image gets these barriers.
    # Server startup reads EOF for ordinary runs. No endpoint controls a
    # barrier, and all locks and writes still go through the real pager.
    app.write_text(replace(app.read_text(),"    start_local_sql_pool();",
        "    let _ = read_line(ddsql::test_cut);\n    start_local_sql_pool();"))
    sql = tree/"src/sqlite"
    owner = sql/"sql_owner.goose"
    owner.write_text(replace(owner.read_text(),"fn phase(h: Recovery&, label: const u8[:], n: i64) {}",r'''
var test_cut: u8[>..] = [];
var test_armed = false;
fn test_barrier(scope: const u8[:], label: const u8[:], n: i64) {
    if !test_armed || test_cut.len == 0 { return; }
    var point: u8[>..] = [];
    format(point,scope,label,n);
    if point[..] == test_cut[..] {
        write_stdout("cut\n");
        flush_stdout();
        var line: u8[>..] = [];
        let _ = read_line(line);
        abort("lost supervisor");
    }
}

fn phase(h: Recovery&, label: const u8[:], n: i64) {
    test_barrier("wal-",label,n);
}'''))
    tx = sql/"sql_write.goose"
    tx.write_text(replace(tx.read_text(),"        var monitor = Recovery {};",
        "        test_armed = tx.history_end > 4096;\n        var monitor = Recovery {};"))
    ck = sql/"sql_checkpoint.goose"
    ck.write_text(replace(ck.read_text(),"fn phase(h: CheckpointHook&, label: const u8[:], n: i64) {}",
        'fn phase(h: CheckpointHook&, label: const u8[:], n: i64) { test_barrier("db-",label,n); }'))
