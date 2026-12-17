"""Opt-in monotonic timing for the isolated Linux L80 DD tree only."""
from pathlib import Path
import json
import shutil
import time
from tempfile import TemporaryDirectory


def one(text,needle,addition):
    if text.count(needle)!=1:
        raise ValueError(("review pinned DD timing site",needle))
    return text.replace(needle,addition)


def stage(host):
    # Capture output from the existing serve() lifecycle, including all
    # process-drain assertions. Never enable the timer in ordinary samples.
    gate = host/"integration/read_cost.py"
    s = one(gate.read_text(),"def serve(binary,root,reference,trace,scoped=False):",
            "def serve(binary,root,reference,trace,scoped=False,phases=None):")
    s = one(s,'    if scoped:\n        assert not reference', '''    if phases is not None:
        assert not reference and not trace and not scoped
        args.append("--test-list-cost")
    if scoped:
        assert not reference''')
    s = one(s,"            out,err = proc.communicate(timeout=15)",'''            out,err = proc.communicate(timeout=15)
            if phases is not None:
                phases.extend(line.split()[1:] for line in err.splitlines() if line.startswith(b"DDCOST "))''')
    gate.write_text(s)


def install(src):
    storage = src/"dd_storage.goose"
    start = "fn ensure_state_shard("
    s = storage.read_text()
    i = s.index(start)
    j = s.index("\n}",i)
    part = s[i:j]
    # Keep Linux install_workers' three-line open site intact.
    part = one(part,"    var path: u8[>..] = [];",'''    let opened_at = if cost_enabled { clock_ns() } else { 0 };
    var path: u8[>..] = [];''')
    part = one(part,"    var floor_v: i64 = 0;",'''    let floor_at = if cost_enabled { clock_ns() } else { 0 };
    var floor_v: i64 = 0;''')
    for name,query in (("kv","MAX(version), 0) FROM worker_kv"),
                       ("mem","MAX(version), 0) FROM memory_state"),
                       ("meta","MAX(max_version), 0) FROM memory_meta")):
        marker='    sqlp_reset(p);\n    if sql_query(db, "SELECT COALESCE('+query
        part=one(part,marker,f'    let {name}_at = if cost_enabled {{ clock_ns() }} else {{ 0 }};\n'+marker)
    part=one(part,"    st.shard_dbs[idx] = db;",'''    if cost_enabled {
        cost_shards += 1;
        cost_open += ddl_at-opened_at;
        cost_ddl += floor_at-ddl_at;
        cost_floor += kv_at-floor_at;
        cost_kv += mem_at-kv_at;
        if idx == 16 { cost_target += mem_at-kv_at; }
        cost_memory += meta_at-mem_at;
        cost_meta += clock_ns()-meta_at;
    }
    st.shard_dbs[idx] = db;''')
    # init_state_shard_schema is synchronous and never called recursively.
    s=s[:i]+part+s[j:]
    s=one(s,'fn init_state_shard_schema(db: i64) -> bool {','''var cost_enabled: bool = false;
var cost_shards: i64 = 0;
var cost_open: i64 = 0;
var ddl_at: i64 = 0;
var cost_ddl: i64 = 0;
var cost_floor: i64 = 0;
var cost_kv: i64 = 0;
var cost_memory: i64 = 0;
var cost_meta: i64 = 0;
var cost_target: i64 = 0;
fn init_state_shard_schema(db: i64) -> bool {
    if cost_enabled { ddl_at = clock_ns(); }''')
    storage.write_text(s)
    isolates=src/"dd_isolates.goose"
    code=one(isolates.read_text(),"fn js_reserve(w: WorkerEntry) -> i64 {",'''var cost_lane: i64 = 0;
var cost_ready: i64 = 0;
fn js_reserve(w: WorkerEntry) -> i64 {
    if cost_enabled { cost_lane = clock_ns(); }''')
    code=one(code,'        } else if msg.op == JS_READY {','''        } else if msg.op == JS_READY {
            if cost_enabled { cost_ready = clock_ns(); }''')
    isolates.write_text(code)
    worker=src/"dd_worker.goose"
    marker="        let listed = state_kv_list_json(g_storage, w[..], b[..], prefix[..], limit, cursor[..], out);"
    worker.write_text(one(worker.read_text(),marker,'''        let cost_list = if cost_enabled { clock_ns() } else { 0 };
'''+marker+'''
        if cost_enabled {
            let cost_end = clock_ns();
            var line: u8[>..] = [];
            line.append("DDCOST");
            for item in [cost_lane,cost_ready,cost_list,cost_end,cost_shards,cost_open,cost_ddl,cost_floor,cost_kv,cost_target,cost_memory,cost_meta] {
                line.push(' ');
                format_int(line,item);
            }
            line.push(10);
            write_stderr(line[..]);
            cost_enabled = false;
        }'''))
    server=src/"dd_server.goose"
    marker='        if s == "--test-scoped-list"'
    server.write_text(one(server.read_text(),marker,'''        if s == "--test-list-cost" { cost_enabled = true; }
        else if s == "--test-scoped-list"'''))


def phases(io,root,server,expected):
    for run in range(3):
        with TemporaryDirectory() as tmp:
            data=Path(tmp)/"data"
            shutil.copytree(root/"data",data)
            events=[]
            with io.serve(server,data,False,None,phases=events) as port:
                start=time.monotonic_ns()
                status,body=io.call(port,"read")
                end=time.monotonic_ns()
                assert status==200 and json.loads(body)==expected
            event,=events
            lane,ready,begin,stop,n,opened,ddl,floor,kv,large,mem,meta=map(int,event)
            assert n==32 and 0<large<=kv and 0<lane<=ready<=begin<stop,event
            cost=stop-begin
            rest=cost-opened-ddl-floor-kv-mem-meta
            assert rest>0 and end-start>cost
            print("COLD",run,"ns",json.dumps(dict(request=end-start,guest=ready-lane,
                  ready_to_list=begin-ready,list=cost,shards=n,open=opened,schema=ddl,
                  floor=floor,kv=kv,shard16=large,memory=mem,meta=meta,list_other=rest,
                  outside_list=end-start-cost,timeline=[start,lane,ready,begin,stop,end])),flush=True)


if __name__=="__main__":
    import sys
    stage(Path(sys.argv[1]))
