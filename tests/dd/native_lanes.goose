// Added only to the registered Linux probe. The actual native JS cores see
// neither SQL handles nor the pending observer. All DB access is serialized.
import sqlite.lane;
import sqlite.sql_owner;

struct Submission {
    stamp: lanes::Stamp,
    data: u8[>..],
}

fn incoming(fd: i64, lane: i64) -> ScriptResult {
    assert(linux::wait_one(fd,linux::READ,10000) == linux::READ);
    assert(tcp::completion_fd() == fd);
    let msg,ok = qpoll<ScriptResult>();
    assert(ok && msg.lane == lane && msg.local_reads == 0 && msg.local_points == 0);
    return msg;
}

fn yielded(fd: i64, lane: i64, key: i64, wire: const u8[:]) -> ScriptResult {
    assert(dd_scriptw_submit(lane,key,wire,0,executor::deadline(30000),true,StorageToken {}) == 0);
    let msg = incoming(fd,lane);
    assert(msg.first == 2 && msg.second == 5 && msg.data[..7] == "KVhello");
    assert(msg.op == 2 && msg.data.len > 7);
    return msg;
}

fn enqueue(box: lanes::Inbox&, msg: const ScriptResult&) -> lanes::Stamp {
    let stamp = lanes::reserve(box,msg.lane,true);
    assert(stamp.serial > 0 && lanes::reserve(box,msg.lane,true).serial == 0);
    var batch: u8[>..] = [];
    var p = SqlParams {};
    kv_batch_begin(batch,0,1);
    let end = msg.first+msg.second;
    kv_params(p,"fixture",msg.data[..msg.first],msg.data[msg.first..end]);
    kv_write_params(p,msg.data[end..],"text",false,0);
    sql_batch_add(batch,KV_UPSERT_SQL,p);
    kv_batch_end(batch);
    if !qput(Submission { stamp,copy(batch) }) {
        assert(lanes::cancel(box,stamp) == lanes::Cancel.Withdrawn);
        abort("submission queue full");
    }
    return stamp;
}

fn terminal(fd: i64,lane: i64,ok: bool) {
    assert(dd_scriptw_submit(lane,0,"",if ok { -4 } else { -3 },executor::deadline(30000),true,StorageToken {}) == 0);
    let msg = incoming(fd,lane);
    if !ok {
        assert(msg.op == -1 && msg.data[..msg.first] == "Error: KV put failed");
        return;
    }
    var body: u8[>..] = [];
    var headers: u8[>..] = [];
    var status: i64 = 0;
    assert((msg.op == -2 || msg.op == 5) && scriptw_response(msg.data[..msg.first],status,headers,body,false));
    assert(status == 200 && body[..] == "success");
}

fn open_lane(box: lanes::Inbox&, generation: i64) -> i64 {
    ddsql::allow_writes = true;
    let db = dd_db_open("shard.db");
    ddsql::allow_writes = false;
    assert(db > 0 && lanes::attach(box,db,generation));
    let obs = sql_observer(db);
    assert(obs > 0 && sql_version(obs) > 0);
    return obs;
}

fn stop_generation(box: lanes::Inbox&, obs: i64) {
    let db = box.db;
    assert(lanes::detach(box) && lanes::idle(box));
    assert(sql_version(obs) >= 0);
    dd_db_close(db);
    assert(sql_version(obs) < 0);
    script_shutdown();
    for slot in guests { assert(slot.id == 0); }
    for entry in inherited { assert(entry.key == 0); }
    assert(script_cache.modules.len == 0 && core_threads[0] < 0);
}

fn exercise_lanes(fd: i64,mode: const u8[:]) {
    assert(mode == "handoff" || mode == "cut" || mode == "drain" || mode == "sync");
    var box = lanes::Inbox {};
    qlimit<Submission>(8);
    var bindings: u8[>..] = [0];
    put_bytes_u32(bindings,"KV");
    var req = HttpRequest {};
    var wire: u8[>..] = [];
    assert(scriptw_request(req,"GET","https://fixture.example.com/",wire));
    prepare(4,"export default {async fetch(req,env) {await env.KV.put('hello','obsolete'); return new Response('success');}}",bindings);
    let first = yielded(fd,0,4,wire);
    let obs = open_lane(box,1);
    let cancelled = enqueue(box,first);
    assert(sql_version(obs) < 0);
    assert(lanes::cancel(box,cancelled) == lanes::Cancel.Withdrawn);
    assert(lanes::cancel(box,cancelled) == lanes::Cancel.Stale && sql_version(obs) > 0);
    terminal(fd,0,false);
    let retry = yielded(fd,0,4,wire);
    let old = enqueue(box,retry);
    let stale = qget<Submission>();
    assert(stale.stamp.serial == cancelled.serial && lanes::claim(box,stale.stamp,true) < 0);
    let other = yielded(fd,1,4,wire);
    let second = enqueue(box,other);
    assert(script_owners[0] == 0 && script_owners[1] == 0 && sql_version(obs) < 0);
    stop_generation(box,obs);
    write_stdout("retired\n");

    // This generation compiles only after the old core and templates exit.
    prepare(5,"export default {async fetch(req,env) {await env.KV.put('hello','stored'); return new Response('success');}}",bindings);
    let current = yielded(fd,0,5,wire);
    let newer = open_lane(box,2);
    let live = enqueue(box,current);
    for stamp in [old,second] {
        let expired = qget<Submission>();
        assert(expired.stamp.serial == stamp.serial && lanes::claim(box,expired.stamp,true) < 0);
        assert(lanes::finish(box,stamp,true) == lanes::Delivery.Stale);
        assert(lanes::cancel(box,stamp) == lanes::Cancel.Stale);
    }
    let active = qget<Submission>();
    assert(active.stamp.serial == live.serial && sql_version(newer) < 0);
    assert(lanes::claim(box,active.stamp,false) < 0);
    let db = lanes::claim(box,active.stamp,true);
    assert(db > 0 && lanes::claim(box,active.stamp,true) < 0);
    var line: u8[>..] = [];
    write_stdout("claimed\n");
    assert(read_line(line) && line[..] == "commit");
    var rows: u8[>..] = [];
    if mode == "drain" {
        assert(dd_db_exec(db,"BEGIN IMMEDIATE","") >= 0);
        assert(db_batch(db,true,active.data[..],rows));
        write_stdout("staged\n");
        line.clear();
        assert(read_line(line) && line[..] == "cancel");
        assert(lanes::cancel(box,live) == lanes::Cancel.Draining);
        assert(!lanes::detach(box) && sql_version(newer) < 0);
        assert(lanes::reserve(box,0,true).serial == 0);
        assert(dd_db_exec(db,"COMMIT","") >= 0);
        assert(lanes::finish(box,live,true) == lanes::Delivery.Discard);
        assert(lanes::finish(box,live,true) == lanes::Delivery.Stale);
        stop_generation(box,newer);
        assert(completion::shutdown() == 0);
        write_stdout("drained\n");
        return;
    }
    let ok = run_job(BatchJob { db: db,write: true,batch: active.data[..] },rows);
    if mode == "sync" {
        assert(!ok && rows.len == 0 && sql_version(newer) < 0);
        assert(lanes::finish(box,live,false) == lanes::Delivery.Uncertain);
        assert(lanes::reserve(box,0,true).serial == 0 && lanes::detach(box));
        script_shutdown();
        assert(completion::shutdown() == 0);
        write_stdout("uncertain\n");
        return;
    }
    assert(ok);
    var offset: i64 = 0;
    var result = SqlResult {};
    assert(sql_batch_next(rows,offset,result) && offset == rows.len);
    assert(sql_cell_i64(result,0,0) == 101);
    write_stdout("committed\n");
    line.clear();
    assert(read_line(line) && line[..] == "deliver");
    assert(mode != "cut");
    assert(lanes::finish(box,live,true) == lanes::Delivery.Reply);
    assert(lanes::finish(box,live,true) == lanes::Delivery.Stale && sql_version(newer) > 0);
    terminal(fd,0,true);
    stop_generation(box,newer);
    assert(completion::shutdown() == 0);
    write_stdout("acknowledged\n");
}
