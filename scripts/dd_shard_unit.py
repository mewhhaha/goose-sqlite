"""Staged call site shared by the DD direct probe and opt-in server."""
import re


def adapt(source,probe=False):
    body, = re.findall(r'^fn ensure_state_shard\(.*?^}',source,re.S|re.M)
    assert body.count("if !init_state_shard_schema(db) {")==1
    assert body.count("    st.shard_dbs[idx] = db;")==1
    assert body.count("return ")==5 and body.count("if sql_query(")==4
    call = "ddsql::begin_shard_v1(db)"
    if probe:
        call = 'if probe_unit { '+call+' } else { 0 }'
    new = body.replace("    if !init_state_shard_schema(db) {",'''
    let unit = '''+call+''';
    if unit < 0 { dd_db_close(db); return -1; }
    if !init_state_shard_schema(db) {
        if unit > 0 { let _ = ddsql::end_shard_v1(db,unit,false); }''')
    new = new.replace("    st.shard_dbs[idx] = db;",'''    if unit > 0 && ddsql::end_shard_v1(db,unit,true) != 1 {
        dd_db_close(db);
        return -1;
    }
    st.shard_dbs[idx] = db;''')
    if probe:
        target = "        let v = sql_cell_i64(res, 0, 0);"
        assert new.count(target)==4
        new = new.replace(target,target+"\n        if probe_watch { watch_revision(v); }")
        new = new.replace("    if unit < 0",'''    if probe_watch && unit <= 0 { abort("missing startup scope"); }
    if unit < 0''')
    return source.replace(body,new)


def install(src):
    p=src/"dd_storage.goose"
    p.write_text("import sqlite.sql_owner;\n"+adapt(p.read_text()))
