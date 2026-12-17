"""Select DD's four SQL workers and scheduler batching in a private staging directory."""
from pathlib import Path
import subprocess
import sys
from dd_observer import section,definition


def dispatch(source,src,sockets=None):
    storage = (src/"dd_storage.goose").read_text()
    scheduler = (src/"dd_scheduler.goose").read_text()
    conn = (src/"dd_conn.goose").read_text()
    queue = groups(storage,scheduler,src)
    if sockets:
        adapter = sockets.read_text()
        for name in ("socket_request","write_socket","send_guest","await_decision"):
            queue += definition(adapter,"fn "+name+"(")
        queue += (Path(__file__).resolve().parents[1]/"tests/dd/callbacks.goose").read_text()
    worker = definition(storage,"thread_fn sql_worker(")
    # A queue contains a one-based logical shard number. No database,
    # statement, observer or lane object is inherited by the four workers.
    worker = worker.replace("let job = qget","var job = qget")
    body = section(worker,"        if job.memory {","        } else if !job.write")
    # DD sends the shard as the token. Barrier tests use a separate
    # serial, so recover the shard from the logical queue address.
    single = body[body.index("            var st ="):]
    single = single.replace("job.token", "shard")
    worker = worker.replace(body,'''        let shard = job.db-1;
        assert(shard >= 0 && shard < 32 && (!serving_deployment || job.token == shard));
        if job.memory && !classify_memory(job,shard) {
            assert(qput(SqlDone { -2-job.token, memory, copy(rows) }));
            dd_notify();
            continue;
        }
        let grouped = job.group_count > 0;
        assert(!grouped || (job.write && !job.memory));
        var path: u8[>..] = [];
        if serving_deployment { path.append("state/"); }
        path.append("shard-");
        if shard < 10 { path.push('0'); }
        format_int(path,shard);
        path.append(".db");
        ddsql::allow_writes = job.write;
        ddsql::executor_shard = if serving_deployment { shard } else { -1 };
        job.db = dd_db_open(path[..]);
        ddsql::executor_shard = -1;
        ddsql::allow_writes = false;
        if job.db <= 0 {
            assert(qput(SqlDone { -2-job.token, memory, copy(rows) }));
            dd_notify();
            continue;
        }
        if grouped {
            ok = run_group(job,shard,memory,rows);
        } else if job.memory {
'''+single+'''            if !serving_deployment { barrier(job.token,false); }
''')
    group = "            if job.group_count > 1 { ok = apply_memory_group(job,memory,rows); }\n            else { ok = db_batch(job.db, job.write, job.batch[..], rows); }"
    if worker.count(group)!=1:
        raise ValueError("DD KV dispatch changed")
    worker = worker.replace(group,'''            ok = db_batch(job.db, job.write, job.batch[..], rows);
            if !serving_deployment {
                if job.write { barrier(job.token); } else { assert(qput(Paused { job.token })); let _ = qget<Proceed>(); }
            }''')
    worker = worker.replace("        if !ok { rows.clear(); }",'''        // A failed commit that retired the owner has an unknown outcome.
        // Fail the pool before publishing an ordinary rollback.
        if !ok { assert(ddsql::owner(job.db) >= 0); rows.clear(); }
        if grouped && ok && !serving_deployment { group_published(job.token); }
        else if job.write && ok && !serving_deployment { barrier(-job.token); }
        dd_db_close(job.db);''')
    # The registered L55 host imports DD storage. Share its queues,
    # submit/poll/drain and connection helpers. Only choose the worker
    # that resolves a logical shard after spawn in this disposable probe.
    queue += worker.replace("thread_fn sql_worker(", "thread_fn local_worker(")
    queue += definition(storage,"fn start_sql_workers(").replace("start_sql_workers","start_local_sql_pool").replace(
        "thread_spawn(sql_worker)","thread_spawn(local_worker)")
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
    if sockets:
        source = source.replace(marker,'''    if argv.len == 3 && argv[1] == "callback" && argv[2] == "start" { compiled_memory(fd,argv[2],"",""); return; }
    if argv.len == 5 && argv[1] == "callback" && argv[2] == "restart" { compiled_memory(fd,argv[2],argv[3],argv[4]); return; }
'''+marker)
    source = source.replace(marker,'''    if argv.len == 3 && argv[1] == "mutate" { mutation_test(fd,argv[2]); return; }
    if argv.len == 3 && argv[1] == "pool" { pool_test(fd,argv[2]); return; }
'''+marker)
    return "\n".join([source,queue,
        section(conn,"const CONN_HTTP:","fn pool_add_conn("),
        "import guest.http_encoding;",
        section(scheduler,"const SCRIPTW_SLOTS:","fn init_fetches("),
        definition(scheduler,"fn memory_blocked("),definition(scheduler,"fn next_waiter("),
        """fn dispatch_writes(shard: i64,token: i64,floor: i64,malformed: bool) -> bool {
    var slot = next_waiter(shard);
    assert(slot >= 0 && g_fetch.jobs[slot].op == 2);""",kv,"    return rc == 0;\n}",
        (Path(__file__).resolve().parents[1]/"tests/dd/dispatch.goose").read_text()])


def groups(storage,scheduler,src):
    # Share the pinned commit decoder, per-command savepoints, command
    # fixture and row mutations with the stock/rollback differential.
    tests = Path(__file__).resolve().parents[1]/"tests/dd"
    selected = subprocess.check_output([sys.executable,"-B",tests/"group_source.py",
                                        src/"dd_storage.goose"],text=True)
    selected = (selected[:selected.index("fn memory_replay(")] + selected[selected.index("fn apply_memory_group("):])
    selected = selected.replace("memory_step(", "commit_step(").replace("apply_memory_group(", "apply_staged_group(")
    adapter = (tests/"candidate.goose").read_text()
    trace = definition((tests/"group_trace.goose").read_text(),"fn fill_group(")
    trace = trace.replace("add_command(job,", "queue_command(job,")
    batch = definition(scheduler,"fn start_batch(")
    admission = section(batch,"        if pending_commit(slot)", "        } else {")
    admission = admission.replace("let owner = g_rt.workers[part.worker];","assert(part.worker == 0);")
    admission = admission.replace("g_rt.str_buf[owner.name_off..owner.name_off + owner.name_len]",'"w"')
    return "\n".join([selected, definition(adapter,"fn stage_nodes("),
        definition(adapter,"fn group_nodes("), definition(scheduler,"fn pending_commit("),trace,
        """fn assemble(shard: i64,request: SqlJob&) {
    let slot = next_waiter(shard);
    assert(slot >= 0);
    g_fetch.jobs[slot].state = FETCH_IO;
""",admission,"    } else { abort(\"requires adjacent commits\"); }\n}",
        (tests/"mutations.goose").read_text()])
