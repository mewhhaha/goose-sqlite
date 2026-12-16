// Initial state shard contract from DD ca6dff2, init_state_shard_schema.
// Keep the exact normalized DDL under differential test against DD itself.
namespace sqlite;
import sqlite.create;

struct ShardTable {
    name: const u8[:],
    sql: const u8[:],
}

fn create_shard(out: u8[>..]&) -> const u8[:] {
    if out.len != 0 { return "output must be empty"; }
    let tables = [
        ShardTable { name: "state_floor",
            sql: "CREATE TABLE state_floor (singleton INTEGER PRIMARY KEY, version INTEGER NOT NULL)" },
        ShardTable { name: "worker_kv",
            sql: "CREATE TABLE worker_kv (worker TEXT NOT NULL, binding TEXT NOT NULL, key TEXT NOT NULL, value BLOB NOT NULL, encoding TEXT NOT NULL, deleted INTEGER NOT NULL, version INTEGER NOT NULL, PRIMARY KEY(worker, binding, key))" },
        ShardTable { name: "memory_state",
            sql: "CREATE TABLE memory_state (worker TEXT NOT NULL, binding TEXT NOT NULL, entity_key TEXT NOT NULL, item_key TEXT NOT NULL, value BLOB NOT NULL, encoding TEXT NOT NULL, deleted INTEGER NOT NULL, version INTEGER NOT NULL, PRIMARY KEY(worker, binding, entity_key, item_key))" },
        ShardTable { name: "memory_meta",
            sql: "CREATE TABLE memory_meta (worker TEXT NOT NULL, binding TEXT NOT NULL, entity_key TEXT NOT NULL, max_version INTEGER NOT NULL, owner_epoch INTEGER NOT NULL, PRIMARY KEY(worker, binding, entity_key))" },
        ShardTable { name: "memory_commands",
            sql: "CREATE TABLE memory_commands (worker TEXT NOT NULL, binding TEXT NOT NULL, entity_key TEXT NOT NULL, idempotency_key TEXT NOT NULL, result_blob BLOB NOT NULL, revision INTEGER NOT NULL, PRIMARY KEY(worker, binding, entity_key, idempotency_key))" },
        ShardTable { name: "memory_outbox",
            sql: "CREATE TABLE memory_outbox (worker TEXT NOT NULL, binding TEXT NOT NULL, entity_key TEXT NOT NULL, effect_id TEXT NOT NULL, revision INTEGER NOT NULL, ordinal INTEGER NOT NULL DEFAULT 0, kind TEXT NOT NULL, payload_blob BLOB NOT NULL, status TEXT NOT NULL, attempt_count INTEGER NOT NULL, next_attempt_at_ms INTEGER NOT NULL, PRIMARY KEY(worker, binding, entity_key, effect_id))" },
    ];
    // Page one, six table roots, five implicit index roots.
    var image: u8[>..] = [];
    image.resize(12 * PAGE_SIZE, 0);
    init_schema(image[..PAGE_SIZE], 12);
    var number = 2;
    for def, i in tables {
        let err = add_root(image[..], number, def.name, def.sql);
        if err.len != 0 { return err; }
        number += 1;
        if i != 0 {
            let why = add_root(image[..], number, def.name, "");
            if why.len != 0 { return why; }
            number += 1;
        }
    }
    // state_floor singleton 1, version 0. Serial codes NULL (rowid) and zero.
    let err = insert_leaf(image[PAGE_SIZE..2 * PAGE_SIZE], 0, 1, [3, 0, 8]);
    if err.len != 0 { return err; }
    out.append(image[..]);
    return "";
}

// DD's cache is a separate database. It shares no version floor or transaction
// with the state shards.
fn create_cache(out: u8[>..]&) -> const u8[:] {
    if out.len != 0 { return "output must be empty"; }
    var image: u8[>..] = [];
    image.resize(3 * PAGE_SIZE, 0);
    init_schema(image[..PAGE_SIZE], 3);
    let err = add_root(image[..], 2, "cache_entries",
        "CREATE TABLE cache_entries (namespace TEXT NOT NULL, cache_key TEXT NOT NULL, status INTEGER NOT NULL, headers_json TEXT NOT NULL, body BLOB NOT NULL, vary TEXT NOT NULL, expires_at_ms INTEGER, updated_at_ms INTEGER NOT NULL, PRIMARY KEY(namespace, cache_key))");
    if err.len != 0 { return err; }
    let issue = add_root(image[..], 3, "cache_entries", "");
    if issue.len != 0 { return issue; }
    out.append(image[..]);
    return "";
}
