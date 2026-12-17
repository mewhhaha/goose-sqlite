// Initial state shard contract from DD ca6dff2, init_state_shard_schema.
// Keep the exact normalized DDL under differential test against DD itself.
namespace sqlite;
import sqlite.create;

struct ShardTable {
    name: const u8[:],
    sql: const u8[:],
}

// Root 2 is the singleton table. Roots 3..12 are table/index pairs.
fn shard_root(number: i64) -> ShardTable {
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
    let def = tables[(number-1)/2];
    if number > 2 && number%2 == 0 { return ShardTable { name: def.name, sql: "" }; }
    return def;
}

fn create_shard(out: u8[>..]&, pages: i64 = 12) -> const u8[:] {
    if pages < 2 || pages > 12 || pages%2 != 0 { return "unknown state prefix"; }
    if out.len != 0 { return "output must be empty"; }
    // Page one, six table roots, five implicit index roots.
    var image: u8[>..] = [];
    image.resize(pages * PAGE_SIZE, 0);
    init_schema(image[..PAGE_SIZE], pages as u8);
    for number in 2..(pages+1) {
        let def = shard_root(number);
        let err = add_root(image[..], number, def.name, def.sql);
        if err.len != 0 { return err; }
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

// The catalog prefix follows DD init_control_schema in creation order.
fn control_catalog(image: u8[>..]&, pages: i64 = 8) -> const u8[:] {
    if pages != 1 && pages != 3 && pages != 5 && pages != 8 { return "unknown catalog prefix"; }
    image.resize(pages * PAGE_SIZE, 0);
    init_schema(image[..PAGE_SIZE], pages as u8);
    if pages == 1 { return ""; }
    if add_root(image[..], 2, "deployments",
        "CREATE TABLE deployments (deployment_id TEXT PRIMARY KEY, worker_name TEXT NOT NULL, source TEXT NOT NULL, config_json TEXT NOT NULL, assets_json TEXT NOT NULL, server_modules_json TEXT NOT NULL, asset_headers TEXT, created_at_ms INTEGER NOT NULL, temporary INTEGER NOT NULL DEFAULT 0, expires_at_ms INTEGER)").len != 0
        || add_root(image[..], 3, "deployments", "").len != 0 { return "invalid deployments catalog"; }
    if pages == 3 { return ""; }
    if add_root(image[..], 4, "active_deployments",
        "CREATE TABLE active_deployments (worker_name TEXT PRIMARY KEY, deployment_id TEXT NOT NULL, updated_at_ms INTEGER NOT NULL)").len != 0
        || add_root(image[..], 5, "active_deployments", "").len != 0 { return "invalid active_deployments catalog"; }
    if pages == 5 { return ""; }
    if add_root(image[..], 6, "deploy_tokens",
        "CREATE TABLE deploy_tokens (id TEXT PRIMARY KEY, name TEXT, token_hash TEXT NOT NULL UNIQUE, created_at_unix INTEGER NOT NULL, expires_at_unix INTEGER, max_uses INTEGER, uses INTEGER NOT NULL DEFAULT 0, last_used_at_unix INTEGER, capabilities_json TEXT NOT NULL)").len != 0
        || add_root(image[..], 7, "deploy_tokens", "").len != 0 { return "invalid deploy_tokens catalog"; }
    return add_root(image[..], 8, "deploy_tokens", "", "_2");
}
