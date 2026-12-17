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

fn reserve(box: Inbox&, lane: i64, write: bool) -> Stamp {
    let slot = ddsql::owner(box.db);
    if box.stopping || lane < 0 || lane >= box.slots.len || box.slots[lane].serial != 0
        || slot < 0 || (write && !ddsql::pool[slot].writable) { return Stamp {}; }
    let id = ddsql::issue();
    if id <= 0 { return Stamp {}; }
    box.slots[lane] = Slot { serial: id, write: write, .. };
    if write { ddsql::owned_sql_pending_write(box.db,1); }
    return Stamp { box.generation,id,lane };
}

fn current(box: const Inbox&, stamp: Stamp) -> bool {
    return stamp.serial > 0 && stamp.generation == box.generation && stamp.lane >= 0
        && stamp.lane < box.slots.len && box.slots[stamp.lane].serial == stamp.serial;
}

// A failed claim never borrows a handle, including on a duplicate dequeue.
fn claim(box: Inbox&, stamp: Stamp, write: bool) -> i64 {
    if box.running != 0 || box.stopping || !current(box,stamp)
        || box.slots[stamp.lane].write != write || !available(box.db) { return -1; }
    box.running = stamp.serial;
    return box.db;
}

fn release_slot(box: Inbox&, lane: i64) {
    if box.slots[lane].write { ddsql::owned_sql_pending_write(box.db,-1); }
    box.slots[lane] = Slot {};
}

// Once execution starts, cancellation suppresses delivery only. The owner
// must finish or roll back under the original stamp before dropping pending.
fn cancel(box: Inbox&, stamp: Stamp) -> Cancel {
    if !current(box,stamp) { return Cancel.Stale; }
    if box.running == stamp.serial {
        box.slots[stamp.lane].cancelled = true;
        return Cancel.Draining;
    }
    release_slot(box,stamp.lane);
    return Cancel.Withdrawn;
}

fn finish(box: Inbox&, stamp: Stamp, known: bool) -> Delivery {
    if !current(box,stamp) || stamp.serial != box.running { return Delivery.Stale; }
    let drop = box.slots[stamp.lane].cancelled || box.stopping;
    let uncertain = !known || !available(box.db);
    if uncertain { box.stopping = true; }
    box.running = 0;
    release_slot(box,stamp.lane);
    if uncertain { ddsql::close(box.db); return Delivery.Uncertain; }
    return if drop { Delivery.Discard } else { Delivery.Reply };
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
