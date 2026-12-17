"""Instrument only disposable Goose pager copies. No clocks in the HTTP servers."""
from contextlib import ExitStack
from hashlib import sha256
from pathlib import Path
import shutil
import sqlite3
import sys
from tempfile import TemporaryDirectory
from statistics import median
from math import ceil

from dd_list_phases import change, sample, timers


HEADER="version frames trial sample total slots attach prepare other_open prefix catalog revision_fetch walk rows guards rest directory pairs checksum frame_io allocation finish page_io tick frames_seen"
MAPPED="a3d5210cbdfe34379e6bf662a6e49d72831fa40e"
VERSIONS=("49ee0bf243a5e6a03477c6629fd8f677055c97a0","ac15047c98fdc3693814cd568d420e1efd9f605b")


def instrument(app):
    timers(app)
    w=app/"sqlite/window.goose"
    trace=app/"sql_trace.goose"
    # An empty WAL may require a full recovery scan during open. Count
    # its cost in open only. Use the same boundaries as page_ns.
    owner=app/"sqlite/sql_owner.goose"
    change(owner,"    let rc = inner_read_window(c);","""    pager_linux::timing_read = true;
    let rc = inner_read_window(c);
    pager_linux::timing_read = false;""")
    change(w,"    scan_ns += clock_ns()-t;\n    scans += 1;","    if timing_read { scan_ns += clock_ns()-t; scans += 1; }")
    change(w,"    catalog_ns += clock_ns()-t;", "    if timing_read { catalog_ns += clock_ns()-t; }")
    change(w,"var scans: i64 = 0;", "var timing_read: bool = false;\nvar scans: i64 = 0;")
    fields=("directory","pairs","checksum","frames_read","allocation","sort_map","pages_read","ticks","frames_seen")
    change(w,"var scans: i64 = 0;", "var scans: i64 = 0;\n"+''.join(f"var {x}_ns: i64 = 0;\n" for x in fields))
    change(trace,"            queries = 0;",''.join(f"            pager_linux::{x}_ns = 0;\n" for x in fields)+"            queries = 0;")
    change(trace,"                print(ddsql::attach_ns);",''.join(f"                print(pager_linux::{x}_ns);\n" for x in fields)+"                print(ddsql::attach_ns);")
    def span(first,last,name):
        change(w,first,f"let t_{name} = clock_ns();\n    "+first)
        change(w,last,last+f"\n    {name}_ns += clock_ns()-t_{name};")
    # Keep page faults on map access attributed to the actual touch.
    span("let ok = if frame == 0 { read_exact(w.db,","else { read_exact(w.wal,56+(frame-1)*sqlite::FRAME_SIZE,data) };","pages_read")
    span("var filled = 0;","if filled < bytes && !read_exact(w.wal,start+filled,chunk[filled..bytes]) { return false; }","frames_read")
    change(w,"zero_buffer(w.region,", "let t_dir = clock_ns();\n    zero_buffer(w.region,")
    change(w,"zero_buffer(w.data,WINDOW_SLOTS*4096);","directory_ns += clock_ns()-t_dir;\n    zero_buffer(w.data,WINDOW_SLOTS*4096);")
    span("w.latest.resize(mx,0);","w.latest.resize(mx,0);","allocation")
    finish="if full_index || !ordered { finish_map(w); }" if "full_index: bool" in w.read_text() else "finish_map(w);"
    span("        if end.commit != mx { return false; }",finish,"sort_map")
    change(w,"                sqlite::accumulate(sum,frame[..8]);","""                let begin_sum = clock_ns();
                sqlite::accumulate(sum,frame[..8]);""")
    change(w,"                end.frames += 1;","""                let after_sum = clock_ns();
                end.frames += 1;""")
    change(w,"                highest = max(highest,n);","""                let after_map = clock_ns();
                let after_tick = clock_ns();
                ticks_ns += after_tick-after_map;
                frames_seen_ns += 1;
                checksum_ns += after_sum-begin_sum;
                pairs_ns += after_map-after_sum;
                highest = max(highest,n);""")
    for x in fields:
        marker=x+"_ns += "
        src=w.read_text()
        assert src.count(marker)==1
        line=src.split(marker,1)[1].split(";",1)[0]
        change(w,marker+line+";","if timing_read { "+marker+line+"; }")


def report(header,rows):
    assert header==HEADER
    rows=list(rows)
    candidate=rows[32].split()[0]
    assert candidate in (VERSIONS[1],MAPPED)
    versions=(VERSIONS[0],candidate)
    rows=iter(rows)
    for frames in (33,1,0):
        samples={(v,first):[] for v in versions for first in (True,False)}
        for t in range(6):
            for v in versions[::1 if t%2==0 else -1]:
                for j in range(32):
                    rev,n,trial,i,*values=next(rows).split()
                    assert (rev,int(n),int(trial),int(i))==(v,frames,t,j)
                    a=list(map(int,values))
                    assert len(a)==21 and min(a)>=0 and a[0]==sum(a[1:12])
                    assert a[20]==frames*(426 if j==0 else 42)
                    assert a[5]>=sum(a[12:18])+a[19]
                    assert min(a[5],a[6],a[12],a[18])>0
                    assert (j>0)==(sum(a[1:5])+a[7]+a[8]==0)
                    assert all((n==0)==(frames==0) for n in a[13:18]+[a[19]])
                    # Directory setup, pair insertions, vector allocation
                    # and final sort or resize. Page I/O is nested in
                    # query phases, not an additive component of total.
                    lookup=a[12]+a[13]+a[16]+a[17]
                    samples[v,j==0].append((a[0],sum(a[1:5]),a[5],lookup,a[14],a[15],
                                             a[18],a[19],a[7]+a[8],a[10],a[11]))
        print("frames version sample | total open prefix lookup checksum frame_io page_io tick MAX guards rest (ms)")
        for (v,first),values in samples.items():
            ordered=sorted(values)
            tail=ordered[ceil(.95*len(values))-1:]
            for label,group in (("all",values),("tail",tail)):
                print(frames,v[:7],"first" if first else "warm",label,len(group),
                      *(f"{median(col)/1e6:.4f}" for col in zip(*group)))
    assert next(rows,None) is None


def measure(stock,executables):
    import read_cost as io
    from dd_matched import checkpointed
    assert sha256(stock.read_bytes()).hexdigest()==io.STOCK and sqlite3.sqlite_version=="3.46.1"
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        files=io.prepare(root,stock,"list",100000)
        print(HEADER)
        for frames in (33,1,0):
            for trial in range(6):
                for exe in executables[::1 if trial%2==0 else -1]:
                    with TemporaryDirectory() as folder,ExitStack() as stack:
                        data=Path(folder)/"data"
                        shutil.copytree(root/"data",data)
                        for file in files:
                            stack.enter_context((io.pinned if frames else checkpointed)(data/"state"/file,frames))
                        for values in sample(exe,data,trial,False):
                            assert values[-1]==frames*(426 if values[0]==0 else 42)
                            print(exe.stem,frames,trial,*values,flush=True)


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("Require assertions")
    if sys.argv[1]=="build":
        import dd_link
        dd_link.build(Path(sys.argv[2]),"-O2",Path(sys.argv[3]),instrument)
    elif sys.argv[1]=="measure":
        measure(Path(sys.argv[2]),list(map(Path,sys.argv[3:])))
    else:
        raise SystemExit("Expected build SOURCE ELF or measure STOCK BEFORE AFTER")
