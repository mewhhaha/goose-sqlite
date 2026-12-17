"""Disposable direct DD storage timers. No instrumentation in the measured HTTP ELF."""
import base64
from contextlib import ExitStack
from hashlib import sha256
import json
import shutil
import sqlite3
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
import sys
from pathlib import Path


def wrap(path,name,params,args,kind,metric):
    raw=path.read_text()
    pos=raw.index('namespace ')
    pos=raw.index(';',pos)+1
    if 'import os;' not in raw:
        raw=raw[:pos]+'\nimport os;'+raw[pos:]
    generic = "<S>" if "reader: S&" in params else ""
    head=f'fn {name}{generic}({params}) -> {kind} {{'
    assert raw.count(head)==1,name
    path.write_text(raw.replace(head,f'''
var {metric}: i64 = 0;
{head}
    let t = clock_ns();
    let rc = inner_{name}({args});
    {metric} += clock_ns()-t;
    return rc;
}}
'''+head.replace("fn ","fn inner_")))


def instrument(app):
    window=app/'sqlite/window.goose'
    typed = "fn scan_pages<S>(" in window.read_text()
    args = "w,mx,expected,region,mapped"
    params = "w: Window&, mx: i64, expected: const u8[:], region: const linux::Region&, mapped: i64"
    if typed:
        args += ",reader"
        params += ", reader: S&"
    if "reader: S&, full_index: bool" in window.read_text():
        args += ",full_index"
        params += ", full_index: bool"
    wrap(window,"scan_pages",params,args,"bool","scan_ns")
    owner=app/'sqlite/sql_owner.goose'
    wrap(owner,"read_window","c: Connection&","c","i64","page_ns")
    wrap(owner,"window_query","c: Connection&, w: pager_linux::Window&","c,w","i64","row_ns")
    floor = app/"dd_floor.goose"
    text = floor.read_text()
    before = """    let rc = dd_db_query(db, sql, sqlp_finish(p), res.raw);
    if rc < 0 { return false; }
    return sql_decode(res);"""
    assert text.count(before)==1
    floor.write_text("""import os;
var db_query_ns: i64 = 0;
var db_decode_ns: i64 = 0;
var queries: i64 = 0;
"""+text.replace(before,"""    let t = clock_ns();
    let rc = dd_db_query(db, sql, sqlp_finish(p), res.raw);
    let done = clock_ns();
    if rc < 0 { return false; }
    let ok = sql_decode(res);
    db_decode_ns += clock_ns()-done;
    db_query_ns += done-t;
    queries += 1;
    return ok;"""))
    trace=app/'sql_trace.goose'
    text=trace.read_text()
    if "import sqlite.window;" not in text:
        text="import sqlite.window;\n"+text
    trace.write_text(text.replace('    if op == "raw-guard" {','''    if op == "phases" {
        let list = argv[3] == "list" || argv[3] == "scoped";
        if list { for i in STATE_SHARDS { assert(ensure_state_shard(g_storage,i)>0); } }
        let db = ensure_state_shard(g_storage,state_shard_index("w","M","73"));
        assert(db > 0);
        var saved: u8[>..] = [];
        for i in 32 {
            var body: u8[>..] = [];
            var version = -1;
            let point = argv[3] == "point";
            let scoped = argv[3] == "scoped";
            queries = 0;
            db_query_ns = 0;
            db_decode_ns = 0;
            ddsql::page_ns = 0;
            ddsql::row_ns = 0;
            pager_linux::scan_ns = 0;
            let start = clock_ns();
            let mark = if scoped { ddsql::begin_reads_v1(1) } else { 0 };
            if list {
                assert(state_kv_list_json(g_storage,"w","STORE","k",10,"k090000",body));
            } else if point {
                let key = if i%2 == 0 { "k1000" } else { "k0999" };
                assert(memory_point(db,true,"w","M","73",key,version,body));
            } else {
                assert(state_mem_load_snapshot_json(g_storage,"w","M","73",body));
            }
            if scoped { assert(mark>0 && ddsql::end_reads_v1(1,mark,true)==1); }
            let elapsed = clock_ns()-start;
            if i > 0 {
                print(queries);
                print(elapsed);
                print(db_query_ns);
                print(db_decode_ns);
                print(ddsql::page_ns);
                print(pager_linux::scan_ns);
                print(ddsql::row_ns);
            }
            if !point && i > 0 { assert(saved[..]==body[..]); }
            if i == 0 || point { saved.clear(); saved.append(body); }
        }
        write_stdout(saved[..]);
    }
    else if op == "raw-guard" {'''))

def check(data,exe,op,mode,frames,tag):
    p=subprocess.run([exe,"--allow-files",".","--","disposable-storage","phases",op],
                     cwd=data,env={},capture_output=True,timeout=45,check=True)
    *values,raw=p.stdout.split(b'\n',31*7)
    assert len(values)==31*7
    if mode=="list":
        assert json.loads(raw)==[dict(key=f"k{i:06d}",val_b64=base64.b64encode(io.value(i%1000)).decode(),
                                    enc="text") for i in range(90001,90020) if i%101!=99][:10]
    if mode=="point":
        assert raw==io.encoded(999)
    if mode=="default":
        assert json.loads(raw)==dict(version="1",items=[
            dict(k=f"k{i:04d}",v=io.encoded(i).decode(),e="v1") for i in range(1,1001)])
    samples=[]
    for i in range(0,len(values),7):
        count,total,query,decode,window,prefix,rows=map(int,values[i:i+7])
        assert count==(42 if mode=="list" else 1), count
        assert total>=query+decode and query>=window>=prefix+rows and min(rows,prefix,decode)>0
        samples.append((total,prefix,rows,window-prefix-rows,query-window,decode,total-query-decode))
    print("PHASE",op,frames,tag,"bytes",len(raw),"median_ns",
          *(median(col) for col in zip(*samples)),flush=True)


def run(stock,before,after):
    assert sqlite3.sqlite_version=="3.46.1" and sha256(stock.read_bytes()).hexdigest()==io.STOCK
    print("mode frames provider bytes, then median ns for total prefix rows other_window other_query decode other_DD")
    for mode,size in (("list",100000),("default",1000),("point",1000)):
        with TemporaryDirectory() as tmp:
            root=Path(tmp)
            files=io.prepare(root,stock,mode,size)
            for frames in (1,33):
                for op in (("list","scoped") if mode=="list" else (mode,)):
                    for tag,exe in (("baseline",before),("candidate",after)):
                        with TemporaryDirectory() as folder,ExitStack() as stack:
                            data=Path(folder)/"data"
                            shutil.copytree(root/"data",data)
                            for file in files:
                                stack.enter_context(io.pinned(data/"state"/file,frames))
                            check(data,exe,op,mode,frames,tag)


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    if sys.argv[1]=="build":
        import dd_link
        dd_link.build(Path(sys.argv[2]),"-O2",Path(sys.argv[3]),instrument)
    elif sys.argv[1]=="measure":
        import read_cost as io
        run(*map(Path,sys.argv[2:]))
    else:
        raise SystemExit("use scripts/dd-read-phases.sh")
