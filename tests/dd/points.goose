// Deterministic lane and event-loop dispatch. All cache, admission,
// version and release decisions run in the pinned DD sources.
var wake: i64 = -1;
root struct PointLane {
    point: StorageRow = StorageRow {},
    pinned: bool = false,
}
var lane = PointLane {};

fn dd_notify() { assert(linux::notify(wake) == 0); }

fn init_points() {
    wake = linux::wakeup();
    assert(wake >= 0);
    memo_init();
    for _ in SCRIPTW_SLOTS { let _slot = pool_alloc_slot(g_pending,256); }
}

fn stop_points() {
    trap(lane);
    for i in SCRIPTW_SLOTS { end_memory(i); }
    assert(linux::close(wake) == 0);
}

fn submit_fetch(slot: i64, module_key: i64, data: const u8[:], status: i64) {
    let token = before_submit(slot,module_key,status);
    remember_row(lane.point,token,"bkpx",1,2,data);
}

fn query_point(db: i64) {
    var expected: i64 = -1;
    var data: u8[>..] = [];
    if !memory_point(db,true,"w","b","k","x",expected,data) { abort("point query"); }
    g_fetch.jobs[3].expected = expected;
    memo_save_point(g_fetch.jobs[3],"bkpx",data[..]);
    g_pending.slots[3].len = 2;
    submit_fetch(3,0,data[..],0);
}

fn point_action(op: const u8[:], db: i64, shard: i64) {
    var rc: i64 = 0;
    if op == "m-request" {
        register_job(3,4,shard);
        assert(next_waiter(shard) == 3);
        if memo_memory_point(3,g_fetch.jobs[3],pool_slot_slice(g_pending,3)) { rc = 1; }
    }
    else if op == "m-query" { query_point(db); rc = g_fetch.jobs[3].expected; }
    else if op == "m-release" { scheduled_release(3); }
    else if op == "m-revision" { rc = g_fetch.jobs[3].expected; }
    else if op == "m-read" || op == "m-wrong" {
        assert(!lane.pinned);
        var data: u8[>..] = [];
        let split = if op == "m-read" { 1 } else { 0 };
        if read_local_row(lane.point,"bkpx",split,2,data) {
            lane.pinned = true;
            print(data.len);
            write_stdout(data[..]);
            flush_stdout();
            return;
        }
        assert(data.len == 0);
        rc = -1;
    }
    else if op == "m-trap" {
        trap(lane);
    }
    else if op == "m-transfer" || op == "m-abort" || op == "m-invalid" {
        assert(lane.pinned);
        var token = StorageToken {};
        if op == "m-invalid" {
            assert(!follow_up(lane,"bzgu",token) && !follow_up(lane,"bkc",token));
            assert(lane.pinned && token.observer < 0);
        } else {
            let msg = if op == "m-transfer" { "bkgx" } else { "bka" };
            assert(follow_up(lane,msg,token));
            if token.observer >= 0 { deliver_pin(Delivery { transfer: token },shard); }
        }
    }
    else if op == "m-get" {
        assert(next_waiter(shard) == 3);
        var expected = g_fetch.jobs[3].expected;
        var data: u8[>..] = [];
        if memory_items(db,"w","b","k",'g',"x",expected,data) {
            g_pending.slots[3].len = 2;
            let _ = before_submit(3,0,0);
            print(data.len);
            write_stdout(data[..]);
            flush_stdout();
            return;
        }
        assert(data.len == 0);
        g_fetch.jobs[3].expected = -1;
        pool_slot_consume(g_pending,3,g_pending.slots[3].len);
        submit_fetch(3,0,"",-3);
        rc = -3;
    }
    else if op == "m-wait" { register_job(4,4,shard); }
    else if op == "m-second" { register_job(5,4,shard); }
    else if op == "m-cancel" || op == "m-cancel2" || op == "m-fail" {
        let slot = if op == "m-cancel" { 4 } else if op == "m-cancel2" { 5 } else { 3 };
        g_fetch.jobs[slot].expected = -1;
        pool_slot_consume(g_pending,slot,g_pending.slots[slot].len);
        submit_fetch(slot,0,"",-3);
    }
    else if op == "m-next" { rc = next_waiter(shard); }
    else if op == "m-drain" {
        rc = linux::wait_one(wake,linux::READ,0);
        if rc == linux::READ { assert(linux::drain(wake) == 0); }
    }
    else if op == "m-pin" { rc = sql_memory_try_pin(db); }
    else if op == "m-held" { rc = sql_memory_pinned(db); }
    else if op == "m-unpin" { rc = sql_memory_unpin(db); }
    else if op == "m-underflow" { sql_memory_pending(db,-1); }
    else { abort("bad point operation"); }
    print(rc);
    flush_stdout();
}
