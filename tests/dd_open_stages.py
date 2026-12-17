"""Profile a real stock last-close, with clocks only in staged sources."""
from contextlib import ExitStack
from hashlib import sha256
from pathlib import Path
import re
import shutil
import sqlite3
import sys
from tempfile import TemporaryDirectory

from dd_list_phases import change, sample, timers

BASE="49ee0bf243a5e6a03477c6629fd8f677055c97a0"
INITIAL="ea83a6cbcd981dae13b9a8e9b7b7807718e00fb5"
REVISIONS=(INITIAL,"b1a7b822d60dc2595454b65e293a7acd774091c8")
OPS="open create stat lock pread pwrite sync close mapping".split()
STEPS="scratch schema memory publish reference".split()
EXTRA=[f"{stage}_{name}_{unit}" for stage in ("prep","attach") for name in OPS+STEPS for unit in ("ns","calls")]
HEADER="build trial index total slots attach prepare other prefix catalog revision_fetch walk rows guards rest "+" ".join(EXTRA)


def instrument(app):
    timers(app)
    owner=app/"sqlite/sql_owner.goose"
    boot=app/"sqlite/live_bootstrap.goose"
    rec=app/"sqlite/live_recover.goose"
    w=app/"sqlite/window.goose"
    trace=app/"sql_trace.goose"
    fd=app/"linux/fd.goose"
    n=len(EXTRA)//2
    fd.write_text(fd.read_text()+f"""
var stage_base: i64 = -1;
var stage_ns: i64[{n}] = [0;{n}];
var stage_count: i64[{n}] = [0;{n}];
fn elapsed_open(k: i64, dt: i64) {{
    if stage_base >= 0 {{
        stage_ns[stage_base+k] += dt;
        stage_count[stage_base+k] += 1;
    }}
}}
""")
    for src in (fd,app/"linux/file.goose",app/"linux/lock.goose",app/"linux/shared.goose",boot,owner,w,rec):
        s=src.read_text()
        for imp in ("os","linux.fd"):
            if f"import {imp};" not in s and not (imp=="linux.fd" and src==fd):
                s=f"import {imp};\n"+s
        src.write_text(s)
    for module,name,key in (("file","open_at","if (flags&64)!=0 { 1 } else { 0 }"),
                             ("file","read_at_op","if op==3 { 2 } else { 4 }"),
                             ("lock","ofd","3"),("file","write_at_op","5"),
                             ("fd","control","if op==3 { 6 } else { 7 }"),
                             ("shared","shared_op","8")):
        path=app/f"linux/{module}.goose"
        s=path.read_text()
        params,=re.findall(rf"extern fn {name}\((.*?)\) -> i64",s)
        args=",".join(x.split(":")[0].strip() for x in params.split(","))
        path.write_text(s.replace(f"extern fn {name}(",f"extern fn raw_{name}(")+f"""
fn {name}({params}) -> i64 {{
    if stage_base < 0 {{ return raw_{name}({args}); }}
    let begin = clock_ns();
    let rc = raw_{name}({args});
    elapsed_open({key},clock_ns()-begin);
    return rc;
}}
""")
    def span(src,first,last,idx):
        change(src,first,f"let started{idx} = clock_ns();\n    "+first)
        change(src,last,last+f"\n    linux::elapsed_open({idx},clock_ns()-started{idx});")
    for src,name,base in [(owner,"attach",n//2),(boot,"prepare_catalog",0)]:
        line,=[x for x in src.read_text().splitlines() if f"let rc = inner_{name}(" in x]
        change(src,line,f"    linux::stage_base = {base};\n{line}\n    linux::stage_base = -1;")
    # Exclude all open work from per-statement WAL and catalog counters.
    for marker in ("scan_ns += clock_ns()-t;","scans += 1;","catalog_ns += clock_ns()-t;"):
        change(w,marker,"if linux::stage_base < 0 { "+marker+" }")
    span(w,"zero_buffer(w.region,","zero_buffer(w.data,WINDOW_SLOTS*4096);",9)
    change(w,"    return checked_catalog(w,target,proof);","""    let start = clock_ns();
    let valid = checked_catalog(w,target,proof);
    linux::elapsed_open(10,clock_ns()-start);
    return valid;""")
    change(w,"fn admit_memory(w: Window&) -> bool {","""fn admit_memory(w: Window&) -> bool {
    let start = clock_ns();
    let ok = audit_open(w);
    linux::elapsed_open(11,clock_ns()-start);
    return ok;
}
fn audit_open(w: Window&) -> bool {""")
    if "sqlite::create_shard(ref)" in w.read_text():
        span(w,"let why = if kind == sqlite::Target.Cache","let schema,issue = sqlite::open(ref[..]);",13)
    span(rec,"if !map_index(r,region.len,true,observer)","r.may_backfill = writable;",12)
    trace.write_text("import linux.fd;\n"+trace.read_text())
    change(trace,"            queries = 0;",f"""            for j in {n} {{ linux::stage_ns[j] = 0; linux::stage_count[j] = 0; }}
            queries = 0;""")
    change(trace,"                print(ddsql::attach_ns);",f"""                for j in {n} {{ print(linux::stage_ns[j]); print(linux::stage_count[j]); }}
                print(ddsql::attach_ns);""")


def measure(stock,exes):
    import read_cost as io
    from dd_matched import checkpointed
    assert sha256(stock.read_bytes()).hexdigest()==io.STOCK and sqlite3.sqlite_version=="3.46.1"
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        files=io.prepare(root,stock,"list",100000)
        print(HEADER)
        for trial in range(20):
            for exe in exes[::1 if trial%2==0 else -1]:
                with TemporaryDirectory() as folder, ExitStack() as stack:
                    data=Path(folder)/"data"
                    shutil.copytree(root/"data",data)
                    for name in files:
                        db=data/"state"/name
                        stack.enter_context(checkpointed(db,0))
                        assert all(not Path(str(db)+ext).exists() for ext in ("-wal","-shm"))
                    cold,*warm=sample(exe,data,trial,False,len(EXTRA))
                    assert len(warm)==31 and all(not any(x[-len(EXTRA):]) for x in warm)
                    print(exe.stem,trial,*cold,flush=True)


def report(path):
    from statistics import median
    header,*rows=path.read_text().splitlines()
    assert header==HEADER and len(rows)==40
    parts=header.split()
    components=parts[parts.index("slots"):parts.index(EXTRA[0])]
    groups={rev:[] for rev in (BASE,rows[1].split()[0])}
    assert len(groups)==2 and list(groups)[1] in REVISIONS
    for ordinal,row in enumerate(rows):
        b,*fields=row.split()
        r=dict(zip(parts[1:],map(int,fields),strict=True))
        t=ordinal//2
        assert (b,r["trial"],r["index"])==(list(groups)[(ordinal%2)^(t%2)],t,0)
        assert min(r.values())>=0 and r["total"]==sum(r[k] for k in components)
        for stage,counts in (("prep",[9,1,9,2,3,0,3,5,0]),("attach",[6,1,14,12,3,8,0,1,97])):
            calls=counts+[1,1,1,int(stage=="attach"),int(b in (BASE,INITIAL))]
            for name,count in zip(OPS+STEPS,calls,strict=True):
                key=f"{stage}_{name}_"
                assert r[key+"calls"]==32*count and (r[key+"ns"]>0)==(count>0),(b,t,key,r[key+"calls"])
            assert r["prepare" if stage=="prep" else stage]>=sum(r[f"{stage}_{name}_ns"] for name in OPS)
            assert r[f"{stage}_reference_ns"]<=r[f"{stage}_schema_ns"]
        r["startup"]=r["prepare"]+r["attach"]
        for name in OPS+STEPS:
            r[name+"_both"]=r["prep_"+name+"_ns"]+r["attach_"+name+"_ns"]
        r["non_sync"]=r["startup"]-r["sync_both"]
        r["schema_all"]=r["schema_both"]+r["catalog"]
        groups[b].append(r)
    metrics=["total","startup","prepare","attach","slots","sync_both","create_both","open_both","stat_both",
             "lock_both","pread_both","pwrite_both","close_both","mapping_both","scratch_both","schema_both",
             "reference_both","memory_both","publish_both","catalog","revision_fetch","walk","non_sync","schema_all"]
    print("build set count"," ".join(metrics))
    for b,runs in groups.items():
        ordered=sorted(runs,key=lambda r:r["startup"])
        for tag,group in [("lower",ordered[:10]),("all",ordered),("slow",ordered[-4:])]:
            # Medians per 32-shard request, then normalized per shard in us.
            for scale,unit in [(1e6,"ms"),(32000,"us/shard")]:
                print(b[:7],tag+"-"+unit,len(group),
                      *(f"{median(r[k] for r in group)/scale:.3f}" for k in metrics))


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("Require assertions")
    if len(sys.argv)==2:
        report(Path(sys.argv[1]))
    elif sys.argv[1]=="build":
        import dd_link
        dd_link.build(Path(sys.argv[2]),"-O2",Path(sys.argv[3]),instrument)
    elif sys.argv[1]=="measure":
        measure(Path(sys.argv[2]),list(map(Path,sys.argv[3:])))
    else:
        raise SystemExit("Supply saved rows, build or measure")
