"""Measure cold and warm storage-only DD list calls in disposable AOT builds."""
import base64
from contextlib import ExitStack
from hashlib import sha256
import json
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


def timers(app):
    instrument(app)
    w = app/"sqlite/window.goose"
    wrap(w,"window_max","w: Window&, root_page: i64, column: i64","w,root_page,column","i64","max_ns")
    wrap(w,"checked_catalog","w: Window&, target: sqlite::Target, proof: CatalogProof&","w,target,proof","bool","catalog_ns")
    change(w,"var scan_ns: i64 = 0;","var scan_ns: i64 = 0;\nvar scans: i64 = 0;")
    change(w,"scan_ns += clock_ns()-t;","scan_ns += clock_ns()-t;\n    scans += 1;")
    owner = app/"sqlite/sql_owner.goose"
    wrap(owner,"open","request: const u8[:]","request","i64","open_ns")
    change(owner,"var open_ns: i64 = 0;","var open_ns: i64 = 0;\nvar slot_ns: i64 = 0;")
    change(owner,"        if i == pool.len {","        let tick = clock_ns();\n        if i == pool.len {")
    change(owner,'        if linux::directory(".", pool[i].dir)', '''        slot_ns += clock_ns()-tick;
        if linux::directory(".", pool[i].dir)''')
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


def sample(exe,folder):
    cmd=[exe,"--allow-files",".","--","disposable-storage","phases","list"]
    p=subprocess.run(cmd,cwd=folder,env={},capture_output=True,check=True,timeout=40)
    *values,body=p.stdout.split(b'\n',32*12)
    assert len(values)==32*12
    assert json.loads(body)==[dict(key=f"k{i:06d}",val_b64=base64.b64encode(io.value(i%1000)).decode(),
                                   enc="text") for i in range(90001,90020) if i%101!=99][:10]
    for j in range(32):
        opened,slots,maxima,catalog,scans,queries,total,query,decode,window,prefix,rows=map(int,values[j*12:j*12+12])
        assert opened>=slots>=0 and rows>=maxima>=0 and total>=window+opened
        assert window>=rows+prefix+catalog and min(rows,catalog,prefix)>0
        assert scans==(426 if j==0 else 42) and queries==(170 if j==0 else 42),(j,scans,queries)
        yield (j,total,slots,opened-slots,prefix,catalog,maxima,rows-maxima,window-prefix-rows-catalog,total-window-opened)


def measure(stock,executables):
    assert sqlite3.sqlite_version=="3.46.1" and sha256(stock.read_bytes()).hexdigest()==io.STOCK
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        files=io.prepare(root,stock,"list",100000)
        print("provider trial index total slots open_io prefix schema maxima rows guards rest",flush=True)
        for trial in range(4):
            for exe in executables[::1 if trial%2==0 else -1]:
                with TemporaryDirectory() as folder,ExitStack() as stack:
                    data=Path(folder)/"data"
                    shutil.copytree(root/"data",data)
                    for file in files:
                        stack.enter_context(io.pinned(data/"state"/file,33))
                    for values in sample(exe,data):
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
