// Staged in the same native executable as the Scriptw and KV dispatcher.
// Feed DD's shared command fixture at the runnable callback boundary.
import sqlite.sql_write;
import sqlite.memory;
import platform.ascii;
import base64;

root struct GroupWork {
    job: SqlJob,
    shard: i64 = 12,
    result: MemoryResult = MemoryResult {},
    rows: u8[>..] = [],
}

// Only the L59 persistent server starts this pool without test barriers.
var serving_deployment = false;
// In the admitted fixture the worker retains the receipt until the
// supervisor signals its decision.
var socket_group = false;
fn group_published(token: i64) {
    if !socket_group { control("published"); return; }
    assert(qput(Paused { token }));
    dd_notify();
    let ack = qget<Proceed>();
    assert(ack.token == token);
}

struct MutationCut {}
fn phase(h: MutationCut&, label: const u8[:], i: i64) {
    if serving_deployment { return; }
    if label == "frame" && i == 0 { control("frame"); }
    if label == "synced" { control("synced"); }
}

fn valid_group(job: const SqlJob&, shard: i64, minimum: i64 = 2) -> bool {
    let b = job.batch[..];
    if job.group_count < minimum || job.group_count > 8 || b.len > 49152 { return false; }
    var pos = 0;
    for _ in job.group_count {
        if b.len-pos < 24 { return false; }
        let n = get_u32_le(b,pos) as i64;
        let binding = get_u32_le(b,pos+4) as i64;
        let key = get_u32_le(b,pos+8) as i64;
        let len = get_u32_le(b,pos+12) as i64;
        if get_i64_le(b,pos+16) < 0 { return false; }
        pos += 24;
        if n == 0 || binding == 0 || binding > key || key >= len || n+len > b.len-pos { return false; }
        let name = b[pos..pos+n];
        pos += n;
        if b[pos+key] != 'c' || state_shard_index(name,b[pos..pos+binding],b[pos+binding..pos+key]) != shard {
            return false;
        }
        pos += len;
    }
    return pos == b.len;
}

fn stage_group(work: GroupWork&, tx: sqlite::ChangeSet&, floor: i64) -> bool {
    let ticket = work.job.token;
    // DD indexes its shard arrays by token. The transport's serial stays
    // outside the selected command decoder and is restored for SqlDone.
    work.job.token = work.shard;
    work.job.floor = floor;
    let ok = apply_staged_group(tx,work.job,work.result,work.rows);
    work.job.token = ticket;
    if !ok || work.rows.len > 49152 { return false; }
    if (work.result.committed == 0) != (tx.numbers.len == 0) { return false; }
    // A rejected single command has the grouped failure sentinel.
    // Validate framing before the transaction can publish.
    if work.job.group_count == 1 && (work.rows.len < 4
        || get_u32_le(work.rows,0) as i64 != work.rows.len-4) { return false; }
    if serving_deployment { return true; }
    // Exercise a rejected outer transaction after all item savepoints.
    // Only the test callback consumes this barrier. No queue format changes.
    print("writing");
    var line: u8[>..] = [];
    assert(read_line(line) && (line[..] == "go" || line[..] == "abort"));
    return line[..] != "abort";
}

fn run_group(job: const SqlJob&, shard: i64, memory: MemoryResult&, rows: u8[>..]&) -> bool {
    if !valid_group(job,shard,if serving_deployment { 1 } else { 2 }) { return false; }
    var work = GroupWork { job: copy(job), shard: shard, .. };
    var hook = MutationCut {};
    if ddsql::memory_group(job.db,work,hook) != 0 { return false; }
    memory = work.result;
    if job.group_count == 1 {
        // DD expects a bare result for a sole commit. The grouped pager
        // still owns its savepoint, conflict decision and durable effects.
        rows.append(work.rows[4..]);
    } else { rows.append(work.rows[..]); }
    return true;
}

// DD leaves an isolated Memory commit in a point envelope. Normalize
// only that operation. Never send arbitrary worker Memory SQL to the pager.
fn classify_memory(job: SqlJob&, shard: i64) -> bool {
    if job.write || job.group_count != 0 || job.name_len <= 0 || job.name_len >= job.batch.len
        || job.binding_len <= 0 || job.binding_len > job.key_end || job.key_end >= job.batch.len-job.name_len {
        return false;
    }
    let name = job.batch[..job.name_len];
    let data = job.batch[job.name_len..];
    if state_shard_index(name,data[..job.binding_len],data[job.binding_len..job.key_end]) != shard { return false; }
    if data[job.key_end] != 'c' { return true; }
    if job.expected < 0 { return false; }
    var batch: u8[>..] = [];
    add_memory_commit(batch,name,data,job.binding_len,job.key_end,job.expected);
    job.batch = copy(batch);
    job.memory = false;
    job.write = true;
    job.group_count = 1;
    return true;
}

fn queue_command(job: SqlJob&, expected: i64, request: const u8[:]) {
    let lane = job.group_count;
    g_fetch.jobs[lane] = FetchJob { worker: 0,state: FETCH_WAIT,shard: 12,op: 4,order: lane+1,
        expected: expected,binding_len: 1,key_end: 2, .. };
    pool_slot_append(g_pending,lane,"bk");
    pool_slot_append(g_pending,lane,request);
    job.group_count += 1;
}

fn mutation_test(fd: i64,mode: const u8[:]) {
    if mode == "inspect" { inspect_group(); return; }
    assert(mode == "group" || mode == "cancel" || mode == "replay-group");
    assert(ddsql::pool.len == 0 && state_shard_index("w","b","k") == 12);
    start_local_sql_pool();
    assert(db_threads.len == 4);
    ddsql::allow_writes = true;
    let db = dd_db_open("shard-12.db");
    ddsql::allow_writes = false;
    var box = lanes::Inbox {};
    assert(db > 0 && lanes::attach(box,db,1));
    let obs = sql_observer(db);
    let initial = sql_version(obs);
    assert(initial > 0 && sql_memory_try_pin(db) == 1);
    for _ in SCRIPTW_SLOTS {
        g_fetch.jobs.push(FetchJob {});
        let _slot = pool_alloc_slot(g_pending,512);
    }
    var job = SqlJob { db: 13,token: 0,write: true,batch: [], .. };
    fill_group(job,mode);
    let count = job.group_count;
    job.group_count = 0;
    assert(count == (if mode == "replay-group" { 2 } else { 5 }));
    var stamps: lanes::Stamp[>..] = [];
    for i in count { stamps.push(lanes::reserve(box,i,true,true)); }
    job.token = stamps[0].serial;
    assert(lanes::claim_batch(box,stamps[..],true) < 0 && sql_memory_unpin(db) == 1);
    assert(lanes::claim_batch(box,stamps[..],true) == db);
    assemble(12,job);
    assert(job.group_count == count && valid_group(job,12) && !valid_group(job,1));
    for i in count { assert(g_fetch.jobs[i].position == i); }
    assert(qput(job));
    let cancelled = mode == "cancel";
    if cancelled { assert(lanes::cancel(box,stamps[0]) == lanes::Cancel.Draining); }
    assert(sql_memory_try_pin(db) == 0 && sql_version(obs) < 0);
    var rows: u8[>..] = [];
    var memory = MemoryResult {};
    let done = completed(fd,rows,memory);
    assert(done == job.token || done == -2-job.token);
    // Disconnect a second lane after completion was queued, before delivery.
    if cancelled { assert(lanes::cancel(box,stamps[2]) == lanes::Cancel.Draining); }
    assert(sql_memory_try_pin(db) == 0 && sql_version(obs) < 0);
    var receipts = [lanes::Delivery.Stale;8];
    var ends = [0;8];
    assert(lanes::finish_memory(box,stamps[..],done,rows[..],receipts[..count],ends[..count]));
    assert(!lanes::finish_memory(box,stamps[..],done,rows[..],receipts[..count],ends[..count]));
    assert(sql_version(obs) == initial+(if memory.committed > 0 { 1 } else { 0 }));
    assert(sql_memory_try_pin(db) == 1 && sql_memory_unpin(db) == 0);
    if done < 0 {
        assert(rows.len == 0 && memory.committed == 0 && memory.floor == 0);
        assert(lanes::detach(box));
        dd_db_close(db);
        db_drain_workers();
        assert(completion::shutdown() == 0);
        print("rejected");
        return;
    }
    var delivered: u8[>..] = [];
    var off = 0;
    for i in count {
        let end = ends[i];
        if cancelled && (i == 0 || i == 2) {
            assert(receipts[i] == lanes::Delivery.Discard);
        } else {
            assert(receipts[i] == lanes::Delivery.Reply);
            delivered.append(rows[off..end]);
        }
        off = end;
    }
    assert(off == rows.len);
    var encoded: u8[>..] = [];
    base64::encode(encoded,delivered[..]);
    print("GROUP ",memory.floor," ",memory.committed," ",encoded[..]);
    assert(lanes::detach(box));
    dd_db_close(db);
    db_drain_workers();
    assert(completion::shutdown() == 0);
}

// A separate invocation. No submit, callback, or write grant survives.
fn inspect_group() {
    let db = dd_db_open("shard-12.db");
    assert(db > 0);
    let key = sqlite::Key { "w","b","k" };
    let first = ddsql::SavedCommand { key,"g1","saved" };
    let last = ddsql::SavedCommand { key,"g3","third" };
    let group = [first,ddsql::SavedCommand { key,"g2","second" },last];
    let evidence = ddsql::reconcile_group(db,4,group[..]);
    if evidence == ddsql::Evidence.Prior { print("prior"); }
    else if evidence == ddsql::Evidence.Published {
        let wrong = [first,ddsql::SavedCommand { key,"g2","lost" },last];
        assert(ddsql::reconcile_group(db,4,wrong[..]) == ddsql::Evidence.Diverged);
        print("published");
    } else if evidence == ddsql::Evidence.Unavailable { print("unavailable"); }
    else { print("diverged"); }
    dd_db_close(db);
    assert(completion::shutdown() == 0);
}
