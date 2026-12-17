// Initial DD control creation is explicitly granted for one basename.
// First-open uses SQLite's database locks and DELETE journal until a stable
// WAL-mode page one exists. Never replace an inode that a peer may own.
namespace pager_linux;
import sqlite.linux_store;
import sqlite.catalog;
import sqlite.live_recover;
import linux.lock;
import os;
import binary;
import std;

fn recover_catalog(f: Files&, current: const u8[:]) -> sqlite::Outcome {
    var undo: u8[>..] = [];
    var prior: u8[>..] = [];
    if !separate_files(f.db,f.undo) || !read_extent(f.undo,8200,undo,true)
        || !sqlite::catalog_undo(current,undo[..],prior) { return sqlite::Outcome.Rejected; }
    if linux::sync(f.undo) != 0 { return sqlite::Outcome.RecoveryRequired; }
    if prior.len > 0 && current[..4096] != prior[..4096]
        && exact(f.db,0,prior[..4096]) != sqlite::Io.Ok { return sqlite::Outcome.RecoveryRequired; }
    if current.len > prior.len && linux::truncate(f.db,prior.len) != 0 { return sqlite::Outcome.RecoveryRequired; }
    return sqlite::finalize_delete(f,sqlite::Outcome.Recovered);
}

fn install_catalog(f: Files&) -> sqlite::Outcome {
    // One nonblocking request covers PENDING, RESERVED and the whole shared
    // range. No RESERVED byte is held while waiting on a hot journal.
    let lock = linux::lock_exclusive(f.db,0x40000000,512);
    if lock != 0 { return lock_status(lock); }
    if linux::stat(f.db,f.identity) != 0 || !current_name(f) { return sqlite::Outcome.Failed; }
    if !absent(f,"-wal") { return sqlite::Outcome.Busy; }
    let state = inspect_files(f);
    if state != sqlite::Io.Ok && state != sqlite::Io.JournalPresent { return sqlite::lock_result(state); }
    var base: u8[>..] = [];
    if !read_extent(f.db,8*4096,base,true) { return sqlite::Outcome.Rejected; }
    if state == sqlite::Io.JournalPresent { return recover_catalog(f,base[..]); }
    let db,valid = sqlite::catalog_base(base[..]);
    if !valid { return sqlite::Outcome.Rejected; }
    if base.len == 0 || base[18] == 1 {
        var tx = sqlite::ChangeSet { db: db, .. };
        var salt: u8[4] = [0;4];
        if !sqlite::stage_catalog(tx) || !random_bytes(salt[..]) { return sqlite::Outcome.Failed; }
        let status = sqlite::write_locked(f,tx,binary::u32be(salt[..],0));
        if status != sqlite::Outcome.Committed { return status; }
    }
    // A stock last-close removes the WAL. Restore only a missing sidecar
    // for a checked, self-contained WAL image while peers are excluded.
    var wal = linux::File {};
    if linux::open_file(f.dir,"control.db-wal",wal,true) != 0 { return sqlite::Outcome.Failed; }
    let ok = linux::sync(wal) == 0 && linux::sync(f.dir) == 0;
    if linux::close(wal) != 0 || !ok { return sqlite::Outcome.Uncertain; }
    return sqlite::Outcome.Committed;
}

fn control_files(f: Files&) -> sqlite::Outcome {
    let path = "control.db";
    f.length = path.len;
    copy_from(f.name[..path.len],path);
    if linux::directory(".",f.dir) != 0 { return sqlite::Outcome.Failed; }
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
    var wal = linux::File {};
    let rc = linux::open_file(f.dir,"control.db-wal",wal);
    if rc == 0 {
        if linux::close(wal) != 0 { return sqlite::Outcome.Failed; }
        return sqlite::Outcome.Committed;
    }
    if rc != -2 { return sqlite::Outcome.Rejected; }
    return install_catalog(f);
}

fn prepare_control() -> bool {
    var wait = BusyWait {};
    var recovered = false;
    loop {
        var f = Files {};
        let status = control_files(f);
        if close_files(f) != sqlite::Io.Ok { return false; }
        if status == sqlite::Outcome.Committed { return true; }
        if status == sqlite::Outcome.Recovered && !recovered { recovered = true; continue; }
        if status != sqlite::Outcome.Busy || !busy_delay(wait) { return false; }
    }
}
