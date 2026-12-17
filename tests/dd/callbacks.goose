// Two compiled Scriptw lanes, each bound to one optimistic Memory update.
// Use the Linux guest, ticket identity and DD TCP adapter in the same ELF.
// Linux L55 owns HTTP parsing, socket readiness, resets and encoded replies.
fn callback_reply(fd: i64,lane: i64,reply: const u8[:],peer: i64) {
    assert(dd_scriptw_submit(lane,0,reply,0,executor::deadline(10000),true,StorageToken {}) == 0);
    if peer > 0 {
        send_guest(fd,lane,peer);
        print("sent ",lane);
        return;
    }
    let msg = incoming(fd,lane);
    var status = 0;
    var headers: u8[>..] = [];
    var body: u8[>..] = [];
    assert((msg.op == -2 || msg.op == 5) &&
        scriptw_response(msg.data[..msg.first],status,headers,body,false));
    assert(status == 200 && body[..] == (if lane == 0 { "11" } else { "21" }));
    print("reply ",lane," ",body[..]);
}

fn compiled_memory(fd: i64, mode: const u8[:],first: const u8[:],second: const u8[:]) {
    let replay = mode == "restart";
    assert(mode == "start" || replay);
    var bindings: u8[>..] = [1];
    put_bytes_u32(bindings,"M");
    prepare(1,"export default {fetch(){return new Response('ready');}}");
    prepare(2,"export default {async fetch(req,env){const r=await env.M.get('73').atomic(tx=>{const n=tx.get('count')+1;tx.put('count',n);tx.emit('counter',n);return n;},{idempotencyKey:'first'});return new Response(String(r));}}",bindings);
    prepare(3,"export default {async fetch(req,env){const r=await env.M.get('86').atomic(tx=>{const n=tx.get('count')+1;tx.put('count',n);tx.emit('counter',n);return n;},{idempotencyKey:'second'});return new Response(String(r));}}",bindings);
    var req = HttpRequest {};
    var wire: u8[>..] = [];
    assert(scriptw_request(req,"GET","https://fixture.example.com/",wire));
    // Fork the core and all SQL workers before taking any handle or socket.
    assert(ddsql::pool.len == 0);
    assert(dd_scriptw_submit(0,1,wire,0,executor::deadline(10000),true,StorageToken {}) == 0);
    let ready = incoming(fd,0);
    assert(ready.op == -2 || ready.op == 5);
    if !replay {
        socket_group = true;
        start_local_sql_pool();
        start_pool();
    }
    ddsql::allow_writes = !replay;
    let db = dd_db_open("shard-12.db");
    ddsql::allow_writes = false;
    assert(db > 0);
    let obs = sql_observer(db);
    let initial = sql_version(obs);
    assert(initial > 0);
    var box = lanes::Inbox {};
    assert(lanes::attach(box,db,if replay { 2 } else { 1 }));
    var state = DdStorage {};
    state.shard_dbs[12] = db;
    let group = [
        ddsql::SavedCommand { sqlite::Key { "w","M","73" },"first",first },
        ddsql::SavedCommand { sqlite::Key { "w","M","86" },"second",second }
    ];
    let evidence = ddsql::reconcile_group(db,4,group[..]);
    if replay && evidence != ddsql::Evidence.Published && evidence != ddsql::Evidence.Retained {
        if evidence == ddsql::Evidence.Unavailable { print("unavailable"); }
        else if evidence == ddsql::Evidence.Prior { print("prior"); }
        else { print("diverged"); }
        stop_generation(box,obs);
        assert(completion::shutdown() == 0);
        return;
    }
    var peers = [-1,-1];
    var listener: i64 = -1;
    if !replay {
        assert(evidence == ddsql::Evidence.Prior);
        listener = tcp::listen("127.0.0.1:0");
        assert(listener > 0);
        print("port ",tcp::local_port(listener));
    }
    for _ in SCRIPTW_SLOTS {
        g_fetch.jobs.push(FetchJob {});
        let _slot = pool_alloc_slot(g_pending,1024);
    }
    var stamps: lanes::Stamp[>..] = [];
    var tickets: Ticket[>..] = [];
    for cmd,i in group {
        if !replay { peers[i] = socket_request(listener,if i == 0 { "/first" } else { "/second" },wire); }
        let deadline = executor::deadline(30000);
        assert(dd_scriptw_submit(i,i+2,wire,0,deadline,true,StorageToken {}) == 0);
        let begin = incoming(fd,i);
        let args = begin.data[..];
        assert(begin.op == 4 && begin.first == 1 && begin.second == 2 && args.len > 4);
        assert(args[..1] == cmd.entity.binding && args[1..3] == cmd.entity.key);
        assert(args[3] == 'b' && args[4..] == cmd.token && state_shard_index("w",args[..1],args[1..3]) == 12);
        let stamp = lanes::reserve(box,i,!replay,true);
        assert(stamp.serial > 0 && sql_memory_try_pin(db) == 0);
        var expected: i64 = -1;
        var reply: u8[>..] = [];
        assert(memory_step(state,"w",args[..1],args[1..3],args[3..],expected,reply));
        if replay {
            assert(expected == -1 && lanes::claim(box,stamp,false) == db);
            assert(lanes::finish(box,stamp,true) == lanes::Delivery.Reply);
            var authorized: u8[>..] = [];
            memory_replay(authorized,cmd.result);
            assert(reply[..] == authorized[..] && sql_version(obs) == initial);
            callback_reply(fd,i,reply[..],-1);
            continue;
        }
        assert(expected == 4-i && sql_version(obs) < 0);
        stamps.push(stamp);
        tickets.push(Ticket { stamp.generation,i,peers[i],stamp.serial });
        assert(dd_scriptw_submit(i,0,reply[..],0,deadline,true,StorageToken {}) == 0);
        let commit = incoming(fd,i);
        assert(commit.op == 4 && commit.first == 1 && commit.second == 2 && commit.data.len > 4);
        assert(commit.data[..3] == args[..3] && commit.data[3] == 'c');
        print("intent ",commit.data[4..]);
        g_fetch.jobs[i] = FetchJob { worker: 0,stream_handle: peers[i],state: FETCH_WAIT,shard: 12,op: 4,order: stamp.serial,
            expected: expected,binding_len: commit.first,key_end: 3, .. };
        pool_slot_append(g_pending,i,commit.data[..]);
    }
    if replay {
        assert(sql_version(obs) == initial);
    } else {
        tcp::close(listener);
        var job = SqlJob { db: 13,token: stamps[0].serial,write: true,batch: [], .. };
        assemble(12,job);
        assert(valid_group(job,12) && job.group_count == 2);
        for i in 2 { assert(g_fetch.jobs[i].position == i); }
        assert(lanes::claim_batch(box,stamps[..],true) == db && qput(job));
        var rows: u8[>..] = [];
        var memory = MemoryResult {};
        waiting(fd,job.token);
        print("published");
        var point = lanes::Inbox {};
        await_decision(fd,peers[..],stamps[..],box,point,"go");
        assert(qput(Proceed { job.token }));
        let done = completed(fd,rows,memory);
        assert(done == job.token && memory.committed == 2 && memory.floor == 6);
        assert(sql_version(obs) < 0 && sql_memory_try_pin(db) == 0);
        for stamp,i in stamps {
            let handle = g_fetch.jobs[stamp.lane].stream_handle;
            assert(same_ticket(tickets[i], Ticket { stamp.generation,stamp.lane,handle,stamp.serial }));
            assert(peers[i] < 0 || peers[i] == handle);
        }
        var receipts = [lanes::Delivery.Stale;2];
        var ends = [0;2];
        assert(lanes::finish_memory(box,stamps[..],done,rows[..],receipts[..],ends[..]));
        assert(sql_version(obs) == initial+1);
        var pos = 0;
        for receipt,i in receipts {
            assert(rows[pos+4..ends[i]] == "{}");
            if peers[i] > 0 {
                assert(receipt == lanes::Delivery.Reply);
                callback_reply(fd,i,rows[pos+4..ends[i]],peers[i]);
            } else {
                assert(receipt == lanes::Delivery.Discard);
                script_evict(i);
                print("discard ",i);
            }
            pos = ends[i];
        }
        assert(pos == rows.len);
        db_drain_workers();
        stop_pool();
    }
    assert(lanes::idle(box));
    stop_generation(box,obs);
    assert(completion::shutdown() == 0);
    print("joined");
}
