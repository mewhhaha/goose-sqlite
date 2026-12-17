"""Stage DD's synchronous JS bridge and an explicitly separate cleanup experiment."""
import re
from pathlib import Path


def cache_source(src, storage, definition, section):
    worker = (src/"dd_worker.goose").read_text()
    packets = (src/"dd_isolates.goose").read_text()
    core = (src/"es_core.goose").read_text()
    tags = re.findall(r"^const VK_(?:NULL|STR|BOOL): .*?;$",core,re.M)
    if len(tags)!=3:
        raise ValueError("DD cache return types changed")
    bridge = definition(worker,"fn js_bridge(")
    dispatch = section(bridge,"    if op == 8 {","    if op == 29 {")
    if [dispatch.count(f"if op == {n} {{") for n in (8,9,10)]!=[1,1,1]:
        raise ValueError("DD cache dispatch changed")
    lookup = definition(storage,"fn cache_get_json(")
    put = definition(storage,"fn cache_put(")
    delete = definition(storage,"fn cache_delete(")
    read, remove, write, repeated = re.findall(r'st.cache_db, "(.*?)"',lookup+put+delete)
    if remove!=repeated:
        raise ValueError("Review DD's expiry predicate")
    # Keep the unedited caller above. Model an opt-in DD change in this
    # isolated build only. Pause after the SELECT has released its snapshot.
    call = f'let _d = dd_db_exec(st.cache_db, "{remove}", sqlp_finish(p));'
    if lookup.count(call)!=1:
        raise ValueError("DD expiry cleanup changed")
    race = lookup.replace("fn cache_get_json(","fn cleanup_race(conditional: bool, ").replace(
        call, f'''write_stderr("ready\\n");
            var line: u8[>..] = [];
            if !read_line(line) {{ abort("lost cleanup controller"); }}
            if conditional {{
                sqlp_i64(p, now_ms);
                let _d = dd_db_exec(st.cache_db, "{remove} AND expires_at_ms <= ?", sqlp_finish(p));
            }} else {{ {call} }}''')
    return "\n".join([
        http_source(src,worker,definition,section),
        "import base64;",*tags,definition(packets,"struct JsPacket"),definition(packets,"fn js_pack("),
        lookup,put,delete,race,
        bridge[:bridge.index("    if (op >= 5")]+dispatch+'    abort("outside cache branch");\n}',
        f'const CACHE_SELECT = "{read}";',f'const CACHE_PUT = "{write}";',f'const CACHE_REMOVE = "{remove}";',
        (Path(__file__).resolve().parents[1]/"tests/dd/cache.goose").read_text()])


def http_source(src,worker,definition,section):
    """Select the real request, suspended key and completion code without sockets."""
    server = (src/"dd_server.goose").read_text()
    js = (src/"dd_js_http.goose").read_text()
    http = (src/"platform/http.goose").read_text()
    front = section(server,"    // 2. Opt-in deployment-scoped","    // Direct Scriptw responses")
    send = "send_worker_response(cidx, req, cst, chdrs[..], cbody[..]);"
    if front.count(send)!=1:
        raise ValueError("Review front response delivery")
    front = front.replace("w.cache_enabled","true").replace("g_rt.str_buf[w.dep_off..w.dep_off + w.dep_len]","dep")
    front = front.replace(send,'''var wire: u8[>..] = [];
                http_write_response(cst,"",chdrs[..],cbody[..],is_head,false,wire);
                write_stdout(wire[..]);''')
    start = section(js,"    // Only cacheable GETs","    g_pool.conns[cidx].mode")
    release = definition(js,"fn release_js(")
    codec = section(release,"        encoder_drop(","    }")
    release = release.replace(codec,'        abort("unexpected streaming codec");\n')
    meta = definition(js,"fn js_metadata(")
    decode = section(meta,"    var status:","    var wire:").replace("fail_js_http(i, err[..]);","abort(err[..]);")
    fill = section(meta,"        if job.cache >= 0","        if !prepare_buffered")
    pump = definition(js,"fn pump_js_http(")
    detach = section(pump,"    var n = js_replies.len;","        if !job.started")
    check = section(pump,"        let i = js_reply_index(act.stream_id);","        let data = g_rt.")
    return "\n".join([
        "import dd_http;",
        definition(http,"fn token("),
        definition(worker,"fn worker_header_valid(").replace("client::token(","token("),
        definition(worker,"fn decode_response("),
        *(definition(server,"fn "+f+"(") for f in ("front_variant","front_matches","front_cache_control","store_front")),
        section(js,"struct JsReply","fn start_js_http("),
        definition(js,"fn js_reply_index("),release,
        """var g_pool = ConnPool {};
struct HttpDelivery { stream_id: i64 }
fn suspend_cache(sid: i64, ns: const u8[:], url: const u8[:], req: const HttpRequest&) {
    let c = g_pool.conns[0];
    var job = JsReply { conn: 0, sid: sid, head: req.method[..] == "HEAD", keep: req.keep_alive,
                        choice: EncodingChoice {}, deadline: 0, .. };""",
        start,
        """    g_pool.conns[0].stream_id = sid;
    js_replies.push(job);
}
fn complete_cache(sid: i64,payload: const u8[:]) {
    for _ in 1 {
        let act = HttpDelivery { stream_id: sid };""",
        check,decode,fill,
        """        release_js(i);
    }
}
fn front_trace(op: const u8[:], dep: const u8[:], full_url: const u8[:], payload: const u8[:], raw: const u8[:]) {
    var req = HttpRequest {};
    if http_parse_headers(raw,req) != 1 { abort("invalid fixture request"); }
    let is_get = req.method[..] == "GET";
    let is_head = req.method[..] == "HEAD";
    let is_ws = http_is_websocket_upgrade(req);
    if is_ws { abort("unsupported upgrade"); }""",front,
        """    let slot = pool_alloc_slot(g_pool,8192);
    pool_slot_append(g_pool,slot,raw);
    g_pool.conns.push(ConnEntry { in_slot: slot, .. });
    suspend_cache(7,front_ns[..],full_url,req);
    if op != "front" { cache_wait(); }
    if op == "cancel-http" {
        if js_replies[0].cache != 0 { abort("no suspended key"); }
        g_pool.conns[0].stream_id = 8;""",
        detach,
        """    }
        if js_replies.len != 0 || js_keys.slots[0].in_use { abort("request still owned"); }
        suspend_cache(8,front_ns[..],"later",req);
        if js_replies[0].cache != 0 { abort("expected slot reuse"); }
        complete_cache(7,payload);
        if js_reply_index(8) != 0 || !js_keys.slots[0].in_use { abort("late reply consumed new request"); }
        release_js(0);
    } else { complete_cache(7,payload); }
    if js_replies.len != 0 { abort("pending reply"); }
    for entry in js_keys.slots { if entry.in_use { abort("retained request"); } }
    write_stdout("miss");
}"""])
