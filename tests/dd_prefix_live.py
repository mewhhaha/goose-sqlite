"""DD's Scriptw partial snapshot and point-to-prefix continuation, over HTTP."""
from contextlib import closing
import json
from pathlib import Path
import shutil
import sqlite3
import sys
from tempfile import TemporaryDirectory

import read_cost as io

SOURCE = '''export default {async fetch(req,env) {
 const m=env.M.get("73");
 const point=req.url.endsWith("/point");
 return Response.json(await m.read(tx=>{
   const first=point?tx.get("k1000"):null;
   const top=tx.list({prefix:"k09",reverse:true,limit:3});
   const next=tx.list({prefix:"k099",limit:2});
   const none=tx.list({prefix:"absent",reverse:true});
   const zero=tx.list({prefix:"k099",limit:0});
   const unicode=tx.list({prefix:"é",reverse:true});
   return [first,top,next,none,zero,unicode,tx.get("missing")];
 }));
}};'''


def verify(oracle,server):
    if not __debug__ or sqlite3.sqlite_version!="3.46.1":
        raise SystemExit("Assertions and pinned stock SQLite 3.46.1 required")
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        io.prepare(root,oracle,"compact",1000)
        with io.stock(oracle,root) as (_,_,post):
            post("/v1/deploy",dict(io.command("point"),source=SOURCE))
        relative = "state/shard-12.db"
        with closing(sqlite3.connect(root/"data"/relative)) as db,db:
            db.execute("UPDATE memory_state SET deleted=1 WHERE item_key='k0998'")
            db.executemany("INSERT INTO memory_state VALUES ('w','M','73',?,?,'v1',0,1)",
                           [(k,io.encoded(i)) for i,k in enumerate(("é","é猫","éx","ê"),1)])
        results = []
        for stock,exe in ((True,oracle),(False,server)):
            data = root/("stock" if stock else "candidate")
            shutil.copytree(root/"data",data)
            with io.serve(exe,data,stock,None) as port, closing(sqlite3.connect(data/relative,isolation_level=None)) as db:
                trace = []
                for round_id in range(2):
                    if round_id:
                        db.executescript("""BEGIN IMMEDIATE;
                            UPDATE memory_state SET deleted=1, version=2 WHERE item_key='k0999';
                            UPDATE memory_meta SET max_version=2;
                            UPDATE state_floor SET version=2; COMMIT;""")
                    def page(prefix,reverse=False,limit=1000):
                        order = "DESC" if reverse else "ASC"
                        rows = db.execute("SELECT item_key,value FROM memory_state WHERE worker='w' AND binding='M' "
                            "AND entity_key='73' AND deleted=0 AND item_key>=?1 AND item_key<(?1||x'ff') "
                            f"ORDER BY item_key {order} LIMIT ?2",(prefix,limit))
                        return [dict(key=k,value=json.loads(v)["r"]) for k,v in rows]
                    for op in ("list","point","point"):
                        code,body = io.call(port,op)
                        assert code==200,(stock,op,code,body[:150])
                        expected = [io.value(1000).decode() if op=="point" else None,
                                    page("k09",True,3),page("k099",False,2),[],[],page("é",True),None]
                        assert json.loads(body)==expected,(stock,op,body[:140])
                        trace.append(body)
                assert db.execute("PRAGMA integrity_check").fetchall()==[("ok",)]
                results.append(trace)
                print("PASS Scriptw prefix callbacks", "stock" if stock else "registered",len(trace),flush=True)
        assert results[0]==results[1]


if __name__=="__main__":
    verify(*map(Path,sys.argv[1:]))
