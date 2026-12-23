// One serialized DD executor. A slot owns its pager handles through close,
// and its snapshot through DONE, finish, read scope or transaction end. Never recycle public IDs.
namespace ddsql;
import std;
import binary;
import sqlite.live_write;
import sqlite.live_recover;
import sqlite.live_bootstrap;
import sqlite.linux_store;
import sqlite.memory;
import sqlite.index;
import sqlite.leaf;
import linux.file;
import linux.lock;
import sqlite.sql_write;
import sqlite.sql_memory;
import sqlite.window;
import sqlite.read_prefix;
import sqlite.sql_checkpoint;
import sqlite.sql_control;
import sqlite.sql_cache;
import sqlite.sql_observer;

enum Plan { Invalid, TokenInsert, TokenList, TokenGet, TokenDelete, TokenFind, TokenUse, Bump, Increment, StatePut, StateDelete, Meta, Receipt, Effect, Save, Undo, Release, KvList, KvFrom, KvAfter, KvFromPrefix, KvAfterPrefix, KvEncoded, KvTuple, Wal, SetFull, SetForeign, Full, Foreign, Floor, MemoryVersion, Saved, Snapshot, Items, Prefix, Point, Get, KvValue, Begin, Reserve, Upsert, Commit, Rollback, History, Activate, Undeploy, Expire, ListAll, ListWorker, Detail, RollbackSource, Restore, CheckCatalog, CheckCache, CheckShard, Seed, MaxKv, MaxMemory, MaxMeta, Match, CacheRead, CachePut, CacheDelete, CacheExpire }
enum Step { Ready, Row, Done, Error }

// Arguments are copied before returning through the ABI. A negative length
// distinguishes an unbound or numeric parameter from an empty byte string.
struct Parameter {
    tag: i64 = -1,
    number: i64 = 0,
    text: u8[4096] = [0;4096],
    length: i64 = -1,
}

struct Connection {
    params: Parameter[10] = [Parameter {}; 10],
    memory: i64 = 0,
    observer: Observer = Observer {},
    name: u8[247] = [0;247],
    name_len: i64 = 0,
    db_id: u8[16] = [0;16],
    wal_id: u8[16] = [0;16],
    shm_id: u8[16] = [0;16],
    dir: linux::Directory = linux::Directory {},
    writable: bool = false,
    target: sqlite::Target = sqlite::Target.None,
    active: bool = false,
    failed: bool = false,
    changes: i64 = 0,
    write_slot: i64 = -1,
    catalog: pager_linux::CatalogProof = pager_linux::CatalogProof {},
    prefix: pager_linux::ReadPrefix = pager_linux::ReadPrefix {},
    floor_proven: bool = false,
    proven_header: u8[48] = [0;48],
    proven_db_size: i64 = 0,
    proven_pages: i64 = 0,
    proven_floor: i64 = 0,
    proven_page1_change: u32 = 0,
    reader: pager_linux::WalReader = pager_linux::WalReader {},
    db: i64 = 0,
    stmt: i64 = 0,
    // A statement's plan is immutable until finish. Its projected width
    // is checked for every column transfer, including NULLs.
    width: i64 = 0,
    projection: i64 = -1,
    plan: Plan = Plan.Invalid,
    step: Step = Step.Ready,
    value: i64 = 0,
    blob: u8[sqlite::MAX_BLOB] = [0;sqlite::MAX_BLOB],
    blob_len: i64 = 0,
    foreign: bool = false,
    sync: i64 = 2,
}

const LIMIT: i64 = 34;
var pool: Connection[>..] = [];
var serial: i64 = 0;
// Explicit embedding policy for future opens. Read-only by default.
var allow_writes: bool = false;
var allow_checkpoints: bool = false;
var allow_control_init: bool = false;
var allow_storage_init: bool = false;

fn issue() -> i64 {
    if serial == 9223372036854775807 { return -1; }
    serial += 1;
    return serial;
}

fn owner(id: i64) -> i64 {
    if id <= 0 { return -1; }
    for i in pool.len { if pool[i].db == id { return i; } }
    return -1;
}

// The serialized executor usually binds and drains the last statement
// prepared. This is only a search hint. Always verify the live token.
var recent: i64 = 0;
fn borrower(id: i64) -> i64 {
    if id <= 0 { return -1; }
    if pool[recent].stmt == id { return recent; }
    for i in pool.len { if pool[i].stmt == id { return i; } }
    return -1;
}

// These are the three descriptors just acquired by attach_files.
// Check all pairs in the same attempt, without repeated metadata reads,
// and record each open descriptor's immutable (st_dev, st_ino) identity.
fn distinct_files(c: Connection&) -> bool {
    var db: u8[144] = [0;144];
    var wal: u8[144] = [0;144];
    var shm: u8[144] = [0;144];
    let r .= c.reader;
    if r.db.handle <= 0 || r.log.handle <= 0 || r.shm.handle <= 0
        || linux::read_at_op(db[..],r.db.handle-1,0,3) != 144
        || linux::read_at_op(wal[..],r.log.handle-1,0,3) != 144
        || linux::read_at_op(shm[..],r.shm.handle-1,0,3) != 144
        || db[..16] == wal[..16] || db[..16] == shm[..16] || wal[..16] == shm[..16] { return false; }
    c.db_id[..].move_from(db[..16]);
    c.wal_id[..].move_from(wal[..16]);
    c.shm_id[..].move_from(shm[..16]);
    return true;
}

struct Recovery {}
fn phase(h: Recovery&, label: const u8[:], n: i64) {}

fn attach(c: Connection&, dir: const linux::Directory&, path: const u8[:], writable: bool, target: sqlite::Target) -> bool {
    let r .= c.reader;
    let backfill = writable && allow_checkpoints;
    var wait = pager_linux::BusyWait {};
    loop {
        if pager_linux::attach_files(r, dir, path, true, writable, backfill) {
            r.may_backfill = backfill;
            if !pager_linux::journal_absent(dir,path) || !distinct_files(c) { return false; }
            if pager_linux::index_header(r.region,r.header[..]) { return true; }
            if backfill && (target == sqlite::Target.None || target == sqlite::Target.Shard) {
                var repair = Recovery {};
                let status = pager_linux::recover_split(r,repair);
                if status == sqlite::Outcome.Recovered { return true; }
                if status != sqlite::Outcome.Busy { return false; }
            }
        }
        if !pager_linux::end_read(r) { return false; }
        var hook = Recovery {};
        let status = pager_linux::recover_live(r,dir,path,hook,backfill,writable,target);
        if status == sqlite::Outcome.Recovered { return distinct_files(c); }
        // A stock first opener can create SHM or take DMS between attach
        // and recovery. After recover_live drops every partial lease,
        // retry attachment to its newly published index, within the
        // same bounded wait budget as provisioning. Never retry damage,
        // failed I/O or uncertain publication.
        if (!backfill && target == sqlite::Target.None) || status != sqlite::Outcome.Busy
            || !pager_linux::busy_delay(wait) { return false; }
    }
}

// Forked DD executors can attach an existing state shard without
// acquiring the authority to create or migrate a catalog.
var executor_shard: i64 = -1;

fn shard_path(path: const u8[:]) -> bool {
    return path.len == 17 && path[..12] == "state/shard-" && path[14..] == ".db"
        && path[12] >= '0' && path[12] <= '3' && path[13] >= '0' && path[13] <= '9'
        && (path[12] != '3' || path[13] <= '1');
}

fn requested_catalog(path: const u8[:]) -> sqlite::Target {
    if !allow_writes || !allow_checkpoints { return sqlite::Target.None; }
    if allow_control_init && path == "control.db" { return sqlite::Target.Control; }
    if allow_storage_init {
        if path == "cache.db" { return sqlite::Target.Cache; }
        if shard_path(path) { return sqlite::Target.Shard; }
    }
    return sqlite::Target.None;
}

fn open(request: const u8[:]) -> i64 {
    if scoped_reads >= 0 { return -1; }
    let target = requested_catalog(request);
    let existing = target == sqlite::Target.None && executor_shard >= 0 && shard_path(request)
        && executor_shard == (request[12]-'0') as i64 * 10 + (request[13]-'0') as i64;
    let path = if existing || target == sqlite::Target.Shard { request[6..] } else { request };
    if path.len > 247 || !linux::leaf(path) { return -1; }
    // Start workers before the first open. Keep empty executors small,
    // then allocate slots lazily. Materialized rows pay for their bytes.
    for i in LIMIT {
        if i == pool.len {
            pool.push(Connection {});
        }
        if pool[i].db != 0 { continue; }
        let provision = target != sqlite::Target.None;
        // Newly appended and closed slots are already empty. A failed
        // attachment below must restore this invariant before reuse.
        pool[i].writable = allow_writes;
        pool[i].target = target;
        if linux::directory(".", pool[i].dir) != 0 { return -1; }
        if (!existing || pager_linux::enter_state(pool[i].dir,false))
            && (!provision || pager_linux::prepare_catalog(pool[i].dir,path,target))
            && attach(pool[i], pool[i].dir, path, pool[i].writable,target) {
            pool[i].reader.allow_blank = provision;
            pool[i].name_len = path.len;
            pool[i].name[..path.len].move_from(path);
            let id = issue();
            if id > 0 { pool[i].db = id; return id; }
        }
        let _ = pager_linux::end_read(pool[i].reader);
        let _ = linux::close(pool[i].dir);
        pool[i] = Connection {};
        return -1;
    }
    return -1;
}

fn kv_range(p: Plan) -> bool {
    return p == Plan.KvFrom || p == Plan.KvAfter || p == Plan.KvFromPrefix || p == Plan.KvAfterPrefix;
}

fn kv_projection(p: Plan) -> bool {
    return p == Plan.KvList || kv_range(p) || p == Plan.KvTuple || p == Plan.KvEncoded;
}

fn plan(sql: const u8[:]) -> Plan {
    // O(1) length dispatch for hot DD storage statements.
    match sql.len {
        6 => if sql == "COMMIT" { return Plan.Commit; },
        8 => if sql == "ROLLBACK" { return Plan.Rollback; },
        15 => if sql == "BEGIN IMMEDIATE" { return Plan.Begin; },
        47 => if sql == "SELECT COALESCE(MAX(version), 0) FROM worker_kv" { return Plan.MaxKv; },
        50 => if sql == "SELECT COALESCE(MAX(version), 0) FROM memory_state" { return Plan.MaxMemory; },
        51 => if sql == "SELECT version FROM state_floor WHERE singleton = 1" { return Plan.Floor; },
        53 => if sql == "SELECT COALESCE(MAX(max_version), 0) FROM memory_meta" { return Plan.MaxMeta; },
        72 => if sql == "UPDATE state_floor SET version = MAX(version, ?) + ? WHERE singleton = 1" { return Plan.Reserve; },
        88 => if sql == "SELECT value FROM worker_kv WHERE worker = ? AND binding = ? AND key = ? AND deleted = 0" { return Plan.KvValue; },
        98 => if sql == "SELECT value, encoding FROM worker_kv WHERE worker = ? AND binding = ? AND key = ? AND deleted = 0" { return Plan.KvEncoded; },
        217 => if sql == "SELECT COALESCE((SELECT max_version FROM memory_meta WHERE worker=?1 AND binding=?2 AND entity_key=?3),0),(SELECT value FROM memory_state WHERE worker=?1 AND binding=?2 AND entity_key=?3 AND item_key=?4 AND deleted=0)" { return Plan.Point; },
        364 => if sql == "INSERT INTO worker_kv (worker, binding, key, value, encoding, deleted, version) VALUES (?, ?, ?, ?, ?, ?, (SELECT version FROM state_floor WHERE singleton = 1) - ?) ON CONFLICT(worker, binding, key) DO UPDATE SET value = excluded.value, encoding = excluded.encoding, deleted = excluded.deleted, version = excluded.version WHERE excluded.version > worker_kv.version" { return Plan.Upsert; },
        _ => {},
    }
    if sql == "SELECT key FROM worker_kv WHERE worker=?1 AND binding=?2 AND deleted=0 AND key>=?3 ORDER BY key LIMIT ?4" { return Plan.KvFrom; }
    if sql == "SELECT key FROM worker_kv WHERE worker=?1 AND binding=?2 AND deleted=0 AND key>?3 ORDER BY key LIMIT ?4" { return Plan.KvAfter; }
    if sql == "SELECT key FROM worker_kv WHERE worker=?1 AND binding=?2 AND deleted=0 AND key>=?3 AND key<(?5||x'ff') ORDER BY key LIMIT ?4" { return Plan.KvFromPrefix; }
    if sql == "SELECT key FROM worker_kv WHERE worker=?1 AND binding=?2 AND deleted=0 AND key>?3 AND key<(?5||x'ff') ORDER BY key LIMIT ?4" { return Plan.KvAfterPrefix; }
    if sql == "SELECT key FROM worker_kv WHERE worker = ?1 AND binding = ?2 AND deleted = 0 AND key >= ?3 AND (?4 = '' OR key > ?4) ORDER BY key LIMIT ?5" { return Plan.KvList; }
    if sql == "SELECT value, encoding, deleted FROM worker_kv WHERE worker = ? AND binding = ? AND key = ?" { return Plan.KvTuple; }
    if sql == "PRAGMA journal_mode=WAL" { return Plan.Wal; }
    if sql == "PRAGMA synchronous=FULL" { return Plan.SetFull; }
    if sql == "PRAGMA foreign_keys=ON" { return Plan.SetForeign; }
    if sql == "PRAGMA synchronous" { return Plan.Full; }
    if sql == "PRAGMA foreign_keys" { return Plan.Foreign; }
    if sql == "SELECT result_blob FROM memory_commands WHERE worker = ? AND binding = ? AND entity_key = ? AND idempotency_key = ?" { return Plan.Saved; }
    if sql == "SELECT NULL AS item_key,COALESCE((SELECT max_version FROM memory_meta WHERE worker=?1 AND binding=?2 AND entity_key=?3),0),NULL UNION ALL SELECT item_key,value,encoding FROM memory_state WHERE worker=?1 AND binding=?2 AND entity_key=?3 AND deleted=0 ORDER BY item_key" { return Plan.Snapshot; }
    if sql == "SELECT NULL AS item_key,COALESCE((SELECT max_version FROM memory_meta WHERE worker=?1 AND binding=?2 AND entity_key=?3),0) UNION ALL SELECT item_key,CASE WHEN length(value)<=4096 THEN value END FROM memory_state WHERE worker=?1 AND binding=?2 AND entity_key=?3 AND deleted=0 ORDER BY item_key LIMIT 6" { return Plan.Items; }
    if sql == "SELECT max_version FROM memory_meta WHERE worker = ? AND binding = ? AND entity_key = ?" {
        return Plan.MemoryVersion;
    }
    if sql == "SELECT item_key,value FROM memory_state WHERE worker=? AND binding=? AND entity_key=? AND deleted=0 AND item_key=?" {
        return Plan.Get;
    }
    if sql == "CREATE TABLE IF NOT EXISTS cache_entries (namespace TEXT NOT NULL, cache_key TEXT NOT NULL, status INTEGER NOT NULL, headers_json TEXT NOT NULL, body BLOB NOT NULL, vary TEXT NOT NULL, expires_at_ms INTEGER, updated_at_ms INTEGER NOT NULL, PRIMARY KEY(namespace, cache_key))" { return Plan.CheckCache; }
    if sql == "CREATE TABLE IF NOT EXISTS state_floor (singleton INTEGER PRIMARY KEY, version INTEGER NOT NULL)" { return Plan.CheckShard; }
    if sql == "INSERT INTO state_floor (singleton, version) VALUES (1, 0) ON CONFLICT(singleton) DO NOTHING" { return Plan.Seed; }
    if sql == "CREATE TABLE IF NOT EXISTS worker_kv (worker TEXT NOT NULL, binding TEXT NOT NULL, key TEXT NOT NULL, value BLOB NOT NULL, encoding TEXT NOT NULL, deleted INTEGER NOT NULL, version INTEGER NOT NULL, PRIMARY KEY(worker, binding, key))" { return Plan.CheckShard; }
    if sql == "CREATE TABLE IF NOT EXISTS memory_state (worker TEXT NOT NULL, binding TEXT NOT NULL, entity_key TEXT NOT NULL, item_key TEXT NOT NULL, value BLOB NOT NULL, encoding TEXT NOT NULL, deleted INTEGER NOT NULL, version INTEGER NOT NULL, PRIMARY KEY(worker, binding, entity_key, item_key))" { return Plan.CheckShard; }
    if sql == "CREATE TABLE IF NOT EXISTS memory_meta (worker TEXT NOT NULL, binding TEXT NOT NULL, entity_key TEXT NOT NULL, max_version INTEGER NOT NULL, owner_epoch INTEGER NOT NULL, PRIMARY KEY(worker, binding, entity_key))" { return Plan.CheckShard; }
    if sql == "CREATE TABLE IF NOT EXISTS memory_commands (worker TEXT NOT NULL, binding TEXT NOT NULL, entity_key TEXT NOT NULL, idempotency_key TEXT NOT NULL, result_blob BLOB NOT NULL, revision INTEGER NOT NULL, PRIMARY KEY(worker, binding, entity_key, idempotency_key))" { return Plan.CheckShard; }
    if sql == "CREATE TABLE IF NOT EXISTS memory_outbox (worker TEXT NOT NULL, binding TEXT NOT NULL, entity_key TEXT NOT NULL, effect_id TEXT NOT NULL, revision INTEGER NOT NULL, ordinal INTEGER NOT NULL DEFAULT 0, kind TEXT NOT NULL, payload_blob BLOB NOT NULL, status TEXT NOT NULL, attempt_count INTEGER NOT NULL, next_attempt_at_ms INTEGER NOT NULL, PRIMARY KEY(worker, binding, entity_key, effect_id))" { return Plan.CheckShard; }
    if sql == "SELECT status, headers_json, body, vary, expires_at_ms FROM cache_entries WHERE namespace = ? AND cache_key = ?" { return Plan.CacheRead; }
    if sql == "DELETE FROM cache_entries WHERE namespace = ? AND cache_key = ?" { return Plan.CacheDelete; }
    if sql == "INSERT INTO cache_entries (namespace, cache_key, status, headers_json, body, vary, expires_at_ms, updated_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(namespace, cache_key) DO UPDATE SET status = excluded.status, headers_json = excluded.headers_json, body = excluded.body, vary = excluded.vary, expires_at_ms = excluded.expires_at_ms, updated_at_ms = excluded.updated_at_ms" { return Plan.CachePut; }
    if sql == "DELETE FROM cache_entries WHERE namespace = ? AND cache_key = ? AND expires_at_ms <= ?" { return Plan.CacheExpire; }
    if sql == "UPDATE state_floor SET version = ? WHERE singleton = 1 AND version < ?" { return Plan.Bump; }
    if sql == "UPDATE state_floor SET version = version + 1 WHERE singleton = 1 RETURNING version" { return Plan.Increment; }
    if sql == "INSERT INTO memory_state (worker, binding, entity_key, item_key, value, encoding, deleted, version) VALUES (?, ?, ?, ?, ?, ?, 0, ?) ON CONFLICT(worker, binding, entity_key, item_key) DO UPDATE SET value = excluded.value, encoding = excluded.encoding, deleted = 0, version = excluded.version" { return Plan.StatePut; }
    if sql == "DELETE FROM memory_state WHERE worker = ? AND binding = ? AND entity_key = ? AND item_key = ?" { return Plan.StateDelete; }
    if sql == "INSERT INTO memory_meta (worker, binding, entity_key, max_version, owner_epoch) VALUES (?, ?, ?, ?, 1) ON CONFLICT(worker, binding, entity_key) DO UPDATE SET max_version = excluded.max_version" { return Plan.Meta; }
    if sql == "INSERT INTO memory_commands (worker, binding, entity_key, idempotency_key, result_blob, revision) VALUES (?, ?, ?, ?, ?, ?)" { return Plan.Receipt; }
    if sql == "INSERT INTO memory_outbox (worker, binding, entity_key, effect_id, revision, ordinal, kind, payload_blob, status, attempt_count, next_attempt_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'pending', 0, ?)" { return Plan.Effect; }
    if sql == "SAVEPOINT dd_item" { return Plan.Save; }
    if sql == "ROLLBACK TO dd_item" { return Plan.Undo; }
    if sql == "RELEASE dd_item" { return Plan.Release; }
    if sql == "INSERT INTO deployments (deployment_id, worker_name, source, config_json, assets_json, server_modules_json, asset_headers, created_at_ms, temporary, expires_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)" { return Plan.History; }
    if sql == "INSERT INTO active_deployments (worker_name, deployment_id, updated_at_ms) VALUES (?, ?, ?) ON CONFLICT(worker_name) DO UPDATE SET deployment_id = excluded.deployment_id, updated_at_ms = excluded.updated_at_ms" { return Plan.Activate; }
    if sql == "CREATE TABLE IF NOT EXISTS deployments (deployment_id TEXT PRIMARY KEY, worker_name TEXT NOT NULL, source TEXT NOT NULL, config_json TEXT NOT NULL, assets_json TEXT NOT NULL, server_modules_json TEXT NOT NULL, asset_headers TEXT, created_at_ms INTEGER NOT NULL, temporary INTEGER NOT NULL DEFAULT 0, expires_at_ms INTEGER)" { return Plan.CheckCatalog; }
    if sql == "CREATE TABLE IF NOT EXISTS active_deployments (worker_name TEXT PRIMARY KEY, deployment_id TEXT NOT NULL, updated_at_ms INTEGER NOT NULL)" { return Plan.CheckCatalog; }
    if sql == "CREATE TABLE IF NOT EXISTS deploy_tokens (id TEXT PRIMARY KEY, name TEXT, token_hash TEXT NOT NULL UNIQUE, created_at_unix INTEGER NOT NULL, expires_at_unix INTEGER, max_uses INTEGER, uses INTEGER NOT NULL DEFAULT 0, last_used_at_unix INTEGER, capabilities_json TEXT NOT NULL)" { return Plan.CheckCatalog; }
    if sql == "SELECT d.worker_name, d.deployment_id, d.created_at_ms, CASE WHEN a.deployment_id = d.deployment_id THEN 1 ELSE 0 END, d.temporary, d.expires_at_ms, d.source, d.config_json, d.assets_json, d.server_modules_json, d.asset_headers FROM deployments d LEFT JOIN active_deployments a ON a.worker_name = d.worker_name WHERE d.deployment_id = ?" { return Plan.Detail; }
    if sql == "SELECT worker_name, deployment_id, source, config_json, assets_json, server_modules_json, asset_headers, temporary, expires_at_ms FROM deployments WHERE deployment_id = ?" { return Plan.RollbackSource; }
    if sql == "SELECT deployment_id FROM deployments WHERE deployment_id = ? AND worker_name = ?" { return Plan.Match; }
    if sql == "SELECT a.worker_name, d.deployment_id, d.source, d.config_json, d.assets_json, d.server_modules_json, d.asset_headers, d.temporary, d.expires_at_ms FROM active_deployments a LEFT JOIN deployments d ON a.deployment_id = d.deployment_id AND a.worker_name = d.worker_name" { return Plan.Restore; }
    if sql == "INSERT INTO deploy_tokens (id, name, token_hash, created_at_unix, expires_at_unix, max_uses, uses, last_used_at_unix, capabilities_json) VALUES (?, ?, ?, ?, ?, ?, 0, NULL, ?)" { return Plan.TokenInsert; }
    if sql == "SELECT id, name, created_at_unix, expires_at_unix, max_uses, uses, last_used_at_unix, capabilities_json FROM deploy_tokens ORDER BY created_at_unix DESC" { return Plan.TokenList; }
    if sql == "SELECT id, name, created_at_unix, expires_at_unix, max_uses, uses, last_used_at_unix, capabilities_json FROM deploy_tokens WHERE id = ?" { return Plan.TokenGet; }
    if sql == "DELETE FROM deploy_tokens WHERE id = ?" { return Plan.TokenDelete; }
    if sql == "SELECT id, expires_at_unix, max_uses, uses, capabilities_json FROM deploy_tokens WHERE token_hash = ?" { return Plan.TokenFind; }
    if sql == "UPDATE deploy_tokens SET uses = uses + 1, last_used_at_unix = ? WHERE id = ? AND (max_uses IS NULL OR uses < max_uses)" { return Plan.TokenUse; }
    if sql == "DELETE FROM active_deployments WHERE worker_name = ?" { return Plan.Undeploy; }
    if sql == "DELETE FROM active_deployments WHERE EXISTS (SELECT 1 FROM deployments d WHERE d.deployment_id = active_deployments.deployment_id AND d.worker_name = active_deployments.worker_name AND d.temporary = 1 AND d.expires_at_ms <= ?)" { return Plan.Expire; }
    if sql == "SELECT d.worker_name, d.deployment_id, d.created_at_ms, CASE WHEN a.deployment_id = d.deployment_id THEN 1 ELSE 0 END, d.temporary, d.expires_at_ms FROM deployments d LEFT JOIN active_deployments a ON a.worker_name = d.worker_name WHERE d.worker_name = ? ORDER BY d.created_at_ms DESC" { return Plan.ListWorker; }
    if sql == "SELECT d.worker_name, d.deployment_id, d.created_at_ms, CASE WHEN a.deployment_id = d.deployment_id THEN 1 ELSE 0 END, d.temporary, d.expires_at_ms FROM deployments d LEFT JOIN active_deployments a ON a.worker_name = d.worker_name ORDER BY d.created_at_ms DESC" { return Plan.ListAll; }
    if sql == "SELECT item_key,value FROM memory_state WHERE worker=? AND binding=? AND entity_key=? AND deleted=0 AND item_key>=?4 AND item_key<(?4||x'ff') ORDER BY item_key" { return Plan.Prefix; }
    return Plan.Invalid;
}

// Explicit, synchronous read burst on this serialized executor. Never
// infer a request boundary from SQL text or keep marks across idle time.
// The ordinary 22 imports continue to work without opting in.
const READ_BUDGET: i64 = 2048;
var scoped_reads: i64 = -1;

// A token is private to this executor. A generation change must clean
// the old token before admitting a new request. No cross-thread calls.
var read_generation: i64 = 0;
var read_token: i64 = 0;
var read_failed: bool = false;
// Nonzero only during the opt-in DD ensure_state_shard sequence.
// The DB handle is also its non-recycled owner generation.
var startup_db: i64 = 0;
const STARTUP_STEPS: i64 = 11;

fn begin_shard_v1(db: i64) -> i64 {
    let i = owner(db);
    if i < 0 || scoped_reads >= 0 || pool[i].target != sqlite::Target.Shard
        || pool[i].active || pool[i].stmt != 0 || pool[i].reader.pinned { return -1; }
    // Compact catalogs and migrations keep the independent statement path.
    if !pager_linux::large_base(pool[i].reader.db) { return 0; }
    let token = begin_reads_v1(db);
    if token <= 0 { return -1; }
    startup_db = db;
    scoped_reads = STARTUP_STEPS;
    return token;
}

fn shard_step(p: Plan, left: i64) -> bool {
    return match left {
        11,9,8,7,6,5 => p == Plan.CheckShard,
        10 => p == Plan.Seed,
        4 => p == Plan.Floor,
        3 => p == Plan.MaxKv,
        2 => p == Plan.MaxMemory,
        1 => p == Plan.MaxMeta,
        _ => false,
    };
}

fn end_shard_v1(db: i64, token: i64, publish: bool) -> i64 {
    if db <= 0 || startup_db != db || token != read_token { return -1; }
    startup_db = 0;
    return end_reads_v1(db,token,publish && scoped_reads == 0);
}

fn begin_reads_v1(generation: i64) -> i64 {
    if generation <= 0 || scoped_reads >= 0 { return -1; }
    for i in pool.len {
        if pool[i].stmt != 0 || pool[i].active || pool[i].reader.pinned { return -1; }
    }
    let token = issue();
    if token <= 0 { return -1; }
    read_token = token;
    read_generation = generation;
    read_failed = false;
    scoped_reads = READ_BUDGET;
    return token;
}

fn drop_prefix(c: Connection&) -> bool {
    c.prefix.proof.slot = 0;
    if pager_linux::release_pin(c.reader) { return true; }
    close(c.db);
    return false;
}

// 1 permits delivery. 0 drained and discarded. -1 means mismatch
// (leave the current owner untouched) or release failure (fail closed).
fn end_reads_v1(generation: i64, token: i64, deliver: bool) -> i64 {
    if startup_db != 0 || scoped_reads < 0 || token != read_token || generation != read_generation { return -1; }
    scoped_reads = -1;
    read_token = 0;
    read_generation = 0;
    var ok = deliver && !read_failed;
    var released = true;
    for i in pool.len {
        if pool[i].stmt != 0 {
            if !finish_on(pool[i].db,pool[i].stmt) { released = false; }
            ok = false;
        }
        if pool[i].prefix.proof.slot != 0 && !drop_prefix(pool[i]) { released = false; }
    }
    if !released { return -1; }
    return if ok { 1 } else { 0 };
}

fn scoped_plan(p: Plan) -> bool {
    return kv_projection(p) || p == Plan.MemoryVersion
        || p == Plan.Point || p == Plan.Items || p == Plan.Get || p == Plan.Prefix;
}

fn done_read(c: Connection&) -> bool {
    return (scoped_reads >= 0 && c.prefix.proof.slot != 0 && c.step != Step.Error)
        || drop_prefix(c);
}

fn prepare(id: i64, sql: const u8[:]) -> i64 {
    let i = owner(id);
    if i < 0 || pool[i].stmt != 0 { return -1; }
    let p = plan(sql);
    if p == Plan.Invalid { return -1; }
    if scoped_reads >= 0 {
        if startup_db != 0 {
            if id != startup_db || read_failed || !shard_step(p,scoped_reads) { return -1; }
        } else if scoped_reads == 0 || !scoped_plan(p) || pool[i].target != sqlite::Target.Shard { return -1; }
        scoped_reads -= 1;
    }
    let target = pool[i].target;
    if (p == Plan.CheckShard || p == Plan.Seed) && target != sqlite::Target.Shard { return -1; }
    if (p == Plan.CheckCache || p == Plan.CacheRead || cache_write(p)) && target != sqlite::Target.Cache { return -1; }
    if target == sqlite::Target.Cache && p != Plan.Wal && p != Plan.SetFull && p != Plan.SetForeign
        && p != Plan.Full && p != Plan.Foreign && p != Plan.CheckCache && p != Plan.CacheRead && !cache_write(p) { return -1; }
    if p == Plan.CheckCatalog && target != sqlite::Target.None && target != sqlite::Target.Control { return -1; }
    if (p == Plan.Undeploy || p == Plan.Expire || token_write(p)) && (!pool[i].writable
        || (target != sqlite::Target.None && target != sqlite::Target.Control)) { return -1; }
    if pool[i].active {
        if pool[i].write_slot < 0 { return -1; }
        if p != Plan.Commit && p != Plan.Rollback {
            if writes[pool[i].write_slot].control {
                if p != Plan.History && p != Plan.Activate { return -1; }
            } else if memory_statement(p) {
                if writes[pool[i].write_slot].window || writes[pool[i].write_slot].count != 0 { return -1; }
            } else if writes[pool[i].write_slot].raw.slot >= 0 || (p != Plan.Reserve && p != Plan.Upsert && p != Plan.Floor) { return -1; }
        }
        if pool[i].failed && p != Plan.Rollback && p != Plan.Undo { return -1; }
    } else {
        if (p == Plan.Begin || p == Plan.Activate) && !pool[i].writable { return -1; }
        if (memory_statement(p) && p != Plan.Saved && p != Plan.MemoryVersion)
            || p == Plan.History || p == Plan.Reserve || p == Plan.Upsert || p == Plan.Commit || p == Plan.Rollback { return -1; }
    }
    let token = issue();
    if token < 0 { return -1; }
    let projection = loan_result(token);
    if projection < 0 { return -1; }
    recent = i;
    pool[i].projection = projection;
    pool[i].stmt = token;
    pool[i].plan = p;
    pool[i].width = projection_width(p);
    pool[i].step = Step.Ready;
    return token;
}

fn finish_on(db: i64, stmt: i64) -> bool {
    let i = owner(db);
    if i < 0 || stmt <= 0 || pool[i].stmt != stmt { return false; }
    if scoped_reads >= 0 && (pool[i].step == Step.Error
        || (startup_db != 0 && pool[i].step != Step.Done)) { read_failed = true; }
    release_result(pool[i]);
    pool[i].stmt = 0;
    if pool[i].active && (memory_statement(pool[i].plan) || pool[i].plan == Plan.Reserve || pool[i].plan == Plan.Upsert
        || pool[i].plan == Plan.History || pool[i].plan == Plan.Activate)
        && pool[i].step != Step.Done { pool[i].failed = true; }
    // Only slots addressable by this plan can have been bound. Rebinding
    // assigns a whole Parameter and never leaves the old text behind.
    for j in parameters(pool[i].plan) {
        let n = pool[i].params[j].length;
        if n > 0 && n <= 4096 { pool[i].params[j].text[..n].move_from(pager_linux::ZERO_BLOCK[..n]); }
        pool[i].params[j].tag = -1;
        pool[i].params[j].length = -1;
        pool[i].params[j].number = 0;
    }
    pool[i].plan = Plan.Invalid;
    pool[i].width = 0;
    pool[i].value = 0;
    pool[i].blob_len = 0;
    if !pool[i].active && !done_read(pool[i]) { return false; }
    return true;
}

fn close(db: i64) {
    let i = owner(db);
    if i < 0 { return; }
    if scoped_reads >= 0 { read_failed = true; }
    release_result(pool[i]);
    pool[i].stmt = 0;
    forget_writer(db);
    release_pending(pool[i]);
    pool[i].db = 0;
    let _ = pager_linux::end_read(pool[i].observer.reader);
    let _ = pager_linux::end_read(pool[i].reader);
    let _ = linux::close(pool[i].dir);
    pool[i] = Connection {};
}

fn parameters(p: Plan) -> i64 {
    if p == Plan.TokenInsert { return 7; }
    if p == Plan.TokenGet || p == Plan.TokenFind || p == Plan.TokenDelete { return 1; }
    if p == Plan.TokenUse || p == Plan.Bump { return 2; }
    if p == Plan.StateDelete || p == Plan.Meta { return 4; }
    if p == Plan.Receipt { return 6; }
    if p == Plan.StatePut { return 7; }
    if p == Plan.Effect { return 9; }
    if p == Plan.KvList || p == Plan.KvFromPrefix || p == Plan.KvAfterPrefix { return 5; }
    if p == Plan.KvFrom || p == Plan.KvAfter { return 4; }
    if p == Plan.KvTuple || p == Plan.KvEncoded { return 3; }
    if p == Plan.Saved || p == Plan.Point || p == Plan.Get || p == Plan.Prefix { return 4; }
    if p == Plan.Reserve || p == Plan.Match { return 2; }
    if p == Plan.CacheRead || p == Plan.CacheDelete { return 2; }
    if p == Plan.CachePut { return 8; }
    if p == Plan.CacheExpire { return 3; }
    if p == Plan.Upsert { return 7; }
    if p == Plan.History { return 10; }
    if p == Plan.Undeploy || p == Plan.Expire { return 1; }
    if p == Plan.Activate { return 3; }
    if p == Plan.Detail || p == Plan.RollbackSource || p == Plan.ListWorker { return 1; }
    return if p == Plan.Items || p == Plan.Snapshot || p == Plan.MemoryVersion || p == Plan.KvValue { 3 } else { 0 };
}

fn parameter_slot(stmt: i64, index: i64) -> i64 {
    let i = borrower(stmt);
    if i < 0 || pool[i].step != Step.Ready
        || index < 1 || index > parameters(pool[i].plan) { return -1; }
    return i;
}

fn project_saved(c: Connection&, db: sqlite::Database, out: Projection&) -> i64 {
    out.offset = 0;
    out.used = 0;
    out.count = 0;
    for i in 4 { if c.params[i].tag != 3 { return -1; } }
    let key = sqlite::Key { c.params[0].text[..c.params[0].length],
        c.params[1].text[..c.params[1].length], c.params[2].text[..c.params[2].length] };
    var row = sqlite::Row {};
    let hit = sqlite::memory_lookup(db,9,key,c.params[3].text[..c.params[3].length],row);
    if hit != 1 { return hit; }
    return if project(out,row,4) { 1 } else { -1 };
}

// During first open a peer can publish a new schema between sampling
// the two header copies and taking a reader slot. Stabilize that handoff
// only for the startup statements. Never wait or promote while holding it.
fn statement_pin(c: Connection&) -> pager_linux::Pin {
    let startup = c.target != sqlite::Target.None && c.plan != Plan.CacheRead;
    if startup {
        let rc = linux::lock_shared(c.reader.shm,pager_linux::WAL_WRITE,2);
        if rc != 0 { return if linux::lock_busy(rc) { pager_linux::Pin.Busy } else { pager_linux::Pin.Refused }; }
    }
    let pin = if pager_linux::index_header(c.reader.region,c.reader.header[..],-1,startup) {
        pager_linux::pin_slot(c.reader,true,true,false,startup)
    } else { pager_linux::changed_header(c.reader,true,false) };
    if startup && linux::unlock(c.reader.shm,pager_linux::WAL_WRITE,2) != 0 {
        close(c.db);
        return pager_linux::Pin.Refused;
    }
    return pin;
}

fn maximum(p: Plan) -> bool {
    return p == Plan.MaxKv || p == Plan.MaxMemory || p == Plan.MaxMeta;
}

fn pin_image(c: Connection&,image: u8[>..]&) -> i64 {
    var wait = pager_linux::BusyWait {};
    loop {
        let pin = statement_pin(c);
        if pin == pager_linux::Pin.Pinned {
            c.reader.pinned = true;
            if pager_linux::large_snapshot(c.reader) { return -1; }
            let status = pager_linux::copy_compact(c.reader,image,false);
            if status == pager_linux::Snapshot.Ready { break; }
            if status == pager_linux::Snapshot.UnlockFailed {
                close(c.db);
                return -1;
            }
            if status != pager_linux::Snapshot.Busy { return -1; }
        } else if pin != pager_linux::Pin.Busy { return -1; }
        // A failed confirmation can hold either an exclusive or a shared
        // reader byte. Neither may survive into the wait or the next scan.
        if !pager_linux::release_pin(c.reader) {
            close(c.db);
            return -1;
        }
        if !pager_linux::busy_delay(wait) { return -2; }
    }
    return 0;
}

// Compare one surviving key and its revision against the same committed
// floor. A match describes visible bytes only. It cannot establish which
// writer produced them or authorize a retry after losing a completion.
enum Evidence { Unavailable, Prior, Published, Diverged, Retained }
struct Revision {
    floor: i64,
    version: i64,
    value: const u8[:],
    encoding: const u8[:],
}

fn matches(expected: Revision, floor: i64, version: i64,
           value: const u8[:], encoding: const u8[:]) -> bool {
    return expected.floor == floor && expected.version == version
        && expected.value == value && expected.encoding == encoding;
}

// A live WAL index can lag a synced commit when a writer dies before
// publication. Freeze the writer while checking the physical end. Even
// preallocated space or a torn frame makes attribution unsafe here.
fn evidence_image(id: i64, image: u8[>..]&) -> bool {
    let i = owner(id);
    if i < 0 || pool[i].stmt != 0 || pool[i].active || pool[i].observer.pending != 0
        || pool[i].observer.failed || pool[i].target != sqlite::Target.None
        || linux::lock_shared(pool[i].reader.shm,pager_linux::WAL_WRITE,1) != 0 { return false; }
    let rc = pin_image(pool[i],image);
    if owner(id) != i { return false; }
    let mx: i64 = binary::u32le(pool[i].reader.header[..],16);
    let exact = rc == 0 && (if mx == 0 { pager_linux::empty_extent(pool[i].reader) }
        else { pager_linux::exact_length(pool[i].reader,mx) });
    let released = pager_linux::release_pin(pool[i].reader);
    if linux::unlock(pool[i].reader.shm,pager_linux::WAL_WRITE,1) != 0 || !released {
        close(id);
        return false;
    }
    return exact;
}

// Hold both guards through comparison. A close may compact the shared
// projection arena, so retire the handle only after consuming all borrows.
fn pinned_evidence(c: Connection&, k: sqlite::Key, prior: Revision, published: Revision) -> Evidence {
    if !pager_linux::index_header(c.reader.region,c.reader.header[..])
        || pager_linux::pin_slot(c.reader,true,true) != pager_linux::Pin.Pinned { return Evidence.Unavailable; }
    c.reader.pinned = true;
    let mx: i64 = binary::u32le(c.reader.header[..],16);
    if !(if mx == 0 { pager_linux::empty_extent(c.reader) }
        else { pager_linux::exact_length(c.reader,mx) }) { return Evidence.Unavailable; }
    var w = pager_linux::Window { db: c.reader.db, wal: c.reader.log, .. };
    if !pager_linux::pinned_window(w,c.reader,sqlite::Target.Shard) { return Evidence.Unavailable; }
    let floor = pager_linux::window_floor(w);
    let key = sqlite::IndexKey { parts: [k.worker,k.binding,k.key,""], arity: 3, rowid: 0, slot: 0 };
    var loc = pager_linux::Location {};
    var row = sqlite::Row {};
    let hit = pager_linux::locate(w,key,loc,row);
    if floor < 0 || hit < 0 { return Evidence.Unavailable; }
    if hit == 0 || row.values[5].integer != 0 { return Evidence.Diverged; }
    let version = row.values[6].integer;
    if version < 0 || version > floor { return Evidence.Unavailable; }
    let value = sqlite::bytes(row,row.values[3]);
    let encoding = sqlite::bytes(row,row.values[4]);
    if matches(prior,floor,version,value,encoding) { return Evidence.Prior; }
    if matches(published,floor,version,value,encoding) { return Evidence.Published; }
    return Evidence.Diverged;
}

fn reconcile(id: i64, key: sqlite::Key, prior: Revision, published: Revision) -> Evidence {
    let i = owner(id);
    if prior.version < 0 || prior.version > prior.floor || prior.floor >= published.version
        || published.version > published.floor || i < 0 || pool[i].stmt != 0 || pool[i].active
        || pool[i].observer.pending != 0 || pool[i].observer.failed || pool[i].target != sqlite::Target.None
        || linux::lock_shared(pool[i].reader.shm,pager_linux::WAL_WRITE,2) != 0 { return Evidence.Unavailable; }
    let evidence = pinned_evidence(pool[i],key,prior,published);
    let released = pager_linux::release_pin(pool[i].reader);
    if linux::unlock(pool[i].reader.shm,pager_linux::WAL_WRITE,2) != 0 || !released {
        close(id);
        return Evidence.Unavailable;
    }
    return evidence;
}

// Only consecutive, newly allocated revisions for a known group of
// idempotent commands can be reconciled this way. Unrelated traffic,
// missing keys or different results never authorize replay.
struct SavedCommand {
    entity: sqlite::Key,
    token: const u8[:],
    result: const u8[:],
}

fn reconcile_group(id: i64, before: i64, commands: const SavedCommand[:]) -> Evidence {
    var image: u8[>..] = [];
    if commands.len < 1 || commands.len > 8 || before < 0 || before > 9223372036854775807-commands.len
        || !evidence_image(id,image) { return Evidence.Unavailable; }
    let db,err = sqlite::parse_header(image[..],true);
    if err.len != 0 || !sqlite::shard_layout(db) { return Evidence.Unavailable; }
    let floor = sqlite::persisted_floor(db);
    if floor < 0 { return Evidence.Unavailable; }
    // Later writers may advance the shared floor without replacing a
    // command. In that case only a complete match of the original
    // revisions and saved results is evidence. Never infer a prior state.
    let last = before+commands.len;
    if floor != before && floor < last { return Evidence.Diverged; }
    for cmd,i in commands {
        if cmd.token.len == 0 { return Evidence.Unavailable; }
        for other in commands[..i] {
            if other.token == cmd.token && other.entity.worker == cmd.entity.worker
                && other.entity.binding == cmd.entity.binding && other.entity.key == cmd.entity.key {
                return Evidence.Unavailable;
            }
        }
        var row = sqlite::Row {};
        let found = sqlite::memory_lookup(db,9,cmd.entity,cmd.token,row);
        if found < 0 { return Evidence.Unavailable; }
        if floor == before {
            if found != 0 { return Evidence.Diverged; }
        } else if found != 1 || row.values[5].integer != before+i+1
            || sqlite::bytes(row,row.values[4]) != cmd.result { return Evidence.Diverged; }
    }
    if floor == before { return Evidence.Prior; }
    return if floor == last { Evidence.Published } else { Evidence.Retained };
}

fn bound_key(c: const Connection&, cache: bool) -> sqlite::IndexKey {
    let a = c.params[0].text[..c.params[0].length];
    let b = c.params[1].text[..c.params[1].length];
    let d = if cache { "" } else { c.params[2].text[..c.params[2].length] };
    return sqlite::IndexKey { parts: [a,b,d,""], arity: if cache { 2 } else { 3 }, rowid: 0, slot: 0 };
}

fn window_query(c: Connection&, w: pager_linux::Window&) -> i64 {
    let cache = w.target == sqlite::Target.Cache;
    if c.plan == Plan.Wal { return if pager_linux::admit_memory(w) { 1 } else { -1 }; }
    // A real INSERT belongs to the write path. During the unit accept
    // ON CONFLICT DO NOTHING only on a verified existing singleton.
    if startup_db != 0 && c.plan == Plan.Seed && pager_linux::window_floor(w) < 0 { return -1; }
    if (cache && c.plan == Plan.CheckCache) || (!cache && (c.plan == Plan.CheckShard || c.plan == Plan.Seed)) {
        c.changes = 0;
        return 0;
    }
    if !cache && (c.plan == Plan.Floor || maximum(c.plan)) {
        if c.plan == Plan.Floor { c.value = pager_linux::window_floor(w); }
        else {
            let root = if c.plan == Plan.MaxKv { 3 } else if c.plan == Plan.MaxMemory { 5 } else { 7 };
            let col = if root == 3 { 6 } else if root == 5 { 7 } else { 3 };
            c.value = pager_linux::window_max(w,root,col);
        }
        return if c.value < 0 { -1 } else { 1 };
    }
    if !cache && (kv_projection(c.plan) || c.plan == Plan.MemoryVersion
        || c.plan == Plan.Point || c.plan == Plan.Get || c.plan == Plan.Prefix || c.plan == Plan.Snapshot || c.plan == Plan.Items) {
        return indexed_read(c,w,results[c.projection]);
    }
    if c.plan != (if cache { Plan.CacheRead } else { Plan.KvValue }) { return -1; }
    let arity = if cache { 2 } else { 3 };
    for i in arity {
        if (c.params[i].tag != 3 && (cache || c.params[i].tag != 1)) || c.params[i].length < 0 || c.params[i].length > c.params[i].text.len {
            return if cache { -1 } else { 0 };
        }
    }
    if !cache {
        var blen: i64 = 0;
        let hit = pager_linux::locate_kv_blob(w,bound_key(c,false),c.blob[..],blen);
        if hit != 1 { return hit; }
        c.blob_len = blen;
        return 1;
    }
    var row = sqlite::Row {};
    var loc = pager_linux::Location {};
    let hit = pager_linux::locate(w,bound_key(c,true),loc,row);
    if hit != 1 { return hit; }
    return cache_columns(results[c.projection],row);
}

// Linux x64 stat layout and open flags match linux.file. Read each
// fresh descriptor and its still-open peer exactly once. The first
// 16 bytes encode st_dev and st_ino. Never lend a descriptor or retain
// these observations across a statement, including a failed close.
fn named_sample(dir: const linux::Directory&, path: const u8[:], original: const linux::File&, raw: u8[:]) -> bool {
    if dir.handle <= 0 || !linux::leaf(path) || original.handle <= 0 || raw.len != 144 { return false; }
    let fd = linux::open_at(path,dir.handle-1,0x20800); // O_RDONLY | O_NOFOLLOW | O_NONBLOCK
    if fd < 0 { return false; }
    var f = linux::File { handle: fd+1 };
    var fresh: u8[144] = [0;144];
    let ok = linux::read_at_op(fresh[..],fd,0,3) == fresh.len
        && (binary::u32le(fresh[..],24)&0xf000) == 0x8000
        && linux::read_at_op(raw,original.handle-1,0,3) == raw.len
        && (binary::u32le(raw,24)&0xf000) == 0x8000 && fresh[..16] == raw[..16];
    return linux::close(f) == 0 && ok;
}

// Keep name failure (fatal) distinct from a publication miss (repin).
// All three files are reopened under the same directory and guards as
// names_match. Only the startup experiment uses the consolidated checks.
fn sample_names(c: const Connection&, db: u8[:], wal: u8[:]) -> bool {
    let name = c.name[..c.name_len];
    if !pager_linux::journal_absent(c.dir,name) || !named_sample(c.dir,name,c.reader.db,db) { return false; }
    var path: u8[255] = [0;255];
    path[..name.len].move_from(name);
    path[name.len..name.len+4].move_from("-wal");
    if !named_sample(c.dir,path[..name.len+4],c.reader.log,wal) { return false; }
    path[name.len..name.len+4].move_from("-shm");
    var shm: u8[144] = [0;144];
    return named_sample(c.dir,path[..name.len+4],c.reader.shm,shm[..]);
}

fn guarded_restore(c: const Connection&, w: pager_linux::Window&) -> bool, bool {
    if startup_db == 0 {
        let named = names_match(c);
        return named, named && pager_linux::restore_prefix(c.prefix,w,c.reader);
    }
    var db: u8[144] = [0;144];
    var wal: u8[144] = [0;144];
    if !sample_names(c,db[..],wal[..]) { return false,false; }
    let size,ok = binary::read_i64le(db[..],48);
    var stamp: u8[56] = [0;56];
    let mx: i64 = binary::u32le(c.reader.header[..],16);
    return true, ok && c.reader.slot >= 1 && c.reader.slot <= 4 && mx >= 1 && mx <= pager_linux::PREFIX_FRAMES
        && pager_linux::matching_mark(c.prefix.proof,c.reader)
        && pager_linux::copy_stamp(wal[..],mx,stamp[..])
        && pager_linux::verified_pin(c.prefix.proof,c.reader,size,stamp[..],true)
        && pager_linux::restore_directory(c.prefix,w);
}

fn read_window(c: Connection&) -> i64 {
    if c.prefix.proof.slot != 0 {
        // Preserve statement_pin's writer contention behavior even on
        // hits. Hold just CKPT while materializing the fresh result.
        let rc = linux::lock_shared(c.reader.shm,pager_linux::WAL_WRITE,2);
        if rc == 0 {
            var w = pager_linux::Window { db: c.reader.db, wal: c.reader.log, .. };
            let named,hit = guarded_restore(c,w);
            if linux::unlock(c.reader.shm,pager_linux::WAL_WRITE,1) != 0 { close(c.db); return -1; }
            var status = -1;
            if hit && pager_linux::checked_catalog(w,c.target,c.catalog) { status = window_query(c,w); }
            if linux::unlock(c.reader.shm,pager_linux::WAL_CKPT,1) != 0 { close(c.db); return -1; }
            if !named { close(c.db); return -1; }
            if hit { return status; }
        } else if !linux::lock_busy(rc) { return -1; }
        if !drop_prefix(c) { return -1; }
    }
    var wait = pager_linux::BusyWait {};
    loop {
        let pin = statement_pin(c);
        if pin == pager_linux::Pin.Pinned {
            c.reader.pinned = true;
            let guarded = c.reader.slot != 0;
            let rc = if guarded { linux::lock_shared(c.reader.shm,pager_linux::WAL_CKPT,1) } else { 0 };
            if rc == 0 {
                if (c.plan == Plan.Floor || c.plan == Plan.KvValue) && c.target == sqlite::Target.None
                    && c.catalog.kind == sqlite::Target.Shard && scoped_reads < 0 {
                    if !guarded {
                        var info = linux::FileStat {};
                        if linux::stat(c.reader.db,info) == 0 && info.size >= 16384
                            && info.size <= pager_linux::WINDOW_LIMIT*4096 && info.size%4096 == 0 {
                            let pages = info.size/4096;
                            let hdr_pages: i64 = binary::u32le(c.reader.header[..],20);
                            if hdr_pages == 0 || hdr_pages == pages {
                                if c.plan == Plan.Floor {
                                    let direct = pager_linux::read_floor_direct(c.reader,c.catalog,word_reader,pages);
                                    if direct >= 0 {
                                        c.value = direct;
                                        return 1;
                                    }
                                } else if (c.params[0].tag == 3 || c.params[0].tag == 1) && c.params[0].length >= 0 && c.params[0].length <= c.params[0].text.len
                                    && (c.params[1].tag == 3 || c.params[1].tag == 1) && c.params[1].length >= 0 && c.params[1].length <= c.params[1].text.len
                                    && (c.params[2].tag == 3 || c.params[2].tag == 1) && c.params[2].length >= 0 && c.params[2].length <= c.params[2].text.len {
                                    var blen: i64 = 0;
                                    let direct = pager_linux::read_kv_direct(c.reader,c.catalog,word_reader,pages,bound_key(c,false),c.blob[..],blen);
                                    if direct >= 0 {
                                        c.blob_len = blen;
                                        return direct;
                                    }
                                }
                            }
                        }
                    } else {
                        let mx: i64 = binary::u32le(c.reader.header[..],16);
                        if mx >= 1 && mx <= 64 {
                            if c.plan == Plan.Floor {
                                let direct = pager_linux::read_floor_wal_direct(c.reader,c.catalog,word_reader,mx);
                                if direct >= 0 {
                                    if linux::unlock(c.reader.shm,pager_linux::WAL_CKPT,1) != 0 { close(c.db); return -1; }
                                    c.value = direct;
                                    return 1;
                                }
                            } else if (c.params[0].tag == 3 || c.params[0].tag == 1) && c.params[0].length >= 0 && c.params[0].length <= c.params[0].text.len
                                && (c.params[1].tag == 3 || c.params[1].tag == 1) && c.params[1].length >= 0 && c.params[1].length <= c.params[1].text.len
                                && (c.params[2].tag == 3 || c.params[2].tag == 1) && c.params[2].length >= 0 && c.params[2].length <= c.params[2].text.len {
                                var blen: i64 = 0;
                                let direct = pager_linux::read_kv_wal_direct(c.reader,c.catalog,word_reader,mx,bound_key(c,false),c.blob[..],blen);
                                if direct >= 0 {
                                    if linux::unlock(c.reader.shm,pager_linux::WAL_CKPT,1) != 0 { close(c.db); return -1; }
                                    c.blob_len = blen;
                                    return direct;
                                }
                            }
                        }
                    }
                }
                var w = pager_linux::Window { db: c.reader.db, wal: c.reader.log, allow_batch_cache: c.target == sqlite::Target.None && scoped_reads < 0, .. };
                var before: u8[56] = [0;56];
                let candidate = scoped_reads >= 0 && guarded && pager_linux::wal_stamp(c.reader,before[..]);
                let ready = pager_linux::read_query(w,c.reader,c.target,c.catalog,word_reader,candidate);
                let status = if ready { window_query(c,w) } else { -1 };
                if status >= 0 && candidate { pager_linux::remember_prefix(c.prefix,w,c.reader,before[..]); }
                if guarded && linux::unlock(c.reader.shm,pager_linux::WAL_CKPT,1) != 0 { close(c.db); return -1; }
                return status;
            }
            if !linux::lock_busy(rc) { return -1; }
        } else if pin != pager_linux::Pin.Busy { return -1; }
        if !pager_linux::release_pin(c.reader) { close(c.db); return -1; }
        if !pager_linux::busy_delay(wait) { return -2; }
    }
}

fn read(c: Connection&) -> i64 {
    // Never pass a retained mark into pin_image, migration or a writer.
    if startup_db != 0 { return read_window(c); }
    if c.plan == Plan.CacheRead || c.plan == Plan.KvValue || kv_projection(c.plan)
        || (c.plan == Plan.Floor && c.catalog.kind == sqlite::Target.Shard && c.target == sqlite::Target.None)
        || c.plan == Plan.Point || c.plan == Plan.Get || c.plan == Plan.Prefix || c.plan == Plan.Snapshot || c.plan == Plan.Items || c.plan == Plan.MemoryVersion
        || linux::load_acquire(c.reader.region,20) > sqlite::MAX_PAGER_PAGES
        || pager_linux::large_base(c.reader.db) {
        return read_window(c);
    }
    var image: u8[>..] = [];
    let rc = pin_image(c,image);
    if rc != 0 { return rc; }
    let db, err = sqlite::parse_header(image[..],true,c.target != sqlite::Target.None);
    if err.len != 0 { return -1; }
    if c.target != sqlite::Target.None {
        if !sqlite::catalog_prefix(db,c.target) { return -1; }
        if c.plan == Plan.Wal { return 1; }
        let ddl = c.plan == Plan.CheckCatalog || c.plan == Plan.CheckCache || c.plan == Plan.CheckShard;
        if db.pages < sqlite::root_count(c.target) {
            if !ddl || !pager_linux::release_pin(c.reader) { return -1; }
            return migrate(c);
        }
        if ddl || c.plan == Plan.Seed { c.changes = 0; return 0; }
        if c.target == sqlite::Target.Cache { return -1; }
    }
    if c.plan == Plan.Saved {
        if !sqlite::shard_layout(db) { return -1; }
        return project_saved(c,db,results[c.projection]);
    }
    if sqlite::control_layout(db) {
        if c.plan == Plan.Wal { return 1; }
        if c.plan == Plan.CheckCatalog { return 0; }
        if projection_width(c.plan) == 0 { return -1; }
        return project_control(c,db,results[c.projection]);
    }
    if c.plan == Plan.CheckCatalog || projection_width(c.plan) != 0 { return -1; }
    if !sqlite::shard_layout(db) { return -1; }
    if maximum(c.plan) {
        let root = if c.plan == Plan.MaxKv { 3 } else if c.plan == Plan.MaxMemory { 5 } else { 7 };
        let col = if root == 3 { 6 } else if root == 5 { 7 } else { 3 };
        c.value = sqlite::max_revision(db,root,col);
        if c.value < 0 { return -1; }
    }
    if c.plan == Plan.Floor {
        c.value = sqlite::persisted_floor(db);
        if c.value < 0 { return -1; }
    }
    return 1;
}

fn advance(c: Connection&) -> i64 {
    if c.step == Step.Row {
        let width = c.width;
        if width != 0 {
            results[c.projection].offset += width;
            if results[c.projection].offset < results[c.projection].count { return 1; }
        }
        c.value = 0;
        c.blob_len = 0;
        c.step = Step.Done;
        if !c.active && !done_read(c) { return -1; }
        return 0;
    }
    if c.step != Step.Ready { return -1; }
    c.step = Step.Error;
    if c.plan == Plan.Undeploy || c.plan == Plan.Expire || token_write(c.plan) {
        let rc = control_mutation(c);
        if rc == 0 { c.step = Step.Done; }
        return rc;
    }
    if cache_write(c.plan) {
        let rc = cache_mutation(c);
        if rc == 0 { c.step = Step.Done; }
        return rc;
    }
    if c.plan == Plan.Activate && !c.active {
        if !ensure_pending(c) { return -1; }
        let rc = activate(c,writes[c.write_slot]);
        if rc == 0 { c.step = Step.Done; }
        return rc;
    }
    if c.active || c.plan == Plan.Begin {
        if !ensure_pending(c) { return -1; }
        let status = execute(c,writes[c.write_slot]);
        if status == 0 { c.step = Step.Done; }
        if status == 1 { c.step = Step.Row; }
        return status;
    }
    if c.plan == Plan.SetFull { c.sync = 2; c.step = Step.Done; return 0; }
    if c.plan == Plan.SetForeign { c.foreign = true; c.step = Step.Done; return 0; }
    if c.plan == Plan.Full { c.value = c.sync; }
    else if c.plan == Plan.Foreign { c.value = if c.foreign { 1 } else { 0 }; }
    else {
        let status = read(c);
        if status < 0 { return status; }
        if status == 0 {
            c.step = Step.Done;
            if !c.active && !done_read(c) { return -1; }
            return 0;
        }
    }
    c.step = Step.Row;
    return 1;
}

fn row(stmt: i64, col: i64) -> i64 {
    let i = borrower(stmt);
    if i < 0 || pool[i].step != Step.Row { return -1; }
    let width = pool[i].width;
    if width != 0 { return if col >= 0 && col < width { i } else { -1 }; }
    if col != 0 && (col != 1 || (pool[i].plan != Plan.Point && pool[i].plan != Plan.Get)) { return -1; }
    return i;
}

// SQLite's byte view of the current text or non-negative integer.
fn bytes(i: i64, out: u8[:]) -> i64 {
    if pool[i].plan == Plan.Wal {
        out[0] = 119; out[1] = 97; out[2] = 108;
        return 3;
    }
    var v = pool[i].value;
    var n: i64 = 0;
    loop {
        out[n] = (48 + v%10) as u8;
        n += 1;
        v /= 10;
        if v == 0 { break; }
    }
    for j in (n/2) {
        let a = out[j];
        out[j] = out[n-1-j];
        out[n-1-j] = a;
    }
    return n;
}

// The index seek owns the lower bound. Stop at the upper bound before
// loading a table row. DD merges ordered results across shards.
fn range_rows(w: pager_linux::Window&, out: Projection&, key: sqlite::IndexKey,
              exclusive: bool, limit: i64, plan: Plan, upper: const u8[:] = "") -> i64 {
    let memory = key.arity == 4;
    let root = if memory { 5 } else { 3 };
    var loc = pager_linux::Location { table: root, .. };
    let hit = pager_linux::index_seek(w,key,loc);
    if hit < 0 { return -1; }
    var idx = sqlite::Row {};
    var row = sqlite::Row {};
    var emitted = 0;
    var skip = exclusive && hit == 1;
    // Bound visits even if a corrupt branch aliases an earlier subtree.
    var remaining = w.pages*512;
    while emitted < limit {
        if remaining <= 0 { return -1; }
        remaining -= 1;
        let rc = pager_linux::next_key(w,loc.keys,key.arity,idx);
        if rc < 0 { return -1; }
        if rc == 0 { break; }
        if skip { skip = false; continue; }
        for i in (key.arity-1) {
            if sqlite::bytes(idx,idx.values[i]) != key.parts[i] { return if out.count > 0 { 1 } else { 0 }; }
        }
        if plan == Plan.KvFromPrefix || plan == Plan.KvAfterPrefix {
            // For a valid UTF-8 key, prefix || FF sorts above every
            // extension of prefix and below every subsequent prefix.
            let k = sqlite::bytes(idx,idx.values[2]);
            if !sqlite::byte_less(k,upper) && (k.len < upper.len || k[..upper.len] != upper) { break; }
        }
        if plan == Plan.Prefix {
            // BINARY lower bound came from index_seek. Within valid UTF-8
            // the exclusive upper bound (?4 || x'ff') is exactly the end
            // of this prefix. Stop before visiting another table row.
            let part = key.parts[3];
            let item = sqlite::bytes(idx,idx.values[3]);
            if item.len < part.len || item[..part.len] != part { break; }
        }
        if !pager_linux::range_seek(w,loc,idx.rowid) || !pager_linux::window_row(w,loc.leaf,loc.slot,row)
            || row.rowid != loc.id || !sqlite::valid_record(root,row.values[..],9223372036854775807,false) { return -1; }
        for i in key.arity {
            if sqlite::bytes(idx,idx.values[i]) != sqlite::bytes(row,row.values[i]) { return -1; }
        }
        if row.values[key.arity+2].integer != 0 { continue; }
        if !project(out,row,key.arity-1) { return -1; }
        if plan == Plan.Snapshot || plan == Plan.Prefix {
            // Neither complete statement has a SQL LIMIT. The extra
            // live row proves overflow. Never return a partial result.
            if emitted >= MAX_SNAPSHOT_ITEMS || !project(out,row,4) { return -1; }
            if plan == Plan.Snapshot && !project(out,row,5) { return -1; }
        } else if plan == Plan.Items {
            if !project(out,row,if sqlite::bytes(row,row.values[4]).len <= 4096 { 4 } else { -1 }) { return -1; }
        }
        emitted += 1;
    }
    return if out.count > 0 { 1 } else { 0 };
}

fn indexed_read(c: Connection&, w: pager_linux::Window&, out: Projection&) -> i64 {
    out.offset = 0;
    out.used = 0;
    out.count = 0;
    c.blob_len = -1;
    c.value = 0;
    for i in 3 {
        if c.params[i].length < 0 || c.params[i].tag == 4 {
            return if c.plan == Plan.Point { 1 } else if c.plan == Plan.Snapshot { -1 } else { 0 };
        }
    }
    var key = bound_key(c,false);
    var row = sqlite::Row {};
    if kv_range(c.plan) {
        let limit = c.params[3].number;
        if c.params[3].tag != 1 || limit < 1 || limit > 1000 { return -1; }
        let after = c.plan == Plan.KvAfter || c.plan == Plan.KvAfterPrefix;
        if c.plan == Plan.KvFromPrefix || c.plan == Plan.KvAfterPrefix {
            if c.params[4].tag != 3 || c.params[4].length < 0 { return -1; }
            return range_rows(w,out,key,after,limit,c.plan,c.params[4].text[..c.params[4].length]);
        }
        return range_rows(w,out,key,after,limit,c.plan);
    }
    if c.plan == Plan.KvList {
        let limit = c.params[4].number;
        if c.params[3].tag != 3 || c.params[4].tag != 1 || limit < 1 || limit > 1000 { return -1; }
        let cursor = c.params[3].text[..c.params[3].length];
        let after = cursor.len != 0 && !sqlite::byte_less(cursor,key.parts[2]);
        if after { key.parts[2] = cursor; }
        return range_rows(w,out,key,after,limit,c.plan);
    }
    if c.plan == Plan.KvTuple || c.plan == Plan.KvEncoded {
        var loc = pager_linux::Location {};
        let rc = pager_linux::locate(w,key,loc,row);
        if rc != 1 { return rc; }
        if c.plan == Plan.KvEncoded && row.values[5].integer != 0 { return 0; }
        let end = if c.plan == Plan.KvEncoded { 5 } else { 6 };
        for i in 3..end { if !project(out,row,i) { return -1; } }
        return 1;
    }
    if c.plan == Plan.Prefix {
        if c.params[3].length < 0 || c.params[3].tag == 4 { return 0; }
        key.arity = 4;
        key.parts[3] = c.params[3].text[..c.params[3].length];
        return range_rows(w,out,key,false,MAX_SNAPSHOT_ITEMS+1,c.plan);
    }
    if c.plan != Plan.Get {
        var meta = pager_linux::Location { table: 7, .. };
        let rc = pager_linux::locate(w,key,meta,row);
        if rc < 0 { return -1; }
        if rc == 1 { c.value = row.values[3].integer; }
        if c.plan == Plan.MemoryVersion { return rc; }
    }
    key.arity = 4;
    if c.plan == Plan.Items || c.plan == Plan.Snapshot {
        out.fields[0] = Field {};
        out.fields[1] = Field { tag: 1, number: c.value, .. };
        if c.plan == Plan.Snapshot {
            out.fields[2] = Field {};
            out.count = 3;
            return range_rows(w,out,key,false,MAX_SNAPSHOT_ITEMS+1,c.plan);
        }
        out.count = 2;
        return range_rows(w,out,key,false,5,c.plan);
    }
    if c.params[3].length < 0 || c.params[3].tag == 4 { return if c.plan == Plan.Get { 0 } else { 1 }; }
    key.parts[3] = c.params[3].text[..c.params[3].length];
    var item = pager_linux::Location { table: 5, .. };
    let match_row = pager_linux::locate(w,key,item,row);
    if match_row < 0 { return -1; }
    if match_row == 1 && row.values[6].integer == 0 {
        let data = sqlite::bytes(row,row.values[4]);
        if data.len > c.blob.len { return -1; }
        c.blob_len = data.len;
        c.blob[..data.len].move_from(data);
    } else if c.plan == Plan.Get { return 0; }
    return 1;
}
