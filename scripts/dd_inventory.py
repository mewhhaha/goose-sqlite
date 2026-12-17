"""Audit the pinned DD runtime literals against the exact SQL owner plans."""
from collections import Counter
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
# This is an inventory of the pinned source, not a general SQL lexer.
SQL = re.compile(r'^(?:SELECT |INSERT |DELETE |UPDATE |CREATE |ALTER |DROP |BEGIN |ROLLBACK|COMMIT|SAVEPOINT |RELEASE |PRAGMA )')
TOKEN = re.compile(r'//[^\n]*|"(?:[^"\\]|\\.)*"')
# Lines are meaningful only in the archive checked by dd.sh. A pin change
# requires review of both the literal and the runtime path that consumes it.
GAPS = {
    "memory-transaction": {311,319,997,1006,1021,1034,1066,1367,1372,1376},
    "memory-prefix": {1196},
    "deploy-token": {522,553,570,584,591,599},
    "active-delete": {391,398},
    "deployment-list": {429,431},
}


def audit(src):
    owner = (ROOT/"sqlite/sql_owner.goose").read_text()
    body = owner.split("fn plan(sql:",1)[1].split("return Plan.Invalid;",1)[0]
    plans = re.findall(r'if sql == "(.*?)" \{\s*return Plan\.(\w+);',body)
    assert len(plans)==len(dict(plans))==body.count('if sql ==')
    plans = dict(plans)
    sites = {}
    for path in sorted(src.rglob("*.goose")):
        rel = path.relative_to(src).as_posix()
        if rel=="dd_storage_bench.goose":
            continue
        for n,line in enumerate(path.read_text().splitlines(),1):
            for token in TOKEN.findall(line):
                if token.startswith('"') and SQL.match(token[1:]):
                    sites.setdefault(token[1:-1],[]).append(f"{rel}:{n}")
    assert len(sites)==62 and sum(map(len,sites.values()))==77
    gaps = {f"dd_storage.goose:{n}":group for group,lines in GAPS.items() for n in lines}
    assert set(plans)-sites.keys()=={
        "PRAGMA synchronous","PRAGMA foreign_keys",
        "DELETE FROM cache_entries WHERE namespace = ? AND cache_key = ? AND expires_at_ms <= ?"}
    report = []
    for sql,locations in sites.items():
        plan = plans.get(sql)
        gap = gaps.pop(locations[0],None)
        assert (plan is None) != (gap is None),locations
        assert plan or len(locations)==1,locations
        report.append(dict(sites=locations,sql=sql,plan=plan,gap=gap))
    assert not gaps,gaps
    return report


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("assertions required")
    report = audit(Path(sys.argv[1]))
    (ROOT/"out/dd-operations.json").write_text(json.dumps(report,indent=2)+"\n")
    print("DD runtime SQL inventory (static)",len(report),"shapes",dict(Counter(
        r["gap"] or "recognized" for r in report)))
