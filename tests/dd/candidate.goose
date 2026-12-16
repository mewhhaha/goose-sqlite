// Test-only typed storage adapter. The pinned DdStorage and public synchronous
// put/delete wrappers are appended verbatim at build time.
import std;
import os;
import binary;
import dd_crypto;
import sqlite.linux_store;
import sqlite.memory;
import sqlite.cache;
import base64;
import json;
import dd_common;
import platform.ascii;

fn shard_name(idx: i64, name: u8[>..]&) {
    name.append("shard-");
    if idx < 10 { name.push('0'); }
    format_int(name, idx);
    name.append(".db");
}

fn state_kv_get(st: DdStorage&, worker: const u8[:], binding: const u8[:], key: const u8[:],
        value: u8[>..]&, encoding: u8[>..]&) -> i64 {
    var name: u8[>..] = [];
    shard_name(state_shard_index(worker, binding, key), name);
    var image: u8[>..] = [];
    if pager_linux::committed_snapshot(name[..], image) != sqlite::Io.Ok { return -1; }
    let db, err = sqlite::open(image[..]);
    if err.len != 0 { return -1; }
    return sqlite::get_kv(db, sqlite::Key { worker, binding, key }, value, encoding);
}

// Own every parameter through finish, including caller scratch buffers.
struct KvSpan {
    start: i64 = 0,
    worker: i64 = 0,
    binding: i64 = 0,
    key: i64 = 0,
    value: i64 = 0,
    encoding: i64 = 0,
    deleted: bool = false,
}

struct KvGroup {
    shard: i64,
    failed: bool = false,
    files: pager_linux::Files = pager_linux::Files { wait_for_readers: true, .. },
    count: i64 = 0,
    fields: KvSpan[256] = [KvSpan {}; 256],
    data: u8[>..] = [],
}

fn kv_group_begin(st: DdStorage&, shard: i64) -> KvGroup {
    var group = KvGroup { shard: shard, .. };
    var name: u8[>..] = [];
    shard_name(shard, name);
    group.failed = pager_linux::reserve(group.files, name[..]) != sqlite::Io.Ok;
    return group;
}

fn kv_group_write(st: DdStorage&, group: KvGroup&, worker: const u8[:], binding: const u8[:],
        key: const u8[:], val: const u8[:], enc: const u8[:], deleted: bool) {
    if group.failed { return; }
    if group.shard != state_shard_index(worker, binding, key) { group.failed = true; return; }
    if group.count >= 256 { group.failed = true; return; }
    var span = KvSpan { start: group.data.len, deleted: deleted, .. };
    group.data.append(worker);
    span.worker = group.data.len;
    group.data.append(binding);
    span.binding = group.data.len;
    group.data.append(key);
    span.key = group.data.len;
    group.data.append(val);
    span.value = group.data.len;
    group.data.append(enc);
    span.encoding = group.data.len;
    group.fields[group.count] = span;
    group.count += 1;
}

fn kv_group_finish(st: DdStorage&, group: KvGroup&) -> bool {
    var nonce: u8[4] = [0; 4];
    if group.failed || group.count == 0 || !random_bytes(nonce[..]) {
        let _ = pager_linux::close_files(group.files);
        return false;
    }
    var ops: sqlite::Mutation[>..] = [];
    let data = group.data[..];
    for a in group.fields[..group.count] {
        let id = sqlite::Key { worker: data[a.start..a.worker], binding: data[a.worker..a.binding],
            key: data[a.binding..a.key] };
        ops.push(sqlite::Mutation { identity: id, value: data[a.key..a.value],
            encoding: data[a.value..a.encoding], deleted: a.deleted });
    }
    let batch = sqlite::Batch { ops: ops[..], floor: st.shard_versions[group.shard], .. };
    let result = sqlite::finish_batch(group.files, batch, binary::u32be(nonce[..], 0),
        st.shard_versions[group.shard]);
    if result == sqlite::Outcome.Uncertain { abort("uncertain commit"); }
    if result != sqlite::Outcome.Committed { return false; }
    st.committed_commands += group.count;
    if group.count > 1 { st.group_commits += 1; }
    return true;
}

fn state_mem_commit_nodes(st: DdStorage&, worker: const u8[:], binding: const u8[:],
        entity: const u8[:], ops: const json::Node&, has_token: bool, token: const u8[:],
        result: const u8[:], outbox: const json::Node?, replay: u8[>..]&, expected: i64) -> i64 {
    if st.grouping_memory { return 0; }
    let idx = state_shard_index(worker, binding, entity);
    var group = kv_group_begin(st, idx);
    if group.failed { return 0; }
    let cmd = sqlite::Command { entity: sqlite::Key { worker, binding, entity }, expected: expected,
        token: if has_token { token } else { "" }, result: result };
    var version = 0;
    let rc = memory_locked(group.files, cmd, ops, outbox, replay, st.shard_versions[idx], version);
    if pager_linux::close_files(group.files) != sqlite::Io.Ok { abort("uncertain close"); }
    if rc == 1 {
        st.shard_versions[idx] = version;
        st.committed_commands += 1;
    }
    return rc;
}

fn memory_locked(files: pager_linux::Files&, cmd: sqlite::Command, ops: const json::Node&,
        outbox: const json::Node?, replay: u8[>..]&, hint: i64, version: i64&) -> i64 {
    var base: u8[>..] = [];
    if pager_linux::read_base(files, base) != sqlite::Io.Ok { return 0; }
    let db, err = sqlite::open(base[..]);
    if err.len != 0 { return 0; }
    var tx = sqlite::ChangeSet { db: db, .. };
    let status = stage_nodes(tx, cmd, ops, outbox, replay, hint, version);
    if status != 1 { return status; }
    return publish_memory(files, tx);
}

fn publish_memory(files: pager_linux::Files&, tx: sqlite::ChangeSet&) -> i64 {
    if !sqlite::seal_group(tx) { return 0; }
    var nonce: u8[4] = [0; 4];
    if !random_bytes(nonce[..]) { return 0; }
    let result = sqlite::write_locked(files, tx, binary::u32be(nonce[..], 0));
    if result == sqlite::Outcome.Uncertain { abort("uncertain commit"); }
    return if result == sqlite::Outcome.Committed { 1 } else { 0 };
}

fn stage_nodes(tx: sqlite::ChangeSet&, cmd: sqlite::Command, ops: const json::Node&,
        outbox: const json::Node?, replay: u8[>..]&, hint: i64, version: i64&) -> i64 {
    var epoch = 0;
    let decision = sqlite::begin_memory(tx, cmd, hint, replay, version, epoch);
    if decision == sqlite::Decision.Replay { return 2; }
    if decision == sqlite::Decision.Stale { return -1; }
    if decision != sqlite::Decision.Apply { return 0; }

    var items = sqlite::Revisions {};
    var cur .= ops.first;
    while cur {
        let op_n = json::member(cur, "op");
        let key_n = json::member(cur, "k");
        if op_n && key_n {
            let op, ok = json::as_string(op_n);
            let key, named = json::as_string(key_n);
            if ok && named && (op == "put" || op == "del") {
                var value: u8[>..] = [];
                var encoding: u8[>..] = [];
                let v = json::member(cur, "v");
                let e = json::member(cur, "e");
                if v { let data, valid = json::as_string(v); if valid { value.append(data); } }
                if e { let data, valid = json::as_string(e); if valid { encoding.append(data); } }
                if encoding.len == 0 { encoding.append("v1"); }
                if !sqlite::add_item(items, cmd.entity, key, value[..], encoding[..], op == "del", version) {
                    return 0;
                }
            }
        }
        cur .= cur.next;
    }
    if !sqlite::stage_command(tx, cmd, items, version, epoch) { return 0; }
    var effects = sqlite::Revisions {};
    if outbox {
        match outbox.val { json::Arr _ => {}, _ => { return 0; } }
        var effect .= outbox.first;
        while effect {
            let kind = json::member(effect, "kind");
            let payload = json::member(effect, "payload");
            if !kind || !payload { return 0; }
            let name, named = json::as_string(kind);
            let blob, encoded = json::as_string(payload);
            if !named || ascii_trim(name).len == 0 || !encoded
                || !sqlite::add_effect(effects, cmd.entity, version, name, blob, now_unix_ms()) { return 0; }
            effect .= effect.next;
        }
    }
    if !sqlite::stage_effects(tx, effects, version) { return 0; }
    return 1;
}

fn cache_mutate(key: sqlite::CacheKey, value: sqlite::CacheValue, op: sqlite::CacheAction, now: i64) -> bool {
    var f = pager_linux::Files { wait_for_readers: true, .. };
    if pager_linux::reserve(f, "cache.db") != sqlite::Io.Ok { return false; }
    let rc = cache_locked(f, key, value, op, now);
    let closed = pager_linux::close_files(f);
    if rc == sqlite::Outcome.Uncertain || closed != sqlite::Io.Ok { abort("uncertain cache write"); }
    return rc == sqlite::Outcome.Committed;
}

fn cache_locked(f: pager_linux::Files&, key: sqlite::CacheKey, value: sqlite::CacheValue,
        op: sqlite::CacheAction, now: i64) -> sqlite::Outcome {
    var image: u8[>..] = [];
    if pager_linux::read_base(f, image) != sqlite::Io.Ok { return sqlite::Outcome.Failed; }
    let db, err = sqlite::open(image[..]);
    if err.len != 0 { return sqlite::Outcome.Rejected; }
    var tx = sqlite::ChangeSet { db: db, .. };
    if sqlite::stage_cache(tx, key, value, op, now) != 1 { return sqlite::Outcome.Rejected; }
    var nonce: u8[4] = [0; 4];
    if !random_bytes(nonce[..]) { return sqlite::Outcome.Failed; }
    return sqlite::write_locked(f, tx, binary::u32be(nonce[..], 0));
}

fn cache_put(st: DdStorage&, ns: const u8[:], key: const u8[:], status: i64, headers: const u8[:],
        body: const u8[:], vary: const u8[:], expires: i64) -> bool {
    let now = now_unix_ms();
    let value = sqlite::CacheValue { status, headers, body, vary, expires, now };
    return cache_mutate(sqlite::CacheKey { ns, key }, value, sqlite::CacheAction.Put, now);
}

fn cache_delete(st: DdStorage&, ns: const u8[:], key: const u8[:]) -> bool {
    return cache_mutate(sqlite::CacheKey { ns, key }, sqlite::CacheValue {}, sqlite::CacheAction.Delete, 0);
}

fn cache_get_json(st: DdStorage&, ns: const u8[:], key: const u8[:], out: u8[>..]&) -> i64 {
    let now = now_unix_ms();
    let k = sqlite::CacheKey { ns, key };
    var image: u8[>..] = [];
    if pager_linux::committed_snapshot("cache.db", image) != sqlite::Io.Ok { return -1; }
    let db, err = sqlite::open(image[..]);
    if err.len != 0 { return -1; }
    var row = sqlite::Row {};
    let hit = sqlite::cache_lookup(db, k, now, row);
    if hit == sqlite::CacheHit.Invalid { return -1; }
    if hit == sqlite::CacheHit.Missing { return 0; }
    if hit == sqlite::CacheHit.Expired {
        let _ = cache_mutate(k, sqlite::CacheValue {}, sqlite::CacheAction.Expire, now);
        return 0;
    }
    let v = row.values[..];
    var b64: u8[>..] = [];
    base64::encode(b64, sqlite::bytes(row, v[4]));
    out.append("{\"status\":");
    format_int(out, v[2].integer);
    out.append(",\"headers\":");
    out.append(sqlite::bytes(row, v[3]));
    out.append(",\"body_b64\":");
    json::format_string(out, b64[..]);
    out.append(",\"vary\":");
    json::format_string(out, sqlite::bytes(row, v[5]));
    out.push('}');
    return 1;
}

// Called only by DD's grouped commit dispatcher. It owns no file handles.
// Publishing command replies must wait until the outer commit and close.
fn group_nodes(item: sqlite::ChangeSet&, st: DdStorage&, worker: const u8[:], binding: const u8[:],
        entity: const u8[:], ops: const json::Node&, has_token: bool, token: const u8[:],
        result: const u8[:], outbox: const json::Node?, replay: u8[>..]&, expected: i64) -> i64 {
    let idx = state_shard_index(worker, binding, entity);
    if !st.grouping_memory || st.shard_dbs[idx] < 0 { return 0; }
    let cmd = sqlite::Command { entity: sqlite::Key { worker, binding, entity }, expected: expected,
        token: if has_token { token } else { "" }, result: result };
    var version = 0;
    let rc = stage_nodes(item, cmd, ops, outbox, replay, st.shard_versions[idx], version);
    if rc == 1 {
        st.shard_versions[idx] = version;
        st.committed_commands += 1;
    }
    return rc;
}

fn execute_group(job: SqlJob&, result: MemoryResult&, output: u8[>..]&) -> bool {
    var name: u8[>..] = [];
    shard_name(job.token, name);
    var f = pager_linux::Files { wait_for_readers: true, .. };
    if pager_linux::reserve(f, name[..]) != sqlite::Io.Ok { return false; }
    var pending = MemoryResult {};
    var rows: u8[>..] = [];
    let ok = group_locked(f, job, pending, rows);
    if pager_linux::close_files(f) != sqlite::Io.Ok { abort("uncertain group close"); }
    if !ok { return false; }
    result = pending;
    output.append(rows[..]);
    return true;
}

fn group_locked(f: pager_linux::Files&, job: SqlJob&, pending: MemoryResult&, rows: u8[>..]&) -> bool {
    var image: u8[>..] = [];
    if pager_linux::read_base(f, image) != sqlite::Io.Ok { return false; }
    let db, err = sqlite::open(image[..]);
    if err.len != 0 || !sqlite::shard_layout(db) { return false; }
    job.floor = sqlite::persisted_floor(db);
    if job.floor < 0 { return false; }
    var tx = sqlite::ChangeSet { db: db, .. };
    if !apply_memory_group(tx, job, pending, rows) { return false; }
    if pending.committed == 0 { return tx.numbers.len == 0; }
    return publish_memory(f, tx) == 1;
}
