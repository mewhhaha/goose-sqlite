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
        "import base64;",*tags,definition(packets,"struct JsPacket"),definition(packets,"fn js_pack("),
        lookup,put,delete,race,
        bridge[:bridge.index("    if (op >= 5")]+dispatch+'    abort("outside cache branch");\n}',
        f'const CACHE_SELECT = "{read}";',f'const CACHE_PUT = "{write}";',f'const CACHE_REMOVE = "{remove}";',
        (Path(__file__).resolve().parents[1]/"tests/dd/cache.goose").read_text()])
