"""Extract pinned DD group code in a temporary source tree. Never write to DD."""
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()


def section(start, stop):
    return source[source.index(start):source.index(stop, source.index(start))]


def once(code, original, replacement):
    if code.count(original) != 1:
        raise SystemExit(f"DD group seam changed: {original}")
    return code.replace(original, replacement)


# Restrict the dispatcher to commit envelopes, preserving DD's JSON decoding,
# idempotent replay and actions. Non-commit reads belong to other entry points.
step = section("fn memory_step(", "    let db = ensure_state_shard(") + "    return false;\n}\n"
step = once(step, "fn memory_step(", "fn memory_step(item: sqlite::ChangeSet&, ")
step = once(step, "state_mem_commit_nodes(st,", "group_nodes(item, st,")
print(step)
print(section("fn memory_replay(", "// A stale version or a rejected mutation"))
group = section("fn apply_memory_group(", "// A shard remains busy")
group = once(group, "fn apply_memory_group(", "fn apply_memory_group(tx: sqlite::ChangeSet&, ")
group = once(group, 'if dd_db_exec(job.db,"SAVEPOINT dd_item","") < 0 { return false; }',
             'var item = sqlite::ChangeSet { db: sqlite::local_view(tx), .. };')
group = once(group, "if memory_step(st,", "if memory_step(item, st,")
group = once(group, "put_u32_le(rows,reply.len as! u32);",
             "if !sqlite::release_item(tx, item) { return false; }\n            put_u32_le(rows,reply.len as! u32);")
group = once(group, 'if dd_db_exec(job.db,"ROLLBACK TO dd_item","") < 0 { return false; }',
             '// Reject the child page set by leaving it unmerged.')
group = once(group, 'if dd_db_exec(job.db,"RELEASE dd_item","") < 0 { return false; }',
             '// End the lifetime of the scoped savepoint.')
if "dd_db_exec(" in group or "sql_query(" in step:
    raise SystemExit("Unexpected SQL in group projection")
print(group)
