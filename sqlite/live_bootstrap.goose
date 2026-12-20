// Provision only DD's validated control, cache and numbered shard paths.
// First-open uses SQLite's database locks and DELETE journal until a stable
// WAL-mode page one exists. Never replace an inode that a peer may own.
namespace pager_linux;
import sqlite.linux_store;
import sqlite.catalog;
import sqlite.window;
import sqlite.live_recover;
import linux.lock;
import os;
import binary;
import std;

fn recover_catalog(f: Files&, current: const u8[:], target: sqlite::Target) -> sqlite::Outcome {
    var undo: u8[>..] = [];
    var prior: u8[>..] = [];
    if !separate_files(f.db,f.undo) || !read_extent(f.undo,12304,undo,true)
        || !sqlite::catalog_undo(current,undo[..],target,prior) { return sqlite::Outcome.Rejected; }
    if linux::sync(f.undo) != 0 { return sqlite::Outcome.RecoveryRequired; }
    for i in min(2,prior.len/4096) {
        let pos = i*4096;
        let old = prior[pos..pos+4096];
        if current[pos..pos+4096] != old && exact(f.db,pos,old) != sqlite::Io.Ok {
            return sqlite::Outcome.RecoveryRequired;
        }
    }
    if current.len > prior.len && linux::truncate(f.db,prior.len) != 0 { return sqlite::Outcome.RecoveryRequired; }
    return sqlite::finalize_delete(f,sqlite::Outcome.Recovered);
}

fn install_catalog(f: Files&, target: sqlite::Target) -> sqlite::Outcome {
    // One nonblocking request covers PENDING, RESERVED and the whole shared
    // range. No RESERVED byte is held while waiting on a hot journal.
    let lock = linux::lock_exclusive(f.db,0x40000000,512);
    if lock != 0 { return lock_status(lock); }
    if linux::stat(f.db,f.identity) != 0 || !current_name(f) { return sqlite::Outcome.Failed; }
    if !absent(f,"-wal") { return sqlite::Outcome.Busy; }
    let state = inspect_files(f);
    if state != sqlite::Io.Ok && state != sqlite::Io.JournalPresent { return sqlite::lock_result(state); }
    if large_base(f.db) {
        var w = Window { db: f.db, wal: linux::File {}, .. };
        if state != sqlite::Io.Ok || !scan_window(w,0,"") || !window_catalog(w,target) || !admit_memory(w) { return sqlite::Outcome.Rejected; }
    } else {
        var base: u8[>..] = [];
        if !read_extent(f.db,sqlite::MAX_PAGER_PAGES*4096,base,true) { return sqlite::Outcome.Rejected; }
        if state == sqlite::Io.JournalPresent { return recover_catalog(f,base[..],target); }
        let db,valid = sqlite::catalog_base(base[..],target);
        if !valid { return sqlite::Outcome.Rejected; }
        if base.len == 0 || base[18] == 1 {
            var tx = sqlite::ChangeSet { db: db, .. };
            var salt: u8[4] = [0;4];
            if !sqlite::stage_catalog(tx,target) || !random_bytes(salt[..]) { return sqlite::Outcome.Failed; }
            let status = sqlite::write_locked(f,tx,binary::u32be(salt[..],0));
            if status != sqlite::Outcome.Committed { return status; }
        }
    }
    // A stock last-close removes the WAL. Restore only a missing sidecar
    // for a checked, self-contained WAL image while peers are excluded.
    var name: u8[>..] = [];
    sidecar(f,"-wal",name);
    var wal = linux::File {};
    if linux::open_file(f.dir,name[..],wal,true) != 0 { return sqlite::Outcome.Failed; }
    let ok = linux::sync(wal) == 0 && linux::sync(f.dir) == 0;
    if linux::close(wal) != 0 || !ok { return sqlite::Outcome.Uncertain; }
    return sqlite::Outcome.Committed;
}

fn catalog_files(f: Files&, path: const u8[:], target: sqlite::Target) -> sqlite::Outcome {
    f.length = path.len;
    f.name[..path.len].move_from(path);
    let opened = linux::open_file(f.dir,path,f.db);
    if opened == -2 {
        if !absent(f,"-wal") || !absent(f,"-shm") || !absent(f,"-journal") {
            // A concurrent creator can win between the first open and probe.
            if linux::open_file(f.dir,path,f.db) == 0 { return sqlite::Outcome.Busy; }
            return sqlite::Outcome.Rejected;
        }
        let code = linux::open_file(f.dir,path,f.db,true);
        if code == -17 { return sqlite::Outcome.Busy; }
        if code != 0 { return sqlite::Outcome.Failed; }
    } else if opened != 0 { return sqlite::Outcome.Failed; }
    var name: u8[>..] = [];
    sidecar(f,"-wal",name);
    var wal = linux::File {};
    let rc = linux::open_file(f.dir,name[..],wal);
    if rc == 0 {
        if linux::close(wal) != 0 { return sqlite::Outcome.Failed; }
        return sqlite::Outcome.Committed;
    }
    if rc != -2 { return sqlite::Outcome.Rejected; }
    return install_catalog(f,target);
}

// The only permitted child of the granted data directory. O_NOFOLLOW
// and O_DIRECTORY bind each shard and its sidecars to the opened directory.
fn enter_state(dir: linux::Directory&, create: bool = true) -> bool {
    // Avoid a failing mkdir on every existing shard. Keep the parent
    // sync even when a peer created state just before this open.
    var fd = linux::open_at("state",dir.handle-1,0x30000);
    if create && fd == -2 {
        let _ = make_dir("state");
        fd = linux::open_at("state",dir.handle-1,0x30000);
    }
    if fd < 0 { return false; }
    let synced = !create || linux::sync(dir) == 0;
    let closed = linux::close(dir) == 0;
    dir.handle = fd+1;
    return synced && closed;
}

fn prepare_catalog(dir: linux::Directory&, path: const u8[:], target: sqlite::Target) -> bool {
    if target == sqlite::Target.Shard && !enter_state(dir) { return false; }
    var wait = BusyWait {};
    var recovered = false;
    loop {
        var f = Files {};
        f.dir.handle = dir.handle;
        dir.handle = 0;
        let status = catalog_files(f,path,target);
        dir.handle = f.dir.handle;
        f.dir.handle = 0;
        if close_files(f) != sqlite::Io.Ok { return false; }
        if status == sqlite::Outcome.Committed { return true; }
        if status == sqlite::Outcome.Recovered && !recovered { recovered = true; continue; }
        if status != sqlite::Outcome.Busy || !busy_delay(wait) { return false; }
    }
}
