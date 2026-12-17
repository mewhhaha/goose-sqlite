// Fault-injectable in-memory disk. Captures both visible and synchronized
// bytes as ordinary database/journal copies in a private test directory.
import sqlite.transaction;
import os;
import std;
import binary;

root struct Disk {
    data: u8[>..] = [],
    stable: u8[>..] = [],
    log: u8[>..] = [],
    synced: u8[>..] = [],
    linked: bool = false,
    durable_link: bool = false,
    count: i64 = 0,
    at: i64 = 0,
    injection: const u8[:],
}

fn name(op: sqlite::Step) -> const u8[:] {
    match op {
        Shared => "shared", Inspect => "inspect", Reserved => "reserved",
        Pending => "pending", Exclusive => "exclusive", Revalidate => "check",
        CreateJournal => "create", WritePreimages => "preimages",
        SyncPreimages => "sync-preimages", PublishHeader => "publish",
        SyncJournal => "sync-journal", SyncCreated => "sync-create",
        WritePage => "page", TruncateDatabase => "truncate", SyncDatabase => "sync-database",
        UnlinkJournal => "unlink", SyncDeleted => "sync-delete", Release => "release",
    }
}

fn status(rc: sqlite::Outcome) -> const u8[:] {
    match rc {
        Committed => "committed", Recovered => "recovered", Busy => "busy",
        Rejected => "rejected", Failed => "failed", RecoveryRequired => "recovery",
        Uncertain => "uncertain",
    }
}

fn event(d: Disk&, label: const u8[:]) -> bool {
    d.count += 1;
    print(label);
    return d.count == d.at;
}

fn read_base(d: Disk&, bytes: u8[>..]&) -> sqlite::Io {
    if event(d, "read") { return sqlite::Io.Error; }
    bytes.append(d.data[..]);
    return sqlite::Io.Ok;
}

fn read_journal(d: Disk&, bytes: u8[>..]&) -> sqlite::Io {
    if event(d, "read-journal") || !d.linked { return sqlite::Io.Error; }
    bytes.append(d.log[..]);
    return sqlite::Io.Ok;
}

fn step(d: Disk&, op: sqlite::Step, offset: i64, bytes: const u8[:]) -> sqlite::Io {
    let hit = event(d, name(op));
    if hit && d.injection == "busy" { return sqlite::Io.Busy; }
    if hit && d.injection == "before" { return sqlite::Io.Error; }
    let n = if hit && d.injection == "torn" { bytes.len / 2 } else { bytes.len };
    if op == sqlite::Step.Inspect && d.linked {
        if hit { return sqlite::Io.Error; }
        return sqlite::Io.JournalPresent;
    }
    if op == sqlite::Step.Revalidate && bytes != d.data[..] { return sqlite::Io.Error; }
    if op == sqlite::Step.CreateJournal {
        if d.linked { return sqlite::Io.Error; }
        d.linked = true;
    }
    if op == sqlite::Step.WritePreimages {
        if !d.linked || d.log.len != 0 || binary::u64be(bytes, 0) != 0
            || binary::u32be(bytes, 8) != 0 { abort("invalid first header"); }
        d.log.append(bytes[..n]);
    }
    if op == sqlite::Step.PublishHeader {
        if d.synced.len != d.log.len || bytes.len != 12 { abort("early publish"); }
        copy_from(d.log[..n], bytes[..n]);
    }
    if op == sqlite::Step.SyncPreimages { d.synced.append(d.log[..]); }
    if op == sqlite::Step.SyncJournal { copy_from(d.synced[..], d.log[..]); }
    if op == sqlite::Step.SyncCreated { d.durable_link = true; }
    if op == sqlite::Step.WritePage {
        if !d.durable_link || !d.linked || d.synced[..] != d.log[..] || bytes.len != 4096
            || offset % 4096 != 0 { abort("unprotected write"); }
        if offset > d.data.len { abort("sparse extension"); }
        if offset+n > d.data.len { d.data.resize(offset+n, 0); }
        copy_from(d.data[offset..offset+n], bytes[..n]);
    }
    if op == sqlite::Step.TruncateDatabase {
        if !d.durable_link || !d.linked || offset >= d.data.len { abort("unsafe truncate"); }
        d.data.resize(offset, 0);
    }
    if op == sqlite::Step.SyncDatabase {
        d.stable.clear();
        d.stable.append(d.data[..]);
    }
    if op == sqlite::Step.UnlinkJournal {
        if d.stable[..] != d.data[..] { abort("early unlink"); }
        d.linked = false;
    }
    if op == sqlite::Step.SyncDeleted { d.durable_link = false; }
    return if hit { sqlite::Io.Error } else { sqlite::Io.Ok };
}

fn main() {
    var argv = args();
    if argv.len != 4 { abort("expected operation, event and fault"); }
    let at, ok = parse_int(argv[2]);
    if !ok { abort("invalid event"); }
    var disk = Disk { at: at, injection: argv[3], .. };
    if !read_file("input.db", disk.data) { abort("missing input"); }
    disk.stable.append(disk.data[..]);
    if file_exists("input.db-journal") {
        if !read_file("input.db-journal", disk.log) { abort("journal read failed"); }
        disk.synced.append(disk.log[..]);
        disk.linked = true;
        disk.durable_link = true;
    }
    let op = sqlite::Mutation { identity: sqlite::Key { worker: "w", binding: "b", key: "k" },
        value: "candidate", encoding: "text", .. };
    let ops = [op];
    let batch = sqlite::Batch { ops: ops[..], floor: 0, exact: true, .. };
    var committed = -1;
    let rc = if argv[1] == "recover" { sqlite::recover(disk) }
        else { sqlite::commit_batch(disk, batch, 123456, committed) };
    if (rc == sqlite::Outcome.Committed) != (committed > 0) { abort("floor outcome"); }
    print(status(rc));
    if !write_file("visible.db", disk.data[..]) || !write_file("synced.db", disk.stable[..])
        || (disk.linked && !write_file("visible.db-journal", disk.log[..]))
        || (disk.durable_link && !write_file("synced.db-journal", disk.synced[..])) {
        abort("capture failed");
    }
}
