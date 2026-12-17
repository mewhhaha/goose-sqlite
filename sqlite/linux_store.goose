// One owned open file description per connection, one trusted disposable
// directory per shard. The directory must not be renamed or aliased.
namespace pager_linux;
import sqlite.transaction;
import linux.file;
import linux.fd;
import linux.lock;
import os;

struct Files {
    name: u8[247] = [0; 247],
    length: i64 = 0,
    wait_for_readers: bool = false,
    upgrade_wait: BusyWait = BusyWait {},
    dir: linux::Directory = linux::Directory {},
    db: linux::File = linux::File {},
    undo: linux::File = linux::File {},
    identity: linux::FileStat = linux::FileStat {},
}

fn close_files(f: Files&) -> sqlite::Io {
    var failed = false;
    if f.undo.handle != 0 && linux::close(f.undo) < 0 { failed = true; }
    if f.db.handle != 0 && linux::close(f.db) < 0 { failed = true; }
    if f.dir.handle != 0 && linux::close(f.dir) < 0 { failed = true; }
    return if failed { sqlite::Io.Error } else { sqlite::Io.Ok };
}

fn open_files(f: Files&, name: const u8[:] = "shard.db") -> bool {
    if f.dir.handle != 0 || name.len > f.name.len || !linux::leaf(name) { return false; }
    f.upgrade_wait = BusyWait {};
    f.length = name.len;
    copy_from(f.name[..f.length], name);
    if linux::directory(".", f.dir) < 0 || linux::open_file(f.dir, f.name[..f.length], f.db) < 0
        || linux::stat(f.db, f.identity) < 0 || (f.identity.size != 3 * 4096
        && (f.identity.size < 12 * 4096 || f.identity.size > sqlite::MAX_SHARD_PAGES * 4096)) {
        let _ = close_files(f);
        return false;
    }
    return true;
}

fn sidecar(f: const Files&, suffix: const u8[:], name: u8[>..]&) {
    name.append(f.name[..f.length]);
    name.append(suffix);
}

fn absent(f: const Files&, suffix: const u8[:]) -> bool {
    var name: u8[>..] = [];
    sidecar(f, suffix, name);
    var file = linux::File {};
    let rc = linux::open_file(f.dir, name[..], file);
    if rc == 0 { let _ = linux::close(file); }
    return rc == -2;
}

fn current_name(f: const Files&) -> bool {
    var named = linux::File {};
    if linux::open_file(f.dir, f.name[..f.length], named) < 0 { return false; }
    var info = linux::FileStat {};
    let rc = linux::stat(named, info);
    return linux::close(named) == 0 && rc == 0
        && info.device == f.identity.device && info.inode == f.identity.inode;
}

fn lock_result(rc: i64) -> sqlite::Io {
    if linux::lock_busy(rc) { return sqlite::Io.Busy; }
    return result(rc);
}

fn shared(f: Files&) -> sqlite::Io {
    let pending = linux::lock_shared(f.db, 0x40000000, 1);
    if pending != 0 { return lock_result(pending); }
    let rc = linux::lock_shared(f.db, 0x40000002, 510);
    if linux::unlock(f.db, 0x40000000, 1) != 0 { return sqlite::Io.Error; }
    return lock_result(rc);
}

fn inspect_files(f: Files&) -> sqlite::Io {
    if !absent(f, "-wal") || !absent(f, "-shm") { return sqlite::Io.Error; }
    if !current_name(f) { return sqlite::Io.Error; }
    let active = linux::lock_conflict(f.db, 0x40000001, 1);
    if active < 0 { return sqlite::Io.Error; }
    if active > 0 { return sqlite::Io.ActiveWriter; }
    // Recovery must reopen the named journal under EXCLUSIVE.
    if f.undo.handle != 0 && linux::close(f.undo) < 0 { return sqlite::Io.Error; }
    var journal: u8[>..] = [];
    sidecar(f, "-journal", journal);
    let rc = linux::open_file(f.dir, journal[..], f.undo);
    if rc == -2 { return sqlite::Io.Ok; }
    if rc < 0 { return sqlite::Io.Error; }
    return sqlite::Io.JournalPresent;
}

fn load(file: const linux::File&, size: i64, out: u8[>..]&) -> sqlite::Io {
    var info = linux::FileStat {};
    if out.len != 0 || linux::stat(file, info) != 0 || info.size < 1 || info.size > 160000
        || (size > 0 && size != info.size) { return sqlite::Io.Error; }
    for i in info.size { out.push(0); }
    let n, rc = linux::read_at(file, 0, out[..]);
    return if rc == 0 && n == info.size { sqlite::Io.Ok } else { sqlite::Io.Error };
}

fn exact(file: const linux::File&, pos: i64, data: const u8[:]) -> sqlite::Io {
    let n, rc = linux::write_at(file, pos, data);
    return if rc == 0 && n == data.len { sqlite::Io.Ok } else { sqlite::Io.Error };
}

fn result(rc: i64) -> sqlite::Io {
    return if rc == 0 { sqlite::Io.Ok } else { sqlite::Io.Error };
}

// Cumulative sleep per SQLite busy handler, followed by DD's outer backoff.
// No retry on I/O failures, rejected data or an uncertain publication.
struct BusyWait {
    attempt: i64 = 0,
    elapsed: i64 = 0,
    calls: i64 = 0,
}

fn retry(w: BusyWait&) -> bool {
    if w.elapsed >= 500 {
        if w.attempt == 7 { return false; }
        w.attempt += 1;
        w.elapsed = 0;
        w.calls = 0;
        sleep_ms(5 * w.attempt);
        return true;
    }
    return busy_delay(w);
}

// SQL callers supply DD's outer retry loop themselves.
fn busy_delay(w: BusyWait&) -> bool {
    if w.elapsed >= 500 { return false; }
    let delays: i64[12] = [1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100];
    let delay = min(delays[min(w.calls, 11)], 500 - w.elapsed);
    w.calls += 1;
    w.elapsed += delay;
    sleep_ms(delay);
    return true;
}

// A reader briefly owns the PENDING byte shared while entering. Both
// conflicts during promotion draw from a single bounded wait budget.
fn upgrade(f: Files&, offset: i64, length: i64) -> sqlite::Io {
    loop {
        let rc = lock_result(linux::lock_exclusive(f.db, offset, length));
        if rc != sqlite::Io.Busy || !f.wait_for_readers || !retry(f.upgrade_wait) { return rc; }
    }
}

fn step(f: Files&, op: sqlite::Step, offset: i64, data: const u8[:]) -> sqlite::Io {
    if op == sqlite::Step.Shared { return shared(f); }
    if op == sqlite::Step.Reserved { return lock_result(linux::lock_exclusive(f.db, 0x40000001, 1)); }
    if op == sqlite::Step.Pending { return upgrade(f, 0x40000000, 1); }
    if op == sqlite::Step.Exclusive { return upgrade(f, 0x40000002, 510); }
    if op == sqlite::Step.Inspect { return inspect_files(f); }
    if op == sqlite::Step.Revalidate {
        if f.identity.size == 0 {
            var info = linux::FileStat {};
            if data.len != 0 || linux::stat(f.db,info) != 0 || info.size != 0 { return sqlite::Io.Error; }
            return inspect_files(f);
        }
        var current: u8[>..] = [];
        if load(f.db, f.identity.size, current) != sqlite::Io.Ok || data != current[..] {
            return sqlite::Io.Error;
        }
        return inspect_files(f);
    }
    if op == sqlite::Step.CreateJournal {
        var journal: u8[>..] = [];
        sidecar(f, "-journal", journal);
        return result(linux::open_file(f.dir, journal[..], f.undo, true));
    }
    if op == sqlite::Step.WritePreimages || op == sqlite::Step.PublishHeader {
        return exact(f.undo, offset, data);
    }
    if op == sqlite::Step.SyncPreimages || op == sqlite::Step.SyncJournal {
        return result(linux::sync(f.undo));
    }
    if op == sqlite::Step.SyncCreated || op == sqlite::Step.SyncDeleted {
        return result(linux::sync(f.dir));
    }
    if op == sqlite::Step.WritePage { return exact(f.db, offset, data); }
    if op == sqlite::Step.TruncateDatabase {
        if offset < 12 * 4096 || offset % 4096 != 0 || offset >= f.identity.size {
            return sqlite::Io.Error;
        }
        return result(linux::truncate(f.db, offset));
    }
    if op == sqlite::Step.SyncDatabase { return result(linux::sync(f.db)); }
    if op == sqlite::Step.UnlinkJournal {
        if linux::close(f.undo) < 0 { return sqlite::Io.Error; }
        var journal: u8[>..] = [];
        sidecar(f, "-journal", journal);
        return result(linux::unlink(f.dir, journal[..]));
    }
    if op == sqlite::Step.Release { return close_files(f); }
    return sqlite::Io.Error;
}


fn read_base(f: Files&, out: u8[>..]&) -> sqlite::Io {
    return load(f.db, f.identity.size, out);
}

fn read_journal(f: Files&, out: u8[>..]&) -> sqlite::Io {
    return load(f.undo, 0, out);
}

// A sidecar can disappear while reopening. Always recheck under SHARED.
// Permit one recovery per operation. A different subsequent journal requires
// the caller to reopen again. Never clear malformed or unpublished evidence.
fn recover_named(name: const u8[:]) -> sqlite::Outcome {
    var active = Files {};
    if !open_files(active, name) { return sqlite::Outcome.Failed; }
    return sqlite::recover(active);
}

// Failed acquisition leaves no descriptors open. The initial read path also
// releases on success. The reserved writer owns the descriptors through finish.
fn acquire(f: Files&, name: const u8[:], writer: bool, image: u8[>..]&) -> sqlite::Io {
    var wait = BusyWait {};
    var recovered = false;
    loop {
        if !open_files(f, name) { return sqlite::Io.Error; }
        let rc = if writer { sqlite::begin_write(f) } else { sqlite::read_snapshot(f, image) };
        if rc == sqlite::Io.Ok { return rc; }
        // Never retain SHARED during a wait for another writer.
        if writer && close_files(f) != sqlite::Io.Ok { return sqlite::Io.Error; }
        if rc == sqlite::Io.JournalPresent && !recovered {
            let status = recover_named(name);
            if status == sqlite::Outcome.Recovered || status == sqlite::Outcome.Rejected {
                recovered = true;
                continue;
            }
            if status == sqlite::Outcome.Busy && retry(wait) { continue; }
            return sqlite::Io.JournalPresent;
        }
        if rc != sqlite::Io.Busy || !retry(wait) { return rc; }
    }
}

fn reserve(f: Files&, name: const u8[:]) -> sqlite::Io {
    var unused: u8[>..] = [];
    return acquire(f, name, true, unused);
}

fn committed_snapshot(name: const u8[:], image: u8[>..]&) -> sqlite::Io {
    var f = Files {};
    return acquire(f, name, false, image);
}
