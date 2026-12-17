"""Private stock DD oracle over disposable Goose-managed cache and shard paths."""
from contextlib import closing
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory

import live_dd
from dd_storage import CACHE, SHARD, index, run, shard, verify

SOURCE = """export default {async fetch(req,env) {
  const key = "https://worker.example.com/cached";
  if (req.url.endsWith("/change")) {
    await env.binding.put("item","stock");
    await caches.default.put(key,new Response("retained",{headers:{"Cache-Control":"max-age=3600"}}));
  }
  const hit = await caches.default.match(key);
  const value = await env.binding.get("item");
  return new Response(value + "/" + (hit ? await hit.text() : "miss"));
}}"""


def fetch(port,path):
    return live_dd.ev.read(port,path,host="worker.example.com")


def service(oracle,root):
    data = root/"data"
    data.mkdir()
    path = shard(data,"item")
    path.parent.mkdir()
    cache = data/"cache.db"
    # Stock DDL stopped after the singleton. The candidate completes the
    # remaining five definitions before stock DD takes its first lease.
    with closing(sqlite3.connect(path,isolation_level=None)) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.executescript("".join(SHARD[:2]))
        db.execute("UPDATE state_floor SET version=23")
    assert list(map(int,run(data,"put","item").split()))==[index("item"),23,24]
    with live_dd.stock(oracle,root,public_ready=True) as (port,_,post):
        post("/v1/deploy",dict(name="worker",source=SOURCE,assets=[],server_modules=[],
             config=dict(public=True,bindings=[dict(type="kv",binding="binding")]),
             temporary=False))
        assert (first:=fetch(port,"read"))==b"item/miss",first
        assert (updated:=fetch(port,"change"))==b"stock/retained",updated

    assert list(map(int,run(data,"init","item").split()))==[index("item"),25]
    rows = verify(path,SHARD)
    assert rows["state_floor"]==[(1,1,25)]
    assert rows["worker_kv"]==[(1,"worker","binding","item",b"stock","text",0,25)]
    assert len(verify(cache,CACHE)["cache_entries"])==1
    with live_dd.stock(oracle,root,public_ready=True) as (port,_,_):
        assert fetch(port,"read")==b"stock/retained"

    # Simulate a deliberately discarded cache only after clean shutdown.
    run(data,"checkpoint","item")
    verify(cache,CACHE)
    assert all(not Path(str(cache)+suffix).exists() for suffix in ("-journal","-wal","-shm"))
    cache.rename(root/"retired.db")
    run(data,"init","item")
    with live_dd.stock(oracle,root,public_ready=True) as (port,_,_):
        assert fetch(port,"read")==b"stock/miss"
    assert verify(path,SHARD)==rows
    assert verify(cache,CACHE)=={"cache_entries":[]}
    assert list(path.parent.glob("*.db"))==[path]
    print("Stock DD served Goose KV, persisted KV and cache, then reopened with only the cache empty")


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    with TemporaryDirectory() as tmp:
        service(Path(sys.argv[1]).resolve(),Path(tmp))
