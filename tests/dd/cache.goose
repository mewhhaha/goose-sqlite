// Disposable memory64 entry point. The same control and cache handles are
// owned by storage_init until the enclosing startup function closes them.
fn cache_wait() {
    write_stderr("ready\n");
    var line: u8[>..] = [];
    if !read_line(line) { abort("lost cache controller"); }
}

fn cache_trace(argv: u8[:][:]) {
    if argv.len < 3 { abort("cache arguments"); }
    let op = argv[0];
    let ns = argv[1];
    let key = argv[2];
    let payload = if argv.len >= 4 { argv[3] } else { "" };
    if op == "front" || op == "cancel-http" || op == "delay-http" {
        if argv.len != 5 { abort("front arguments"); }
        front_trace(op,ns,key,payload,argv[4]);
        return;
    }
    let db = g_storage.cache_db;
    var out: u8[>..] = [];
    // Generate large bodies in the guest so execve argument size is
    // independent of the cache and SQL limits.
    if op == "fill" {
        let n,ok = parse_int(payload);
        if !ok || n < 0 || n > 524289 { abort("cache fill length"); }
        var body: u8[>..] = [];
        for i in n { body.push((i%251) as u8); }
        print(if cache_put(g_storage,ns,key,200,"[]",body[..],"",0) { 1 } else { 0 });
        return;
    }
    if op == "put" || op == "get" || op == "delete" {
        var msg = JsPacket { op: if op == "get" { 8 } else if op == "put" { 9 } else { 10 }, .. };
        var reply = JsPacket {};
        js_pack(msg,ns,key,payload,"");
        js_bridge(msg,reply);
        if reply.kind == VK_STR { write_stdout(reply.data[..]); }
        else if reply.kind == VK_BOOL { print(reply.id); }
        else if reply.kind == VK_NULL { write_stdout("null"); }
        else { abort("cache reply type"); }
        return;
    }
    if op == "race" || op == "guard" {
        print(cleanup_race(op == "guard",g_storage,ns,key,out));
        return;
    }
    var p = SqlParams {};
    sqlp_text(p,ns);
    sqlp_text(p,key);
    if op == "raw" {
        if dd_db_query(db,CACHE_SELECT,sqlp_finish(p),out) < 0 { exit(5); return; }
        write_stdout(out[..]);
        return;
    }
    if op == "watch" {
        let obs = sql_observer(db);
        if obs <= 0 { abort("cache observer"); }
        for sample in 3 {
            print(sql_version(obs));
            out.clear();
            if dd_db_query(db,CACHE_SELECT,sqlp_finish(p),out) != 1 { abort("cache sample"); }
            var row = SqlResult {};
            row.raw.append(out[..]);
            if !sql_decode(row) { abort("cache decode"); }
            write_stdout(sql_cell_bytes(row,0,2));
            write_stdout("\n");
            if sample < 2 { cache_wait(); }
        }
        return;
    }
    if op == "overlap" {
        let other = dd_db_open("cache.db");
        let last = dd_db_open("cache.db");
        if other <= 0 || last <= 0 { abort("overlap open"); }
        let fields = ddsql::results.len;
        let bytes = ddsql::result_bytes.len;
        var pins: i64[3] = [0;3];
        for owner,i in [db,other,last] {
            var args = SqlParams {};
            sqlp_text(args,ns);
            sqlp_text(args,if i == 0 { key } else if i == 1 { "middle" } else { "last" });
            let stmt = sql_prepare(owner,CACHE_SELECT);
            if stmt <= 0 || !db_bind(stmt,sqlp_finish(args)) || sql_next(stmt) != 1 { abort("overlap pin"); }
            pins[i] = stmt;
        }
        assert(ddsql::results.len == max(3,fields));
        let slot = ddsql::pool[ddsql::owner(other)].projection;
        assert(ddsql::results[slot].ticket == pins[1]);
        dd_db_close(other);
        assert(ddsql::results[slot].ticket == 0 && sql_number(pins[2],0) == 200);
        // Reuse the middle result while the final row remains loaned.
        let fresh = dd_db_open("cache.db");
        let stmt = sql_prepare(fresh,CACHE_SELECT);
        assert(stmt > 0 && ddsql::results[slot].ticket == stmt);
        sql_finish(pins[1]);
        assert(ddsql::results[slot].ticket == stmt);
        dd_db_close(fresh);
        sql_finish(pins[0]);
        assert(sql_number(pins[2],0) == 200);
        if sql_size(pins[1],2) >= 0 || sql_size(pins[0],2) >= 0 { abort("stale projection"); }
        let n = sql_size(pins[2],2);
        if n < 0 || n > sqlite::MAX_CACHE_BODY { abort("overlap length"); }
        out.resize(n,0);
        if sql_copy(pins[2],2,out[..]) != 0 { abort("overlap copy"); }
        sql_finish(pins[2]);
        assert(ddsql::result_bytes.len == bytes);
        for i in ddsql::results.len { assert(ddsql::results[i].ticket == 0); }
        dd_db_close(last);
        write_stdout(out[..]);
        return;
    }
    if op == "pin" {
        let stmt = sql_prepare(db,CACHE_SELECT);
        if stmt <= 0 || !db_bind(stmt,sqlp_finish(p)) || sql_next(stmt) != 1 { abort("pin cache"); }
        cache_wait();
        let n = sql_size(stmt,2);
        if n < 0 || n > sqlite::MAX_CACHE_BODY || sql_type(stmt,2) != 4 { abort("cache blob"); }
        out.resize(n,0);
        if sql_copy(stmt,2,out[..]) != 0 { abort("pin copy"); }
        sql_finish(stmt);
        write_stdout(out[..]);
        return;
    }
    if op == "cancel" || op == "abandon" {
        let stmt = sql_prepare(db,CACHE_REMOVE);
        if stmt <= 0 || !db_bind(stmt,sqlp_finish(p)) { abort("prepare cache removal"); }
        let obs = sql_observer(db);
        if obs <= 0 { abort("observer"); }
        sql_pending_write(db,1);
        if sql_version(obs) >= 0 || dd_db_checkpoint(db) != -2 { abort("pending cache"); }
        cache_wait();
        if op == "cancel" {
            sql_finish(stmt);
            sql_pending_write(db,-1);
            if sql_version(obs) < 0 { abort("cancelled cache"); }
        } else {
            dd_db_close(db);
            let fresh = dd_db_open("cache.db");
            if fresh <= 0 || fresh == db || sql_prepare(db,CACHE_SELECT) >= 0
                || sql_version(obs) >= 0 { abort("stale cache owner"); }
            g_storage.cache_db = fresh;
        }
        if sql_next(stmt) != -1 || sql_changes(stmt) != -1 || sql_columns(stmt) != -1 {
            abort("stale cache stmt");
        }
        sql_finish(stmt);
        return;
    }
    if op == "malformed" {
        if sql_prepare(g_storage.control_db,CACHE_PUT) >= 0 || sql_prepare(db,"BEGIN IMMEDIATE") >= 0
            || sql_prepare(db,"DELETE FROM cache_entries") >= 0 { abort("wrong target"); }
        sqlp_i64(p,200);
        sqlp_text(p,"[]");
        sqlp_text(p,"not a blob");
        sqlp_text(p,"");
        sqlp_null(p);
        sqlp_i64(p,99);
        if dd_db_exec(db,CACHE_PUT,sqlp_finish(p)) != -1 { abort("cache parameter types"); }
        return;
    }
    abort("unknown cache command");
}
