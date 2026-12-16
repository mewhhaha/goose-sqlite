// Test-only typed storage adapter. The pinned DdStorage and public synchronous
// put/delete wrappers are appended verbatim at build time.
import std;
import os;
import binary;
import dd_crypto;
import sqlite.linux_store;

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
    var wait = pager_linux::BusyWait {};
    loop {
        var f = pager_linux::Files {};
        if !pager_linux::open_files(f, name[..]) { return -1; }
        let rc = sqlite::read_snapshot(f, image);
        if rc == sqlite::Io.Ok { break; }
        if rc != sqlite::Io.Busy || !pager_linux::retry(wait) { return -1; }
    }
    let db, err = sqlite::open(image[..]);
    if err.len != 0 { return -1; }
    return sqlite::get_kv(db, sqlite::Key { worker, binding, key }, value, encoding);
}

// Own every parameter through finish, including caller scratch buffers.
struct Span {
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
    fields: Span[256] = [Span {}; 256],
    data: u8[>..] = [],
}

fn kv_group_begin(st: DdStorage&, shard: i64) -> KvGroup {
    var group = KvGroup { shard: shard, .. };
    var name: u8[>..] = [];
    shard_name(shard, name);
    var wait = pager_linux::BusyWait {};
    loop {
        if !pager_linux::open_files(group.files, name[..]) { break; }
        let rc = sqlite::begin_write(group.files);
        if rc == sqlite::Io.Ok { return group; }
        // A losing writer must not retain SHARED during its sleep.
        if pager_linux::close_files(group.files) != sqlite::Io.Ok
            || rc != sqlite::Io.Busy || !pager_linux::retry(wait) { break; }
    }
    group.failed = true;
    return group;
}

fn kv_group_write(st: DdStorage&, group: KvGroup&, worker: const u8[:], binding: const u8[:],
        key: const u8[:], val: const u8[:], enc: const u8[:], deleted: bool) {
    if group.failed { return; }
    if group.shard != state_shard_index(worker, binding, key) { group.failed = true; return; }
    if group.count >= 256 { group.failed = true; return; }
    var span = Span { start: group.data.len, deleted: deleted, .. };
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
