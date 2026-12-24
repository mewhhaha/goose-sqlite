"""Opt-in same-memory static binding for the pinned DD memory64 guest."""
from io import BytesIO
from pathlib import Path
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/"vendor/dd-abi"))
from sql_abi import CATALOG, imports, unsigned, vector

BOUND = set("""sql_open dd_db_close dd_db_checkpoint sql_prepare sql_parameters sql_columns sql_next
               sql_type sql_number sql_size sql_copy sql_changes sql_finish
               sql_bind_number sql_bind_bytes sql_observer sql_pending_write sql_version
               sql_memory_pending sql_memory_pinned sql_memory_try_pin sql_memory_unpin""".split())


def uleb(n):
    return bytes([n]) if n < 128 else bytes([128 | (n & 127)]) + uleb(n >> 7)


def blob(value):
    return uleb(len(value)) + value


def sections_of(module):
    if module.read(8) != b"\0asm\1\0\0\0":
        raise ValueError("missing direct Wasm")
    sections = []
    while tag := module.read(1):
        sections.append((tag, vector(module)))
    return sections


def check(source, expected):
    with source.open("rb") as module:
        actual = imports(module)
        if actual != expected:
            raise ValueError(f"DD memory64 SQL signature drift {actual}")
        module.seek(0)
        sections = sections_of(module)

    def section(tag):
        body, = [value for key, value in sections if key == bytes([tag])]
        return BytesIO(body)

    mem = section(5)
    if unsigned(mem) != 1 or not unsigned(mem) & 4:
        raise ValueError("expected one memory64")
    types = []
    stream = section(1)
    for _ in range(unsigned(stream)):
        if stream.read(1) != b"\x60":
            raise ValueError("unexpected type")
        types.append((vector(stream), vector(stream)))
    funcs = section(3)
    signatures = [types[unsigned(funcs)] for _ in range(unsigned(funcs))]
    stream = section(7)
    exports = {}
    for _ in range(unsigned(stream)):
        name, kind, idx = vector(stream).decode(), stream.read(1), unsigned(stream)
        if kind == b"\0":
            exports[name] = idx

    stream = section(2)
    count = unsigned(stream)
    for name in BOUND:
        index = exports["owned_"+name]
        if index < count or signatures[index-count] != CATALOG_TYPES[name]:
            raise ValueError(f"provider type mismatch {name}")
    return section,sections,types


CATALOG_TYPES = {}
for row in CATALOG.read_text().splitlines()[1:]:
    name, args, result, _ = row.split("\t")
    CATALOG_TYPES[name] = (b"\x7e"*len(args.split(",")), b"\x7e" if result == "i64" else b"")


def bind_guest(raw, host):
    # The final compiler must see both sides of each call to budget live
    # data regions. Change declarations only, after verifying raw imports.
    check(raw,{name: CATALOG_TYPES[name] for name in BOUND})
    original = host.read_text()
    declared = re.findall(r'^extern fn \w+\(.*?\).*? = "(.*?)";$', original, re.M)
    if len(CATALOG_TYPES) != 22 or sorted(declared) != sorted(CATALOG_TYPES):
        raise ValueError("DD declaration drift")

    def forward(match):
        name, params, result, symbol = match.groups("")
        if name != symbol or symbol not in BOUND:
            return match[0]
        args = []
        for parameter in params.split(", "):
            key, typ = parameter.split(": ")
            if typ == "i64":
                args.append(key)
            elif typ in ("u8[:]", "const u8[:]"):
                args.extend([f"ddsql::address({key})", key+".len"])
            else:
                raise ValueError(typ)
        prefix = "return " if result else ""
        return f"fn {name}({params}){result} {{ {prefix}ddsql::owned_{name}({', '.join(args)}); }}"

    bound = re.sub(r'^extern fn (\w+)\((.*?)\)( -> i64)? = "(.*?)";$',
                   forward,original,flags=re.M)
    host.write_text("import sqlite.sql_abi;\n"+bound)


def intrinsics(source, target):
    # Promote only the memory primitives. Keep every defined
    # function at its original index, including all exported providers.
    section, sections, types = check(source,{})
    stream = section(2)
    new_types, bodies, keep = [], [], []
    # memory.copy checks both ranges. No guest address escapes a call.
    operations = {
        "dd_address": ((b"\x7e"*2,b"\x7e"), b"\x20\0"),
        "dd_word_address": ((b"\x7e"*2,b"\x7e"), b"\x20\0"),
        "dd_copy_in": ((b"\x7e"*3,b""), b"\x20\0\x20\2\x20\1\xfc\x0a\0\0"),
        "dd_copy_out": ((b"\x7e"*3,b""), b"\x20\0\x20\1\x20\2\xfc\x0a\0\0"),
    }
    kept, moved = [], []
    for index in range(unsigned(stream)):
        start = stream.tell()
        namespace, name = vector(stream), vector(stream).decode()
        if stream.read(1) != b"\0":
            raise ValueError("expected imported functions")
        tid = unsigned(stream)
        if name not in operations:
            kept.append(index)
            keep.append(stream.getvalue()[start:stream.tell()])
            continue
        moved.append(index)
        signature, op = operations.pop(name)
        if namespace != b"env" or types[tid] != signature:
            raise ValueError(name)
        new_types.append(uleb(tid))
        bodies.append(blob(b"\0"+op+b"\x0b"))
    operations.pop("dd_word_address", None)
    if operations or stream.read():
        raise ValueError("incomplete intrinsic bindings or extra import data")

    def prepend(tag, items):
        stream = section(tag)
        return uleb(unsigned(stream)+len(items)) + b"".join(items) + stream.read()

    from dd_relocate import relocated
    count, code = relocated(section,sections,kept+moved)
    changed = {2: uleb(len(keep))+b"".join(keep), 3: prepend(3,new_types),
               10: uleb(count+len(bodies))+b"".join(bodies)+code}
    target.write_bytes(b"\0asm\1\0\0\0" + b"".join(k+blob(changed.get(k[0],v)) for k,v in sections))
    check(target,{})
    print(f"Bound {len(BOUND)} DD SQL imports, {len(CATALOG_TYPES)-len(BOUND)} outside this build")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def kv_worker(storage):
    # Keep the KV-only worker branch, excluding scheduling, qput and Memory
    # dispatch. Reject upstream changes to the split instead of guessing.
    worker = storage[storage.index("thread_fn sql_worker()"):]
    start = worker.index('if !job.write || dd_db_exec(job.db, "BEGIN IMMEDIATE"')
    end = worker.index("        let token =",start)
    group = "            if job.group_count > 1 { ok = apply_memory_group(job,memory,rows); }\n            else { ok = db_batch(job.db, job.write, job.batch[..], rows); }"
    branch = worker[start:end]
    if branch.count(group) != 1:
        raise ValueError("DD KV worker dispatch changed")
    return """struct BatchJob { db: i64, write: bool, batch: const u8[:] }
fn run_job(job: BatchJob, rows: u8[>..]&) -> bool {
    var ok = false;
    """ + branch.replace(group,"            ok = db_batch(job.db, job.write, job.batch[..], rows);") + "    return ok;\n}\n"


def guest(src, app):
    shutil.copytree(ROOT/"sqlite",app/"sqlite")
    shutil.copy2(ROOT/"sqlite.goose", app)
    shutil.copytree(ROOT/"vendor/goose-linux/src/linux", app/"linux")
    shutil.copy2(src/"sqlite/host.goose",app/"sqlite")
    shutil.copy2(src/"dd_common.goose",app)
    shutil.copy2(src/"dd_crypto.goose",app)
    shutil.copy2(src/"dd_http.goose",app)
    (app/"platform").mkdir()
    shutil.copy2(src/"platform/ascii.goose",app/"platform")
    shutil.copy2(ROOT/"tests/dd/sql_trace.goose",app)
    from dd_observer import stage_observer
    stage_observer(src,app)
    # Linux's pinned registration deliberately strips disposable-storage
    # and its grants. Never inject probe callbacks into that smaller build.
    if "fn unit_trace(" in (app/"sql_trace.goose").read_text():
        from dd_shard_unit import adapt
        observer = app/"dd_observer.goose"
        observer.write_text("import sqlite.sql_owner;\n"+adapt(observer.read_text(),probe=True))
    storage = (src/"dd_storage.goose").read_text()
    schema, = re.findall(r"^fn init_control_schema\(.*?^}",storage,re.S|re.M)
    ddl = re.findall(r'"(CREATE TABLE IF NOT EXISTS .*?)"',schema)
    if len(ddl) != 3:
        raise ValueError("DD control schema changed")
    (ROOT/"out/dd-control.sql").write_text(";\n".join(ddl)+";\n")
    for name, count in (("cache",1),("state_shard",7)):
        schema, = re.findall(r"^fn init_"+name+r"_schema\(.*?^}",storage,re.S|re.M)
        calls = re.findall(r'dd_db_exec\(db, "(.*?)"',schema)
        if len(calls) != count:
            raise ValueError("DD startup contract changed")
        (ROOT/f"out/dd-{name}.sql").write_text(";\n".join(calls)+";\n")
    codec = storage[storage.index("// --- Parameterized SQL encoding ---"):storage.index("// --- Storage root state ---")]
    floor = storage[storage.index("    var floor_v: i64 = 0;"):]
    revisions = floor[:floor.index("    st.shard_dbs[idx] = db;")]
    if revisions.count("if sql_query(")!=4 or revisions.count("MAX(")!=3:
        raise ValueError("DD revision queries changed")
    floor = floor[:floor.index("    sqlp_reset(p);",floor.index("if sql_query("))]
    helpers = "".join(re.search(r"^fn "+fn+r"\(.*?^}",storage,re.M|re.S)[0]+"\n"
                      for fn in ["kv_params","memory_version","sql_batch_add","kv_batch_begin","kv_batch_end","kv_write_params"])
    helpers += re.search(r"^const KV_UPSERT_SQL: .*?;$",storage,re.M)[0]+"\n"
    prefix, = re.findall(r'"(SELECT item_key,value FROM memory_state [^"]+item_key>=\?4 [^"]+)"',storage)
    helpers += f'const MEMORY_PREFIX_SQL = "{prefix}";\n'
    helpers += kv_worker(storage)
    bench = (src/"dd_storage_bench.goose").read_text()
    start = bench.index("    kv_batch_begin(batch, floor, 2);",bench.index("fn check_batch("))
    end = bench.index("    var poll =",start)
    helpers += "fn stale_batch(batch: u8[>..]&, floor: i64) {\n"+bench[start:end]+"}\n"
    (app/"dd_floor.goose").write_text(
        "import std;\nimport sqlite.host;\nimport dd_common;\n"+codec+helpers+
        "fn read_revisions(db: i64) -> i64 {\n"+revisions+"    return floor_v;\n}\n"+
        "fn read_floor(db: i64) -> i64 {\n"+floor+
        "    if res.row_count != 1 { return -1; }\n    return floor_v;\n}\n")


def build(src,opt,elf=ROOT/"out/dd-sql",instrument=None):
    os.environ["BUILD_OUT"] = str(ROOT/"toolchain/linux")
    linux = load("linux_build",ROOT/"vendor/goose-linux/build.py")
    linux.OUT.mkdir(exist_ok=True,parents=True)
    with tempfile.TemporaryDirectory(dir=linux.OUT) as tmp:
        stage = Path(tmp)
        linux.unpack(stage)
        root = stage/f"wtime-{linux.REV}"
        linux.install_runner_bindings(root)
        wtime = load("wtime_build",root/"scripts/build.py")
        goosew, bootstrap = str(stage/linux.GOOSE/"bin/goosew"), str(stage/"wtime-aot")
        cache = linux.OUT/"cache"
        cache.mkdir(exist_ok=True)
        app = stage/"app"
        guest(src,app)
        if instrument is not None:
            instrument(app)
        raw, linked = elf.with_suffix(".unlinked.wasm"),elf.with_suffix(".wasm")
        flags = [goosew,app/"sql_trace.goose","--target","wasm-direct","--wasm-memory64","--wasm-fixed-regions",
                 "--wasm-max-pages","65536","--cache-dir",cache,opt,"-o"]
        subprocess.run([*flags,raw],check=True)
        bind_guest(raw,app/"sqlite/host.goose")
        bound = stage/"bound.wasm"
        subprocess.run([*flags,bound],check=True)
        intrinsics(bound,linked)
        wtime.link_linux_host(goosew,bootstrap,wtime.tool_digest(bootstrap),cache,opt,linked,elf,"x64")


if __name__ == "__main__":
    build(Path(sys.argv[1]),sys.argv[2])
