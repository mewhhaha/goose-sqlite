// One persistent read-only pager per observing owner. Commands are serialized
// by the owning executor. IDs and counters must never be copied into workers.
namespace ddsql;
import std;
import linux.file;
import sqlite.live_wal;

struct Observer {
    reader: pager_linux::WalReader = pager_linux::WalReader {},
    last: u8[48] = [0;48],
    version: i64 = 0,
    pending: i64 = 0,
    sampling: bool = false,
    failed: bool = false,
}

fn identical(a: const linux::File&, b: const linux::File&) -> bool {
    var left = linux::FileStat {};
    var right = linux::FileStat {};
    return linux::stat(a,left) == 0 && linux::stat(b,right) == 0
        && left.device == right.device && left.inode == right.inode;
}

fn observe(o: Observer&, owner: const pager_linux::WalReader&,
           dir: const linux::Directory&, name: const u8[:]) -> bool {
    if o.failed { return false; }
    if o.reader.db.handle != 0 { return true; }
    // Require the original file family. An auxiliary open must never
    // recover, create a sidecar, or sample a replacement at the same path.
    if pager_linux::attach_live(o.reader,dir,name,true,false,false)
        && identical(owner.db,o.reader.db) && identical(owner.log,o.reader.log)
        && identical(owner.shm,o.reader.shm) { return true; }
    if !pager_linux::end_read(o.reader) { o.failed = true; }
    return false;
}

fn register_write(o: Observer&, delta: i64) {
    if o.failed { return; }
    if delta == 1 && o.pending < 2147483647 { o.pending += 1; return; }
    if delta == -1 && o.pending > 0 { o.pending -= 1; return; }
    // The ABI is void. A broken registration sequence disables cache hits
    // through close instead of silently restoring an idle state.
    o.failed = true;
}

fn sample(o: Observer&) -> i64 {
    if o.reader.db.handle == 0 || o.pending != 0 || o.sampling || o.failed { return -1; }
    o.sampling = true;
    var valid = false;
    if pager_linux::index_header(o.reader.region,o.reader.header[..]) {
        // A single nonblocking attempt. pin_slot rechecks the complete
        // publication after locking, including the database-only case.
        valid = pager_linux::pin_slot(o.reader,true) == pager_linux::Pin.Pinned;
    }
    if !pager_linux::release_pin(o.reader) {
        o.failed = true;
        let _ = pager_linux::end_read(o.reader);
    }
    o.sampling = false;
    if !valid || o.failed || o.pending != 0 { return -1; }

    // SQLite data_version is local to the observer. Multiple published
    // commits between successful samples produce a single transition.
    // Include salts and checksums so a reset to the same mxFrame counts.
    if o.version == 0 || o.last[..] != o.reader.header[..] {
        if o.version == 9223372036854775807 { o.failed = true; return -1; }
        o.last[..].move_from(o.reader.header[..]);
        o.version = if o.version == 0 { 2 } else { o.version+1 };
    }
    return o.version;
}
