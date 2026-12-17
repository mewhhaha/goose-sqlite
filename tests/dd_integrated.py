"""Disposable loopback DD startup and serial KV transactions at DD 2ee9304."""
from contextlib import closing
from hashlib import sha256
from http.client import HTTPConnection
from itertools import permutations
import json
import os
from pathlib import Path
import secrets
import select
import shutil
import socket
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import clock_gettime_ns, perf_counter_ns

from dd_provider_arm import DD, MANIFEST, CURRENT, clean

SOURCE='''export default { async fetch(req, env) {
  const value = await req.text();
  await env.KV.put("k", value);
  return new Response(value);
}};'''
CONFIG=json.dumps(dict(runtime="scriptw",public=True,bindings=[dict(type="kv",binding="KV")]),
                  separators=(",",":"))
DEPLOY=("00000000-0000-4000-8000-000000000001","w",SOURCE,CONFIG,"[]","[]",None,1700000000000,0,None)
PARTS=(b"w",b"KV",b"k")
SHARD=sha256(b"".join(len(v).to_bytes(8,"big")+v for v in PARTS)).digest()[0]&31
N=9
CASES=("empty","existing","first","reopen")
ARMS=("native","manifest","current")


def seed(root):
    # Input data only. Every binary restores the identical fixture through
    # its own ordinary storage and compiler paths. No deployment request.
    with closing(sqlite3.connect(root/"control.db",isolation_level=None)) as db:
        assert db.execute("PRAGMA journal_mode").fetchone()==("wal",)
        db.execute("PRAGMA synchronous=FULL")
        db.execute("BEGIN IMMEDIATE")
        db.execute("INSERT INTO deployments VALUES(?,?,?,?,?,?,?,?,?,?)",DEPLOY)
        db.execute("INSERT INTO active_deployments VALUES(?,?,?)",("w",DEPLOY[0],DEPLOY[7]))
        db.commit()
        assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()==(0,0,0)


def verify(root,version):
    expected={"control.db","cache.db"}
    shard=f"state/shard-{SHARD:02d}.db"
    if version: expected.add(shard)
    files={str(p.relative_to(root)) for p in root.rglob("*.db")}
    assert files==expected,(files,expected)
    for name in sorted(files):
        # Exclude copied shared memory. Stock reconstructs the committed view.
        with TemporaryDirectory() as folder:
            path=Path(folder)/"check.db"
            for suffix in ("","-wal"):
                src=root/(name+suffix)
                if src.is_file(): shutil.copyfile(src,Path(str(path)+suffix))
            with closing(sqlite3.connect(path,isolation_level=None)) as db:
                assert db.execute("PRAGMA journal_mode").fetchone()==("wal",)
                assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
                if name=="control.db":
                    assert db.execute("SELECT * FROM deployments").fetchall()==([DEPLOY] if version else [])
                    assert db.execute("SELECT * FROM active_deployments").fetchall()==(
                        [("w",DEPLOY[0],DEPLOY[7])] if version else [])
                elif name=="cache.db":
                    assert not db.execute("SELECT * FROM cache_entries").fetchall()
                else:
                    assert db.execute("SELECT * FROM state_floor").fetchall()==[(1,version)]
                    rows=db.execute("SELECT rowid,* FROM worker_kv").fetchall()
                    assert rows==[(1,"w","KV","k",value(version),"text",0,version)],rows
                    for table in ("memory_state","memory_meta","memory_commands","memory_outbox"):
                        assert not db.execute("SELECT * FROM "+table).fetchall()


def value(n):
    return f"v{n:05d}".encode()


def ports():
    with socket.socket() as a, socket.socket() as b:
        a.bind(("127.0.0.1",0))
        b.bind(("127.0.0.1",0))
        return a.getsockname()[1],b.getsockname()[1]


def cpu(pid):
    group={}
    for entry in os.listdir("/proc"):
        if not entry.isdecimal(): continue
        child=int(entry)
        try:
            if os.getpgid(child)==pid:
                group[child]=clock_gettime_ns((~child<<3)|2)
        except ProcessLookupError:
            continue
    assert pid in group
    return group


def reaped(group):
    # Process CPU clocks omit compiler children waited for before readiness.
    # /proc fields 16-17 include their user + kernel ticks, cumulatively.
    total=0
    for pid in group:
        fields=Path(f"/proc/{pid}/stat").read_text().rsplit(")",1)[1].split()
        total+=int(fields[13])+int(fields[14])
    return total*1_000_000_000//os.sysconf("SC_CLK_TCK")


def request(conn,path,body=None):
    conn.request("GET" if body is None else "POST",path,body,
                 {"Host":"w.example.com","Content-Type":"text/plain","Accept-Encoding":"identity"})
    r=conn.getresponse()
    data=r.read()
    assert r.status==200,(path,r.status,data[:128])
    return data


def run(root,exe,standalone,case,diagnostic,trace=None):
    public,private=ports()
    cmd=[exe]
    if standalone: cmd+=["--allow-files",".","--"]
    cmd+=["--data-dir=","--private-token",secrets.token_hex(24),
          "--public-base-domain","example.com","--bind-public-addr",f"127.0.0.1:{public}",
          "--bind-private-addr",f"127.0.0.1:{private}"]
    writes=case in ("first","reopen")
    first=N+1 if case=="reopen" else 1
    observed={}
    def sample():
        nonlocal observed
        if not diagnostic: return 0
        after=cpu(proc.pid)
        assert observed.keys()<=after.keys()
        used=sum(after.values())-sum(observed.values())
        assert used>=0
        observed=after
        return used
    env={k:v for k,v in os.environ.items() if k in ("LD_LIBRARY_PATH","PATH")}
    if trace:
        cmd=["strace","-D","-f","-qq","-yy","-o",trace,"-e","trace=fsync,fdatasync",*cmd]
    start=perf_counter_ns()
    proc=subprocess.Popen(cmd,cwd=root,env=env,stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL,stderr=subprocess.PIPE,start_new_session=True)
    try:
        assert select.select([proc.stderr],[],[],30)[0]
        banner=proc.stderr.readline()
        assert banner.startswith(b"dd_server (Goose): public="),banner[:200]
        with closing(HTTPConnection("127.0.0.1",private,timeout=15)) as admin:
            ready=json.loads(request(admin,"/readyz"))
            check=perf_counter_ns()
            assert all(ready[k] for k in ("ok","ready","storage_ready","migrations_ready","worker_restoration_ready"))
            assert ready["restore_failure_count"]==0 and not ready["failed_components"]
        startup=sample()
        waited=reaped(observed) if diagnostic=="account" else 0
        offset=trace.stat().st_size if trace else 0
        events=[]
        times=[]
        with closing(HTTPConnection("127.0.0.1",public,timeout=15)) as client:
            for i in range(N if writes else 1):
                body=value(first+i) if writes else None
                t=perf_counter_ns()
                data=request(client,"/set" if writes else "/healthz",body)
                end=perf_counter_ns()
                if i==0: through=end-start
                used=sample()
                assert data==(body if writes else b'{"ok":true}'),data
                if trace and writes:
                    lines=trace.read_bytes()
                    calls=[line for line in lines[offset:].splitlines() if b"sync(" in line]
                    offset=len(lines)
                    assert all(line.rstrip().endswith(b"= 0") for line in calls),calls
                    wal=f"shard-{SHARD:02d}.db-wal>".encode()
                    count=sum(wal in line for line in calls)
                    assert count>=1,(case,i,calls)
                    events.append((count,len(calls)))
                    verify(root,first+i)
                times.append(used if diagnostic else end-t)
        assert proc.poll() is None
        if trace: return events
        if diagnostic=="account": return [startup,waited,len(observed)]
        return ([startup,len(observed)] if diagnostic else [check-start,through])+times
    finally:
        if proc.poll() is None: proc.terminate()
        _,err=proc.communicate(timeout=15)
        assert proc.returncode==0,(proc.returncode,err[-200:])


def cases(exe,arm,diagnostic,audit=False):
    with TemporaryDirectory() as tmp:
        root=Path(tmp)
        for case,version in zip(CASES,(0,0,N,2*N),strict=True):
            if case=="first": seed(root)
            rows=run(root,exe,arm!="native",case,diagnostic,root/"sync.log" if audit else None)
            verify(root,version)
            yield case,rows


def schedule(n):
    orders=list(permutations(ARMS))
    block=orders+orders[::-1]
    for i in range(n):
        row=block[i%12]
        yield i,row if i<12 else row[::-1]


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def metadata(root,profile,arms):
    clean(root/"dd")
    clean(root/"native")
    assert sqlite3.sqlite_version=="3.46.1"
    lib,=[Path(line.split()[2]) for line in subprocess.check_output(
        ["ldd",arms["native"]],text=True).splitlines() if "libsqlite3.so.0 =>" in line]
    assert digest(lib)=="317d80bf5d592f98a71e14d2330591d6a339f631f37c5977835af748a1f26715"
    guest,=(root/"native/out").glob("wtime-*/dd-guest.so")
    assert digest(guest)=="6d5a8d2ea30ae78ed2d69533bcfc4ffa5240aeb07223dd22fb5b393b440a7a53"
    for name in (profile,"current-"+profile):
        log=(root/(name+".log")).read_text()
        assert "SQL owner "+(CURRENT if name.startswith("current-") else MANIFEST["sqlite"]) in log
        assert "registered 22" in log and "Standalone DD "+("-O0" if profile=="fast" else "-O2") in log
    return ["DD",DD,profile,MANIFEST["sqlite"],CURRENT,digest(lib),digest(guest),
            *(digest(arms[tag]) for tag in ARMS)]


def measure(root,profile,account=False):
    assert profile in ("fast","release")
    arms=dict(native=root/"native/out/dd_server",manifest=root/profile,current=root/("current-"+profile))
    header=metadata(root,profile,arms)
    print(*header,flush=True)
    # Qualify the providers on this particular fixture before admitting
    # either of them to the timed series. No timed directory is reused.
    if not account:
        for arm,exe in arms.items():
            for case,events in cases(exe,arm,False,True):
                if events:
                    print("sync",arm,case,*(v for event in events for v in event),flush=True)
    phases=(("account",12),) if account else (("wall",24),("cpu",12))
    for phase,count in phases:
        for trial,order in schedule(count):
            for arm in order:
                for case,rows in cases(arms[arm],arm,False if phase=="wall" else phase):
                    print(phase,trial,arm,case,*rows,flush=True)
    assert header==metadata(root,profile,arms)
    print("PASS",profile,flush=True)


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    assert sys.argv[3:] in ([],["--account"])
    measure(Path(sys.argv[1]).resolve(),sys.argv[2],bool(sys.argv[3:]))
