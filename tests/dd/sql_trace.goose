import std;
import os;
// As in the full server, lower the memory helpers before live Linux
// imports. The executable gates exercise relocated calls in both directions.
import sqlite.sql_abi;
import sqlite.wal;
import sqlite.wal_layout;
import sqlite.window;
import sqlite.live_wal;
import linux.lock;
import sqlite.record;
import sqlite.sql_owner;
import sqlite.lane;
import sqlite.kv;
import sqlite.sql_checkpoint;
import linux.wakeup;
import linux.poll;
import sqlite.host;
import dd_floor;
import dd_crypto;
import dd_observer;

const FLOOR = "SELECT version FROM state_floor WHERE singleton = 1";

fn query(db: i64, sql: const u8[:]) {
    var out: u8[>..] = [];
    if dd_db_query(db,sql,"",out) != 1 { abort("query"); }
    write_stdout(out[..]);
}

fn pause() {
    write_stderr("ready\n");
    var line: u8[>..] = [];
    if !read_line(line) { abort("lost parent"); }
}

fn stale(stmt: i64) {
    if sql_columns(stmt) != -1 || sql_next(stmt) != -1 || sql_changes(stmt) != -1
        || sql_parameters(stmt) != -1 || sql_number(stmt,0) != -1 || sql_size(stmt,0) != -1
        || sql_type(stmt,0) != -1 { abort("stale lease"); }
    sql_finish(stmt);
}

// Exercise every two-byte prefix, including nonminimal encodings.
// The slow path must still reject a missing terminating byte.
fn short_varints() {
    var data: u8[4] = [0,128,0,1];
    for i in 16384 {
        data[1] = (128+i/128) as u8;
        data[2] = (i%128) as u8;
        var pos = 1;
        let v,ok = sqlite::read_varint(data[..],pos);
        assert(ok && v == i && pos == 3);
        pos = 1;
        data[2] = data[2] | 128;
        let _,truncated = sqlite::read_varint(data[..3],pos);
        assert(!truncated && pos == 3);
        pos = 1;
        let longer,complete = sqlite::read_varint(data[..],pos);
        assert(complete && longer == i*128+1 && pos == 4);
    }
}

fn ownership(db: i64, path: const u8[:]) {
    let other = dd_db_open(path);
    let s = sql_prepare(db,FLOOR);
    let t = sql_prepare(other,FLOOR);
    if other <= 0 || other == db || s <= 0 || t <= 0 || s == t
        || ddsql::finish_on(db,t) || ddsql::finish_on(other,s)
        || sql_prepare(s,FLOOR) != -1 || sql_prepare(db,FLOOR) != -1 { abort("owner"); }
    dd_db_close(t);
    stale(db);
    if sql_parameters(s) != 0 || sql_columns(s) != 1 || sql_changes(s) != 0
        || sql_type(s,0) != -1 || sql_next(s) != 1 || sql_type(s,0) != 1
        || sql_type(s,1) != -1 || sql_type(s,-1) != -1 || sql_next(t) != 1 { abort("row"); }
    let v = sql_number(t,0);
    dd_db_close(db);
    dd_db_close(db);
    stale(s);
    if sql_prepare(db,FLOOR) != -1 || sql_number(t,0) != v || sql_next(t) != 0
        || sql_type(t,0) != -1 || sql_next(t) != -1 { abort("close ordering"); }
    sql_finish(t);
    stale(t);
    let fresh = dd_db_open(path);
    let newer = sql_prepare(fresh,FLOOR);
    dd_db_close(db);
    sql_finish(s);
    if fresh <= 0 || newer <= 0 || fresh == db || newer == s
        || sql_next(newer) != 1 || sql_number(newer,0) != v { abort("reused token"); }
    sql_finish(newer);
    dd_db_close(fresh);
    if read_floor(other) != v { abort("sibling"); }
    dd_db_close(other);
    pause();
}

fn errors(db: i64) {
    if sql_open("") != -1 || sql_open("abc\0def") != -1
        || sql_prepare(db,"") != -1 || sql_prepare(db,"PRAGMA foreign_keys\0") != -1
        || sql_prepare(db,"PRAGMA journal_mode=DELETE") != -1
        || sql_prepare(db,"DELETE FROM state_floor") != -1 { abort("bad input"); }
    var out: u8[>..] = [];
    out.push(90);
    if dd_db_query(db,FLOOR,"\x01\0\0\0\0",out) != -1
        || dd_db_query(db,"BEGIN IMMEDIATE","",out) != -1
        || out.len != 1 || out[0] != 90 { abort("partial output"); }
    let s = sql_prepare(db,FLOOR);
    if s <= 0 || sql_bind_number(s,1,1,1) != -1 || sql_bind_bytes(s,1,3,"x") != -1 {
        abort("placeholder");
    }
    sql_finish(s);
    let t = sql_prepare(db,"PRAGMA journal_mode=WAL");
    var b: u8[4] = [90;4];
    if sql_copy(t,0,b[..3]) != -1 || sql_next(t) != 1 || sql_size(t,0) != 3
        || sql_copy(t,0,b[..]) != -1 || sql_copy(t,0,b[..2]) != -1
        || b[..] != "ZZZZ" || sql_copy(t,0,b[..3]) != 0 || b[..] != "walZ" { abort("copy"); }
    sql_finish(t);
    let v = sql_prepare(db,FLOOR);
    var buf: u8[20] = [0;20];
    if sql_next(v) != 1 { abort("floor"); }
    let n = sql_size(v,0);
    if n < 1 || n > 19 || sql_copy(v,0,buf[..n]) != 0 { abort("number"); }
    sql_finish(v);
    write_stdout(buf[..n]);
}

// Compare both projections under one stock-compatible mark. The caller
// independently reconstructs the last frame for each page from stock WAL.
fn lookup_trace(c: ddsql::Connection&, fallback: bool) {
    assert(ddsql::statement_pin(c) == pager_linux::Pin.Pinned);
    c.reader.pinned = true;
    let guarded = c.reader.slot != 0;
    if guarded { assert(linux::lock_shared(c.reader.shm,pager_linux::WAL_CKPT,1) == 0); }
    var a = pager_linux::Window { db: c.reader.db, wal: c.reader.log, .. };
    var b = pager_linux::Window { db: c.reader.db, wal: c.reader.log, .. };
    var reader = ddsql::WordChecksum {};
    assert(pager_linux::read_query(a,c.reader,c.target,c.catalog,reader,false));
    assert(pager_linux::read_query(b,c.reader,c.target,c.catalog,reader,true));
    assert(b.region.len == sqlite::index_bytes(b.mx));
    if fallback || a.mx < 8 { assert(a.region[..] == b.region[..]); }
    else { assert(a.region.len == sqlite::DIRECTORY_START); }
    assert(a.mx == b.mx && a.pages == b.pages && a.region[..sqlite::DIRECTORY_START] == b.region[..sqlite::DIRECTORY_START]);
    assert(a.latest[..] == b.latest[..] && a.latest.len <= a.mx);
    print(a.mx);
    print(a.pages);
    for page in 1..a.pages+1 {
        let frame = pager_linux::latest_frame(a,page);
        assert(frame == pager_linux::latest_frame(b,page));
        if frame > 0 {
            print(page);
            print(frame);
        }
    }
    if guarded { assert(linux::unlock(c.reader.shm,pager_linux::WAL_CKPT,1) == 0); }
    assert(pager_linux::release_pin(c.reader));
}

fn capacity(path: const u8[:]) {
    assert(ddsql::pool.len == 0 && ddsql::writes.len == 0 && ddsql::results.len == 0);
    var ids: i64[34] = [0;34];
    for i in ids.len {
        let id = sql_open(path);
        if id <= 0 { abort("early limit"); }
        assert(ddsql::pool.len == i+1 && ddsql::writes.len == 0 && ddsql::results.len == 0);
        ids[i] = id;
    }
    if sql_open(path) != -1 { abort("missing limit"); }
    // Allocate in reverse DB order and reuse a hole. Keep all other
    // owners live through vector growth and the stale-handle close.
    for i in ids.len {
        let j = ids.len-1-i;
        assert(ddsql::ensure_pending(ddsql::pool[j]));
        assert(ddsql::writes[i].owner == ids[j] && ddsql::pool[j].write_slot == i);
    }
    let stale_db = ids[23];
    dd_db_close(stale_db);
    ids[23] = sql_open(path);
    assert(ids[23] > stale_db && ddsql::pool[23].write_slot == -1);
    assert(ddsql::ensure_pending(ddsql::pool[23]));
    dd_db_close(stale_db);
    assert(ddsql::writes[10].owner == ids[23] && ddsql::writes.len == ids.len);
    var holds: i64[34] = [0;34];
    for i in ids.len {
        holds[i] = sql_prepare(ids[i],FLOOR);
        assert(holds[i] > 0 && ddsql::results.len == i+1 && ddsql::results[i].ticket == holds[i]);
    }
    for i in ids.len {
        assert(sql_next(holds[i]) == 1 && sql_number(holds[i],0) == 4);
        dd_db_close(ids[i]);
        assert(ddsql::results[i].ticket == 0 && ddsql::writes[ids.len-1-i].owner == 0);
    }
    for i in 128 {
        let id = dd_db_open(path);
        if id <= 0 || read_floor(id) < 0 { abort("reuse"); }
        dd_db_close(id);
    }
    pause();
}

fn deployment(path: const u8[:], op: const u8[:], id: const u8[:], name: const u8[:], source: const u8[:]) {
    ddsql::allow_writes = true;
    ddsql::allow_checkpoints = true;
    ddsql::allow_control_init = op == "init" || op == "start-save";
    let db = dd_db_open(path);
    if db <= 0 { exit(3); return; }
    g_storage.control_db = db;
    if !init_control_schema(db) { abort("control catalog"); }
    if op == "init" || op == "settings" {
        if sql_prepare(db,"PRAGMA journal_mode=DELETE") != -1
            || sql_prepare(db,"PRAGMA synchronous=OFF") != -1
            || sql_prepare(db,"PRAGMA foreign_keys=OFF") != -1
            || sql_prepare(db,"CREATE TABLE IF NOT EXISTS deployments(x)") != -1
            || dd_db_exec(db,FLOOR,"") != -1 { abort("unsupported control operation"); }
        query(db,"PRAGMA journal_mode=WAL");
        query(db,"PRAGMA synchronous");
        query(db,"PRAGMA foreign_keys");
    } else if op == "token-add" || op == "token-limit" {
        let limited = op == "token-limit";
        print(ctrl_insert_token(g_storage,id,limited,name,source,42,limited,500,limited,2,"{}"));
    } else if op == "token-list" || op == "token-get" {
        var out: u8[>..] = [];
        if op == "token-list" {
            if !ctrl_list_tokens_json(g_storage,out) { exit(7); return; }
        } else if ctrl_get_token_json(g_storage,id,out) < 0 { exit(7); return; }
        write_stdout(out[..]);
    } else if op == "token-find" {
        var rows = SqlResult {};
        if !ctrl_find_token_by_hash(g_storage,id,rows) { exit(7); return; }
        write_stdout(rows.raw[..]);
    } else if op == "token-delete" { print(ctrl_delete_token(g_storage,id)); }
    else if op == "token-use" { print(if ctrl_consume_token(g_storage,id,199) { 1 } else { 0 }); }
    else if op == "save" || op == "temporary" || op == "start-save" {
        let temp = op == "temporary";
        let config = "{\"runtime\":\"scriptw\",\"public\":true,\"bindings\":[]}";
        let ok = ctrl_save_deployment(g_storage,name,source,config,"[]","[]",temp,"etag",temp,4102444800000,id);
        print(if ok { 1 } else { 0 });
    } else if op == "restore" {
        var rows = SqlResult {};
        if !ctrl_load_active_deployments(g_storage,rows) { abort("restore"); }
        write_stdout(rows.raw[..]);
    } else if op == "get" {
        var out: u8[>..] = [];
        if ctrl_get_deployment_json(g_storage,id,out) < 0 { abort("detail"); }
        write_stdout(out[..]);
    } else if op == "list" {
        var out: u8[>..] = [];
        if !ctrl_list_deployments_json(g_storage,name,out) { exit(7); return; }
        write_stdout(out[..]);
    } else if op == "lookup" {
        var params = SqlParams {};
        var rows = SqlResult {};
        sqlp_reset(params);
        sqlp_text(params,id);
        if !sql_query(db,"SELECT worker_name, deployment_id, source, config_json, assets_json, server_modules_json, asset_headers, temporary, expires_at_ms FROM deployments WHERE deployment_id = ?",params,rows) { abort("rollback source"); }
        write_stdout(rows.raw[..]);
    } else if op == "rollback" { print(ctrl_rollback(g_storage,name,id)); }
    else if op == "undeploy" { print(ctrl_undeploy(g_storage,name)); }
    else if op == "expire" {
        if ctrl_expire_deployments(g_storage,4102444800000) {
            let slot = ddsql::owner(db);
            print(ddsql::pool[slot].changes);
        } else { print(-1); }
    }
    else if op == "checkpoint" { print(dd_db_checkpoint(db)); }
    else { abort("unknown deployment command"); }
    dd_db_close(db);
}

// Read-only gate for current DD statement shapes, independent of the
// historical DD consumer used by the rest of the harness.
fn current_kv(argv: u8[:][:]) {
    let db = dd_db_open(argv[2]);
    assert(db > 0);
    var p = SqlParams {};
    sqlp_reset(p);
    sqlp_text(p,"worker");
    sqlp_text(p,"binding");
    sqlp_text(p,argv[4]);
    if argv.len > 5 { sqlp_i64(p,2); }
    if argv.len == 7 { sqlp_text(p,argv[6]); }
    var res = SqlResult {};
    assert(sql_query(db,argv[3],p,res));
    var wire: u8[>..] = [];
    for i in res.row_count {
        for j in res.col_count {
            put_bytes_u32(wire,sql_cell_bytes(res,i,j));
        }
    }
    dd_db_close(db);
    write_stdout(wire);
}

fn measured_read(argv: u8[:][:], db: i64, arg: i64, reply: u8[>..]&) -> bool {
    if argv[2] == "list" {
        return state_kv_list_json(g_storage,"worker","binding",argv[3],arg,argv[4],reply);
    }
    var version = arg;
    var body: u8[>..] = [];
    if argv[3] == "prefix" && argv.len == 7 && argv[6] == "continue" {
        // A real partial open establishes the expected version. Let the
        // independent stock writer run before the follow-up on this owner.
        if !memory_items(db,"worker","binding","entity",'r',"",version,body) || version < 0 { return false; }
        body.clear();
        pause();
    }
    if argv[3] == "point" {
        if !memory_point(db,true,"worker","binding","entity",argv[4],version,body) { return false; }
    } else {
        let kind: u8 = if argv[3] == "open" { 'r' } else if argv[3] == "prefix" { 'l' } else { 'g' };
        if !memory_items(db,"worker","binding","entity",kind,argv[4],version,body) { return false; }
    }
    format_int(reply,version);
    reply.push(10);
    reply.append(body[..]);
    return true;
}

fn read_trace(argv: u8[:][:]) {
    assert(argv.len == 6 || argv.len == 7);
    let mode = if argv.len == 6 { "plain" } else { argv[6] };
    var db: i64 = 0;
    if argv[2] == "list" {
        for i in STATE_SHARDS { assert(ensure_state_shard(g_storage,i) > 0); }
    } else {
        db = ensure_state_shard(g_storage,state_shard_index("worker","binding","entity"));
        assert(db > 0);
    }
    let arg,valid = parse_int(argv[5]);
    assert(valid);
    write_stderr("measured\n");
    var expected: u8[>..] = [];
    var token: i64 = 0;
    var generation: i64 = 73;
    if mode == "bench" {
        for i in 31 {
            for j in 3 {
                var sample: u8[>..] = [];
                let start = clock_ns();
                if j == 1 { token = ddsql::begin_reads_v1(generation); assert(token > 0); }
                assert(measured_read(argv,db,arg,sample));
                if j == 2 { assert(ddsql::end_reads_v1(generation,token,true) == 1); }
                let elapsed = clock_ns()-start;
                if i == 0 && j == 0 { expected.append(sample[..]); }
                assert(sample[..] == expected[..]);
                print(elapsed);
            }
        }
    } else {
        if mode != "plain" { token = ddsql::begin_reads_v1(generation); assert(token > 0 && ddsql::begin_reads_v1(generation) < 0); }
        var ok = measured_read(argv,db,arg,expected);
        if ok && mode == "cancel" {
            let stmt = sql_prepare(db,"SELECT max_version FROM memory_meta WHERE worker = ? AND binding = ? AND entity_key = ?");
            assert(stmt > 0 && ddsql::end_reads_v1(generation+1,token,false) == -1);
            assert(ddsql::end_reads_v1(generation,token+1,false) == -1 && sql_parameters(stmt) == 3);
            pause();
            assert(ddsql::end_reads_v1(generation,token,false) == 0);
            stale(stmt);
            expected.clear();
            pause();
            let old = token;
            generation += 1;
            assert(ddsql::begin_reads_v1(0) == -1);
            token = ddsql::begin_reads_v1(generation);
            assert(token > old && ddsql::end_reads_v1(generation-1,old,false) == -1);
            ok = measured_read(argv,db,arg,expected);
            assert(ddsql::end_reads_v1(generation,old,false) == -1);
            pause();
        }
        if ok && mode == "close" {
            dd_db_close(db);
            assert(ddsql::end_reads_v1(generation,token,true) == 0);
            assert(ddsql::end_reads_v1(generation,token,false) == -1);
            exit(8);
            return;
        }
        if ok && mode == "abandon" {
            let sql = "SELECT max_version FROM memory_meta WHERE worker = ? AND binding = ? AND entity_key = ?";
            let stmt = sql_prepare(db,sql);
            assert(stmt > 0 && ddsql::end_reads_v1(generation,token,true) == 0);
            stale(stmt);
            token = ddsql::begin_reads_v1(generation); assert(token > 0);
            for i in ddsql::READ_BUDGET {
                let s = sql_prepare(db,sql);
                assert(s > 0);
                sql_finish(s);
            }
            assert(sql_prepare(db,sql) < 0);
        }
        if ok && mode == "pair" {
            var again: u8[>..] = [];
            write_stderr("warm\n");
            assert(measured_read(argv,db,arg,again) && again[..] == expected[..]);
        }
        if ok && (mode == "race" || mode == "renew") {
            assert(dd_db_checkpoint(db) == -2 && sql_prepare(db,"BEGIN IMMEDIATE") == -1);
            if mode == "renew" { assert(ddsql::end_reads_v1(generation,token,true) == 1); }
            write_stdout(expected[..]);
            pause();
            if mode == "renew" { token = ddsql::begin_reads_v1(generation); assert(token > 0); }
            expected.clear();
            ok = measured_read(argv,db,arg,expected);
        }
        if mode != "plain" {
            let result = ddsql::end_reads_v1(generation,token,ok);
            assert(result == (if ok { 1 } else { 0 }));
            assert(ddsql::end_reads_v1(generation,token,true) == -1);
        }
        if !ok { exit(8); return; }
    }
    write_stdout(expected[..]);
}

// Run the pinned DD initializer and lazy shard lookup in an isolated root.
// The synchronous harness owns every handle. No async jobs are submitted.
var probe_unit: bool = false;
var probe_watch: bool = false;
var probe_row: i64 = 0;
fn watch_revision(v: i64) {
    print(v);
    if probe_row == 0 { pause(); }
    probe_row += 1;
}

fn unit_trace(mode: const u8[:]) {
    let idx = state_shard_index("worker","binding","x");
    if mode == "owner" {
        let db = dd_db_open("state/shard-17.db");
        let other = dd_db_open("state/shard-00.db");
        assert(db > 0 && other > 0 && idx == 17 && ddsql::begin_shard_v1(other) == 0);
        let unit = ddsql::begin_shard_v1(db);
        assert(unit > 0 && ddsql::begin_reads_v1(4) < 0 && ddsql::begin_shard_v1(db) < 0);
        assert(ddsql::end_reads_v1(db,unit,true) < 0 && ddsql::end_shard_v1(other,unit,true) < 0);
        assert(ddsql::end_shard_v1(db,unit+1,true) < 0 && dd_db_checkpoint(db) < 0);
        assert(sql_prepare(db,FLOOR) < 0 && sql_prepare(db,"BEGIN IMMEDIATE") < 0);
        assert(!init_state_shard_schema(other) && init_state_shard_schema(db));
        let stmt = sql_prepare(db,FLOOR);
        assert(stmt > 0 && sql_next(stmt) == 1);
        assert(ddsql::end_shard_v1(db,unit,true) == 0);
        stale(stmt);
        let again = ddsql::begin_shard_v1(db);
        assert(again > unit && ddsql::end_shard_v1(db,unit,true) < 0);
        assert(init_state_shard_schema(db) && ddsql::end_shard_v1(db,again,false) == 0);
        let last = ddsql::begin_shard_v1(db);
        assert(last > again && init_state_shard_schema(db));
        dd_db_close(db);
        assert(ddsql::end_shard_v1(db,last,true) == 0);
        dd_db_close(other);
        pause();
        return;
    }
    probe_unit = mode != "plain";
    probe_watch = mode == "pause";
    let db = ensure_state_shard(g_storage,idx);
    assert(ddsql::scoped_reads == -1 && ddsql::startup_db == 0);
    for i in ddsql::pool.len {
        assert(!ddsql::pool[i].reader.pinned && ddsql::pool[i].reader.slot == -1
            && ddsql::pool[i].prefix.proof.slot == 0 && ddsql::pool[i].stmt == 0);
    }
    if db <= 0 {
        assert(g_storage.shard_dbs[idx] < 0);
        write_stderr("rejected\n");
        pause();
        return;
    }
    print(g_storage.shard_versions[idx]);
    if mode == "pause" { pause(); print(read_floor(db)); }
    dd_db_close(db);
}

fn startup(argv: u8[:][:]) {
    if argv[2] == "attach" {
        assert(argv.len == 4);
        ddsql::executor_shard = state_shard_index("worker","binding","x");
        let db = dd_db_open(argv[3]);
        ddsql::executor_shard = -1;
        if db < 0 { exit(7); return; }
        var params = SqlParams {};
        var rows = SqlResult {};
        sqlp_reset(params);
        assert(sql_query(db,FLOOR,params,rows) && rows.row_count == 1);
        print(sql_cell_i64(rows,0,0));
        dd_db_close(db);
        assert(dd_db_open(argv[3]) < 0);
        return;
    }
    ddsql::allow_writes = true;
    ddsql::allow_checkpoints = true;
    ddsql::allow_control_init = true;
    ddsql::allow_storage_init = true;
    if !storage_init(g_storage,"",false) || !g_storage.ready { exit(3); return; }
    let op = argv[2];
    if op == "unit" { unit_trace(argv[3]); return; }
    if op == "lookup" || op == "lookup-fallback" {
        let db = ddsql::open(argv[3]);
        assert(db > 0);
        lookup_trace(ddsql::pool[ddsql::owner(db)],op == "lookup-fallback");
        ddsql::close(db);
        return;
    }
    if op == "checksum" {
        var reader = ddsql::WordChecksum {};
        var page: u8[4096] = [0;4096];
        var leaf: u8[3996] = [0;3996];
        for i in leaf.len {
            leaf[i] = (i*71+3) as! u8;
            page[100+i] = leaf[i];
        }
        assert(reader.equal_leaf(page[100..],leaf[..]));
        assert(!reader.equal_leaf(page[101..],leaf[..]));
        assert(!reader.equal_leaf(page[100..],leaf[1..]));
        for i in leaf.len {
            leaf[i] = leaf[i]^1;
            assert(!reader.equal_leaf(page[100..],leaf[..]));
            leaf[i] = leaf[i]^1;
        }
        assert(reader.equal_leaf(page[100..],leaf[..]));
        for big in [false,true] {
            var sum = sqlite::WalSum { a: 0xffffffff, b: 0xfffffff1, big: big };
            for i in 67 {
                for j in page.len {
                    page[j] = if i == 0 { 0 } else if i == 1 { 255 }
                        else if i == 2 { (j*71+3) as! u8 }
                        else if j%64 == i-3 { (j/64+1) as u8 } else { 0 };
                }
                reader.checksum_page(sum,page[..]);
                print(sum.a);
                print(sum.b);
            }
            reader.checksum_page(sum,page[..24]);
            print(sum.a);
            print(sum.b);
        }
        return;
    }
    if op == "raw-guard" {
        let db = ensure_state_shard(g_storage,state_shard_index("worker","binding","entity"));
        let other = ensure_state_shard(g_storage,state_shard_index("worker","binding","other"));
        assert(db > 0 && other > 0 && db != other);
        var params = SqlParams {};
        sqlp_reset(params);
        sqlp_i64(params,1);
        sqlp_i64(params,1);
        let bump = "UPDATE state_floor SET version = ? WHERE singleton = 1 AND version < ?";
        assert(sql_prepare(db,bump) < 0);
        for id in [db,other] {
            assert(dd_db_exec(id,"BEGIN IMMEDIATE","") >= 0);
            assert(dd_db_exec(id,bump,sqlp_finish(params)) == 1);
            assert(dd_db_exec(id,"COMMIT","") < 0);
        }
        dd_db_close(other);
        assert(dd_db_exec(db,"ROLLBACK","") >= 0);
        assert(read_floor(db) == 0);
        assert(dd_db_exec(db,"BEGIN IMMEDIATE","") >= 0);
        assert(dd_db_exec(db,"SAVEPOINT dd_item","") >= 0);
        let stmt = sql_prepare(db,bump);
        assert(stmt > 0 && sql_bind_number(stmt,1,1,1) == 0 && sql_bind_number(stmt,2,1,2) == 0);
        assert(sql_next(stmt) < 0);
        sql_finish(stmt);
        stale(stmt);
        assert(sql_prepare(db,"COMMIT") < 0);
        assert(dd_db_exec(db,"ROLLBACK TO dd_item","") >= 0);
        assert(dd_db_exec(db,"RELEASE dd_item","") >= 0);
        assert(dd_db_exec(db,"COMMIT","") >= 0 && read_floor(db) == 0);
    }
    else if op == "raw" {
        let idx = state_shard_index("worker","binding","entity");
        let db = ensure_state_shard(g_storage,idx);
        let floor,ok = parse_int(argv[3]);
        assert(db > 0 && ok && argv.len >= 7 && (argv.len-4)%3 == 0);
        let n = (argv.len-4)/3;
        var job = SqlJob { db: db, token: idx, write: true, memory: n == 1, floor: floor,
            name_len: 6, binding_len: 7, key_end: 13, batch: [], .. };
        for i in n {
            let expected,valid = parse_int(argv[4+3*i]);
            let entity = argv[5+3*i];
            assert(valid && state_shard_index("worker","binding",entity) == idx);
            var data: u8[>..] = [];
            data.append("binding");
            data.append(entity);
            data.append(argv[6+3*i]);
            if n == 1 {
                job.key_end = 7+entity.len;
                job.expected = expected;
                job.batch.append("worker");
                job.batch.append(data);
            } else {
                add_memory_commit(job.batch,"worker",data[..],7,7+entity.len,expected);
                job.group_count += 1;
            }
        }
        var rows: u8[>..] = [];
        var result = MemoryResult {};
        let success = memory_worker(job,rows,result);
        print(if success { 1 } else { 0 });
        print(result.floor);
        print(result.committed);
        write_stdout(rows[..]);
    }
    else if op == "bind-prefix" {
        let db = ensure_state_shard(g_storage,state_shard_index("worker","binding","entity"));
        let stmt = sql_prepare(db,MEMORY_PREFIX_SQL);
        assert(stmt > 0 && sql_parameters(stmt) == 4 && sql_columns(stmt) == 2);
        assert(sql_bind_number(stmt,5,1,1) < 0);
        sql_finish(stmt);
        stale(stmt);
        var p = SqlParams {};
        var res = SqlResult {};
        kv_params(p,"worker","binding","entity");
        if argv[3] == "null" { sqlp_null(p); }
        else if argv[3] == "number" { sqlp_i64(p,17); }
        else if argv[3] == "blob" { sqlp_blob(p,"17"); }
        else { sqlp_text(p,argv[3]); }
        if !sql_query(db,MEMORY_PREFIX_SQL,p,res) { exit(8); return; }
        write_stdout(res.raw[..]);
    }
    else if op == "snapshot" {
        assert(argv.len == 6);
        var reply: u8[>..] = [];
        if !state_mem_load_snapshot_json(g_storage,argv[3],argv[4],argv[5],reply) { exit(8); return; }
        write_stdout(reply[..]);
    }
    else if op == "list" || op == "entity" { read_trace(argv); }
    else if op == "cache" { cache_trace(argv[3..]); }
    else if op == "reject" {
        if argv.len != 4 || dd_db_open(argv[3]) >= 0 { abort("invalid path"); }
    } else {
        if op != "init" && op != "put" && op != "checkpoint" { abort("storage operation"); }
        for key in argv[3..] {
            let idx = state_shard_index("worker","binding",key);
            let db = ensure_state_shard(g_storage,idx);
            if db <= 0 { exit(4); return; }
            print(idx);
            print(g_storage.shard_versions[idx]);
            if op == "put" {
                var p = SqlParams {};
                var batch: u8[>..] = [];
                var rows: u8[>..] = [];
                kv_batch_begin(batch,g_storage.shard_versions[idx],1);
                kv_params(p,"worker","binding",key);
                kv_write_params(p,key,"text",false,0);
                sql_batch_add(batch,KV_UPSERT_SQL,p);
                kv_batch_end(batch);
                if !run_job(BatchJob { db: db, write: true, batch: batch[..] },rows) { exit(5); return; }
                // Capture the floor returned inside this transaction. A separate
                // read after COMMIT can already observe another owner's revision.
                var pos: i64 = 0;
                var result = SqlResult {};
                if !sql_batch_next(rows[..],pos,result) || pos != rows.len || result.row_count != 1
                    || result.col_count != 1 || sql_cell(result,0,0).tag != 1 { abort("batch floor"); }
                g_storage.shard_versions[idx] = sql_cell_i64(result,0,0);
                print(g_storage.shard_versions[idx]);
            }
        }
        if op == "checkpoint" {
            var data: u8[>..] = [];
            if !storage_checkpoint_json(g_storage,data) { exit(6); return; }
            write_stdout(data[..]);
        }
    }
    for db in g_storage.shard_dbs { if db > 0 { dd_db_close(db); } }
    dd_db_close(g_storage.cache_db);
    dd_db_close(g_storage.control_db);
}

fn main() {
    var argv = args();
    if argv.len >= 5 && argv.len <= 7 && argv[1] == "current-kv" { current_kv(argv[..]); return; }
    if argv.len >= 3 && argv[1] == "disposable-storage" { startup(argv[..]); return; }
    if argv.len == 7 && argv[1] == "disposable-control" {
        deployment(argv[2],argv[3],argv[4],argv[5],argv[6]);
        return;
    }
    if argv.len == 4 && argv[1] == "disposable-cut" {
        ddsql::allow_checkpoints = true;
        ddsql::allow_writes = true;
        let db = dd_db_open(argv[2]);
        if db <= 0 { abort("open cut"); }
        if argv[3].len > 8 && argv[3][..8] == "recycle-" {
            var monitor = ResetCut { stop: argv[3][8..], .. };
            var batch: u8[>..] = [];
            var rows: u8[>..] = [];
            example_batch(batch);
            assert(dd_db_exec(db,"BEGIN IMMEDIATE","") >= 0 && db_batch(db,true,batch[..],rows));
            let i = ddsql::owner(db);
            let _ = ddsql::publish(ddsql::pool[i],ddsql::writes[ddsql::pool[i].write_slot],monitor);
            abort("missed recycle cut");
        }
        if argv[3].len > 6 && argv[3][..6] == "watch-" {
            var watch = ResetCut { stop: argv[3][6..], .. };
            pause();
            let _ = ddsql::attempt_reset(ddsql::pool[ddsql::owner(db)],watch);
            abort("missed repair cut");
        }
        var hook = ResetCut { stop: argv[3], .. };
        let _ = ddsql::attempt_reset(ddsql::pool[ddsql::owner(db)],hook);
        abort("missed reset cut");
    }
    if argv.len == 4 && argv[1] == "disposable-write" {
        ddsql::allow_writes = true;
        write_batch(argv[2],argv[3]);
        return;
    }
    if argv.len != 3 { exit(2); return; }
    let mode = argv[1];
    let path = argv[2];
    if mode == "disposable-checkpoint" { ddsql::allow_checkpoints = true; observer_trace(path); return; }
    if mode == "disposable-observe" { observer_trace(path); return; }
    if mode == "capacity" { capacity(path); return; }
    let db = dd_db_open(path);
    if db <= 0 { exit(3); return; }
    if mode == "owners" { ownership(db,path); return; }
    if mode == "read" { print(read_floor(db)); }
    else if mode == "unlock" {
        if read_floor(db) != -1 || sql_prepare(db,FLOOR) != -1 { abort("poisoned owner"); }
        let fresh = dd_db_open(path);
        if fresh <= 0 || fresh == db { abort("reopen"); }
        print(read_floor(fresh));
        dd_db_close(fresh);
    }
    else if mode == "memory-open" { open_callback(db); }
    else if mode == "batch" { batch_read(db); }
    else if mode == "contended" {
        pause();
        print(read_floor(db));
    }
    else if mode == "meta" { meta(db); }
    else if mode == "frames" {
        short_varints();
        query(db,"PRAGMA journal_mode=WAL");
        query(db,"PRAGMA synchronous");
        query(db,"PRAGMA foreign_keys");
        query(db,FLOOR);
    }
    else if mode == "errors" { errors(db); }
    else if mode == "pin" {
        let s = sql_prepare(db,FLOOR);
        if sql_next(s) != 1 { abort("pin"); }
        let v = sql_number(s,0);
        pause();
        if v != sql_number(s,0) { abort("lost pin"); }
        sql_finish(s);
        print(v);
        print(read_floor(db));
    }
    else if mode == "retry" {
        pause();
        var out: u8[>..] = [];
        out.push(90);
        let rc = dd_db_query(db,FLOOR,"",out);
        if rc >= 0 || out.len != 1 || out[0] != 90 { abort("bad retry"); }
        print(rc);
        pause();
        print(read_floor(db));
    }
    else { exit(2); }
    dd_db_close(db);
}

fn meta(db: i64) {
    let sql = "SELECT max_version FROM memory_meta WHERE worker = ? AND binding = ? AND entity_key = ?";
    print(memory_version(db,"w","b","a\0b"));
    print(memory_version(db,"w","b","absent"));
    print(memory_version(db,"w","b",""));
    let s = sql_prepare(db,sql);
    var key: u8[3] = [97,0,98];
    var huge: u8[257] = [90;257];
    if s <= 0 || sql_parameters(s) != 3 || sql_bind_number(s,0,0,0) != -1
        || sql_bind_number(s,4,1,0) != -1 || sql_bind_number(s,1,2,0) != -1
        || sql_bind_bytes(s,1,3,huge[..]) != -1 || sql_bind_bytes(s,1,3,"w") != 0
        || sql_bind_bytes(s,2,3,"b") != 0 || sql_bind_bytes(s,3,3,"absent") != 0
        || sql_bind_bytes(s,3,3,key[..]) != 0 { abort("meta bind"); }
    key[0] = 99;
    if sql_next(s) != 1 || sql_bind_number(s,3,1,0) != -1 { abort("copy ownership"); }
    print(sql_number(s,0));
    sql_finish(s);
    for tag in [0, 1, 4, -1] {
        let t = sql_prepare(db,sql);
        if sql_bind_bytes(t,1,3,"w") != 0 || sql_bind_bytes(t,2,3,"b") != 0 { abort("reset"); }
        if tag == 4 && sql_bind_bytes(t,3,4,"a\0b") != 0 { abort("blob"); }
        if (tag == 0 || tag == 1) && sql_bind_number(t,3,tag,-123) != 0 { abort("number"); }
        let rc = sql_next(t);
        if rc < 0 { abort("step"); }
        print(if rc == 1 { sql_number(t,0) } else { 0 });
        sql_finish(t);
    }
}

fn batch_read(db: i64) {
    var batch: u8[>..] = [];
    var out: u8[>..] = [];
    var params = SqlParams {};
    kv_batch_end(batch);
    let sql = "SELECT max_version FROM memory_meta WHERE worker = ? AND binding = ? AND entity_key = ?";
    kv_params(params,"w","b","a\0b");
    sql_batch_add(batch,sql,params);
    kv_params(params,"w","b","missing");
    sql_batch_add(batch,sql,params);
    kv_batch_end(batch);
    if !db_batch(db,false,batch[..],out) { abort("batch"); }
    var rows = SqlResult {};
    var pos: i64 = 0;
    for n in [1,1,0,1] {
        if !sql_batch_next(out[..],pos,rows) || rows.col_count != 1 || rows.row_count != n {
            abort("batch framing");
        }
    }
    if pos != out.len { abort("trailing data"); }
    write_stdout(out[..]);
    out.clear();
    if db_batch(db,false,batch[..batch.len-1],out) { abort("truncated batch"); }
    out.clear();
    if !db_batch(db,false,batch[..],out) { abort("failed batch left loan"); }
    write_stdout(out[..]);
}

fn add_kv(batch: u8[>..]&, key: const u8[:], value: const u8[:], deleted: bool, remaining: i64) {
    var p = SqlParams {};
    kv_params(p,"w","b",key);
    kv_write_params(p,value,if deleted { "json" } else { "text" },deleted,remaining);
    sql_batch_add(batch,KV_UPSERT_SQL,p);
}

fn example_batch(batch: u8[>..]&) {
    kv_batch_begin(batch,7,5);
    add_kv(batch,"73","a\0b",false,3);
    add_kv(batch,"k","",true,2);
    add_kv(batch,"73","last\0",false,0);
    kv_batch_end(batch);
}

fn write_batch(path: const u8[:], mode: const u8[:]) {
    let db = dd_db_open(path);
    if db <= 0 { exit(3); return; }
    var batch: u8[>..] = [];
    var rows: u8[>..] = [];
    if mode == "inbox" { inbox_trace(db,path); return; }
    if mode == "commands" { inspect_commands(db); return; }
    if mode == "evidence" { inspect_revision(db); return; }
    if mode == "grouped" { grouped_inbox(db); return; }
    if mode == "stale" { stale_batch(batch,7); }
    else if mode == "raw-profile" {
        // Length framing leaves stdin available for the post-commit probe.
        var line: u8[>..] = [];
        if !read_line(line) { abort("missing length"); }
        let n,valid = parse_int(line[..]);
        if !valid || n < 1 || n > 262144 { abort("invalid length"); }
        while batch.len < n && read_stdin(batch,n) {}
        if batch.len != n { abort("short input"); }
    }
    else if mode == "raw" || mode == "raw-uncertain" {
        while batch.len <= 262144 && read_stdin(batch,262145) {}
        if batch.len > 262144 { exit(2); return; }
    }
    else { example_batch(batch); }
    var ok = false;
    if mode == "hold" || mode == "rollback" || mode == "cancel" {
        let other = dd_db_open(path);
        if other <= 0 || dd_db_exec(db,"BEGIN IMMEDIATE","") < 0
            || !db_batch(db,true,batch[..],rows) { abort("stage batch"); }
        let old = read_floor(other);
        if read_floor(db) != max(old,7)+5 || dd_db_exec(other,"COMMIT","") != -1
            || dd_db_exec(other,"ROLLBACK","") != -1 { abort("writer ownership"); }
        pause();
        if mode == "hold" { ok = dd_db_exec(db,"COMMIT","") >= 0; }
        else if mode == "rollback" {
            if dd_db_exec(db,"ROLLBACK","") < 0 || read_floor(db) != old { abort("rollback"); }
        } else {
            let stmt = sql_prepare(db,FLOOR);
            if sql_next(stmt) != 1 { abort("borrow"); }
            dd_db_close(db);
            stale(stmt);
            if sql_prepare(db,FLOOR) != -1 || read_floor(other) != old { abort("cancel"); }
        }
        if !ok { rows.clear(); }
        dd_db_close(other);
    } else {
        ok = run_job(BatchJob { db: db, write: true, batch: batch[..] },rows);
    }
    if mode == "raw-profile" && ok { pause(); }
    if mode == "uncertain" || mode == "raw-uncertain" {
        if ok || rows.len != 0 || sql_prepare(db,FLOOR) != -1 { abort("uncertain loan reused"); }
        dd_db_close(db);
        if mode == "uncertain" { pause(); }
    }
    dd_db_close(db);
    if !ok {
        if rows.len != 0 { abort("uncommitted rows"); }
        exit(7);
        return;
    }
    write_stdout(rows[..]);
}

// Each input line resumes one deterministic owner action. Database operations
// always use the real DD host declarations, including on the worker path.
fn observer_trace(path: const u8[:]) {
    ddsql::allow_writes = true;
    let shard = 12;
    var db = dd_db_open(path);
    if db <= 0 { abort("open observer shard"); }
    g_storage.shard_dbs[shard] = db;
    for _ in SCRIPTW_SLOTS { g_fetch.jobs.push(FetchJob {}); }
    var line: u8[>..] = [];
    var stmt: i64 = -1;
    var token = StorageToken {};
    var cache = KvRows {};
    init_points();
    var sibling: i64 = -1;
    var out_line: u8[>..] = [];
    loop {
        line.clear();
        if !read_line(line) { break; }
        let op = line[..];
        var rc: i64 = 0;
        if op.len > 2 && op[..2] == "m-" { point_action(op,db,shard); continue; }
        if op == "fetch" || op == "reject-read" || op == "fetch73" || op == "fetch-late" || op == "hit" || op == "hit73" || op == "wrong-binding" {
            let key = if op == "fetch73" || op == "hit73" { "73" } else { "k" };
            cached_read(cache,db,shard,key,op);
            continue;
        }
        if op == "capture" { capture_read(2,shard); }
        else if op == "sample" { rc = memo_version(shard); }
        else if op == "direct" { rc = sql_version(db); }
        else if op == "sibling" {
            if sibling < 0 {
                sibling = dd_db_open(path);
                if sibling <= 0 || sibling == db || sql_observer(sibling) != sibling { abort("sibling"); }
            }
            rc = sql_version(sibling);
        }
        else if op == "grant" {
            capture_read(2,shard);
            token = before_submit(2,0,0);
            if token.observer != db { abort("observer identity"); }
            rc = token.version;
        }
        else if op == "token" { rc = sql_version(token.observer); }
        else if op == "queue" { register_job(0,2,shard); }
        else if op == "delete" { register_job(1,3,shard); }
        else if op == "cancel" { let _ = before_submit(0,0,-3); }
        else if op == "finish" { let _ = before_submit(0,0,0); }
        else if op == "release" { let _ = before_submit(1,0,0); }
        else if op == "underflow" { sql_pending_write(db,-1); }
        else if op == "begin" { rc = dd_db_exec(db,"BEGIN IMMEDIATE",""); }
        else if op == "stage" {
            var batch: u8[>..] = [];
            var rows: u8[>..] = [];
            example_batch(batch);
            if !db_batch(db,true,batch[..],rows) { abort("stage"); }
            rc = read_floor(db);
        }
        else if op == "commit" { if dd_db_exec(db,"COMMIT","") < 0 { abort("commit"); } }
        else if op == "reject-commit" {
            if dd_db_exec(db,"COMMIT","") >= 0 { abort("unexpected commit"); }
        }
        else if op == "other-begin" {
            sibling = dd_db_open("other.db");
            if sibling <= 0 || dd_db_exec(sibling,"BEGIN IMMEDIATE","") < 0 { abort("other begin"); }
        }
        else if op == "other-close" {
            dd_db_close(sibling);
            sibling = -1;
        }
        else if op == "rollback" { if dd_db_exec(db,"ROLLBACK","") < 0 { abort("rollback"); } }
        else if op == "one" || op == "refuse-one" {
            var batch: u8[>..] = [];
            var rows: u8[>..] = [];
            kv_batch_begin(batch,1,1);
            add_kv(batch,"k","single",false,0);
            kv_batch_end(batch);
            let ok = run_job(BatchJob { db: db, write: true, batch: batch[..] },rows);
            if ok != (op == "one") || (!ok && rows.len != 0) { abort("single result"); }
            rc = read_floor(db);
        }
        else if op == "worker" || op == "stale" {
            var batch: u8[>..] = [];
            var rows: u8[>..] = [];
            if op == "worker" { example_batch(batch); }
            else { stale_batch(batch,7); }
            let ok = run_job(BatchJob { db: db, write: true, batch: batch[..] },rows);
            if ok != (op == "worker") || (!ok && rows.len > 0) { abort("worker result"); }
            rc = read_floor(db);
        }
        else if op == "pin" {
            stmt = sql_prepare(db,FLOOR);
            if sql_next(stmt) != 1 { abort("pin"); }
            rc = sql_number(stmt,0);
        }
        else if op == "pinned" { rc = sql_number(stmt,0); }
        else if op == "unpin" { sql_finish(stmt); }
        else if op == "evidence" {
            let prior = ddsql::Revision { 12,12,"last\0","text" };
            let next = ddsql::Revision { 17,17,"last\0","text" };
            let key = sqlite::Key { "w","b","73" };
            let ev = ddsql::reconcile(db,key,prior,next);
            rc = if ev == ddsql::Evidence.Unavailable { -1 } else if ev == ddsql::Evidence.Prior { 12 }
                else if ev == ddsql::Evidence.Published { 17 } else { 0 };
        }
        else if op == "checkpoint" { rc = dd_db_checkpoint(db); }
        else if op == "checkpoint-all" {
            var data: u8[>..] = [];
            // Only a state shard is open. DD must decline aggregate success.
            if storage_checkpoint_json(g_storage,data) || data.len != 0 { abort("partial checkpoint"); }
            rc = -1;
        }
        else if op == "revisions" { rc = read_revisions(db); }
        else if op == "floor" { rc = read_floor(db); }
        else if op == "close" {
            dd_db_close(db);
            g_storage.shard_dbs[shard] = -1;
            if sql_observer(db) != -1 || sql_version(db) != -1 { abort("closed owner"); }
        }
        else if op == "reopen" {
            let old = db;
            db = dd_db_open(path);
            if db <= 0 || db == old { abort("reopen"); }
            g_storage.shard_dbs[shard] = db;
        }
        else { abort("unexpected schedule operation"); }
        out_line.clear();
        format_int(out_line,rc);
        out_line.push(10);
        write_stdout(out_line[..]);
    }
    stop_points();
    if sibling > 0 { dd_db_close(sibling); }
    dd_db_close(db);
}

fn cached_read(cache: KvRows&, db: i64, shard: i64, key: const u8[:], op: const u8[:]) {
    var query: u8[>..] = [];
    query.append("b");
    query.append(key);
    var data: u8[>..] = [];
    var found = false;
    if op == "hit" || op == "hit73" || op == "wrong-binding" {
        let split = if op == "wrong-binding" { 0 } else { 1 };
        found = read_local_kv(cache,query[..],split,data);
    } else {
        if op != "fetch-late" { capture_read(2,shard); }
        var batch: u8[>..] = [];
        var p = SqlParams {};
        kv_params(p,"w","b",key);
        lookup_batch(batch,p);
        var output: u8[>..] = [];
        let ok = run_job(BatchJob { db: db, write: false, batch: batch[..] },output);
        if op == "reject-read" {
            let token = before_submit(2,0,-3);
            if ok || output.len != 0 || token.observer >= 0 { abort("unsafe KV failure"); }
            print(-3);
            flush_stdout();
            return;
        }
        if !ok { abort("KV read"); }
        var result = SqlResult {};
        var pos: i64 = 0;
        if !sql_batch_next(output[..],pos,result) || pos != output.len ||
            result.col_count != 1 || result.row_count > 1 { abort("KV framing"); }
        found = result.row_count == 1;
        if found {
            if sql_cell(result,0,0).tag != 4 { abort("expected blob"); }
            data.append(sql_cell_bytes(result,0,0));
        }
        let token = before_submit(2,0,if found { 0 } else { -2 });
        remember_kv(cache,token,query[..],1,data[..]);
    }
    if found {
        var wire: u8[>..] = [];
        format_int(wire,data.len);
        wire.push(10);
        wire.append(data[..]);
        write_stdout(wire[..]);
    } else {
        if data.len != 0 { abort("bytes on miss"); }
        write_stdout("-1\n");
    }
}

struct ResetCut { stop: const u8[:], final: bool = false }
fn accept(h: ResetCut&, image: const u8[:]) -> bool {
    var validator = ddsql::CheckpointHook {};
    return ddsql::accept(validator,image);
}
fn phase(h: ResetCut&, label: const u8[:], n: i64) {
    var point: u8[>..] = [];
    if label == "synced" { h.final = true; }
    if h.final && (label == "half" || label == "copy") { point.append("final"); }
    format(point,label,n);
    if point[..] == h.stop { pause(); }
}

fn inbox_trace(db: i64,path: const u8[:]) {
    let obs = sql_observer(db);
    let initial = sql_version(obs);
    var box = lanes::Inbox {};
    var duplicate = lanes::Inbox {};
    assert(initial > 0 && !lanes::attach(box,-1,1));
    assert(lanes::attach(box,db,1) && !lanes::attach(duplicate,db,2));
    assert(lanes::reserve(box,-1,true).serial == 0 && lanes::reserve(box,8,true).serial == 0);
    var ids: lanes::Stamp[8] = [lanes::Stamp {};8];
    for i in 8 {
        ids[i] = lanes::reserve(box,i,i%2 == 0);
        assert(ids[i].serial > 0 && lanes::reserve(box,i,true).serial == 0);
    }
    assert(sql_version(obs) == -1);
    assert(lanes::claim(box,ids[0],false) == -1);
    assert(lanes::claim(box,ids[0],true) == db);
    assert(lanes::claim(box,ids[1],false) == -1);
    assert(lanes::finish(box,ids[2],true) == lanes::Delivery.Stale);
    assert(!lanes::detach(box) && sql_version(obs) == -1);
    assert(lanes::cancel(box,ids[0]) == lanes::Cancel.Draining);
    assert(lanes::finish(box,ids[0],true) == lanes::Delivery.Discard);
    assert(sql_version(obs) == initial && lanes::detach(box));
    assert(!lanes::attach(box,db,1) && lanes::attach(box,db,2));
    let current = lanes::reserve(box,1,false);
    for id in ids {
        assert(lanes::claim(box,id,false) == -1 && lanes::cancel(box,id) == lanes::Cancel.Stale);
    }
    assert(lanes::claim(box,current,false) == db);
    assert(lanes::finish(box,current,true) == lanes::Delivery.Reply);
    assert(lanes::finish(box,current,true) == lanes::Delivery.Stale);
    let gone = lanes::reserve(box,0,true);
    assert(lanes::claim(box,gone,true) == db);
    assert(lanes::finish(box,gone,false) == lanes::Delivery.Uncertain);
    assert(sql_version(obs) == -1 && sql_prepare(db,FLOOR) == -1 && lanes::detach(box));
    let fresh = dd_db_open(path);
    assert(fresh != db && lanes::attach(box,fresh,3));
    assert(lanes::claim(box,gone,true) == -1 && lanes::detach(box));
    dd_db_close(fresh);
}

fn grouped_inbox(db: i64) {
    var box = lanes::Inbox {};
    let obs = sql_observer(db);
    let initial = sql_version(obs);
    assert(initial > 0 && lanes::attach(box,db,1));
    let a = lanes::reserve(box,4,true);
    let b = lanes::reserve(box,2,true);
    let c = lanes::reserve(box,6,true);
    let read = lanes::reserve(box,0,false);
    let later = lanes::reserve(box,5,true);
    let reversed = [b,a,c];
    let skip = [a,c];
    let mixed = [a,b,c,read];
    let group = [a,b,c];
    assert(lanes::claim_batch(box,reversed[..],true) < 0 && lanes::claim_batch(box,skip[..],true) < 0);
    assert(lanes::claim_batch(box,mixed[..],true) < 0 && lanes::claim(box,later,true) < 0);
    assert(lanes::claim_batch(box,group[..],true) == db);
    assert(lanes::cancel(box,b) == lanes::Cancel.Draining);
    var receipts = [lanes::Delivery.Stale;3];
    assert(lanes::finish(box,a,true) == lanes::Delivery.Stale);
    assert(!lanes::finish_batch(box,reversed[..],true,receipts[..]) && sql_version(obs) < 0);
    assert(lanes::finish_batch(box,group[..],true,receipts[..]));
    assert(receipts[0] == lanes::Delivery.Reply && receipts[1] == lanes::Delivery.Discard
        && receipts[2] == lanes::Delivery.Reply);
    assert(!lanes::finish_batch(box,group[..],true,receipts[..]) && sql_version(obs) < 0);
    assert(lanes::cancel(box,later) == lanes::Cancel.Withdrawn && sql_version(obs) == initial);
    assert(lanes::claim(box,read,false) == db && lanes::finish(box,read,true) == lanes::Delivery.Reply);
    assert(sql_memory_try_pin(db) == 1);
    let pending = lanes::reserve(box,0,false,true);
    assert(lanes::claim(box,pending,false) < 0 && sql_memory_unpin(db) == 1);
    assert(sql_memory_try_pin(db) == 0 && lanes::cancel(box,pending) == lanes::Cancel.Withdrawn);
    assert(sql_memory_try_pin(db) == 1 && sql_memory_unpin(db) == 0);
    let active = lanes::reserve(box,0,false,true);
    assert(lanes::claim(box,active,false) == db && lanes::cancel(box,active) == lanes::Cancel.Draining);
    assert(sql_memory_try_pin(db) == 0 && lanes::finish(box,active,true) == lanes::Delivery.Discard);
    assert(sql_memory_try_pin(db) == 1 && sql_memory_unpin(db) == 0);
    let kv = lanes::reserve(box,0,true);
    let first = lanes::reserve(box,1,true,true);
    let last = lanes::reserve(box,2,true,true);
    let invalid = [kv,first];
    let mutations = [first,last];
    assert(lanes::claim_batch(box,invalid[..],true) < 0);
    assert(lanes::cancel(box,kv) == lanes::Cancel.Withdrawn);
    assert(lanes::claim_batch(box,mutations[..],true) == db);
    assert(lanes::cancel(box,first) == lanes::Cancel.Draining);
    assert(sql_version(obs) < 0 && sql_memory_try_pin(db) == 0);
    var ends = [-1;2];
    let framed = "\xff\xff\xff\xff\x02\0\0\0{}";
    let wrong = [last,first];
    assert(!lanes::finish_memory(box,mutations[..],last.serial,framed,receipts[..2],ends[..]));
    assert(!lanes::finish_memory(box,wrong[..],last.serial,framed,receipts[..2],ends[..]));
    assert(!lanes::finish_memory(box,mutations[..],-2-first.serial,framed,receipts[..2],ends[..]));
    assert(!lanes::finish_memory(box,mutations[..],first.serial,framed[..6],receipts[..2],ends[..]));
    assert(!lanes::finish_memory(box,mutations[..],first.serial,framed[..9],receipts[..2],ends[..]));
    assert(!lanes::finish_memory(box,mutations[..],first.serial,"\0\0\0\0\0\0\0\0x",receipts[..2],ends[..]));
    assert(ends[0] == -1 && ends[1] == -1 && sql_version(obs) < 0 && sql_memory_try_pin(db) == 0);
    assert(lanes::finish_memory(box,mutations[..],first.serial,framed,receipts[..2],ends[..]));
    assert(ends[0] == 4 && ends[1] == 10);
    assert(!lanes::finish_memory(box,mutations[..],first.serial,framed,receipts[..2],ends[..]));
    assert(receipts[0] == lanes::Delivery.Discard && receipts[1] == lanes::Delivery.Reply);
    assert(sql_version(obs) == initial && sql_memory_try_pin(db) == 1 && sql_memory_unpin(db) == 0);
    assert(lanes::detach(box));
    dd_db_close(db);
}

fn inspect_revision(db: i64) {
    let prior = ddsql::Revision { 12,12,"last\0","text" };
    let next = ddsql::Revision { 17,17,"last\0","text" };
    let key = sqlite::Key { "w","b","73" };
    let obs = sql_observer(db);
    let before = sql_version(obs);
    assert(before > 0);
    sql_pending_write(db,1);
    assert(ddsql::reconcile(db,key,prior,next) == ddsql::Evidence.Unavailable);
    sql_pending_write(db,-1);
    let stmt = sql_prepare(db,FLOOR);
    assert(stmt > 0 && ddsql::reconcile(db,key,prior,next) == ddsql::Evidence.Unavailable);
    sql_finish(stmt);
    assert(ddsql::reconcile(db,key,next,prior) == ddsql::Evidence.Unavailable);
    let seen = ddsql::reconcile(db,key,prior,next);
    if seen == ddsql::Evidence.Prior { print("prior"); }
    else if seen == ddsql::Evidence.Published { print("published"); }
    else { assert(seen == ddsql::Evidence.Diverged); print("diverged"); }
    assert(sql_version(obs) == before);
    dd_db_close(db);
    assert(ddsql::reconcile(db,key,prior,next) == ddsql::Evidence.Unavailable);
}

fn inspect_commands(db: i64) {
    let key = sqlite::Key { "w","b","k" };
    let first = ddsql::SavedCommand { key,"g1","saved" };
    let group = [first,ddsql::SavedCommand { key,"g2","second" },ddsql::SavedCommand { key,"g3","third" }];
    let duplicate = [first,first,first];
    assert(ddsql::reconcile_group(db,4,duplicate[..]) != ddsql::Evidence.Published);
    let seen = ddsql::reconcile_group(db,4,group[..]);
    if seen == ddsql::Evidence.Retained { print("retained"); }
    else if seen == ddsql::Evidence.Prior { print("prior"); }
    else if seen == ddsql::Evidence.Published { print("published"); }
    else if seen == ddsql::Evidence.Diverged { print("diverged"); }
    else { print("unavailable"); }
    dd_db_close(db);
    assert(ddsql::reconcile_group(db,4,group[..]) == ddsql::Evidence.Unavailable);
}

fn open_callback(db: i64) {
    var batch: u8[>..] = [];
    var out: u8[>..] = [];
    var params = SqlParams {};
    for entity in ["k","missing"] {
        kv_params(params,"w","b",entity);
        sql_batch_add(batch,"SELECT NULL AS item_key,COALESCE((SELECT max_version FROM memory_meta WHERE worker=?1 AND binding=?2 AND entity_key=?3),0) UNION ALL SELECT item_key,CASE WHEN length(value)<=4096 THEN value END FROM memory_state WHERE worker=?1 AND binding=?2 AND entity_key=?3 AND deleted=0 ORDER BY item_key LIMIT 6",params);
        sqlp_text(params,"id");
        sql_batch_add(batch,"SELECT result_blob FROM memory_commands WHERE worker = ? AND binding = ? AND entity_key = ? AND idempotency_key = ?",params);
    }
    assert(db_batch(db,false,batch[..],out));
    write_stdout(out[..]);
}
