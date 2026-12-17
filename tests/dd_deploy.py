"""Use DD's own prepared statements, params, result decoder and control callers."""
from contextlib import closing
import json
from pathlib import Path
import select
import sqlite3
import subprocess
from tempfile import TemporaryDirectory
import time
import unittest

from dd_oracle import ROOT, result
from dd_sql import CMD
from wal_append import raw
from wal_recover import pair

CONFIG = '{"runtime":"scriptw","public":true,"bindings":[]}'
RESTORE = """SELECT a.worker_name,d.deployment_id,d.source,d.config_json,d.assets_json,
             d.server_modules_json,d.asset_headers,d.temporary,d.expires_at_ms
             FROM active_deployments a LEFT JOIN deployments d
             ON a.deployment_id=d.deployment_id AND a.worker_name=d.worker_name"""
TABLES = ["sqlite_schema","deployments","active_deployments","deploy_tokens"]


def snapshot(db):
    return {t:db.execute(f"SELECT rowid,* FROM {t} ORDER BY rowid").fetchall() for t in TABLES}


def arguments(path, op, key="", worker="fixture", source="body"):
    return [*CMD,"disposable-control",path.name,op,key,worker,source]


class TestDeployment(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.path = self.root/"control.db"
        self.wal = self.root/"control.db-wal"
        self.db = sqlite3.connect(self.path,isolation_level=None,timeout=0)
        self.addCleanup(self.db.close)
        self.db.executescript("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;"+
                              (ROOT/"out/dd-control.sql").read_text())
        self.db.execute("INSERT INTO deploy_tokens VALUES ('t',NULL,'hash',0,NULL,NULL,0,NULL,'{}')")
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.initial = snapshot(self.db)

    def invoke(self,*args,path=None,rc=0):
        p = subprocess.run(arguments(path or self.path,*args),cwd=self.root,capture_output=True,timeout=8)
        self.assertEqual((p.returncode,p.stderr),(rc,b""),args)
        return p.stdout

    def check(self,path=None):
        path = path or self.path
        with closing(sqlite3.connect(path)) as db:
            self.assertEqual(self.invoke("restore",path=path),result(db.execute(RESTORE).fetchall(),9))
            for name in TABLES[1:3]:
                by_index = db.execute(f"SELECT rowid,* FROM {name} INDEXED BY sqlite_autoindex_{name}_1").fetchall()
                self.assertEqual(sorted(by_index),snapshot(db)[name])
            self.assertEqual(snapshot(db)["deploy_tokens"],self.initial["deploy_tokens"])
            self.assertEqual(snapshot(db)["sqlite_schema"],self.initial["sqlite_schema"])
            self.assertEqual(subprocess.check_output(["sqlite3","-bail",path,"PRAGMA integrity_check;"],timeout=5),b"ok\n")
            return snapshot(db)

    def test_tokens(self):
        # Use the pinned consumer SQL on a separate stock database. Only
        # synthetic labels are used, never a credential or a live request.
        queries = json.loads((ROOT/"out/dd-operations.json").read_text())
        def sql(line):
            query, = [q["sql"] for q in queries if f"dd_storage.goose:{line}" in q["sites"]]
            return query
        oracle = sqlite3.connect(":memory:",isolation_level=None)
        self.addCleanup(oracle.close)
        self.db.backup(oracle)
        def compare():
            self.assertEqual(snapshot(self.db),snapshot(oracle))
            columns = "id name created_at_unix expires_at_unix max_uses uses last_used_at_unix".split()
            expected = [dict(zip(columns,row[:-1]),capabilities=json.loads(row[-1]))
                        for row in oracle.execute(sql(553))]
            self.assertEqual(json.loads(self.invoke("token-list")),dict(ok=True,tokens=expected))
            self.assertEqual(self.invoke("token-get","missing"),b"")
            for key in ("t","a","z","missing"):
                item = oracle.execute(sql(570),(key,)).fetchone()
                actual = self.invoke("token-get",key)
                if item is None:
                    self.assertEqual(actual,b"")
                else:
                    self.assertEqual(json.loads(actual),dict(ok=True,token=dict(
                        zip(columns,item[:-1]),capabilities=json.loads(item[-1]))))
            for label in ("hash","opaque-A","opaque-a","unknown"):
                self.assertEqual(self.invoke("token-find",label),result(
                    oracle.execute(sql(591),(label,)).fetchall(),5))
            self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        for key,label,limited in [("z","opaque-A",True),("a","opaque-a",False)]:
            name = 'λ "row"'
            args = (key,name if limited else None,label,42,500 if limited else None,2 if limited else None,"{}")
            self.assertEqual(oracle.execute(sql(522),args).rowcount,1)
            self.assertEqual(self.invoke("token-limit" if limited else "token-add",key,name,label),b"1\n")
        compare()
        for key,label in [("a","other"),("new","opaque-A")]:
            old = raw(self.wal)
            with self.assertRaises(sqlite3.IntegrityError):
                oracle.execute(sql(522),(key,None,label,42,None,None,"{}"))
            self.assertEqual(self.invoke("token-add",key,"",label),b"-1\n")
            self.assertEqual(raw(self.wal),old)
        for key in ("z","z","z","a","missing"):
            old = raw(self.wal)
            n = oracle.execute(sql(599),(199,key)).rowcount
            self.assertEqual(self.invoke("token-use",key),f"{n}\n".encode())
            if not n:
                self.assertEqual(raw(self.wal),old)
        compare()
        for key in ("z","z"):
            n = oracle.execute(sql(584),(key,)).rowcount
            self.assertEqual(self.invoke("token-delete",key),f"{n}\n".encode())
        self.assertEqual(self.invoke("checkpoint"),b"0\n")
        compare()

    def test_token_race(self):
        self.db.execute("UPDATE deploy_tokens SET max_uses=1")
        self.db.execute("BEGIN")
        old = snapshot(self.db)
        cmd = arguments(self.path,"token-use","t")
        with subprocess.Popen(cmd,cwd=self.root,stdout=subprocess.PIPE) as first:
            second = self.invoke("token-use","t")
            self.assertEqual(sorted([first.communicate(timeout=10)[0],second]),[b"0\n",b"1\n"])
            self.assertEqual(first.returncode,0)
        self.assertEqual(snapshot(self.db),old)
        self.db.rollback()
        self.assertEqual(self.db.execute("SELECT uses,last_used_at_unix FROM deploy_tokens").fetchone(),(1,199))
        self.db.execute("BEGIN IMMEDIATE")
        self.db.execute("UPDATE deploy_tokens SET max_uses=2")
        self.assertEqual(self.invoke("token-use","t"),b"0\n")
        self.db.rollback()
        self.assertEqual(self.invoke("token-use","t"),b"0\n")
        self.db.execute("UPDATE deploy_tokens SET max_uses=2")
        q = "UPDATE deploy_tokens SET uses=uses+1,last_used_at_unix=201 WHERE id='t' AND uses<max_uses"
        with subprocess.Popen(cmd,cwd=self.root,stdout=subprocess.PIPE) as worker:
            self.db.execute("PRAGMA busy_timeout=3000")
            stock = self.db.execute(q).rowcount
            goose = int(worker.communicate(timeout=10)[0])
            self.assertEqual((worker.returncode,stock+goose),(0,1))
        self.assertEqual(self.db.execute("SELECT uses,last_used_at_unix FROM deploy_tokens").fetchone(),
                         (2,201 if stock else 199))
        self.db.execute("UPDATE deploy_tokens SET max_uses=NULL,uses=127")
        self.assertEqual(self.invoke("token-use","t"),b"1\n")
        self.assertEqual(self.db.execute("SELECT uses FROM deploy_tokens").fetchone(),(128,))
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def test_token_bounds(self):
        before = raw(self.path),raw(self.wal)
        for key,label in [("id","x"*1000),("x"*1000,"opaque")]:
            self.assertEqual(self.invoke("token-add",key,"",label),b"-1\n")
        self.assertEqual((raw(self.path),raw(self.wal)),before)
        self.db.execute("UPDATE deploy_tokens SET uses=9223372036854775807")
        self.assertEqual(self.invoke("token-use","t"),b"0\n")
        self.assertEqual(self.db.execute("SELECT uses FROM deploy_tokens").fetchone(),(2**63-1,))
        # Force a full table leaf, then prove that rejection did not leave
        # an index-only edit or a partial row.
        for i in range(12):
            before = snapshot(self.db),raw(self.wal)
            if self.invoke("token-limit",str(i),"x"*900,f"opaque{i}")==b"-1\n":
                self.assertGreater(i,0)
                self.assertEqual((snapshot(self.db),raw(self.wal)),before)
                break
        else:
            self.fail("expected the leaf bound to be reached")
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchone(),("ok",))

    def test_token_indexes(self):
        # Change only the index key, keeping legal record lengths and
        # unchanged table data. Reads and writes must both fail closed.
        for n,old in ((7,b"t"),(8,b"hash")):
            image = bytearray(raw(self.path))
            last = n*4096
            self.assertEqual(image[last-len(old):last],old)
            image[last-1] ^= 1
            path = self.root/f"broken{n}.db"
            pair(path,image,b"")
            self.invoke("token-list",path=path,rc=7)
            self.assertEqual(self.invoke("token-add","new","","opaque",path=path),b"-1\n")
            self.assertEqual(raw(path),image)
            self.assertEqual(raw(path.with_suffix(".db-wal")),b"")

    def test_token_cuts(self):
        self.interrupt(None,4,token=True)

    def test_settings(self):
        before = raw(self.path),raw(self.wal)
        settings = ["PRAGMA journal_mode","PRAGMA synchronous","PRAGMA foreign_keys"]
        self.db.executescript("PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;")
        expected = b"".join(result(self.db.execute(sql).fetchall(),1) for sql in settings)
        self.assertEqual(self.invoke("settings"),expected)
        self.assertEqual((raw(self.path),raw(self.wal)),before)
        # A missing WAL or a rollback-mode header is never treated as an
        # implicit request to provision a writable WAL database.
        path = self.root/"missing.db"
        path.write_bytes(before[0])
        self.invoke("settings",path=path,rc=3)
        self.assertFalse(path.with_suffix(".db-wal").exists())
        with closing(sqlite3.connect(path,isolation_level=None)) as legacy:
            self.assertEqual(legacy.execute("PRAGMA journal_mode=DELETE").fetchone(),("delete",))
        path.with_suffix(".db-wal").write_bytes(b"")
        legacy = raw(path)
        self.invoke("settings",path=path,rc=3)
        self.assertEqual(raw(path),legacy)

    def test_publish(self):
        self.check()
        self.assertEqual(self.invoke("get","absent"),b"")
        before = time.time_ns()//1000000
        self.assertEqual(self.invoke("save","one","fixture",'café "ok"'),b"1\n")
        self.assertEqual(self.invoke("temporary","two"),b"1\n")
        self.assertEqual(self.invoke("save","three","other",""),b"1\n")
        after = time.time_ns()//1000000
        actual = self.check()
        with closing(sqlite3.connect(":memory:")) as stock:
            stock.executescript((ROOT/"out/dd-control.sql").read_text())
            for i,(key,worker,source,temp) in enumerate([("one","fixture",'café "ok"',0),
                    ("two","fixture","body",1),("three","other","",0)]):
                stamp = actual["deployments"][i][8]
                self.assertTrue(before <= stamp <= after)
                args = (key,worker,source,CONFIG,"[]","[]","etag" if temp else None,stamp,
                        temp,4102444800000 if temp else None)
                stock.execute("INSERT INTO deployments VALUES (?,?,?,?,?,?,?,?,?,?)",args)
                stock.execute("INSERT INTO active_deployments VALUES (?,?,?) ON CONFLICT(worker_name) "
                              "DO UPDATE SET deployment_id=excluded.deployment_id,updated_at_ms=excluded.updated_at_ms",
                              (worker,key,stamp))
                detail = json.loads(self.invoke("get",key))
                self.assertEqual(detail,dict(ok=True,deployment=dict(worker=worker,deployment_id=key,
                    created_at_ms=stamp,active=i!=0,temporary=bool(temp),expires_at_ms=args[-1],source=source,
                    config=json.loads(CONFIG),assets=[],server_modules=[],asset_headers=args[6])))
            for t in TABLES[1:3]:
                self.assertEqual(snapshot(stock)[t],actual[t])
        self.assertEqual(self.invoke("rollback","one","other"),b"0\n")
        self.assertEqual(self.invoke("rollback","missing"),b"0\n")
        self.assertEqual(self.check(),actual)
        self.assertEqual(self.invoke("rollback","one"),b"1\n")
        self.assertEqual(self.invoke("checkpoint"),b"0\n")
        self.assertEqual(raw(self.wal),b"")
        final = self.check()
        self.assertEqual(final["deployments"],actual["deployments"])
        self.assertEqual(final["active_deployments"][0][:3],(1,"fixture","one"))
        self.assertEqual(final["active_deployments"][1],actual["active_deployments"][1])

    def test_rollback_source(self):
        query = """SELECT worker_name,deployment_id,source,config_json,assets_json,
                          server_modules_json,asset_headers,temporary,expires_at_ms
                   FROM deployments WHERE deployment_id=?"""
        self.db.executemany("INSERT INTO deployments VALUES (?,?,?,?,?,?,?,?,?,?)", [
            ("old","fixture","café\0v1",CONFIG,"[1]","[2]",None,100,0,None),
            ("OLD","other","v2",CONFIG,"[3]","[4]","",101,1,1),
            ("current","fixture","",CONFIG,"[]","[]","etag",102,1,4102444800000)])
        self.db.execute("INSERT INTO active_deployments VALUES ('fixture','current',103)")
        before = raw(self.path),raw(self.wal)
        for key in ("old", "OLD", "current", "absent", "Old"):
            rows = self.db.execute(query,(key,)).fetchall()
            self.assertEqual(self.invoke("lookup",key),result(rows,9))
        self.assertEqual((raw(self.path),raw(self.wal)),before)
        self.check()

    def test_restore(self):
        self.db.executescript("""
            INSERT INTO deployments VALUES('old','w','stock','{}','[]','[]','',12,0,NULL);
            INSERT INTO active_deployments VALUES('x','old',12),('w','old',12),('z','missing',10);
        """)
        self.check()
        self.assertEqual(self.invoke("save","new","w"),b"1\n")
        self.db.execute("UPDATE active_deployments SET deployment_id='old' WHERE worker_name='w'")
        self.check()
        self.assertTrue(json.loads(self.invoke("get","old"))["deployment"]["active"])
        self.assertEqual(self.invoke("checkpoint"),b"0\n")
        self.assertEqual(self.invoke("save","cold","x"),b"1\n")
        expected = self.check()
        path = self.root/"reopen.db"
        pair(path,raw(self.path),raw(self.wal))
        self.assertEqual(self.invoke("restore",path=path),result(self.db.execute(RESTORE).fetchall(),9))
        self.assertEqual(self.check(path),expected)

    def test_stock_overflow(self):
        history = {}
        for i,size in enumerate((1510,5610,12288,5100,5200)):
            key = f"id-{i}"
            source = "雪"*(size//3)+"x"*(size%3)
            history[key] = source
            self.db.execute("INSERT INTO deployments VALUES(?,?,?,?,?,?,?,?,?,?)",
                            (key,"fixture",source,CONFIG,"[]","[]",None,101+i,0,None))
            self.db.execute("INSERT INTO active_deployments VALUES('fixture',?,?) ON CONFLICT(worker_name) "
                            "DO UPDATE SET deployment_id=excluded.deployment_id,updated_at_ms=excluded.updated_at_ms",
                            (key,101+i))
            self.check()
            self.assertEqual(json.loads(self.invoke("get",key))["deployment"]["source"],source)
        self.assertGreater(self.db.execute("PRAGMA page_count").fetchone()[0],12)
        self.assertEqual(self.db.execute("SELECT pagetype FROM dbstat WHERE pageno=2").fetchone(),("internal",))
        self.assertEqual(self.invoke("rollback","id-1"),b"1\n")
        self.assertEqual(self.invoke("checkpoint"),b"0\n")
        self.assertEqual({r[1]:r[3] for r in self.check()["deployments"]},history)
        self.assertEqual(raw(self.wal),b"")

    def test_bad_chain(self):
        self.db.execute("INSERT INTO deployments VALUES('old','fixture',?,'{}','[]','[]',NULL,1,0,NULL)",
                        ("s"*10500,))
        self.db.execute("INSERT INTO active_deployments VALUES('fixture','old',1)")
        self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        self.check()
        base = raw(self.path)
        self.assertEqual(len(base),10*4096)
        for tag,offset,value in (("short",8*4096,0),("cycle",8*4096,9),("root",8*4096,4),
                ("long",9*4096,9),("past",8*4096,11),("orphan",28,11)):
            with self.subTest(tag=tag):
                damaged = bytearray(base)
                damaged[offset:offset+4] = value.to_bytes(4,"big")
                if tag=="orphan":
                    damaged.extend(bytes(4096))
                path = self.root/(tag+".db")
                pair(path,damaged,b"")
                self.invoke("save","bad",path=path,rc=3)
                self.assertEqual(raw(path),damaged)
                self.assertEqual(raw(path.with_suffix(".db-wal")),b"")

    def test_growth(self):
        with closing(sqlite3.connect(":memory:")) as oracle:
            self.db.backup(oracle)
            for i,size in enumerate((1510,5610,3950,4010,4097,12288,4800,10240)):
                key = f"version-{i}"
                body = "a"*(size-3)+"雪"
                if i==1:
                    self.db.execute("BEGIN")
                    pinned = snapshot(self.db)
                self.assertEqual(self.invoke("save",key,"fixture",body),b"1\n")
                current = self.check()
                if i==1:
                    self.assertEqual(snapshot(self.db),pinned)
                    self.assertEqual(self.invoke("checkpoint"),b"-2\n")
                    self.db.rollback()
                stamp = current["deployments"][-1][8]
                oracle.execute("INSERT INTO deployments VALUES(?,?,?,?,?,?,?,?,?,?)",
                               (key,"fixture",body,CONFIG,"[]","[]",None,stamp,0,None))
                oracle.execute("INSERT INTO active_deployments VALUES('fixture',?,?) ON CONFLICT(worker_name) "
                               "DO UPDATE SET deployment_id=excluded.deployment_id,updated_at_ms=excluded.updated_at_ms",
                               (key,stamp))
                self.assertEqual(snapshot(oracle),current)
                if i==1:
                    # Compare complete bytes, including the SQLite varints,
                    # header, pointer array, overflow link and terminal page.
                    got,expected = self.db.serialize(),oracle.serialize()
                    self.assertEqual(len(got),9*4096)
                    for n in (2,3,9):
                        self.assertEqual(got[(n-1)*4096:n*4096],expected[(n-1)*4096:n*4096])
                self.assertEqual(json.loads(self.invoke("get",key))["deployment"]["source"],body)
            self.assertEqual(self.invoke("checkpoint"),b"0\n")
            self.assertEqual(snapshot(oracle),self.check())
            self.assertEqual(self.invoke("rollback","version-1"),b"1\n")
            self.assertEqual(self.check()["active_deployments"][0][2],"version-1")
            self.assertGreater(len(raw(self.path)),12*4096)

    def test_capacity(self):
        for i in range(48):
            before = raw(self.path),raw(self.wal)
            rc = self.invoke("save",str(i),f"w{i}","z"*12288)
            if rc == b"0\n":
                self.assertGreater(i,32)
                self.assertEqual((raw(self.path),raw(self.wal)),before)
                self.assertEqual(len(self.check()["deployments"]),i)
                self.assertEqual(self.invoke("checkpoint"),b"0\n")
                self.assertIn(len(raw(self.path))//4096,range(125,129))
                self.assertGreater(len(self.invoke("restore")),400000)
                return
            self.assertEqual(rc,b"1\n")
        self.fail("pager extent cap not enforced")

    def test_failure(self):
        self.assertEqual(self.invoke("save","one"),b"1\n")
        before = self.check(),raw(self.path),raw(self.wal)
        for key,body in [("one","duplicate"),("two","x"*12289),("two","雪"*4097),("i"*1024,"body")]:
            with self.subTest(size=len(body)):
                self.assertEqual(self.invoke("save",key,"new",body),b"0\n")
                self.assertEqual((self.check(),raw(self.path),raw(self.wal)),before)
        self.db.execute("CREATE TRIGGER unexpected AFTER UPDATE ON active_deployments BEGIN SELECT 1; END")
        before = snapshot(self.db),raw(self.wal)
        self.invoke("save","three",rc=3)
        self.assertEqual((snapshot(self.db),raw(self.wal)),before)

    def test_contention(self):
        self.assertEqual(self.invoke("save","one"),b"1\n")
        self.db.execute("BEGIN")
        old = snapshot(self.db)
        self.assertEqual(self.invoke("save","two"),b"1\n")
        self.assertEqual(snapshot(self.db),old)
        self.assertEqual(self.invoke("checkpoint"),b"-2\n")
        self.db.rollback()
        self.db.execute("BEGIN IMMEDIATE")
        self.assertEqual(self.invoke("save","three"),b"0\n")
        self.db.rollback()
        self.assertEqual(self.db.execute("PRAGMA wal_checkpoint(FULL)").fetchone()[0],0)
        self.assertEqual(self.invoke("rollback","one"),b"1\n")
        self.assertEqual(len(self.check()["deployments"]),2)

    def test_listing(self):
        queries = json.loads((ROOT/"out/dd-operations.json").read_text())
        def compare(worker):
            line = 429 if worker else 431
            sql, = [r["sql"] for r in queries if f"dd_storage.goose:{line}" in r["sites"]]
            rows = self.db.execute(sql,(worker,) if worker else ()).fetchall()
            expected = [dict(worker=w,deployment_id=k,created_at_ms=t,active=bool(a),
                             temporary=bool(tmp),expires_at_ms=e) for w,k,t,a,tmp,e in rows]
            response = json.loads(self.invoke("list","",worker))
            self.assertEqual(response,dict(ok=True,deployments=expected))
            for item in response["deployments"]:
                self.assertIs(type(item["active"]),bool)
                self.assertIs(type(item["temporary"]),bool)
        compare("")
        for i,worker in enumerate(["a","b","a","é",'b"']):
            # Insert the full timestamp up front. Rewriting overflow
            # sources can leave a control freelist, outside this layout.
            self.db.execute("INSERT INTO deployments VALUES (?,?,?,'{}','[]','[]',NULL,?,?,?)",
                (str(i),worker,"s"*5610,2**53+1-i%2,i%2,100 if i%2 else None))
            self.db.execute("INSERT INTO active_deployments VALUES (?,?,0) ON CONFLICT(worker_name) "
                            "DO UPDATE SET deployment_id=excluded.deployment_id",(worker,str(i)))
        self.db.execute("UPDATE active_deployments SET deployment_id='3' WHERE worker_name='b'")
        before = raw(self.wal)
        for worker in ("","a","b","A","é",'b"'):
            compare(worker)
        self.assertEqual(raw(self.wal),before)
        self.assertEqual(self.invoke("undeploy","","a"),b"1\n")
        compare("a")
        self.assertEqual(self.invoke("rollback","0","a"),b"1\n")
        self.assertEqual(self.invoke("checkpoint"),b"0\n")
        compare("")
        self.db.execute("UPDATE deployments SET source='' WHERE deployment_id='0'")
        self.assertGreater(self.db.execute("PRAGMA freelist_count").fetchone()[0],0)
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])
        before = raw(self.wal)
        self.invoke("list","","",rc=3)
        self.invoke("undeploy","","a",rc=3)
        self.assertEqual(raw(self.wal),before)

    def test_list_limit(self):
        # Six columns per summary. Refuse the entire over-limit result,
        # but a selective WHERE must still succeed on the same snapshot.
        insert = "INSERT INTO deployments VALUES (?,?,'','{}','[]','[]',NULL,?,0,NULL)"
        self.db.execute("BEGIN")
        self.db.executemany(insert,((str(i),"w",341-i) for i in range(341)))
        self.db.commit()
        self.assertEqual(len(json.loads(self.invoke("list","",""))["deployments"]),341)
        self.db.execute(insert,("z","other",100))
        self.assertEqual(self.invoke("list","","",rc=7),b"")
        rows = json.loads(self.invoke("list","","other"))["deployments"]
        self.assertEqual([r["deployment_id"] for r in rows],["z"])
        self.assertEqual(self.db.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_withdraw(self):
        # Include a current replacement for an older expired deployment,
        # a mismatched worker, NULL, permanent and exact-cutoff entries.
        for i,name in enumerate(("past","equal","future","null","permanent","replacement","wrong")):
            self.assertEqual(self.invoke("temporary",str(i),name,"雪"*1870 if i==0 else "body"),b"1\n")
        db = self.db
        cutoff = 4102444800000
        db.executemany("UPDATE deployments SET expires_at_ms=? WHERE deployment_id=?",
                       [(cutoff-1,"0"),(cutoff+1,"2"),(None,"3")])
        db.execute("UPDATE deployments SET temporary=0 WHERE deployment_id='4'")
        db.execute("UPDATE active_deployments SET deployment_id='0' WHERE worker_name='wrong'")
        db.execute("BEGIN IMMEDIATE")
        self.assertEqual(self.invoke("expire"),b"-1\n")
        self.assertEqual(self.invoke("undeploy","","equal"),b"-2\n")
        db.execute("INSERT INTO deployments VALUES ('new','replacement','src','{}','[]','[]',NULL,1,0,NULL)")
        db.execute("UPDATE active_deployments SET deployment_id='new' WHERE worker_name='replacement'")
        db.commit()
        queries = json.loads((ROOT/"out/dd-operations.json").read_text())
        def sql(line):
            q, = [r["sql"] for r in queries if f"dd_storage.goose:{line}" in r["sites"]]
            return q
        with closing(sqlite3.connect(":memory:",isolation_level=None)) as ref:
            db.backup(ref)
            original = snapshot(ref)
            def change(op,value):
                before = raw(self.wal)
                count = ref.execute(sql(391 if op=="expire" else 398),(value,)).rowcount
                self.assertEqual(self.invoke(op,"",str(value)),f"{count}\n".encode())
                if not count:
                    self.assertEqual(raw(self.wal),before)
                self.assertEqual(self.check(),snapshot(ref))
                return count
            db.execute("BEGIN")
            self.assertEqual(snapshot(db),original)
            self.assertEqual(change("expire",cutoff),2)
            self.assertEqual(change("expire",cutoff),0)
            self.assertEqual(change("undeploy","wrong"),1)
            self.assertEqual(change("undeploy","wrong"),0)
            self.assertEqual(snapshot(db),original)
            db.rollback()
            self.assertEqual(snapshot(db),snapshot(ref))
            self.assertEqual(self.invoke("checkpoint"),b"0\n")
            self.assertEqual(change("undeploy","replacement"),1)
            self.assertEqual(snapshot(db)["deployments"],original["deployments"])
        self.assertEqual(self.invoke("rollback","new","replacement"),b"1\n")
        self.assertEqual(self.invoke("expire"),b"0\n")
        self.assertEqual(db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone(),(0,0,0))
        self.assertEqual(self.check()["deployments"],original["deployments"])

    def test_withdraw_cuts(self):
        self.assertEqual(self.invoke("temporary","old"),b"1\n")
        self.assertEqual(self.invoke("temporary","other","second"),b"1\n")
        self.interrupt(None,3)

    def test_interrupted(self):
        self.interrupt("body",5)

    def test_overflow_cuts(self):
        self.interrupt("雪"*1870,6)
        self.interrupt("x"*10500,7)

    def interrupt(self,body,frames,token=False):
        # Expiry touches the active table, its PK and page one. A new
        # deployment also changes history, its PK and any overflow.
        sweep = body is None and not token
        self.db.execute("UPDATE deploy_tokens SET uses=1")
        base,prefix = raw(self.path),raw(self.wal)
        trace = self.root/"trace"
        def write(path,inject=None):
            cmd = arguments(path,"expire") if sweep else arguments(path,"save","new","fixture",body)
            if token:
                cmd = arguments(path,"token-limit","fresh","name","synthetic")
            flags = ["-e","inject="+inject] if inject else []
            return subprocess.run(["strace","-qq","-o",trace,"-e","trace=fcntl,fsync,pwrite64",
                *flags,*cmd],cwd=self.root,capture_output=True,timeout=8)
        # First-owner recovery adds fcntl calls. Calibrate on the same
        # cold file pair used for each fault, with no live stock opener.
        baseline_path = self.root/"baseline.db"
        pair(baseline_path,base,prefix)
        baseline = write(baseline_path)
        self.assertEqual((baseline.returncode,baseline.stdout),(0,b"2\n" if sweep else b"1\n"))
        lines = trace.read_text().splitlines()
        loan, = [i for i,s in enumerate(lines) if "l_start=120," in s and "F_WRLCK" in s and "l_len=1}" in s]
        pre = sum(s.startswith("pwrite64(") for s in lines[:loan])
        sizes = [int(s.split(" = ")[-1]) for s in lines[loan:] if s.startswith("pwrite64(")]
        self.assertEqual(sizes,[24,4096]*frames)
        unlock, = [i for i,s in enumerate(lines) if "l_start=120," in s and "F_UNLCK" in s and "l_len=1}" in s]
        n = sum(s.startswith("fcntl(") for s in lines[:unlock+1])
        cuts = [(f"pwrite64:signal=SIGKILL:when={pre+i}",0) for i in range(1,2*frames+1)]
        cuts += [("fsync:signal=SIGKILL:when=1",1),(f"fcntl:signal=SIGKILL:when={n}",1),
                 ("fsync:error=EIO:when=1",1),(f"pwrite64:error=ENOSPC:when={pre+2*frames}",0)]
        for i,(fault,visible) in enumerate(cuts):
            with self.subTest(fault=fault):
                path = self.root/f"cut{i}.db"
                pair(path,base,prefix)
                p = write(path,fault)
                self.assertEqual((p.returncode,p.stdout),(-9,b"") if "SIGKILL" in fault else (0,b"-1\n" if sweep or token else b"0\n"))
                self.assertIn("SIGKILL" if "SIGKILL" in fault else "INJECTED",trace.read_text())
                cold = self.root/f"cold{i}.db"
                pair(cold,raw(path),raw(path.with_suffix(".db-wal")))
                candidate = self.invoke("restore",path=path)
                with closing(sqlite3.connect(cold)) as stock:
                    self.assertEqual(candidate,result(stock.execute(RESTORE).fetchall(),9))
                    rows = snapshot(stock)
                    if token:
                        expected = snapshot(self.db)
                        if visible:
                            expected["deploy_tokens"].append((2,"fresh","name","synthetic",42,500,2,0,None,"{}"))
                        self.assertEqual(rows,expected)
                        self.assertEqual(self.invoke("token-find","synthetic",path=path),
                                         result([("fresh",500,2,0,"{}")] if visible else [],5))
                    elif sweep:
                        expected = snapshot(self.db)
                        if visible:
                            expected["active_deployments"] = []
                        self.assertEqual(rows,expected)
                    else:
                        self.assertEqual([len(rows[t]) for t in TABLES[1:3]],[visible,visible])
                    if visible and not sweep and not token:
                        self.assertEqual(rows["deployments"][0][3],body)
                        self.assertEqual(rows["active_deployments"][0][1:],("fixture","new",rows["deployments"][0][8]))
                    self.assertEqual(stock.execute("PRAGMA integrity_check").fetchall(),[("ok",)])

    def test_checkpoint_cuts(self):
        self.assertEqual(self.invoke("save","one","fixture","s"*5610),b"1\n")
        expected = self.check()
        base,final = raw(self.path),self.db.serialize()
        self.assertEqual((len(base),len(final)),(8*4096,9*4096))
        for n in (1,2048,4095):
            path = self.root/f"partial{n}.db"
            pair(path,base+final[len(base):len(base)+n],raw(self.wal))
            self.assertEqual(self.invoke("checkpoint",path=path),b"0\n")
            self.assertEqual(self.check(path),expected)
            self.assertEqual(raw(path),final)
        for point in ("page1","page2","page9","dbsync0","half48","counters0","half0","truncated0"):
            path = self.root/(point+".db")
            pair(path,raw(self.path),raw(self.wal))
            with self.subTest(point=point),subprocess.Popen([*CMD,"disposable-cut",path.name,point],
                    cwd=self.root,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as p:
                try:
                    self.assertTrue(select.select([p.stderr],[],[],5)[0])
                    self.assertEqual(p.stderr.readline(),b"ready\n")
                finally:
                    p.kill()
                    self.assertEqual(p.communicate(timeout=4),(b"",b""))
                self.assertEqual(p.returncode,-9)
                self.assertEqual(self.invoke("restore",path=path),result(self.db.execute(RESTORE).fetchall(),9))
                self.assertEqual(self.check(path),expected)

    def test_record_bound(self):
        # Let stock compute the encoded size. Keep the serial-type width
        # constant while moving exactly one byte past the record bound.
        sql = "INSERT INTO deployments VALUES('d','fixture',?,?,'[]','[]',NULL,101,0,NULL)"
        size = "SELECT mx_payload FROM dbstat WHERE name='deployments' AND pageno=2"
        body = "雪"*4096
        with closing(sqlite3.connect(":memory:")) as oracle:
            self.db.backup(oracle)
            oracle.execute(sql,(body," "*4000))
            pad = 4000+16384-oracle.execute(size).fetchone()[0]
        for delta in (0,1):
            path = self.root/f"bound{delta}.db"
            with closing(sqlite3.connect(path,isolation_level=None)) as db:
                self.db.backup(db)
                db.execute(sql,(body,"{}"+" "*(pad+delta-2)))
                self.assertEqual(db.execute(size).fetchone(),(16384+delta,))
                db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                if delta:
                    before = raw(path)
                    self.invoke("save","bad",path=path,rc=3)
                    self.assertEqual((raw(path),raw(path.with_suffix(".db-wal"))),(before,b""))
                else:
                    self.assertEqual(self.invoke("rollback","d",path=path),b"1\n")
                    self.assertEqual(self.check(path)["deployments"][0][3],body)

    def test_mixed_growth(self):
        # Alternate inserts through an independently split stock tree.
        # Keep the oracle on a live WAL, including across a reset.
        expected = {}
        for i,n in enumerate((5610,12288,5520,7200,4097,6500,8000,5000,8070,3950)):
            key = f"m{9-i}"
            source = chr(65+i)*n
            if i%2 == 0 or i<3:
                self.db.execute("BEGIN IMMEDIATE")
                self.db.execute("INSERT INTO deployments VALUES(?,?,?,?,?,?,?,?,?,?)",
                                (key,"fixture",source,CONFIG,"[]","[]",None,101+i,0,None))
                self.db.execute("INSERT INTO active_deployments VALUES('fixture',?,?) ON CONFLICT(worker_name) "
                                "DO UPDATE SET deployment_id=excluded.deployment_id,updated_at_ms=excluded.updated_at_ms",
                                (key,101+i))
                self.db.execute("COMMIT")
            else:
                self.assertEqual(self.invoke("save",key,"fixture",source),b"1\n")
            expected[key] = source
            current = self.check()
            self.assertEqual([(r[0],r[1],r[3]) for r in current["deployments"]],
                             [(j,k,v) for j,(k,v) in enumerate(expected.items(),1)])
            self.assertEqual(current["active_deployments"][0][2],key)
            if i==4:
                self.assertEqual(self.invoke("checkpoint"),b"0\n")
        self.assertGreater(self.db.execute("PRAGMA page_count").fetchone()[0],12)
