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
    var f = pager_linux::Files { name: name[..], .. };
    if !pager_linux::open_files(f) { return -1; }
    var image: u8[>..] = [];
    if sqlite::read_snapshot(f, image) != sqlite::Io.Ok { return -1; }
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
    count: i64 = 0,
    fields: Span[256] = [Span {}; 256],
    data: u8[>..] = [],
}

fn kv_group_begin(st: DdStorage&, shard: i64) -> KvGroup {
    return KvGroup { shard: shard, .. };
}

fn kv_group_write(st: DdStorage&, group: KvGroup&, worker: const u8[:], binding: const u8[:],
        key: const u8[:], val: const u8[:], enc: const u8[:], deleted: bool) {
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

fn kv_group_finish(st: DdStorage&, group: const KvGroup&) -> bool {
    if group.failed || group.count == 0 { return false; }
    var nonce: u8[4] = [0; 4];
    if !random_bytes(nonce[..]) { return false; }
    var name: u8[>..] = [];
    shard_name(group.shard, name);
    var f = pager_linux::Files { name: name[..], .. };
    if !pager_linux::open_files(f) { return false; }
    var ops: sqlite::Mutation[>..] = [];
    let data = group.data[..];
    for a in group.fields[..group.count] {
        let id = sqlite::Key { worker: data[a.start..a.worker], binding: data[a.worker..a.binding],
            key: data[a.binding..a.key] };
        ops.push(sqlite::Mutation { identity: id, value: data[a.key..a.value],
            encoding: data[a.value..a.encoding], deleted: a.deleted });
    }
    let batch = sqlite::Batch { ops: ops[..], floor: st.shard_versions[group.shard], .. };
    let result = sqlite::commit_batch(f, batch, binary::u32be(nonce[..], 0),
        st.shard_versions[group.shard]);
    if result == sqlite::Outcome.Uncertain { abort("uncertain commit"); }
    if result != sqlite::Outcome.Committed { return false; }
    st.committed_commands += group.count;
    if group.count > 1 { st.group_commits += 1; }
    return true;
}
