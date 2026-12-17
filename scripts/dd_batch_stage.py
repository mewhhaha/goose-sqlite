"""Select DD's four SQL workers and scheduler batching on disposable shard zero."""
from pathlib import Path
from dd_observer import section,definition


def dispatch(source,src):
    storage = (src/"dd_storage.goose").read_text()
    scheduler = (src/"dd_scheduler.goose").read_text()
    conn = (src/"dd_conn.goose").read_text()
    queue = section(storage,"struct SqlJob {","// Only adjacent commits")
    worker = definition(storage,"thread_fn sql_worker(")
    # A queue contains a one-based logical shard number. No database,
    # statement, observer or lane object is inherited by the four workers.
    worker = worker.replace("let job = qget","var job = qget")
    body = section(worker,"        if job.memory {","        } else if !job.write")
    worker = worker.replace(body,'''        assert(job.db >= 1 && job.db <= 4 && job.group_count == 0);
        ddsql::allow_writes = job.write;
        let files = ["shard-00.db","shard-01.db","shard-02.db","shard-03.db"];
        job.db = dd_db_open(files[job.db-1]);
        ddsql::allow_writes = false;
        assert(job.db > 0);
        if job.memory {
            assert(!job.write && job.expected < 0);
            let data = job.batch[job.name_len..];
            assert(data[job.key_end] == 'p');
            ok = memory_point(job.db,true,job.batch[..job.name_len],data[..job.binding_len],
                data[job.binding_len..job.key_end],data[job.key_end+1..],memory.expected,rows);
            barrier(job.token,false);
''')
    group = "            if job.group_count > 1 { ok = apply_memory_group(job,memory,rows); }\n            else { ok = db_batch(job.db, job.write, job.batch[..], rows); }"
    if worker.count(group)!=1:
        raise ValueError("DD KV dispatch changed")
    worker = worker.replace(group,'''            ok = db_batch(job.db, job.write, job.batch[..], rows);
            if job.write { barrier(job.token); } else { assert(qput(Paused { job.token })); let _ = qget<Proceed>(); }''')
    worker = worker.replace("        if !ok { rows.clear(); }",'''        // A failed commit that retired the owner has an unknown outcome.
        // Fail the pool before publishing an ordinary rollback.
        if !ok { assert(ddsql::owner(job.db) >= 0); rows.clear(); }
        if job.write && ok { barrier(-job.token); }
        dd_db_close(job.db);''')
    queue += worker + storage[storage.index("var db_threads:"):]
    # Preserve DD's next_waiter ordering, position assignment, adjacent-key
    # coalescing and SQL construction. Only one deployment and shard here.
    start = definition(scheduler,"fn start_batch(")
    kv = section(start,"    let write =","    if rc < 0 {")
    kv = kv.replace(section(kv,"    let db = ensure_state_shard","    var batch:"),"    let db = shard+1;\n")
    kv = kv.replace("g_storage.shard_versions[shard]","floor")
    kv = kv.replace("        let w = g_rt.workers[job.worker];","        assert(job.worker == 0);")
    kv = kv.replace("g_rt.str_buf[w.name_off..w.name_off + w.name_len]",'"fixture"')
    kv = kv.replace("dd_db_submit(db, shard,","dd_db_submit(db, token,")
    kv = kv.replace("    let rc = ","    if malformed { batch.push(1); }\n    let rc = ")
    marker = "    if argv.len == 2 { exercise_lanes"
    if source.count(marker)!=1:
        raise ValueError("review registered entry")
    source = source.replace(marker,'''    if argv.len == 3 && argv[1] == "pool" { pool_test(fd,argv[2]); return; }
'''+marker)
    return "\n".join([source,queue,definition(storage,"fn memory_point("),
        section(conn,"const CONN_HTTP:","fn pool_add_conn("),
        "import guest.http_encoding;",
        section(scheduler,"const SCRIPTW_SLOTS:","fn init_fetches("),
        definition(scheduler,"fn memory_blocked("),definition(scheduler,"fn next_waiter("),
        """fn dispatch_writes(shard: i64,token: i64,floor: i64,malformed: bool) -> bool {
    var slot = next_waiter(shard);
    assert(slot >= 0 && g_fetch.jobs[slot].op == 2);""",kv,"    return rc == 0;\n}",
        (Path(__file__).resolve().parents[1]/"tests/dd/dispatch.goose").read_text()])
