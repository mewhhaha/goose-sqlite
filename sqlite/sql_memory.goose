// Exact DD worker statements. One outer writer loan, one optional dd_item.
// Pages enter the WAL only when the enclosing COMMIT is stepped.
namespace ddsql;
import std;
import sqlite.sql_owner;
import sqlite.sql_write;
import sqlite.sql_control;
import sqlite.live_write;
import sqlite.memory;
import sqlite.leaf;

fn memory_statement(p: Plan) -> bool {
    return p == Plan.MemoryVersion || p == Plan.Saved || p == Plan.Bump || p == Plan.Increment
        || p == Plan.StatePut || p == Plan.StateDelete || p == Plan.Meta || p == Plan.Receipt
        || p == Plan.Effect || p == Plan.Save || p == Plan.Undo || p == Plan.Release;
}

// Keep the base immutable and save the complete dirty prefix on SAVEPOINT.
// The last WAL slot always belongs to the commit header.
const IMAGE_SPACE: i64 = sqlite::MAX_PAGER_PAGES * sqlite::PAGE_SIZE;
const DIRTY_SPACE: i64 = sqlite::WINDOW_DIRTY * sqlite::PAGE_SIZE;
const LOAN_SPACE: i64 = IMAGE_SPACE + 2*DIRTY_SPACE;
var loans: u8[>..] = [];
var leased: bool[>..] = [];

enum CommandStep { Start, Fallback, Reserved, MetaStaged, Replay }
struct RawMemory {
    slot: i64 = -1,
    length: i64 = 0,
    numbers: i64[sqlite::WINDOW_DIRTY] = [0;sqlite::WINDOW_DIRTY],
    used: i64 = 0,
    peak: i64 = 0,
    save: bool = false,
    grouped: bool = false,
    saved_floor: i64 = 0,
    saved_size: i64 = 0,
    step: CommandStep = CommandStep.Start,
    ordinal: i64 = 0,
    receipt: bool = false,
    identity: i64[4] = [0;4],
    fields: i64 = 0,
}

fn release_memory(m: RawMemory&) {
    if m.slot < 0 { return; }
    let start = m.slot*LOAN_SPACE;
    for i in start..(start+m.length) { loans[i] = 0; }
    for i in m.peak {
        loans[start+IMAGE_SPACE+i] = 0;
        loans[start+IMAGE_SPACE+DIRTY_SPACE+i] = 0;
    }
    leased[m.slot] = false;
    m = RawMemory {};
}

// Hold offsets across ABI calls. A second connection can grow the arena.
// A failed statement leaves the loan with its owner until rollback/close.
fn retain_memory(c: Connection&, tx: Pending&) -> bool {
    var image: u8[>..] = [];
    if pager_linux::copy_compact(c.reader,image,true) != pager_linux::Snapshot.Ready
        || image.len > IMAGE_SPACE { return false; }
    let db,err = sqlite::parse_header(image[..],true);
    if err.len != 0 || !sqlite::shard_layout(db) || sqlite::persisted_floor(db) != tx.initial { return false; }
    for slot in LIMIT {
        if leased.len == slot { leased.push(false); }
        if leased[slot] { continue; }
        let start = slot*LOAN_SPACE;
        if loans.len < start+LOAN_SPACE { loans.resize(start+LOAN_SPACE,0); }
        copy_from(loans[start..start+image.len],image[..]);
        leased[slot] = true;
        tx.raw.slot = slot;
        tx.raw.length = image.len;
        return true;
    }
    return false;
}

fn complete_memory(m: const RawMemory&) -> bool {
    return (m.step == CommandStep.MetaStaged && (m.fields != 4 || m.receipt)) || m.step == CommandStep.Replay
        || (m.grouped && m.step == CommandStep.Start);
}

fn save_memory(c: Connection&, tx: Pending&) -> i64 {
    let data = tx.raw.slot*LOAN_SPACE + IMAGE_SPACE;
    let off = data+DIRTY_SPACE;
    if c.plan == Plan.Save {
        if tx.raw.save || tx.raw.step != CommandStep.Start || tx.raw.fields != 0 { return -1; }
        tx.raw.grouped = true;
        tx.raw.save = true;
        tx.raw.saved_floor = tx.floor;
        tx.raw.saved_size = tx.raw.used;
        copy_from(loans[off..off+tx.raw.used],loans[data..data+tx.raw.used]);
        return 0;
    }
    if !tx.raw.save { return -1; }
    if c.plan == Plan.Undo {
        // release_item only appends new page numbers. The prefix survives.
        tx.floor = tx.raw.saved_floor;
        for i in tx.raw.saved_size..tx.raw.used { loans[data+i] = 0; }
        tx.raw.used = tx.raw.saved_size;
        copy_from(loans[data..data+tx.raw.used],loans[off..off+tx.raw.used]);
        c.failed = false;
    } else {
        if !complete_memory(tx.raw) { return -1; }
        tx.raw.save = false;
    }
    tx.raw.fields = 0;
    tx.raw.receipt = false;
    tx.raw.ordinal = 0;
    tx.raw.step = CommandStep.Start;
    return 0;
}

// Keep command identity and optional receipt key in the
// transaction arena. A successful reservation must end with this entity's
// meta and, if a token was checked and absent, this token's receipt.
fn same_command(c: const Connection&, tx: Pending&) -> bool {
    let n = if c.plan == Plan.Saved || c.plan == Plan.Receipt { 4 } else { 3 };
    var pos = 0;
    for i in n {
        let size = c.params[i].length;
        if c.params[i].tag != 3 || size < 0 || pos+size > tx.data.len { return false; }
        if i < tx.raw.fields {
            if tx.raw.identity[i] != size || tx.data[pos..pos+size] != c.params[i].text[..size] { return false; }
        } else {
            tx.raw.identity[i] = size;
            copy_from(tx.data[pos..pos+size],c.params[i].text[..size]);
            tx.used = max(tx.used,pos+size);
        }
        pos += size;
    }
    tx.raw.fields = max(n,tx.raw.fields);
    return true;
}

fn bump_memory(c: Connection&, tx: Pending&, child: sqlite::ChangeSet&) -> i64 {
    var base = tx.floor;
    if c.plan == Plan.Bump {
        if tx.raw.step != CommandStep.Start || c.params[0].tag != 1 || c.params[1].tag != 1
            || c.params[0].number <= 0 || c.params[0].number != c.params[1].number { return -1; }
        if c.params[0].number <= tx.floor {
            tx.raw.step = CommandStep.Fallback;
            c.changes = 0;
            return 0;
        }
        base = c.params[0].number-1;
    } else if tx.raw.step != CommandStep.Fallback { return -1; }
    var actual = 0;
    if sqlite::reserve_versions(child,base,1,false,actual).len != 0 || actual != base { return -1; }
    tx.floor = base+1;
    tx.raw.step = CommandStep.Reserved;
    c.changes = 1;
    if c.plan == Plan.Increment { c.value = tx.floor; return 1; }
    return 0;
}

fn stage_memory(c: Connection&, tx: Pending&, child: sqlite::ChangeSet&) -> i64 {
    if c.plan == Plan.Bump || c.plan == Plan.Increment { return bump_memory(c,tx,child); }
    if c.plan == Plan.Receipt && tx.raw.fields != 4 { return -1; }
    if !same_command(c,tx) { return -1; }
    let entity = sqlite::Key { c.params[0].text[..c.params[0].length],
        c.params[1].text[..c.params[1].length],c.params[2].text[..c.params[2].length] };
    var row = sqlite::Row {};
    if c.plan == Plan.Saved || c.plan == Plan.MemoryVersion {
        if tx.raw.step != CommandStep.Start { return -1; }
        if c.plan == Plan.Saved {
            if c.params[3].length <= 0 { return -1; }
            let found = project_saved(c,child.db,results[c.projection]);
            if found == 1 { tx.raw.step = CommandStep.Replay; }
            return found;
        }
        let found = sqlite::memory_lookup(child.db,7,entity,"",row);
        if found == 1 { c.value = row.values[3].integer; }
        return found;
    }
    let v = tx.floor;
    c.changes = 1;
    if c.plan == Plan.Meta {
        if tx.raw.step != CommandStep.Reserved || c.params[3].tag != 1 || c.params[3].number != v { return -1; }
        let found = sqlite::memory_lookup(child.db,7,entity,"",row);
        if found < 0 { return -1; }
        let epoch = if found == 0 { 1 } else { row.values[4].integer };
        if epoch < 0 || !sqlite::stage_meta(child,entity,v,epoch) { return -1; }
        tx.raw.step = CommandStep.MetaStaged;
        return 0;
    }
    if c.params[3].tag != 3 { return -1; }
    let key = c.params[3].text[..c.params[3].length];
    var changes = sqlite::Revisions {};
    if c.plan == Plan.StatePut || c.plan == Plan.StateDelete {
        if tx.raw.step != CommandStep.Reserved { return -1; }
        if c.plan == Plan.StateDelete {
            c.changes = sqlite::memory_lookup(child.db,5,entity,key,row);
            if c.changes < 0 || !sqlite::add_item(changes,entity,key,"","",true,v) { return -1; }
        } else if c.params[4].tag != 4 || c.params[5].tag != 3 || c.params[6].tag != 1
            || c.params[6].number != v || !sqlite::add_item(changes,entity,key,
                c.blob[..c.params[4].length],c.params[5].text[..c.params[5].length],false,v) { return -1; }
        return if sqlite::stage_rows(child,5,changes,v).len == 0 { 0 } else { -1 };
    }
    if tx.raw.step != CommandStep.MetaStaged { return -1; }
    if c.plan == Plan.Receipt {
        if tx.raw.receipt || tx.raw.ordinal != 0 || c.params[4].tag != 4
            || c.params[5].tag != 1 || c.params[5].number != v { return -1; }
        let cmd = sqlite::Command { entity, -1, key, c.params[4].text[..c.params[4].length] };
        if !sqlite::stage_receipt(child,cmd,v) { return -1; }
        tx.raw.receipt = true;
        return 0;
    }
    let ordinal = tx.raw.ordinal;
    var id: u8[>..] = [];
    format_int(id,v);
    id.push(':');
    format_int(id,ordinal);
    if c.plan != Plan.Effect || key != id[..] || c.params[4].tag != 1 || c.params[4].number != v
        || c.params[5].tag != 1 || c.params[5].number != ordinal || c.params[6].tag != 3
        || c.params[7].tag != 4 || c.params[8].tag != 1
        || !sqlite::add_effect_at(changes,entity,v,c.params[6].text[..c.params[6].length],
            c.params[7].text[..c.params[7].length],c.params[8].number,ordinal)
        || sqlite::stage_rows(child,11,changes,v).len != 0 { return -1; }
    tx.raw.ordinal += 1;
    return 0;
}

fn restore_pages(tx: const Pending&, parent: sqlite::ChangeSet&, publishing: bool = false) {
    let data = tx.raw.slot*LOAN_SPACE+IMAGE_SPACE;
    var header: i64 = -1;
    for i in tx.raw.used/sqlite::PAGE_SIZE {
        let n = tx.raw.numbers[i];
        let pos = data+i*sqlite::PAGE_SIZE;
        // A modified freelist header is visible between statements, but
        // only seal_group may publish it, after all newly allocated pages.
        if n == 1 && publishing { header = pos; continue; }
        parent.added = max(parent.added,n-parent.db.pages);
        parent.numbers.push(n);
        parent.dirty.append(loans[pos..pos+sqlite::PAGE_SIZE]);
    }
    if header >= 0 { copy_from(sqlite::edit(parent,1),loans[header..header+sqlite::PAGE_SIZE]); }
}

fn memory_execute(c: Connection&, tx: Pending&) -> i64 {
    if tx.raw.slot < 0 && !retain_memory(c,tx) { return -1; }
    if c.plan == Plan.Save || c.plan == Plan.Undo || c.plan == Plan.Release { return save_memory(c,tx); }
    if tx.raw.grouped && !tx.raw.save { return -1; }
    let pos = tx.raw.slot*LOAN_SPACE;
    let db,err = sqlite::parse_header(loans[pos..pos+tx.raw.length],true);
    if err.len != 0 { return -1; }
    var parent = sqlite::ChangeSet { db: db, .. };
    restore_pages(tx,parent);
    var child = sqlite::ChangeSet { db: sqlite::local_view(parent), .. };
    let rc = stage_memory(c,tx,child);
    if rc < 0 || child.numbers.len == 0 { return rc; }
    if child.free.changed { sqlite::stage_free(child); }
    if !sqlite::release_item(parent,child) || parent.numbers.len >= sqlite::WINDOW_DIRTY { return -1; }
    let data = pos+IMAGE_SPACE;
    tx.raw.used = parent.dirty.len;
    tx.raw.peak = max(tx.raw.peak,tx.raw.used);
    copy_from(loans[data..data+tx.raw.used],parent.dirty[..]);
    for n,i in parent.numbers { tx.raw.numbers[i] = n; }
    return rc;
}

fn publish_memory<S>(c: Connection&, tx: const Pending&, hook: S&) -> sqlite::Outcome {
    if tx.raw.used == 0 { return sqlite::Outcome.Committed; }
    let pos = tx.raw.slot*LOAN_SPACE;
    let db,err = sqlite::parse_header(loans[pos..pos+tx.raw.length],true);
    if err.len != 0 { return sqlite::Outcome.Rejected; }
    var parent = sqlite::ChangeSet { db: db, .. };
    restore_pages(tx,parent,true);
    if !sqlite::seal_group(parent) || !sqlite::shard_layout(sqlite::local_view(parent)) {
        return sqlite::Outcome.Rejected;
    }
    return pager_linux::append_locked(c.reader,c.dir,parent,hook);
}
