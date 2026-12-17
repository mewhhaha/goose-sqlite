// All gates here use isolated, existing state/shard-00.db contents.
// Barriers pause the actual sql_worker after SQL, before its completion.
import guest.notify;
import sqlite.kv;
import guest.dd_crypto;

struct Paused { token: i64 }
struct Proceed { token: i64 }

fn barrier(token: i64, write: bool = true) {
    assert(qput(Paused { token }));
    dd_notify();
    let ack = qget<Proceed>();
    assert(ack.token == token);
    // The worker alone owns the test barrier. The supervisor remains in
    // its ordinary result wait and never receives a death notification.
    if !write { return; }
    if token > 0 { control("writing"); }
    else { control("published"); }
}

fn waiting(fd: i64,token: i64) {
    loop {
        assert(tcp::completion_fd() == fd);
        let held,ok = qpoll<Paused>();
        if ok { assert(held.token == token); return; }
        await_worker(fd);
    }
}

fn collect(fd: i64,token: i64,rows: u8[>..]&,memory: MemoryResult&) -> i64 {
    assert(qput(Proceed { token }));
    // A previous job can still have a delayed delivery. Only accept a
    // receipt for this shard's single running token, success or failure.
    loop {
        let done = completed(fd,rows,memory);
        if done == token || done == -2-token { return done; }
        assert((done >= 0 && done < token) || (done <= -2 && done > -2-token));
        rows.clear();
        memory = MemoryResult {};
    }
}

fn parked(fd: i64,lane: i64,key: i64,wire: const u8[:]) -> ScriptResult {
    assert(dd_scriptw_submit(lane,key,wire,0,executor::deadline(30000),true,StorageToken {}) == 0);
    let msg = incoming(fd,lane);
    let end = msg.first+msg.second;
    assert(state_shard_index("fixture",msg.data[..msg.first],msg.data[msg.first..end]) == 0);
    var job = FetchJob { worker: 0,state: FETCH_WAIT,shard: 0,op: msg.op,order: key,
                         binding_len: msg.first,key_end: end, .. };
    g_fetch.jobs[lane] = job;
    pool_slot_append(g_pending,lane,msg.data[..]);
    return msg;
}

fn pool_test(fd: i64,mode: const u8[:]) {
    var bindings: u8[>..] = [0];
    put_bytes_u32(bindings,"KV");
    if mode == "restart" { restart_local_sql_pool(fd,bindings[..]); return; }
    prepare(4,"export default {async fetch(req,env) {await env.KV.put('hello','first'); return new Response('success');}}",bindings);
    prepare(5,"export default {async fetch(req,env) {await env.KV.put('hello','last'); return new Response('success');}}",bindings);
    var mem: u8[>..] = [1];
    put_bytes_u32(mem,"M");
    prepare(6,"export default {async fetch(req,env) {const v=await env.M.get('21').read(tx=>tx.get('item'));return new Response(v);}}",mem);
    var req = HttpRequest {};
    var wire: u8[>..] = [];
    assert(scriptw_request(req,"GET","https://fixture.example.com/",wire));
    for _ in SCRIPTW_SLOTS {
        g_fetch.jobs.push(FetchJob {});
        let _slot = pool_alloc_slot(g_pending,256);
    }
    assert(ddsql::pool.len == 0);
    start_local_sql_pool();
    assert(db_threads.len == 4);
    let first = parked(fd,1,4,wire);
    let last = parked(fd,0,5,wire);
    let point = parked(fd,2,6,wire);
    assert(first.op == 2 && last.op == 2 && point.op == 4 && point.data[..] == "M21pitem");
    // Four independent read jobs park before any worker is released.
    var p = SqlParams {};
    var data: u8[>..] = [];
    sql_batch_add(data,"SELECT version FROM state_floor WHERE singleton = 1",p);
    for i in 4 { assert(dd_db_submit(1+i,1000+i,0,data[..]) == 0); }
    var seen: bool[4] = [false;4];
    for _ in 4 {
        let entered = qget<Paused>();
        assert(entered.token >= 1000 && entered.token < 1004 && !seen[entered.token-1000]);
        seen[entered.token-1000] = true;
    }
    control("parallel");
    for _ in 4 { assert(qput(Proceed { 0 })); }
    var rows: u8[>..] = [];
    var memory = MemoryResult {};
    for _ in 4 {
        let done = completed(fd,rows,memory);
        assert(done >= 1000 && done < 1004 && seen[done-1000]);
        assert(floor_value(rows[..]) == 100+done-1000);
        seen[done-1000] = false;
    }
    var box = lanes::Inbox {};
    ddsql::allow_writes = true;
    let db = dd_db_open("shard-00.db");
    ddsql::allow_writes = false;
    assert(db > 0 && lanes::attach(box,db,1));
    let observer = sql_observer(db);
    let initial = sql_version(observer);
    assert(initial > 0);
    let a = lanes::reserve(box,1,true);
    let b = lanes::reserve(box,0,true);
    let group = [a,b];
    let m = lanes::reserve(box,2,false,true);
    assert(m.serial > 0 && sql_memory_try_pin(db) == 0 && sql_version(observer) < 0);
    assert(lanes::claim(box,m,false) < 0 && lanes::claim_batch(box,group[..],true) == db);
    let failed = mode == "rollback";
    assert(dispatch_writes(0,a.serial,100,failed));
    assert(g_fetch.jobs[1].position == 0 && g_fetch.jobs[0].position == 1);
    waiting(fd,a.serial);
    // One client disconnects. Both revisions remain part of this batch.
    assert(lanes::cancel(box,a) == lanes::Cancel.Draining && sql_version(observer) < 0);
    assert(qput(Proceed { a.serial }));
    if !failed {
        waiting(fd,-a.serial);
        assert(sql_version(observer) < 0);
        assert(qput(Proceed { -a.serial }));
    }

    let done = completed(fd,rows,memory);
    assert(sql_version(observer) < 0);
    assert(done == (if failed { -2-a.serial } else { a.serial }));
    if failed { assert(rows.len == 0); } else { assert(floor_value(rows[..]) == 102); }
    var replies = [lanes::Delivery.Stale;2];
    assert(lanes::finish_batch(box,group[..],true,replies[..]));
    assert(replies[0] == lanes::Delivery.Discard && replies[1] == lanes::Delivery.Reply);
    assert(!lanes::finish_batch(box,group[..],true,replies[..]));
    assert(sql_version(observer) == initial + (if failed { 0 } else { 1 }));
    terminal(fd,0,!failed);

    // Preserve the original pending callback through worker dispatch and
    // body delivery. Only its own read release may restore local pins.
    assert(lanes::claim(box,m,false) == db);
    assert(!lanes::finish_batch(box,group[..],true,replies[..]));
    assert(sql_memory_try_pin(db) == 0);
    var request = SqlJob { db: 1,token: m.serial,write: false,memory: true,name_len: 7,
        binding_len: point.first,key_end: point.first+point.second,batch: [], .. };
    request.batch.append("fixture");
    request.batch.append(point.data[..]);
    assert(qput(request));
    waiting(fd,m.serial);
    assert(sql_memory_try_pin(db) == 0);
    let stop = mode == "cancel";
    control("point");
    if stop { assert(lanes::cancel(box,m) == lanes::Cancel.Draining); }
    // Late success and rejection on the real queue after a new claim.
    assert(qput(SqlDone { a.serial,MemoryResult { expected: 444, .. },[65] }));
    assert(qput(SqlDone { -2-a.serial,MemoryResult { expected: 555, .. },[66] }));
    assert(sql_memory_try_pin(db) == 0 && collect(fd,m.serial,rows,memory) == m.serial);
    assert(memory.expected == 91 && rows[..] == "\"memory\"");
    if !stop {
        assert(dd_scriptw_submit(2,0,rows[..],0,executor::deadline(10000),true,
            StorageToken { expected: memory.expected, .. }) == 0);
        let release = take_result(fd,2);
        assert(release.op == SCRIPTW_RELEASE_READ);
    }
    assert(sql_memory_try_pin(db) == 0);
    let receipt = lanes::finish(box,m,true);
    assert(receipt == (if stop { lanes::Delivery.Discard } else { lanes::Delivery.Reply }));
    assert(lanes::finish(box,m,true) == lanes::Delivery.Stale);
    assert(sql_memory_try_pin(db) == 1 && sql_memory_unpin(db) == 0);
    if !stop {
        let response = take_result(fd,2);
        var body: u8[>..] = [];
        var hdrs: u8[>..] = [];
        var status: i64 = 0;
        assert(response.op == -2 || response.op == 5);
        assert(scriptw_response(response.data[..response.first],status,hdrs,body,false));
        assert(status == 200 && body[..] == "memory");
    }
    db_drain_workers();
    assert(db_threads.len == 0);
    stop_generation(box,observer);
    assert(completion::shutdown() == 0);
    print("joined");
}

fn control(stage: const u8[:]) {
    print(stage);
    var line: u8[>..] = [];
    assert(read_line(line) && line[..] == "go");
}

// Wtime checks worker exit status only on a timed queue wait. Keep the
// completion descriptor as the fast path. A timeout is never a death.
// Nobody sends this private type. A failed child retires the whole host.
struct HealthTick { unused: i64 }
var checked_at: i64 = 0;
fn await_worker(fd: i64) {
    let rc = linux::wait_one(fd,linux::READ,25);
    assert(rc == 0 || rc == linux::READ);
    let now = clock_ns();
    if rc == 0 || now-checked_at >= 25000000 {
        checked_at = now;
        let _,got = qget<HealthTick>(1);
        assert(!got);
    }
}

fn completed(fd: i64,rows: u8[>..]&,memory: MemoryResult&) -> i64 {
    rows.clear();
    loop {
        assert(tcp::completion_fd() == fd);
        let done = dd_db_poll(rows,memory);
        if done != -1 { return done; }
        await_worker(fd);
    }
}

fn take_result(fd: i64,lane: i64) -> ScriptResult {
    loop {
        assert(tcp::completion_fd() == fd);
        let msg,ok = qpoll<ScriptResult>();
        if ok { assert(msg.lane == lane); return msg; }
        await_worker(fd);
    }
}

fn floor_value(data: const u8[:]) -> i64 {
    var result = SqlResult {};
    var offset: i64 = 0;
    assert(sql_batch_next(data,offset,result) && offset == data.len);
    assert(result.row_count == 1 && result.col_count == 1);
    return sql_cell_i64(result,0,0);
}

// A fresh supervisor after failure may inspect the surviving revision.
// Never repeat the failed submit on the strength of a missing reply.
fn restart_local_sql_pool(fd: i64,bindings: const u8[:]) {
    prepare(3,"export default {async fetch(req,env) {return new Response(await env.KV.get('hello'));}}",bindings);
    var req = HttpRequest {};
    var wire: u8[>..] = [];
    assert(scriptw_request(req,"GET","https://fixture.example.com/",wire));
    assert(ddsql::pool.len == 0);
    start_local_sql_pool();
    let db = dd_db_open("shard-00.db");
    let observer = sql_observer(db);
    let before = sql_version(observer);
    assert(before > 0);
    let key = sqlite::Key { "fixture","KV","hello" };
    let prior = ddsql::Revision { 100,100,"previous","text" };
    let published = ddsql::Revision { 102,102,"last","text" };
    let evidence = ddsql::reconcile(db,key,prior,published);
    if evidence == ddsql::Evidence.Diverged {
        print("diverged");
        dd_db_close(db);
        db_drain_workers();
        script_shutdown();
        assert(completion::shutdown() == 0);
        return;
    }
    assert(evidence == ddsql::Evidence.Prior || evidence == ddsql::Evidence.Published);
    let expected = if evidence == ddsql::Evidence.Prior { prior } else { published };
    assert(dd_scriptw_submit(0,3,wire,0,executor::deadline(30000),true,StorageToken {}) == 0);
    let query = incoming(fd,0);
    assert(query.op == 1 && query.first == 2 && query.second == 5 && query.data[..] == "KVhello");
    var p = SqlParams {};
    var data: u8[>..] = [];
    sql_batch_add(data,"SELECT version FROM state_floor WHERE singleton = 1",p);
    kv_params(p,"fixture",query.data[..query.first],query.data[query.first..]);
    sql_batch_add(data,LOOKUP,p);
    assert(dd_db_submit(1,1,0,data[..]) == 0);
    let entered = qget<Paused>();
    assert(entered.token == 1 && qput(Proceed { 0 }));
    var rows: u8[>..] = [];
    var mem = MemoryResult {};
    assert(completed(fd,rows,mem) == 1);
    var result = SqlResult {};
    var off: i64 = 0;
    assert(sql_batch_next(rows[..],off,result) && result.row_count == 1);
    assert(sql_cell_i64(result,0,0) == expected.floor);
    assert(sql_batch_next(rows[..],off,result) && result.row_count == 1 && off == rows.len);
    assert(sql_cell_bytes(result,0,0) == expected.value && sql_version(observer) == before);
    dd_db_close(db);
    assert(ddsql::reconcile(db,key,prior,published) == ddsql::Evidence.Unavailable);
    print(expected.floor);
    assert(dd_scriptw_submit(0,0,sql_cell_bytes(result,0,0),0,executor::deadline(10000),true,StorageToken {}) == 0);
    let response = incoming(fd,0);
    var status: i64 = 0;
    var body: u8[>..] = [];
    var hdrs: u8[>..] = [];
    assert((response.op == -2 || response.op == 5) && scriptw_response(response.data[..response.first],status,hdrs,body,false));
    assert(status == 200);
    print(body[..]);
    db_drain_workers();
    script_shutdown();
    assert(completion::shutdown() == 0);
}
