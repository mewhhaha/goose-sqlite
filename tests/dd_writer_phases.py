"""Time a disposable direct-AOT DD worker, with stock result checks at every step."""
from hashlib import sha256
import json
from math import ceil
from pathlib import Path
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/"scripts"))
import dd_link

REV = "ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae"
ARCHIVE = "abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67"


def one(src,before,after):
    if src.count(before)!=1:
        raise ValueError("probe site changed: "+before)
    return src.replace(before,after)


def instrument(app):
    # Add counters only to the temporary guest copy. No clock in the library.
    p = app/"sqlite/window.goose"
    s = one(p.read_text(),"import std;","""import std;
import os;
var prefix_ns: i64 = 0;
var checksum_ns: i64 = 0;
var scan_ns: i64 = 0;
var sync_ns: i64 = 0;
var scans: i64 = 0;
var growth: i64 = 0;""")
    # Mapped reads enter scan_pages directly. Enclose every timed frame
    # checksum, including those from the guarded statement during open.
    sig = ("fn scan_pages<S>(w: Window&, mx: i64, expected: const u8[:], "
           "region: const linux::Region&, mapped: i64, reader: S&) -> bool {")
    args="w,mx,expected,region,mapped,reader"
    if "reader: S&, full_index: bool" in s:
        sig=sig.replace("reader: S&","reader: S&, full_index: bool")
        args += ",full_index"
    s = one(s,sig,sig+"""
    let t = clock_ns();
    let ok = timed_window("""+args+""");
    prefix_ns += clock_ns()-t;
    scans += 1;
    if ok { growth = w.pages-w.size/4096; }
    return ok;
}

"""+sig.replace("scan_pages","timed_window"))
    marker = "                sqlite::accumulate(sum,frame[..8]);"
    s = one(s,marker,"                let tick = clock_ns();\n"+marker)
    marker = "                if !sqlite::matches_sum(sum,frame,16) { return false; }"
    s = one(s,marker,marker+"\n                checksum_ns += clock_ns()-tick;")
    p.write_text(s)
    p = app/"sqlite/sql_write.goose"
    marker = "    for table in [3,5,7] {"
    s = one(p.read_text(),marker,"    let scan_start = clock_ns();\n"+marker)
    marker = "    var floor: u8[>..] = [3,0,sqlite::positive_type(pending.floor)];"
    s = one(s,marker,"    pager_linux::scan_ns += clock_ns()-scan_start;\n"+marker)
    p.write_text(one(s,"import std;","import std;\nimport os;"))
    p = app/"sqlite/live_write.goose"
    s = p.read_text()
    for name in ("r.log","dir"):
        call = "linux::sync("+name+")"
        s = s.replace(call,"timed_sync("+name+")")
    p.write_text(s+"""
fn timed_sync<T>(file: const T&) -> i64 {
    let t = clock_ns();
    let rc = linux::sync(file);
    sync_ns += clock_ns()-t;
    return rc;
}
""")
    p = app/"sql_trace.goose"
    s = p.read_text()
    if "import sqlite.window;" not in s:
        s = one(s,"import sqlite.sql_owner;","import sqlite.sql_owner;\nimport sqlite.window;")
    marker = "fn write_batch(path: const u8[:], mode: const u8[:]) {"
    s = one(s,marker,marker+"""
    let opening = clock_ns();""")
    marker = '    if mode == "inbox" { inbox_trace(db,path); return; }'
    s = one(s,marker,"""    let opened = clock_ns()-opening;
    let open_wal = pager_linux::prefix_ns;
    let open_sum = pager_linux::checksum_ns;
    let open_passes = pager_linux::scans;
"""+marker)
    marker = "        ok = run_job(BatchJob { db: db, write: true, batch: batch[..] },rows);"
    s = one(s,marker,"        let job_start = clock_ns();\n"+marker+"""
        let job_ns = clock_ns()-job_start;
        var info: u8[>..] = [];
        format(info,opened," ",open_wal," ",open_sum," ",open_passes," ",job_ns," ",
            pager_linux::prefix_ns-open_wal," ",pager_linux::checksum_ns-open_sum," ",
            pager_linux::scans-open_passes," ",pager_linux::scan_ns," ",pager_linux::sync_ns," ",pager_linux::growth);
        write_stderr(info[..]);""")
    p.write_text(s)


def main():
    from dd_writer_perf import compare, make_base
    assert __debug__ and sqlite3.sqlite_version=="3.46.1"
    archive = ROOT/"toolchain"/ARCHIVE
    assert sha256(archive.read_bytes()).hexdigest()==ARCHIVE
    samples = int(sys.argv[1]) if len(sys.argv)==2 else 31
    assert 1<=samples<=34
    with TemporaryDirectory() as folder:
        root = Path(folder)
        subprocess.run(["tar","-xzf",archive,"--strip-components=1","-C",root,"dd-"+REV+"/src"],check=True)
        exe = root/"phases"
        dd_link.build(root/"src","-O2",exe,instrument)
        print("instrumented",sha256(exe.read_bytes()).hexdigest(),flush=True)
        base,keys = make_base(root)
        for retained in (False,True):
            groups = {"update":[],"insert":[]}
            def record(op,buf):
                values = list(map(int,buf.split()))
                assert len(values)==11
                a,b,c,d,e,f,g,h,i,j,k = values
                assert a>=b>=c>=0 and e>=f+i+j and f>=g>=0 and i>0 and j>0
                groups[op].append(dict(open=a,open_prefix=b,open_checksum=c,open_passes=d,
                                    job=e,job_prefix=f,job_checksum=g,job_passes=h,
                                    revisions=i,fsync=j,other_job=e-f-i-j,wal_growth_pages=k))
            compare(base,keys,[exe,ROOT/"out/dd-sql"],retained,samples,record)
            for op,rows in groups.items():
                assert len(rows)==samples
                summary={k:sorted(r[k] for r in rows)[ceil(samples/2)-1] for k in rows[0]}
                print("PHASE",json.dumps(dict(retained=retained,op=op,median_ns=summary,rows=rows)),flush=True)


if __name__=="__main__":
    main()
