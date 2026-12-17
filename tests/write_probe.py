"""Build the pinned DD KV worker with an adjacent-key command, optionally timed."""
from hashlib import sha256
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from dd_writer_phases import ARCHIVE, REV, ROOT, dd_link, instrument, one

KEYS = tuple(f"k{i:06d}" for i in range(5192,5200))
FIELDS = "clear lookup scan prefix checksum scans sync syncs".split()


def nearby(app):
    path = app/"sql_trace.goose"
    marker = '        else if op == "one" || op == "refuse-one" {'
    puts = "".join(f'            add_kv(batch,"{key}","single",false,{7-i});\n'
                   for i,key in enumerate(KEYS))
    path.write_text(one(path.read_text(),marker,"""        else if op == "nearby" {
            var batch: u8[>..] = [];
            var rows: u8[>..] = [];
            kv_batch_begin(batch,1,8);
"""+puts+"""            kv_batch_end(batch);
            if !run_job(BatchJob { db: db, write: true, batch: batch[..] },rows) { abort("nearby"); }
            rc = read_floor(db);
        }
"""+marker))


def timed(app):
    instrument(app)
    nearby(app)
    path = app/"sqlite/live_write.goose"
    s = one(path.read_text(),"    sync_ns +=", "    syncs += 1;\n    sync_ns +=")
    s += "\nvar syncs: i64 = 0;\n"
    for name,args,field in (("clear_words","start: i64, stop: i64","clear"),
                            ("lookup_matches","buf: const u8[:]","lookup")):
        sig = f"fn {name}(r: const WalReader&, {args}) -> bool {{"
        actual = "start,stop" if field=="clear" else "buf"
        s = one(s,sig,f"""var {field}_ns: i64 = 0;
{sig}
    let t = clock_ns();
    let result = probe_{name}(r,{actual});
    {field}_ns += clock_ns()-t;
    return result;
}}

"""+sig.replace(name,"probe_"+name))
    path.write_text(s)
    path = app/"sql_trace.goose"
    fields = ["pager_linux::"+k+("" if k.endswith("s") else "_ns") for k in FIELDS]
    start = '        else if op == "nearby" {'
    s = path.read_text()
    for marker in (start,'        else if op == "one" || op == "refuse-one" {'):
        pos = s.index(marker)
        end = s.index("            rc = read_floor(db);",pos)+len("            rc = read_floor(db);")
        s = (s[:pos]+marker+"\n            "+"\n            ".join(f+" = 0;" for f in fields)
             +s[pos+len(marker):end]+'\n            var timings: u8[>..] = [];\n'
             +'            format(timings,'+'," ",'.join(fields)+',"\\n");\n'
             +'            write_stderr(timings[..]);'+s[end:])
    path.write_text(s)


def build(profile,target):
    archive = ROOT/"toolchain"/ARCHIVE
    assert sha256(archive.read_bytes()).hexdigest()==ARCHIVE
    opt = {"fast":"-O0","release":"-O2"}[profile]
    with TemporaryDirectory() as folder:
        subprocess.run(["tar","-xzf",archive,"--strip-components=1","-C",folder,"dd-"+REV+"/src"],check=True)
        for fn in (None,nearby,timed):
            name = fn.__name__ if fn else "plain"
            elf = target/(profile+"-"+name)
            dd_link.build(Path(folder)/"src",opt,elf,fn)
            print(profile,name,sha256(elf.read_bytes()).hexdigest(),flush=True)


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    build(sys.argv[1],Path(sys.argv[2]).resolve())
