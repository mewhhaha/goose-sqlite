// A supervisor owns one inbox per shard and all the handles in it.
// Only the stamp and owned bytes cross a queue. The worker's continuation
// may be resumed once, by this supervisor, after checking the stamp.
namespace lanes;
import sqlite.sql_abi;
import sqlite.sql_owner;

struct Stamp {
    generation: i64 = 0,
    serial: i64 = 0,
    lane: i64 = -1,
}

struct Slot {
    serial: i64 = 0,
    write: bool = false,
    cancelled: bool = false,
    memory: bool = false,
    position: i64 = -1,
}

root struct Inbox {
    db: i64 = 0,
    generation: i64 = 0,
    running: i64 = 0,
    slots: Slot[8] = [Slot {};8],
    stopping: bool = false,
}

enum Cancel { Stale, Withdrawn, Draining }
enum Delivery { Stale, Reply, Discard, Uncertain }

fn idle(box: const Inbox&) -> bool {
    for slot in box.slots { if slot.serial != 0 { return false; } }
    return box.running == 0;
}

// Slots can be recycled after close. A connection ID never is.
var attached: i64[ddsql::LIMIT] = [0;ddsql::LIMIT];

fn available(db: i64) -> bool {
    let i = ddsql::owner(db);
    return i >= 0 && !ddsql::pool[i].active && ddsql::pool[i].stmt == 0;
}

fn attach(box: Inbox&, db: i64, generation: i64) -> bool {
    let slot = ddsql::owner(db);
    if box.db != 0 || !idle(box) || generation <= box.generation || slot < 0
        || attached[slot] == db || !available(db) { return false; }
    attached[slot] = db;
    box.db = db;
    box.generation = generation;
    box.stopping = false;
    return true;
}

fn reserve(box: Inbox&, lane: i64, write: bool, memory: bool = false) -> Stamp {
    let slot = ddsql::owner(box.db);
    if box.stopping || lane < 0 || lane >= box.slots.len || box.slots[lane].serial != 0
        || slot < 0 || (write && !ddsql::pool[slot].writable) { return Stamp {}; }
    let id = ddsql::issue();
    if id <= 0 { return Stamp {}; }
    box.slots[lane] = Slot { serial: id, write: write, memory: memory, .. };
    if write { ddsql::owned_sql_pending_write(box.db,1); }
    if memory { ddsql::owned_sql_memory_pending(box.db,1); }
    return Stamp { box.generation,id,lane };
}

fn current(box: const Inbox&, stamp: Stamp) -> bool {
    return stamp.serial > 0 && stamp.generation == box.generation && stamp.lane >= 0
        && stamp.lane < box.slots.len && box.slots[stamp.lane].serial == stamp.serial;
}

// Validate the complete FIFO prefix before changing any member. A read
// cannot cross a write. Memory point reads retain one callback per lease.
fn claim_batch(box: Inbox&, stamps: const Stamp[:], write: bool) -> i64 {
    if box.running != 0 || box.stopping || stamps.len == 0 || stamps.len > box.slots.len
        || !available(box.db) { return -1; }
    var previous: i64 = 0;
    var memory = false;
    for stamp in stamps {
        if !current(box,stamp) || stamp.serial <= previous { return -1; }
        let member = box.slots[stamp.lane];
        if previous == 0 { memory = member.memory; }
        if member.write != write || member.memory != memory { return -1; }
        if memory && ((!write && stamps.len != 1)
            || ddsql::owned_sql_memory_pinned(box.db) != 0) { return -1; }
        for slot in box.slots {
            if slot.serial > previous && slot.serial < stamp.serial { return -1; }
        }
        previous = stamp.serial;
    }
    for stamp,i in stamps { box.slots[stamp.lane].position = i; }
    box.running = stamps.len;
    return box.db;
}

fn claim(box: Inbox&, stamp: Stamp, write: bool) -> i64 {
    let one = [stamp];
    return claim_batch(box,one[..],write);
}

fn release_slot(box: Inbox&, lane: i64) {
    if box.slots[lane].write { ddsql::owned_sql_pending_write(box.db,-1); }
    if box.slots[lane].memory { ddsql::owned_sql_memory_pending(box.db,-1); }
    box.slots[lane] = Slot {};
}

// Once execution starts, cancellation suppresses delivery only. The owner
// must finish or roll back under the original stamp before dropping pending.
fn cancel(box: Inbox&, stamp: Stamp) -> Cancel {
    if !current(box,stamp) { return Cancel.Stale; }
    if box.slots[stamp.lane].position >= 0 {
        box.slots[stamp.lane].cancelled = true;
        return Cancel.Draining;
    }
    release_slot(box,stamp.lane);
    return Cancel.Withdrawn;
}

// Do not accept partial or reordered acknowledgements. Callers publish
// the committed floor before resuming any member, including for a batch
// whose clients all disconnected. A known rollback also retires the group.
fn finish_batch(box: Inbox&, stamps: const Stamp[:], known: bool, results: Delivery[:]) -> bool {
    if stamps.len == 0 || stamps.len != box.running || results.len != stamps.len { return false; }
    for stamp,i in stamps {
        if !current(box,stamp) || box.slots[stamp.lane].position != i { return false; }
    }
    let uncertain = !known || !available(box.db);
    if uncertain { box.stopping = true; }
    for stamp,i in stamps {
        let drop = box.slots[stamp.lane].cancelled || box.stopping;
        results[i] = if uncertain { Delivery.Uncertain } else if drop { Delivery.Discard } else { Delivery.Reply };
        release_slot(box,stamp.lane);
    }
    box.running = 0;
    if uncertain { ddsql::close(box.db); }
    return true;
}

// Each successful group has one length-prefixed response per admitted
// command, including disconnected lanes. DD uses UINT32_MAX for rejection.
// Validate the entire envelope before releasing any observer or pin.
// Only pass a negative token for a confirmed rollback. Worker loss is
// uncertain and must instead retire the generation through finish_batch.
fn finish_memory(box: Inbox&, stamps: const Stamp[:], token: i64, rows: const u8[:],
                 results: Delivery[:], ends: i64[:]) -> bool {
    if stamps.len < 2 || stamps.len != box.running || stamps.len != ends.len
        || stamps.len > 8 || rows.len > 49152 { return false; }
    let first = stamps[0].serial;
    if first <= 0 || first > 9223372036854775806 || (token != first && token != -2-first) { return false; }
    var parsed = [0;8];
    var offset = 0;
    for stamp,i in stamps {
        if !current(box,stamp) || !box.slots[stamp.lane].memory || !box.slots[stamp.lane].write { return false; }
        if token < 0 { continue; }
        if rows.len-offset < 4 { return false; }
        let n = (rows[offset] as i64) + (rows[offset+1] as i64)*256
            + (rows[offset+2] as i64)*65536 + (rows[offset+3] as i64)*16777216;
        offset += 4;
        if n != 4294967295 {
            if n > rows.len-offset { return false; }
            offset += n;
        }
        parsed[i] = offset;
    }
    if offset != rows.len || !finish_batch(box,stamps,true,results) { return false; }
    for i in stamps.len { ends[i] = parsed[i]; }
    return true;
}

fn finish(box: Inbox&, stamp: Stamp, known: bool) -> Delivery {
    let one = [stamp];
    var results = [Delivery.Stale];
    if !finish_batch(box,one[..],known,results[..]) { return Delivery.Stale; }
    return results[0];
}

// Reject further admissions first. Queued envelopes are now stale. A
// claimed batch still owns its slot and connection until finish returns.
fn detach(box: Inbox&) -> bool {
    box.stopping = true;
    for i in box.slots.len {
        let s = box.slots[i].serial;
        if s > 0 { let _ = cancel(box,Stamp { box.generation,s,i }); }
    }
    if !idle(box) { return false; }
    let i = ddsql::owner(box.db);
    if i >= 0 { attached[i] = 0; }
    box.db = 0;
    return true;
}
