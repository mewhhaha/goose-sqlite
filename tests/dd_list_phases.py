"""Measure cold and warm storage-only DD list calls in disposable AOT builds."""
import base64
from contextlib import ExitStack
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory

from dd_read_phases import instrument, wrap


def change(path,old,new):
    text = path.read_text()
    assert text.count(old)==1,old
    path.write_text(text.replace(old,new))


def identity_timers(app,owner,fields):
    # Instrument the disposable provider copies only. Restrict host clocks
    # to the locked recheck, excluding initial opens and unrelated I/O.
    linux=app/"linux/file.goose"
    text=linux.read_text().replace("namespace linux;","""namespace linux;
import os;
var tracing_identity: bool = false;
""")
    for name,params,args,cond in (
        ("open_at","name: const u8[:], dir: i64, flags: i64","name,dir,flags",""),
        ("read_at_op","dst: u8[:], fd: i64, offset: i64, op: i64","dst,fd,offset,op"," || op != 3"),
        ("close","file: File&","file","")):
        head=f"fn {name}({params}) -> i64"
        assert text.count(head)==1
        text=text.replace(head,head.replace(f"fn {name}",f"fn raw_{name}"))
        text+=f"""
var {name}_ns: i64 = 0;
var {name}_calls: i64 = 0;
{head} {{
    if !tracing_identity{cond} {{ return raw_{name}({args}); }}
    let tick = clock_ns();
    let result = raw_{name}({args});
    {name}_ns += clock_ns()-tick;
    {name}_calls += 1;
    return result;
}}
"""
        fields.extend([f"linux::{name}_ns",f"linux::{name}_calls"])
    linux.write_text(text)
    change(owner,"fn read_window(c: Connection&) -> i64 {","""var checks_ns: i64 = 0;
fn read_window(c: Connection&) -> i64 {""")
    text=owner.read_text()
    first="            let named,hit = guarded_restore(c,w);" if "fn guarded_restore(" in text else "            let named = names_match(c);"
    change(owner,first,"""            linux::tracing_identity = true;
            let check_started = clock_ns();
"""+first)
    last="            if linux::unlock(c.reader.shm,pager_linux::WAL_WRITE,1) != 0 { close(c.db); return -1; }"
    change(owner,last,"""            checks_ns += clock_ns()-check_started;
            linux::tracing_identity = false;
"""+last)
    fields.append("ddsql::checks_ns")


def shard_timers(app,owner,trace,w):
    # Record deltas at each actual ensure, emit after the measured call.
    if 'fn begin_shard_v1(' in owner.read_text():
        change(trace,'        assert(argv[3] == "list");','        assert(argv[3] == "list");\n        probe_unit = true;')
    change(owner,'fn statement_pin(c: Connection&) -> pager_linux::Pin {','''var marks: i64 = 0;
fn statement_pin(c: Connection&) -> pager_linux::Pin {
    marks += 1;''')
    change(w,'    max_ns += clock_ns()-t;', '    max_ns += clock_ns()-t;\n    maxima += 1;')
    change(w,'var max_ns: i64 = 0;', 'var max_ns: i64 = 0;\nvar maxima: i64 = 0;')
    prefix=app/"sqlite/read_prefix.goose"
    if "fn sample_names(" in owner.read_text():
        wrap(owner,"sample_names","c: const Connection&, db: u8[:], wal: u8[:]","c,db,wal","bool","names_ns")
        wrap(prefix,"restore_directory","p: const ReadPrefix&, w: Window&","p,w","bool","restore_ns")
        wrap(prefix,"verified_pin","p: const PinProof&, r: const WalReader&, size: i64, stamp: const u8[:], guarded: bool","p,r,size,stamp,guarded","bool","evidence_ns")
    else:
        wrap(app/"sqlite/sql_checkpoint.goose","names_match","c: const Connection&","c","bool","names_ns")
        wrap(prefix,"restore_prefix","p: const ReadPrefix&, w: Window&, r: const WalReader&","p,w,r","bool","restore_ns")
        wrap(prefix,"same_pin","p: const PinProof&, r: const WalReader&, limit: i64","p,r,limit","bool","evidence_ns")
    wrap(app/"sqlite/live_wal.goose","confirm_slot","r: const WalReader&, guarded: bool = false","r,guarded","bool","confirm_ns")
    observer=app/"dd_observer.goose"
    fields=['ddsql::marks','pager_linux::scans','pager_linux::maxima','pager_linux::scan_ns','pager_linux::max_ns']
    fields.extend(["ddsql::names_ns","pager_linux::restore_ns","pager_linux::evidence_ns","pager_linux::confirm_ns"])
    if os.getenv("DD_LIST_PHASES")=="identity":
        identity_timers(app,owner,fields)
    observer.write_text("import linux.file;\nimport sqlite.sql_checkpoint;\nimport sqlite.live_wal;\nimport sqlite.read_prefix;\nimport sqlite.window;\nimport sqlite.sql_owner;\n"+
                        ''.join(f"var delta{i}: i64[32] = [0;32];\n" for i in range(len(fields)))+
                        observer.read_text().replace('import sqlite.sql_owner;',''))
    start='    let db = dd_db_open(path[..]);'
    end='    st.shard_dbs[idx] = db;'
    change(observer,start,''.join(f'    let initial{i} = {f};\n' for i,f in enumerate(fields))+start)
    change(observer,end,''.join(f'    delta{i}[idx] = {f}-initial{i};\n' for i,f in enumerate(fields))+end)
    done='        write_stdout(saved[..]);'
    change(trace,done,'        for shard in 32 {\n'+
           ''.join(f'            print(delta{i}[shard]);\n' for i in range(len(fields)))+'        }\n'+done)


def timers(app):
    instrument(app)
    w = app/"sqlite/window.goose"
    wrap(w,"window_max","w: Window&, root_page: i64, column: i64","w,root_page,column","i64","max_ns")
    if "fn verify_catalog<S>" in w.read_text():
        wrap(w,"verify_catalog","w: Window&, target: sqlite::Target, proof: CatalogProof&, reader: S&","w,target,proof,reader","bool","catalog_ns")
    else:
        wrap(w,"checked_catalog","w: Window&, target: sqlite::Target, proof: CatalogProof&","w,target,proof","bool","catalog_ns")
    change(w,"var scan_ns: i64 = 0;","var scan_ns: i64 = 0;\nvar scans: i64 = 0;")
    change(w,"scan_ns += clock_ns()-t;","scan_ns += clock_ns()-t;\n    scans += 1;")
    owner = app/"sqlite/sql_owner.goose"
    wrap(owner,"open","request: const u8[:]","request","i64","open_ns")
    change(owner,"var open_ns: i64 = 0;","var open_ns: i64 = 0;\nvar slot_ns: i64 = 0;")
    change(owner,"        if i == pool.len {","        let tick = clock_ns();\n        if i == pool.len {")
    change(owner,'        if linux::directory(".", pool[i].dir)', '''        slot_ns += clock_ns()-tick;
        if linux::directory(".", pool[i].dir)''')
    if os.getenv("DD_LIST_PHASES") in ("open","words","lookup"):
        wrap(owner,"attach","r: pager_linux::WalReader&, dir: const linux::Directory&, path: const u8[:], writable: bool, target: sqlite::Target","r,dir,path,writable,target","bool","attach_ns")
        wrap(app/"sqlite/live_bootstrap.goose","prepare_catalog","dir: linux::Directory&, path: const u8[:], target: sqlite::Target","dir,path,target","bool","prepare_ns")
        change(w,'var max_ns: i64 = 0;', 'var max_ns: i64 = 0;\nvar transfer_ns: i64 = 0;')
        first='        let data = if cached { branch[..] } else if slot == 0'
        change(w,first,'        let before_transfer = clock_ns();\n'+first)
        last='        if data.len != 4096 || (data[0] != 13 && data[0] != 5) { return -1; }'
        change(w,last,'        transfer_ns += clock_ns()-before_transfer;\n'+last)
    trace=app/"sql_trace.goose"
    change(trace,'''        if list { for i in STATE_SHARDS { assert(ensure_state_shard(g_storage,i)>0); } }
        let db = ensure_state_shard(g_storage,state_shard_index("w","M","73"));
        assert(db > 0);''','''        assert(argv[3] == "list");
        let db = -1;''')
    change(trace,"            queries = 0;",'''            ddsql::slot_ns = 0;
            ddsql::open_ns = 0;
            pager_linux::max_ns = 0;
            pager_linux::catalog_ns = 0;
            pager_linux::scans = 0;
            queries = 0;''')
    change(trace,'''            if i > 0 {
                print(queries);''','''            if i >= 0 {
                print(ddsql::open_ns);
                print(ddsql::slot_ns);
                print(pager_linux::max_ns);
                print(pager_linux::catalog_ns);
                print(pager_linux::scans);
                print(queries);''')


    if os.getenv("DD_LIST_PHASES") in ("open","words","lookup"):
        trace.write_text("import sqlite.live_bootstrap;\n"+trace.read_text())
        change(trace,"            ddsql::slot_ns = 0;", """            ddsql::attach_ns = 0;
            pager_linux::prepare_ns = 0;
            pager_linux::transfer_ns = 0;
            ddsql::slot_ns = 0;""")
        change(trace,"                print(ddsql::open_ns);","""                print(ddsql::attach_ns);
                print(pager_linux::prepare_ns);
                print(pager_linux::transfer_ns);
                print(ddsql::open_ns);""")
    if os.getenv("DD_LIST_PHASES") in ("bootstrap","identity"):
        shard_timers(app,owner,trace,w)


def sample(exe,folder,trial,unit,extra=0):
    import read_cost as io
    cmd=[exe,"--allow-files",".","--","disposable-storage","phases","list"]
    p=subprocess.run(cmd,cwd=folder,env={},capture_output=True,check=True,timeout=40)
    identity=os.getenv("DD_LIST_PHASES")=="identity"
    detail=identity or os.getenv("DD_LIST_PHASES")=="bootstrap"
    width=16 if identity else 9
    step=15 if os.getenv("DD_LIST_PHASES") in ("open","words","lookup") else 12
    if os.getenv("DD_LIST_PHASES")=="lookup":
        step=24
    step+=extra
    *values,body=p.stdout.split(b'\n',32*(12+width if detail else step))
    if detail:
        counts=values[32*12:]
        values=values[:32*12]
        for k in range(32):
            fields=list(map(int,counts[width*k:width*(k+1)]))
            want=2 if unit else 12
            assert fields[:3]==[want,want,3] and min(fields[3:5])>0 and min(fields[5:])>=0,(k,fields)
            if identity:
                assert fields[10:15:2]==[40,60 if exe.stem.startswith("c2ad3d4") else 110,30],fields
                assert fields[-1]>=sum(fields[9:15:2])>0
            print("SHARD",exe.stem,trial,k,*fields)
    assert len(values)==32*step
    assert json.loads(body)==[dict(key=f"k{i:06d}",val_b64=base64.b64encode(io.value(i%1000)).decode(),
                                   enc="text") for i in range(90001,90020) if i%101!=99][:10]
    for j in range(32):
        opened,slots,maxima,catalog,scans,queries,total,query,decode,window,prefix,rows=map(int,values[(j+1)*step-12:(j+1)*step])
        assert opened>=slots>=0 and rows>=maxima>=0 and total>=window+opened
        assert window>=rows+prefix+catalog and min(rows,catalog,prefix)>0
        assert scans==((106 if unit else 426) if j==0 else 42) and queries==(170 if j==0 else 42),(j,scans,queries)
        if step>=15:
            *diagnostics,attach,prepare,transfer=map(int,values[j*step:(j+1)*step-12])
            assert opened>=slots+attach+prepare and maxima>=transfer
            assert (j>0)==(attach==prepare==transfer==0)
            yield (j,total,slots,attach,prepare,opened-slots-attach-prepare,prefix,catalog,transfer,maxima-transfer,rows-maxima,window-prefix-rows-catalog,total-window-opened,*diagnostics)
            continue
        yield (j,total,slots,opened-slots,prefix,catalog,maxima,rows-maxima,window-prefix-rows-catalog,total-window-opened)


def measure(stock,executables):
    assert sqlite3.sqlite_version=="3.46.1" and sha256(stock.read_bytes()).hexdigest()==io.STOCK
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        files=io.prepare(root,stock,"list",100000)
        if os.getenv("DD_LIST_PHASES") in ("open","words","lookup"):
            print("provider trial index total slots attach prepare open_other prefix schema transfer revision_walk rows guards rest",flush=True)
        else:
            print("provider trial index total slots open_io prefix schema maxima rows guards rest",flush=True)
        for trial in range(4):
            for exe in executables[::1 if trial%2==0 else -1]:
                with TemporaryDirectory() as folder,ExitStack() as stack:
                    data=Path(folder)/"data"
                    shutil.copytree(root/"data",data)
                    for file in files:
                        stack.enter_context(io.pinned(data/"state"/file,33))
                    unit=os.getenv("DD_LIST_PHASES")=="identity" or (os.getenv("DD_LIST_PHASES")=="bootstrap" and exe==executables[1])
                    for values in sample(exe,data,trial,unit):
                        print(exe.stem,trial,*values,flush=True)


if __name__=="__main__":
    if not __debug__ or len(sys.argv)<4:
        raise SystemExit("Require assertions and a build or measure command")
    if sys.argv[1]=="build":
        import dd_link
        dd_link.build(Path(sys.argv[2]),"-O2",Path(sys.argv[3]),timers)
    elif sys.argv[1]=="measure" and len(sys.argv)==5:
        import read_cost as io
        measure(Path(sys.argv[2]),list(map(Path,sys.argv[3:])))
    else:
        raise SystemExit("Expected build SOURCE ELF or measure STOCK BEFORE AFTER")
