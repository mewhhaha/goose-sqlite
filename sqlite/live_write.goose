// Bounded multi-region WAL append. Assumes a durable existing WAL pathname, Linux
// x64 and powersafe overwrite as on the default SQLite unix VFS.
namespace pager_linux;
import sqlite.live_wal;
import sqlite.wal_index;
import sqlite.transaction;
import linux.file;
import linux.lock;
import linux.shared;
import binary;
import std;
import os;

fn clean_index(r: const WalReader&, log: const u8[:], buf: u8[:]) -> bool {
    let count: i64 = binary::u32le(r.header[..],16);
    if count < 1 || count > sqlite::LIVE_FRAMES { return false; }
    if !sqlite::build_lookup(log,count,buf) { return false; }
    return lookup_matches(r,buf);
}

fn lookup_matches(r: const WalReader&, buf: const u8[:]) -> bool {
    for i in 34..(buf.len/4) {
        if linux::load_acquire(r.region,i*4) != binary::u32le(buf,i*4) { return false; }
    }
    return true;
}

fn publish_word(r: const WalReader&, offset: i64, word: u32) -> bool {
    return linux::store_release(r.region,offset,word) == 0
        && linux::load_acquire(r.region,offset) == word;
}

// Only the exclusive writer changes the directory or hash. One naturally
// aligned x64 release store replaces an empty u16 and preserves the adjacent
// u16 exactly. Stock readers can only observe an old or new complete lane.
fn publish_entry(r: const WalReader&, buf: u8[:], frame: i64, page: u32) -> bool {
    let addr = sqlite::frame_address(frame);
    let off = addr.region*SHM_SIZE;
    if off+SHM_SIZE > buf.len { return false; }
    let pos = sqlite::index_entry(buf[off..off+SHM_SIZE],addr,page);
    if pos < 0 { return false; }
    let aligned = off + pos - pos%4;
    let word = binary::u32le(buf,aligned);
    let before: i64 = word;
    if linux::load_acquire(r.region,aligned) != before - (addr.local_frame << ((pos%4)*8)) { return false; }
    return publish_word(r,off+addr.page_offset,page) && publish_word(r,aligned,word);
}

fn publish_header<S>(r: const WalReader&, header: const u8[:], offset: i64, observer: S&) -> bool {
    for i in 12 {
        if !publish_word(r,offset+i*4,binary::u32le(header,4*i)) { return false; }
        if i == 5 { observer.phase("half",offset); }
    }
    linux::shared_barrier();
    observer.phase("copy",offset);
    return true;
}

fn append_locked<S,B>(r: WalReader&, dir: const linux::Directory&, batch: const B&,
                    observer: S&) -> sqlite::Outcome {
    let mx: i64 = binary::u32le(r.header[..],16);
    if !confirm_slot(r) { return sqlite::Outcome.Busy; }
    if mx == 0 { return begin_generation(r,dir,batch,observer); }
    let backfill = linux::load_acquire(r.region,96);
    if mx >= sqlite::LIVE_FRAMES || backfill < 0 || backfill >= mx
        || linux::load_acquire(r.region,128) < backfill {
        return sqlite::Outcome.Rejected;
    }
    if append_extent(r,mx) < 0 { return sqlite::Outcome.RecoveryRequired; }
    var image: u8[>..] = [];
    var prefix: u8[>..] = [];
    var frames: u8[>..] = [];
    if !read_pinned(r,image,prefix,true) {
        return sqlite::Outcome.RecoveryRequired;
    }
    if batch.encode_frames(image[..],prefix[..],frames).len != 0 {
        return sqlite::Outcome.Rejected;
    }
    // Keep lookup scratch out of the snapshot read and encoder lifetimes.
    var buf: u8[>..] = [];
    buf.resize(sqlite::index_bytes(mx),0);
    if !sqlite::build_lookup(prefix[..],mx,buf[..]) { return sqlite::Outcome.RecoveryRequired; }
    return publish_suffix(r,mx,frames[..],buf,observer);
}

fn publish_suffix<S>(r: WalReader&, mx: i64, frames: const u8[:], buf: u8[>..]&, observer: S&) -> sqlite::Outcome {
    let last = mx + frames.len/sqlite::FRAME_SIZE;
    if last > sqlite::LIVE_FRAMES { return sqlite::Outcome.Rejected; }
    let active = sqlite::index_bytes(mx);
    buf.resize(sqlite::index_bytes(last),0);
    if !map_index(r,buf.len,true,observer) { return sqlite::Outcome.Failed; }
    if !confirm_slot(r) || !lookup_matches(r,buf[..active]) {
        return sqlite::Outcome.RecoveryRequired;
    }
    // Old index capacity survives TRUNCATE. Only clear newly entered
    // regions. No pinned reader can address a frame beyond mx.
    if active < buf.len {
        if !clear_words(r,active,buf.len) { return sqlite::Outcome.Failed; }
        linux::shared_barrier();
        observer.phase("cleared",0);
    }
    let end = 32+mx*sqlite::FRAME_SIZE;
    let physical = append_extent(r,mx);
    if physical < end { return sqlite::Outcome.RecoveryRequired; }
    if physical > end {
        // A partial overwrite must never turn stale payload into a
        // complete, bad-checksum frame bearing this generation's salts.
        if linux::truncate(r.log,end) != 0 || linux::sync(r.log) != 0 { return sqlite::Outcome.Failed; }
        observer.phase("retired",0);
    }
    observer.phase("locked",0);
    return publish_frames(r,mx,end,frames,buf[..],observer);
}

fn publish_frames<S>(r: const WalReader&, mx: i64, start: i64, frames: const u8[:],
                     buf: u8[:], observer: S&) -> sqlite::Outcome {
    var header: u8[48] = [0; 48];
    sqlite::next_header(r.header[..],frames[..],header[..]);
    let count = frames.len/sqlite::FRAME_SIZE;
    for i in count {
        let offset = i*sqlite::FRAME_SIZE;
        let frame = frames[offset..offset+sqlite::FRAME_SIZE];
        let h, rc = linux::write_at(r.log,start+offset,frame[..24]);
        if h != 24 || rc != 0 { return sqlite::Outcome.Uncertain; }
        observer.phase("header",i);
        let n, issue = linux::write_at(r.log,start+offset+24,frame[24..]);
        if n != 4096 || issue != 0 { return sqlite::Outcome.Uncertain; }
        observer.phase("frame",i);
    }
    if linux::sync(r.log) != 0 { return sqlite::Outcome.Uncertain; }
    observer.phase("synced",0);
    for i in count {
        if !publish_entry(r,buf[..],mx+i+1,binary::u32be(frames[..],i*sqlite::FRAME_SIZE)) {
            return sqlite::Outcome.Uncertain;
        }
        observer.phase("entry",i);
    }
    if !publish_header(r,header[..],48,observer) || !publish_header(r,header[..],0,observer) {
        return sqlite::Outcome.Uncertain;
    }
    var check: u8[48] = [0; 48];
    if !index_header(r.region,check[..]) || check[..] != header[..] { return sqlite::Outcome.Uncertain; }
    return sqlite::Outcome.Committed;
}

fn append_wal<S>(dir: const linux::Directory&, name: const u8[:], expected: i64,
                 op: sqlite::Mutation, observer: S&) -> sqlite::Outcome {
    var r = WalReader {};
    let pin = begin_read(r,dir,name,true,true);
    if pin == Pin.Busy { return sqlite::Outcome.Busy; }
    if pin != Pin.Pinned { return sqlite::Outcome.Rejected; }
    var result = sqlite::Outcome.Rejected;
    var ok = true;
    if (r.slot > 0 || binary::u32le(r.header[..],16) == 0) && journal_absent(dir,name) {
        observer.phase("pinned",0);
        let lock = linux::lock_exclusive(r.shm,WAL_WRITE,1);
        if lock == 0 {
            let ckpt = linux::lock_shared(r.shm,WAL_CKPT,1);
            if ckpt == 0 {
                let ops = [op];
                let batch = sqlite::Batch { ops: ops[..], floor: expected, exact: true, .. };
                result = append_locked(r,dir,batch,observer);
                if linux::unlock(r.shm,WAL_CKPT,1) != 0 { ok = false; }
            } else { result = if linux::lock_busy(ckpt) { sqlite::Outcome.Busy } else { sqlite::Outcome.Failed }; }
            if linux::unlock(r.shm,WAL_WRITE,1) != 0 { ok = false; }
            observer.phase("unlocked",0);
        } else { result = if linux::lock_busy(lock) { sqlite::Outcome.Busy } else { sqlite::Outcome.Failed }; }
    }
    if !end_read(r) || !ok { return sqlite::Outcome.Uncertain; }
    observer.phase("released",0);
    return result;
}

// Only WRITE or exclusive first-owner recovery may extend. Allocate each
// new 4 KiB page before mapping it so a failed allocation is an I/O error.
// A kill leaves a page-aligned, reusable extent. Keep every existing byte
// and all kernel locks. Only this handle's own mapping is ever replaced.
fn map_index<S>(r: WalReader&, size: i64, grow: bool, observer: S&) -> bool {
    if size < SHM_SIZE || size > sqlite::LIVE_INDEX_LIMIT || size%SHM_SIZE != 0 { return false; }
    var info = linux::FileStat {};
    if linux::stat(r.shm,info) != 0 || info.size < 0 || info.size > sqlite::LIVE_INDEX_LIMIT
        || info.size%4096 != 0 || (!grow && info.size < size) { return false; }
    var pos = info.size;
    while pos < size {
        let n,rc = linux::write_at(r.shm,pos+4095,"\0");
        if n != 1 || rc != 0 { return false; }
        pos += 4096;
        observer.phase("grow",pos/4096);
    }
    if r.region.token != 0 {
        if size == SHM_SIZE { return true; }
        if linux::unmap(r.region) != 0 { return false; }
    }
    if linux::map_shared(r.shm,0,size,true,r.region) != 0 { return false; }
    observer.phase("mapped",size/SHM_SIZE);
    return true;
}

// Stock RESTART overwrites the beginning of an existing WAL. Old
// generations may remain after the current commit. Call only with WRITE
// or exclusive recovery. This is an extent hint, never a checksum proof.
// Walk backwards through complete older-salt runs. A partial, conflicting
// or unrecognized suffix keeps its physical length and must fail the
// existing exact-end test. Never skip a current-salt frame.
fn generation_extent(file: const linux::File&, size: i64) -> i64 {
    if size <= 32+sqlite::FRAME_SIZE || size > sqlite::LIVE_WAL_LIMIT
        || (size-32)%sqlite::FRAME_SIZE != 0 { return size; }
    var head: u8[32] = [0;32];
    let n,rc = linux::read_at(file,0,head[..]);
    if rc != 0 || n != head.len { return -1; }
    let salt: i64 = binary::u32be(head[..],16);
    if binary::u32be(head[..],12) == 0 { return size; }
    var prior: i64 = 2147483648;
    var nonce: i64 = 0;
    var pos = size;
    var frame: u8[16] = [0;16];
    while pos > 32 {
        let got,err = linux::read_at(file,pos-sqlite::FRAME_SIZE,frame[..]);
        if err != 0 || got != frame.len { return -1; }
        if frame[8..16] == head[16..24] { return pos; }
        let old: i64 = binary::u32be(frame[..],8);
        let age = (salt-old+4294967296)%4294967296;
        let second: i64 = binary::u32be(frame[..],12);
        let page: i64 = binary::u32be(frame[..],0);
        if age <= 0 || age > prior || age >= 2147483648
            || (age == prior && nonce != second) || page == 0 || page > sqlite::MAX_IMAGE/4096
            || binary::u32be(frame[..],4) > sqlite::MAX_IMAGE/4096 { return size; }
        prior = age;
        nonce = second;
        pos -= sqlite::FRAME_SIZE;
    }
    return size;
}

// Return the physical size so a publisher can retire an old suffix
// after checking the entire current prefix and before the first write.
fn append_extent(r: const WalReader&, mx: i64) -> i64 {
    var info = linux::FileStat {};
    let end = 32+mx*sqlite::FRAME_SIZE;
    if mx < 1 || mx > sqlite::LIVE_FRAMES
        || linux::stat(r.shm,info) != 0 || info.size < sqlite::index_bytes(mx)
        || info.size > sqlite::LIVE_INDEX_LIMIT || info.size%4096 != 0
        || linux::stat(r.log,info) != 0 || info.size < end { return -1; }
    if info.size != end && generation_extent(r.log,info.size) != end { return -1; }
    return info.size;
}

fn exact_length(r: const WalReader&, mx: i64) -> bool {
    return append_extent(r,mx) == 32+mx*sqlite::FRAME_SIZE;
}

// Slot zero protects the base throughout the first transaction. A stock
// TRUNCATE may leave the old directory intact, while a cold stock opener
// leaves an empty index with no page geometry. Require zero physical length
// in either case. A failed first attempt may have left a recoverable commit.
fn empty_extent(r: const WalReader&) -> bool {
    var info = linux::FileStat {};
    return linux::stat(r.shm,info) == 0 && info.size >= SHM_SIZE
        && info.size <= sqlite::LIVE_INDEX_LIMIT && info.size%4096 == 0
        && linux::stat(r.log,info) == 0 && info.size == 0;
}

fn clear_words(r: const WalReader&, start: i64, stop: i64) -> bool {
    for i in (start/4)..(stop/4) {
        if !publish_word(r,i*4,0) { return false; }
    }
    return true;
}

fn clear_generation<S>(r: const WalReader&,observer: S&) -> bool {
    // WRITE excludes other publishers. No frame is visible at mxFrame=0.
    for slot in 1..5 {
        let mark = linux::load_acquire(r.region,100+4*slot);
        if mark != 0 && mark != 0xffffffff { return false; }
    }
    if !clear_words(r,sqlite::DIRECTORY_START,16384) { return false; }
    observer.phase("directory",0);
    if !clear_words(r,16384,SHM_SIZE) { return false; }
    linux::shared_barrier();
    return true;
}

fn begin_generation<S,B>(r: const WalReader&, dir: const linux::Directory&, batch: const B&,
                       observer: S&) -> sqlite::Outcome {
    if r.slot != 0 || !empty_extent(r)
        || !separate_files(r.db,r.shm) { return sqlite::Outcome.RecoveryRequired; }
    var base: u8[>..] = [];
    var prefix: u8[>..] = [];
    var frames: u8[>..] = [];
    if !read_pinned(r,base,prefix,true) { return sqlite::Outcome.Rejected; }
    var salts: u8[8] = [0; 8];
    if !random_bytes(salts[..]) || salts[..] == r.header[32..40] { return sqlite::Outcome.Failed; }
    prefix.resize(32,0);
    sqlite::generation_header(prefix[..],salts[..]);
    if batch.encode_frames(base[..],prefix[..],frames).len != 0
        || frames.len/sqlite::FRAME_SIZE > sqlite::FIRST_REGION_FRAMES { return sqlite::Outcome.Rejected; }
    return publish_generation(r,dir,prefix[..],frames[..],observer);
}

fn publish_generation<S>(r: WalReader&, dir: const linux::Directory&, prefix: const u8[:],
                         frames: const u8[:], observer: S&) -> sqlite::Outcome {
    var buf: u8[>..] = [];
    buf.resize(SHM_SIZE,0);
    let readers = linux::lock_exclusive(r.shm,WAL_READ+1,4);
    if linux::lock_busy(readers) { return sqlite::Outcome.Busy; }
    if readers != 0 { return sqlite::Outcome.Failed; }
    let cleared = confirm_slot(r) && clear_generation(r,observer);
    if linux::unlock(r.shm,WAL_READ+1,4) != 0 || !cleared { return sqlite::Outcome.Failed; }
    observer.phase("locked",0);
    let n,rc = linux::write_at(r.log,0,prefix[..]);
    if n != 32 || rc != 0 { return sqlite::Outcome.Uncertain; }
    observer.phase("walheader",0);
    if linux::sync(r.log) != 0 { return sqlite::Outcome.Uncertain; }
    observer.phase("headersync",0);
    if linux::sync(dir) != 0 { return sqlite::Outcome.Uncertain; }
    observer.phase("namesync",0);
    return publish_frames(r,0,32,frames[..],buf[..],observer);
}
