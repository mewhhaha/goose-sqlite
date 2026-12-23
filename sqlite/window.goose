// A clean cache belongs to exactly one read mark and file-handle pair.
// It dies before the mark is released. A returned page is borrowed only
// until the next fetch. Dirty pages live separately in ChangeSet.
namespace pager_linux;
import sqlite.live_wal;
import sqlite.catalog;
import sqlite.leaf;
import sqlite.shard_audit;
import sqlite.wal_index;
import linux.file;
import linux.shared;
import linux.lock;
import binary;
import std;

const WINDOW_SLOTS: i64 = 32;
const WINDOW_LIMIT: i64 = sqlite::LIVE_PAGE_LIMIT;

// Direct AOT lowers byte-vector resize with a fill value to a per-byte
// loop. Copy an immutable zero span into each new private buffer instead.
// Scratch buffers below belong to one serialized single-threaded worker
// instance (each DD worker thread runs in its own isolated Wasm memory);
// no page, key, mapping or validation state survives a call.
const ZERO_BLOCK: u8[65536] = [0;65536];
var scratch_page: u8[4096] = [0;4096];
var scan_branch: u8[4096] = [0;4096];
// Single shared scratch buffer for mutually exclusive batched I/O paths
// (scan_pages <= 64 frames + 32B WAL header = 263712B, revision_page <= 64
// pages = 262144B, audit_base_page 4x16 pages = 262144B, read_kv_direct =
// 4096B, read_floor_direct = 8192B/16384B). Keeps RSS < 16 MiB.
var batch_buf: u8[263712] = [0;263712];
// Monotonic ownership counter incremented before every batch_buf overwrite so
// no nested or stale Window can ever read frames written by another path.
var batch_gen: i64 = 0;
// Process-local audit MAP_SHARED slots (serialized single-threaded worker).
// Held at module scope so a failed linux::unmap preserves its token across
// local Window lifetimes and retries cleanly before any future map_shared.
var audit_reg0: linux::Region = linux::Region {};
var audit_reg1: linux::Region = linux::Region {};

fn zero_buffer(buf: u8[>..]&, length: i64) {
    while buf.len < length {
        buf.append(ZERO_BLOCK[..min(length-buf.len,ZERO_BLOCK.len)]);
    }
}

root struct Window {
    db: linux::File,
    wal: linux::File,
    size: i64 = 0,
    pages: i64 = 0,
    target: sqlite::Target = sqlite::Target.None,
    tags: i64[WINDOW_SLOTS] = [0;WINDOW_SLOTS],
    age: i64[WINDOW_SLOTS] = [0;WINDOW_SLOTS],
    used_slots: i64 = 0,
    clock: i64 = 0,
    // A writer may choose a lower dirty ceiling. Allocation stays
    // private to the generation and only a changed trunk needs a frame.
    budget: i64 = sqlite::CACHE_DIRTY,
    // Private edits are distinct from evictable clean pages. Never
    // cache a borrowed dirty slice across a stage or allocation.
    added: i64 = 0,
    numbers: i64[>..] = [],
    frames: u8[>..] = [],
    operation: u16 = 0,
    touched: u16[sqlite::CACHE_DIRTY] = [0;sqlite::CACHE_DIRTY],
    free_head: i64 = 0,
    free_left: i64 = 0,
    consumed: i64 = 0,
    ownership: u8[>..] = [],
    retired: i64[>..] = [],
    data: u8[>..] = [],
    latest: i64[>..] = [],
    region: u8[>..] = [],
    head: u8[32] = [0;32],
    mx: i64 = 0,
    a: i64 = 0,
    b: i64 = 0,
    allow_batch_cache: bool = false,
    batch_mx: i64 = 0,
    batch_gen_id: i64 = 0,
    audit_active: bool = false,
    audit_first0: i64 = 0,
    audit_count0: i64 = 0,
    audit_first1: i64 = 0,
    audit_count1: i64 = 0,
    audit_bstart: i64[4] = [0;4],
    audit_bstop: i64[4] = [0;4],
    audit_bnext: i64 = 0,
    audit_lru: i64 = 0,
    audit_disabled: bool = false,
}

fn clear_window(w: Window&) {
    w.size = 0;
    w.pages = 0;
    w.target = sqlite::Target.None;
    for i in w.used_slots { w.tags[i] = 0; w.age[i] = 0; }
    w.used_slots = 0;
    w.clock = 0;
    w.budget = sqlite::CACHE_DIRTY;
    w.added = 0;
    w.numbers.clear();
    w.frames.clear();
    w.operation = 0;
    w.free_head = 0;
    w.free_left = 0;
    w.consumed = 0;
    w.ownership.clear();
    w.retired.clear();
    w.data.clear();
    w.latest.clear();
    w.region.clear();
    w.mx = 0;
    w.a = 0;
    w.b = 0;
    w.batch_mx = 0;
    w.batch_gen_id = 0;
    w.audit_active = false;
    let _ = audit_release_slots(w);
    w.audit_lru = 0;
    w.audit_disabled = false;
}

// Attempt to unmap both audit MAP_SHARED slots independently, preserving each
// Region token if linux::unmap fails so no shared-region slot is leaked.
fn audit_release_slots(w: Window&) -> bool {
    var ok0 = true;
    if audit_reg0.token != 0 {
        if linux::unmap(audit_reg0) == 0 {
            audit_reg0 = linux::Region {};
        } else {
            ok0 = false;
        }
    }
    w.audit_first0 = 0;
    w.audit_count0 = 0;
    var ok1 = true;
    if audit_reg1.token != 0 {
        if linux::unmap(audit_reg1) == 0 {
            audit_reg1 = linux::Region {};
        } else {
            ok1 = false;
        }
    }
    w.audit_first1 = 0;
    w.audit_count1 = 0;
    for bi in 4 {
        w.audit_bstart[bi] = 0;
        w.audit_bstop[bi] = 0;
    }
    w.audit_bnext = 0;
    return ok0 && ok1;
}

fn large_base(file: const linux::File&) -> bool {
    var info = linux::FileStat {};
    return linux::stat(file,info) == 0 && info.size > sqlite::MAX_PAGER_PAGES*4096;
}

// nPage can cross the image adapter's boundary while the base is
// unchanged. The first sample only selects a reader. Writers and reset
// decide under their locks and every path validates the pinned extent.
fn large_snapshot(r: const WalReader&) -> bool {
    return binary::u32le(r.header[..],20) > sqlite::MAX_PAGER_PAGES || large_base(r.db);
}

fn read_exact(file: const linux::File&, offset: i64, buf: u8[:]) -> bool {
    let n,rc = linux::read_at(file,offset,buf);
    return rc == 0 && n == buf.len;
}

// One sortable word per committed frame. The low 16 bits fit all
// three regions. The high 32 bits are an unsigned SQLite page number.
// Keep the last frame per page in ascending page order for backfill.
const FRAME_UNIT: i64 = 65536;

fn finish_map(w: Window&) {
    sort(w.latest[..]) { a,b => a < b };
    var size = 0;
    for i in w.latest.len {
        let word = w.latest[i];
        if size == 0 || w.latest[size-1]/FRAME_UNIT != word/FRAME_UNIT { size += 1; }
        w.latest[size-1] = word;
    }
    w.latest.resize(size,0);
}

// The committed page count can exceed the physical base. In the sorted,
// unique latest-frame map, page one must describe that growth and every
// missing page (including a torn last base page) must be in the suffix.
// The SQLite pending-byte page is reserved and has no frame.
fn covers_extent(size: i64, pages: i64, latest: const i64[:]) -> bool {
    if size < 4096 || !sqlite::live_page(pages) || pages*4096 < size { return false; }
    if pages*4096 == size { return true; }
    if latest.len == 0 || latest[0]/FRAME_UNIT != 1 { return false; }
    var n = pages;
    var i = latest.len;
    while n > size/4096 {
        if n != sqlite::LOCK_PAGE {
            if i == 0 || latest[i-1]/FRAME_UNIT != n { return false; }
            i -= 1;
        }
        n -= 1;
    }
    return true;
}

fn latest_frame_in(latest: const i64[:], page: i64) -> i64 {
    var left = 0;
    var right = latest.len;
    while left < right {
        let mid = (left+right)/2;
        let word = latest[mid];
        let n = word/FRAME_UNIT;
        if n == page { return word%FRAME_UNIT; }
        if n < page { left = mid+1; } else { right = mid; }
    }
    return 0;
}

fn latest_frame(w: const Window&, page: i64) -> i64 {
    return latest_frame_in(w.latest[..],page);
}

fn fetch(w: Window&, n: i64) -> const u8[:] {
    if w.numbers.len > 0 {
        if n > 0 && n <= w.ownership.len && w.ownership[n-1] == 3 { return ""; }
        for number,i in w.numbers {
            if number == n { return w.frames[i*sqlite::FRAME_SIZE+24..(i+1)*sqlite::FRAME_SIZE]; }
        }
    }
    return pinned_page(w,n);
}

fn audit_base_page(w: Window&, n: i64) -> const u8[:] {
    w.batch_mx = 0;
    batch_gen += 1;
    let base_pages = w.size / 4096;
    for bi in 4 {
        if n >= w.audit_bstart[bi] && n < w.audit_bstop[bi] {
            let off = bi * 65536 + (n - w.audit_bstart[bi]) * 4096;
            return batch_buf[off..off + 4096];
        }
    }
    var use0 = false;
    if w.audit_count0 > 0 && n >= w.audit_first0 && n - w.audit_first0 < w.audit_count0 {
        use0 = true;
        w.audit_lru = 1;
    } else if w.audit_count1 > 0 && n >= w.audit_first1 && n - w.audit_first1 < w.audit_count1 {
        use0 = false;
        w.audit_lru = 0;
    } else {
        let aligned = 1 + ((n - 1) / SCAN_PAGES) * SCAN_PAGES;
        let cnt = min(SCAN_PAGES, base_pages - aligned + 1);
        if w.audit_lru == 0 {
            if audit_reg0.token != 0 {
                if linux::unmap(audit_reg0) != 0 {
                    w.audit_count0 = 0;
                    w.audit_disabled = true;
                    return "";
                }
                audit_reg0 = linux::Region {};
            }
            w.audit_first0 = aligned;
            w.audit_count0 = cnt;
            if linux::map_shared(w.db, (aligned - 1) * 4096, cnt * 4096, false, audit_reg0) != 0 {
                w.audit_count0 = 0;
                w.audit_disabled = true;
                return "";
            }
            use0 = true;
            w.audit_lru = 1;
        } else {
            if audit_reg1.token != 0 {
                if linux::unmap(audit_reg1) != 0 {
                    w.audit_count1 = 0;
                    w.audit_disabled = true;
                    return "";
                }
                audit_reg1 = linux::Region {};
            }
            w.audit_first1 = aligned;
            w.audit_count1 = cnt;
            if linux::map_shared(w.db, (aligned - 1) * 4096, cnt * 4096, false, audit_reg1) != 0 {
                w.audit_count1 = 0;
                w.audit_disabled = true;
                return "";
            }
            use0 = false;
            w.audit_lru = 0;
        }
    }
    let sfirst = if use0 { w.audit_first0 } else { w.audit_first1 };
    let scount = if use0 { w.audit_count0 } else { w.audit_count1 };
    let run = min(16, sfirst + scount - n);
    let bi = w.audit_bnext;
    w.audit_bnext = (bi + 1) & 3;
    w.audit_bstart[bi] = 0;
    w.audit_bstop[bi] = 0;
    let bbase = bi * 65536;
    let rc = if use0 {
        linux::read_region(audit_reg0, (n - sfirst) * 4096, batch_buf[bbase..bbase + run * 4096])
    } else {
        linux::read_region(audit_reg1, (n - sfirst) * 4096, batch_buf[bbase..bbase + run * 4096])
    };
    if rc != 0 {
        w.audit_disabled = true;
        return "";
    }
    w.audit_bstart[bi] = n;
    w.audit_bstop[bi] = n + run;
    return batch_buf[bbase..bbase + 4096];
}

fn seed_page(w: Window&, n: i64, page: const u8[:]) {
    if page.len != 4096 || w.used_slots >= WINDOW_SLOTS { return; }
    let slot = w.used_slots;
    zero_buffer(w.data,(slot+1)*4096);
    w.data[slot*4096..(slot+1)*4096].move_from(page);
    w.tags[slot] = n;
    w.clock += 1;
    w.age[slot] = w.clock;
    w.used_slots = slot + 1;
}

fn pinned_page(w: Window&, n: i64) -> const u8[:] {
    if !sqlite::live_page(n) || n > w.pages { return ""; }
    if w.audit_active && w.numbers.len == 0 && !w.audit_disabled
        && n <= w.size / 4096 && latest_frame(w, n) == 0 {
        let mapped = audit_base_page(w, n);
        if mapped.len == 4096 { return mapped; }
    }
    let frame = latest_frame(w,n);
    let batch_valid = w.batch_mx > 0 && w.batch_gen_id == batch_gen && frame <= w.batch_mx;
    if frame > 0 && batch_valid && w.numbers.len == 0 && !w.audit_active {
        let off = (frame - 1) * sqlite::FRAME_SIZE + 24;
        return batch_buf[off..off + 4096];
    }
    w.clock += 1;
    var slot = 0;
    let used = w.used_slots;
    for i in used {
        if w.tags[i] == n {
            w.age[i] = w.clock;
            return w.data[i*4096..(i+1)*4096];
        }
        if w.age[i] < w.age[slot] { slot = i; }
    }
    if used < WINDOW_SLOTS {
        slot = used;
        w.used_slots = used + 1;
        zero_buffer(w.data,(slot+1)*4096);
    }
    w.tags[slot] = 0;
    let data = w.data[slot*4096..(slot+1)*4096];
    let ok = if frame == 0 { read_exact(w.db,(n-1)*4096,data) }
        else if batch_valid {
            let off = (frame - 1) * sqlite::FRAME_SIZE + 24;
            data[..].move_from(batch_buf[off..off + 4096]);
            true
        }
        else { read_exact(w.wal,56+(frame-1)*sqlite::FRAME_SIZE,data) };
    if !ok { return ""; }
    w.tags[slot] = n;
    w.age[slot] = w.clock;
    return data;
}

struct ByteChecksum {}
fn checksum_page(reader: ByteChecksum&, sum: sqlite::WalSum&, data: const u8[:]) {
    sqlite::accumulate(sum,data);
}

fn scan_window(w: Window&, mx: i64, expected: const u8[:]) -> bool {
    var region = linux::Region {};
    var reader = ByteChecksum {};
    return scan_pages(w,mx,expected,region,0,reader,true);
}

// Only the immutable committed prefix under a held nonzero mark and
// checkpoint guard qualifies. Never map the partial physical last page.
fn read_query<S>(w: Window&, r: const WalReader&, kind: sqlite::Target, proof: CatalogProof&, reader: S&, retain_directory: bool) -> bool {
    if !r.pinned || r.slot < 0 || r.slot > 4 { return false; }
    let mx: i64 = if r.slot == 0 { 0 } else { binary::u32le(r.header[..],16) };
    var region = linux::Region {};
    var mapped = 0;
    if mx >= 8 && mx <= sqlite::LIVE_FRAMES {
        // Leave the header and both incomplete edges on pread. A failed
        // map uses exactly the same validator with a full pread transfer.
        let size = min(1048576,((32+mx*sqlite::FRAME_SIZE)/4096-1)*4096);
        if linux::map_shared(w.wal,4096,size,false,region) == 0 { mapped = size; }
    }
    let ok = scan_pages(w,mx,r.header[..],region,mapped,reader,retain_directory || mapped == 0);
    if mapped != 0 && linux::unmap(region) != 0 { return false; }
    return ok && verify_catalog(w,kind,proof,reader);
}

fn checked_window_fast<S>(w: Window&, r: const WalReader&, kind: sqlite::Target, proof: CatalogProof&, reader: S&, full_index: bool = true) -> bool {
    if !r.pinned || r.slot < 0 || r.slot > 4 { return false; }
    let mx: i64 = if r.slot == 0 { 0 } else { binary::u32le(r.header[..],16) };
    var region = linux::Region {};
    return scan_pages(w,mx,r.header[..],region,0,reader,full_index && mx > 0) && verify_catalog(w,kind,proof,reader);
}

// Validate the complete pinned WAL prefix in bounded batches. Keep only
// one sorted latest-frame map for ordinary reads. Publication, repair
// and retained marks still require the stock directory and hash tables.
// In either mode reconstruct the identical header for validation.
fn scan_pages<S>(w: Window&, mx: i64, expected: const u8[:], region: const linux::Region&, mapped: i64, reader: S&, full_index: bool) -> bool {
    if mx < 0 || mx > sqlite::LIVE_FRAMES || w.data.len != 0 { return false; }
    var info = linux::FileStat {};
    if linux::stat(w.db,info) != 0 || info.size < 4096 || info.size > WINDOW_LIMIT*4096 { return false; }
    w.size = info.size;
    w.pages = info.size/4096;
    w.mx = mx;
    w.batch_mx = 0;
    w.batch_gen_id = 0;
    if mx == 0 && !full_index {
        if !sqlite::live_page(w.pages) || w.size%4096 != 0 { return false; }
        if expected.len != 0 {
            let pages: i64 = binary::u32le(expected,20);
            if pages != 0 && pages != w.pages { return false; }
        }
        return true;
    }
    zero_buffer(w.region,if full_index { sqlite::index_bytes(mx) } else { sqlite::DIRECTORY_START });
    var end = sqlite::WalBoundary {};
    if mx > 0 {
        if !read_exact(w.wal,0,w.head[..]) || sqlite::scan_wal(w.head[..],end).len != 0 || end.width != 4096 { return false; }
        var sum = sqlite::WalSum {
            a: binary::u32be(w.head[..],24), b: binary::u32be(w.head[..],28), big: (w.head[3]&1) != 0 };
        let batch = 64;
        batch_gen += 1;
        let my_gen = batch_gen;
        let chunk = batch_buf[..min(batch,mx)*sqlite::FRAME_SIZE];
        let salt64 = binary::u64le(w.head[..],16);
        let skip = if w.pages < sqlite::LOCK_PAGE && w.pages+mx >= sqlite::LOCK_PAGE { 1 } else { 0 };
        let limit = min(WINDOW_LIMIT,w.pages+mx+skip);
        w.latest.resize(mx,0);
        // Consecutive versions probe the same immutable collision chain.
        // Resume just after its last insertion, never across a region.
        var last_page = 0;
        var next_slot = 0;
        var used = 0;
        var ordered = true;
        var highest = 0;
        var prior = 0;
        while end.frames < mx {
            let count = min(batch,mx-end.frames);
            let start = 32+end.frames*sqlite::FRAME_SIZE;
            let bytes = count*sqlite::FRAME_SIZE;
            // A chunk may straddle either edge of the mapping. Refill
            // failed or uncovered portions before validating any frames.
            // linux::read_region is bounded at 65536 bytes per call.
            var filled = 0;
            if mapped > 0 && start < 4096+mapped {
                filled = min(bytes,max(0,4096-start));
                if filled > 0 && !read_exact(w.wal,start,chunk[..filled]) { return false; }
                let through = min(bytes,4096+mapped-start);
                while filled < through {
                    let take = min(through - filled, 65536);
                    if linux::read_region(region, start + filled - 4096, chunk[filled..filled + take]) != 0 {
                        break;
                    }
                    filled += take;
                }
            }
            if filled < bytes && !read_exact(w.wal,start+filled,chunk[filled..bytes]) { return false; }
            for j in count {
                let frame = chunk[j*sqlite::FRAME_SIZE..(j+1)*sqlite::FRAME_SIZE];
                let n: i64 = binary::u32be(frame,0);
                let pages: i64 = binary::u32be(frame,4);
                if !sqlite::live_page(n) || n > limit || binary::u64le(frame,8) != salt64 { return false; }
                if !sum.big {
                    let w0 = binary::u64le(frame,0);
                    let sa = ((sum.a as u64) + (sum.b as u64) + (w0 & 0xffffffff)) & 0xffffffff;
                    sum.a = sa as! u32;
                    sum.b = (((sum.b as u64) + sa + (w0 >> 32)) & 0xffffffff) as! u32;
                } else {
                    let sa = ((sum.a as u64) + (sum.b as u64) + (n as! u64)) & 0xffffffff;
                    sum.a = sa as! u32;
                    sum.b = (((sum.b as u64) + sa + (pages as! u64)) & 0xffffffff) as! u32;
                }
                reader.checksum_page(sum,frame[24..]);
                if !sqlite::matches_sum(sum,frame,16) { return false; }
                end.frames += 1;
                if full_index {
                    let addr = sqlite::frame_address(end.frames);
                    let pos = addr.region*SHM_SIZE;
                    let slot = if n == last_page && addr.local_frame > 1 { next_slot } else { (n*383)%8192 };
                    let inserted = sqlite::insert_frame(w.region[pos..pos+SHM_SIZE],addr,n,slot);
                    if inserted < 0 { return false; }
                    last_page = n;
                    next_slot = (inserted/2+1)%8192;
                    w.latest[end.frames-1] = n*FRAME_UNIT+end.frames;
                } else {
                    // Absolute frame numbers never restart at a region edge.
                    // A consecutive duplicate overwrites only the preceding
                    // entry AFTER its replacement has passed the checksum.
                    if n < last_page { ordered = false; }
                    if n != last_page { used += 1; }
                    w.latest[used-1] = n*FRAME_UNIT+end.frames;
                    last_page = n;
                }
                highest = max(highest,n);
                if pages != 0 {
                    if !sqlite::live_page(pages) || pages < prior || pages > limit || highest > pages { return false; }
                    end.commit = end.frames;
                    end.pages = pages;
                    prior = pages;
                }
            }
        }
        if end.commit != mx { return false; }
        if !full_index { w.latest.resize(used,0); }
        if full_index || !ordered { finish_map(w); }
        if !covers_extent(w.size,end.pages,w.latest[..]) { return false; }
        w.pages = end.pages;
        w.a = sum.a;
        w.b = sum.b;
        if w.allow_batch_cache && mx <= batch && my_gen == batch_gen {
            w.batch_mx = mx;
            w.batch_gen_id = my_gen;
        }
    } else if !sqlite::live_page(w.pages) || w.size%4096 != 0 { return false; }
    sqlite::recovered_header(w.region[..],w.head[..],end,w.a,w.b);
    if expected.len != 0 {
        if mx > 0 && expected[12..40] != w.region[12..40] { return false; }
        let pages: i64 = binary::u32le(expected,20);
        if pages != 0 && pages != w.pages { return false; }
    }
    return true;
}

// Only complete WAL catalogs qualify. A single sqlite_schema leaf is
// compared by record to the same canonical roots as the image reader.
struct CatalogProof {
    kind: sqlite::Target = sqlite::Target.None,
    leaf: u8[3996] = [0;3996],
}

fn window_catalog(w: Window&, target: sqlite::Target) -> bool {
    var proof = CatalogProof {};
    return checked_catalog(w,target,proof);
}

fn checked_catalog(w: Window&, target: sqlite::Target, proof: CatalogProof&) -> bool {
    var reader = ByteChecksum {};
    return verify_catalog(w,target,proof,reader);
}

fn equal_leaf(reader: ByteChecksum&, a: const u8[:], b: const u8[:]) -> bool {
    return a == b;
}

fn equal_bytes(reader: ByteChecksum&, a: const u8[:], b: const u8[:]) -> bool {
    return a == b;
}

// Only the exact sqlite_schema leaf is memoized. Page one comes from
// the current validated snapshot on every call. Always parse its header
// and check the requested catalog and extent, even on a byte-for-byte hit.
fn verify_catalog<S>(w: Window&, target: sqlite::Target, proof: CatalogProof&, reader: S&) -> bool {
    let head = fetch(w,1);
    let parsed,err = sqlite::parse_geometry(head,w.pages*4096,true);
    if err.len != 0 || parsed.page_size != 4096 || parsed.usable != 4096 || head[100] != 13
        || binary::u32be(head,52) != 0 || binary::u32be(head,64) != 0 { return false; }
    if proof.kind != sqlite::Target.None && (target == sqlite::Target.None || target == proof.kind)
        && w.pages >= sqlite::root_count(proof.kind) && reader.equal_leaf(head[100..],proof.leaf[..]) {
        w.target = proof.kind;
        return true;
    }
    for kind in [sqlite::Target.Cache,sqlite::Target.Shard] {
        if target != sqlite::Target.None && target != kind { continue; }
        let roots = sqlite::root_count(kind);
        if w.pages < roots { continue; }
        var db = parsed;
        db.pages = roots;
        let valid = if kind == sqlite::Target.Shard { sqlite::matches_shard_leaf(db) } else { matches_cache_leaf(db) };
        if valid {
            proof.leaf[..].move_from(head[100..]);
            proof.kind = kind;
            w.target = kind;
            return true;
        }
    }
    return false;
}

fn matches_cache_leaf(db: sqlite::Database) -> bool {
    var ref: u8[>..] = [];
    if sqlite::create_cache(ref).len != 0 { return false; }
    let schema,issue = sqlite::open(ref[..]);
    return issue.len == 0 && sqlite::matches_schema(db,schema);
}

fn pinned_window(w: Window&, r: const WalReader&, kind: sqlite::Target) -> bool {
    var proof = CatalogProof {};
    return checked_window(w,r,kind,proof);
}

fn checked_window(w: Window&, r: const WalReader&, kind: sqlite::Target, proof: CatalogProof&) -> bool {
    if !r.pinned || r.slot < 0 || r.slot > 4 { return false; }
    let mx: i64 = if r.slot == 0 { 0 } else { binary::u32le(r.header[..],16) };
    return scan_window(w,mx,r.header[..]) && checked_catalog(w,kind,proof);
}

// Store the descent as page numbers and child ordinals. Neither a range
// scan nor a split may keep a borrowed page alive across LRU eviction.
struct Path {
    pages: i64[32] = [0;32],
    slots: i64[32] = [0;32],
    depth: i64 = 0,
}

struct Location {
    keys: Path = Path {},
    rows: Path = Path {},
    table: i64 = 0,
    index: i64 = 0,
    key_slot: i64 = 0,
    parent: i64 = 0,
    child: i64 = 0,
    leaf: i64 = 0,
    slot: i64 = 0,
    id: i64 = 0,
}

inline fn node_count(data: const u8[:], leaf: bool) -> i64 {
    if data.len != 4096 { return -1; }
    let count: i64 = binary::u16be(data,3);
    let first: i64 = binary::u16be(data,5);
    if (!leaf && count == 0) || first > 4096 || first < (if leaf { 8 } else { 12 })+2*count { return -1; }
    return count;
}

inline fn cell_offset(data: const u8[:], leaf: bool, slot: i64) -> i64 {
    let ptr: i64 = binary::u16be(data,(if leaf { 8 } else { 12 })+2*slot);
    if ptr < binary::u16be(data,5) || ptr >= (if leaf { 4096 } else { 4092 }) { return -1; }
    return ptr;
}

// Direct single-pass validation and BINARY comparison of an index record
// against key. Validates exact arity Text fields (valid UTF-8) plus one
// positive Integer rowid. Returns -2 on malformed record, -1 if record < key,
// 0 on exact match (writing rowid_out), +1 if record > key.
inline fn cmp_index_record(rec: const u8[:], key: sqlite::IndexKey, rowid_out: i64&) -> i64 {
    var pos = 0;
    let header, ok = sqlite::read_varint(rec, pos);
    if !ok || header < pos || header > rec.len { return -2; }
    var body = header;
    var cmp: i64 = 0;
    for i in key.arity {
        if pos >= header { return -2; }
        var code: i64 = rec[pos];
        if code < 128 { pos += 1; }
        else {
            let wide, complete = sqlite::read_varint(rec[..header], pos);
            if !complete || wide < 0 { return -2; }
            code = wide;
        }
        if code < 13 || (code & 1) == 0 { return -2; }
        let flen = (code - 13) >> 1;
        if flen > rec.len - body { return -2; }
        let field = rec[body..body + flen];
        if !ascii_keys(field) && !sqlite::valid_utf8(field) { return -2; }
        if cmp == 0 {
            let target = key.parts[i];
            let n = min(flen, target.len);
            var k = 0;
            while k + 8 <= n && binary::u64le(field, k) == binary::u64le(target, k) {
                k += 8;
            }
            while k < n {
                if field[k] != target[k] {
                    cmp = if field[k] < target[k] { -1 } else { 1 };
                    break;
                }
                k += 1;
            }
            if cmp == 0 && flen != target.len {
                cmp = if flen < target.len { -1 } else { 1 };
            }
        }
        body += flen;
    }
    if pos >= header { return -2; }
    var rcode: i64 = rec[pos];
    if rcode < 128 { pos += 1; }
    else {
        let wide, complete = sqlite::read_varint(rec[..header], pos);
        if !complete || wide < 0 { return -2; }
        rcode = wide;
    }
    if pos != header { return -2; }
    var id: i64 = 0;
    if rcode == 8 || rcode == 9 {
        id = rcode - 8;
    } else if rcode >= 1 && rcode <= 6 {
        let rlen = if rcode <= 4 { rcode } else if rcode == 5 { 6 } else { 8 };
        if rlen > rec.len - body { return -2; }
        id = sqlite::signed_integer(rec[body..body + rlen]);
        body += rlen;
    } else {
        return -2;
    }
    if body != rec.len || id < 1 { return -2; }
    if cmp == 0 && key.rowid != 0 {
        if id < key.rowid { cmp = -1; }
        else if id > key.rowid { cmp = 1; }
    }
    if cmp == 0 { rowid_out = id; }
    return cmp;
}

fn index_seek(w: Window&, key: sqlite::IndexKey, loc: Location&) -> i64 {
    let roots = sqlite::root_count(w.target);
    if loc.table == 0 { loc.table = if w.target == sqlite::Target.Cache { 2 } else { 3 }; }
    var n = loc.table+1;
    for depth in 32 {
        let data = fetch(w,n);
        if data.len != 4096 || (data[0] != 2 && data[0] != 10) { return -1; }
        loc.keys.depth = depth;
        loc.keys.pages[depth] = n;
        let leaf = data[0] == 10;
        let count = node_count(data,leaf);
        if count < 0 || (count == 0 && depth != 0) { return -1; }
        var lo = 0;
        var hi = count;
        while lo < hi {
            let mid = (lo+hi)/2;
            let off = cell_offset(data,leaf,mid);
            if off < 0 { return -1; }
            var pos = off+(if leaf { 0 } else { 4 });
            let size,ok = sqlite::read_varint(data,pos);
            if !ok || size < 1 || size > min(1002,4096-pos) { return -1; }
            var id: i64 = 0;
            let cmp = cmp_index_record(data[pos..pos+size], key, id);
            if cmp == -2 { return -1; }
            if cmp < 0 { lo = mid+1; }
            else if cmp > 0 { hi = mid; }
            else {
                loc.keys.slots[depth] = mid;
                loc.index = n;
                loc.key_slot = mid;
                loc.id = id;
                return 1;
            }
        }
        loc.keys.slots[depth] = lo;
        if leaf {
            loc.index = n;
            loc.key_slot = lo;
            return 0;
        }
        let ptr = if lo == count { 8 } else { cell_offset(data,false,lo) };
        if ptr < 0 { return -1; }
        n = binary::u32be(data,ptr);
        if n <= roots { return -1; }
    }
    return -1;
}

fn table_seek(w: Window&, loc: Location&, append: bool) -> bool {
    return descend_table(w,loc,append,false);
}

// Only a single immutable range statement may resume a descent. A key
// ordered index need not have ordered rowids. Restart at the root for
// every switch backwards. The previous slot is an inclusive lower bound
// while the rowid increases and the descent still shares its ancestors.
// Reread that slot and validate all new cells. Never borrow evictable data.
fn range_seek(w: Window&, loc: Location&, id: i64) -> bool {
    let forward = loc.id > 0 && id > loc.id && loc.leaf != 0;
    loc.id = id;
    return descend_table(w,loc,false,forward);
}

fn record_limit(w: const Window&) -> i64 {
    return if w.target == sqlite::Target.Cache { sqlite::MAX_CACHE_RECORD } else { sqlite::MAX_MUTABLE_RECORD };
}

inline fn cell_rowid_limit(data: const u8[:], leaf: bool, slot: i64, limit: i64) -> i64, bool {
    let off = cell_offset(data,leaf,slot);
    if off < 0 { return 0, false; }
    var pos = off;
    if leaf {
        let size,ok = sqlite::read_varint(data,pos);
        if !ok || size < 1 || size > limit { return 0, false; }
    } else { pos += 4; }
    let id,ok = sqlite::read_varint(data,pos);
    if !ok || id < 1 { return 0, false; }
    return id, true;
}

inline fn cell_rowid(w: const Window&, data: const u8[:], leaf: bool, slot: i64) -> i64, bool {
    return cell_rowid_limit(data,leaf,slot,record_limit(w));
}

fn descend_table(w: Window&, loc: Location&, append: bool, forward: bool) -> bool {
    var shared = forward;
    let last = loc.rows.depth;
    let roots = sqlite::root_count(w.target);
    var n = loc.table;
    for depth in 32 {
        let data = fetch(w,n);
        if data.len != 4096 || (data[0] != 5 && data[0] != 13) { return false; }
        let leaf = data[0] == 13;
        let count = node_count(data,leaf);
        if count < 0 || (count == 0 && depth != 0) { return false; }
        var previous = 0;
        var slot = count;
        shared = shared && depth <= last && loc.rows.pages[depth] == n;
        let start = if shared { loc.rows.slots[depth] } else { 0 };
        if start > count { return false; }
        if append {
            for i in start..count {
                let id,ok = cell_rowid(w,data,leaf,i);
                if !ok || id <= previous { return false; }
                previous = id;
            }
        } else {
            var lo = start;
            var hi = count;
            if shared && lo < count {
                // Fast check for monotonic next-slot hits during ordered scans.
                let id0,ok0 = cell_rowid(w,data,leaf,lo);
                if !ok0 { return false; }
                if loc.id <= id0 { hi = lo; }
                else { lo += 1; }
            }
            while lo < hi {
                let mid = (lo+hi)/2;
                let id,ok = cell_rowid(w,data,leaf,mid);
                if !ok { return false; }
                if id < loc.id { lo = mid+1; } else { hi = mid; }
            }
            slot = lo;
            if leaf {
                if slot == count { return false; }
                let id,ok = cell_rowid(w,data,true,slot);
                if !ok || id != loc.id { return false; }
                if slot > 0 {
                    let prev_id,pok = cell_rowid(w,data,true,slot-1);
                    if !pok || prev_id >= id { return false; }
                }
            } else if slot < count && slot > 0 {
                let id,ok = cell_rowid(w,data,false,slot);
                let prev_id,pok = cell_rowid(w,data,false,slot-1);
                if !ok || !pok || prev_id >= id { return false; }
            }
        }
        shared = shared && slot == start;
        loc.rows.depth = depth;
        loc.rows.pages[depth] = n;
        loc.rows.slots[depth] = slot;
        if leaf {
            if append {
                if previous == 9223372036854775807 { return false; }
                loc.id = previous+1;
            } else if slot == count { return false; }
            loc.leaf = n;
            loc.slot = slot;
            return true;
        }
        loc.parent = n;
        loc.child = slot;
        let ptr = if slot == count { 8 } else { cell_offset(data,false,slot) };
        n = binary::u32be(data,ptr);
        if n <= roots { return false; }
    }
    return false;
}

fn window_row(w: Window&, number: i64, slot: i64, row: sqlite::Row&) -> bool {
    let data = fetch(w,number);
    if slot < 0 || slot >= node_count(data,true) || data[0] != 13 { return false; }
    var pos = cell_offset(data,true,slot);
    if pos < 0 { return false; }
    let size,ok = sqlite::read_varint(data,pos);
    let id,complete = sqlite::read_varint(data,pos);
    if !ok || !complete || id < 1 || size < 1 || size > record_limit(w) { return false; }
    let local = sqlite::local_size(4096,size);
    if local+(if size == local { 0 } else { 4 }) > 4096-pos { return false; }
    row.payload.clear();
    row.payload.append(data[pos..pos+local]);
    row.rowid = id;
    row.overflow = 0;
    if size != local {
        var link: i64 = binary::u32be(data,pos+local);
        row.overflow = link;
        while row.payload.len < size {
            if link <= sqlite::root_count(w.target) || link == number { return false; }
            let part = fetch(w,link);
            if part.len != 4096 { return false; }
            let take = min(4092,size-row.payload.len);
            row.payload.append(part[4..4+take]);
            link = binary::u32be(part,0);
        }
        if link != 0 { return false; }
    }
    return sqlite::decode(row).len == 0;
}

fn locate(w: Window&, key: sqlite::IndexKey, loc: Location&, row: sqlite::Row&) -> i64 {
    let hit = index_seek(w,key,loc);
    if hit != 1 { return hit; }
    if !table_seek(w,loc,false) || !window_row(w,loc.leaf,loc.slot,row) || row.rowid != loc.id
        || !sqlite::valid_record(loc.table,row.values[..],9223372036854775807,false)
        || (loc.table != 7 && sqlite::bytes(row,row.values[if loc.table == 3 { 3 } else { 4 }]).len
            > (if loc.table == 2 { sqlite::MAX_CACHE_BODY } else { sqlite::MAX_BLOB })) { return -1; }
    for i in key.arity { if sqlite::bytes(row,row.values[i]) != key.parts[i] { return -1; } }
    return 1;
}

// Fast zero-allocation worker_kv value lookup on a validated Window when the
// row fits locally on its table leaf. Falls back to full locate() for overflow.
fn locate_kv_blob(w: Window&, key: sqlite::IndexKey, out_blob: u8[:], out_len: i64&) -> i64 {
    var loc = Location { table: 3, .. };
    let hit = index_seek(w,key,loc);
    if hit != 1 { return hit; }
    if !table_seek(w,loc,false) { return -1; }
    let data = fetch(w,loc.leaf);
    if loc.slot < 0 || loc.slot >= node_count(data,true) || data[0] != 13 { return -1; }
    var pos = cell_offset(data,true,loc.slot);
    if pos < 0 { return -1; }
    let size,ok = sqlite::read_varint(data,pos);
    let id,complete = sqlite::read_varint(data,pos);
    if !ok || !complete || id != loc.id || size < 1 || size > record_limit(w) { return -1; }
    let local = sqlite::local_size(4096,size);
    if size == local && size <= 4096 - pos {
        let payload = data[pos..pos+size];
        var vals: sqlite::Value[7] = [sqlite::Value {}; 7];
        if sqlite::decode_fixed(payload,vals[..]) != 7
            || !sqlite::valid_record(3,vals[..],9223372036854775807,false) { return -1; }
        let blen = vals[3].end - vals[3].start;
        if blen > sqlite::MAX_BLOB || blen > out_blob.len { return -1; }
        for i in 3 {
            if payload[vals[i].start..vals[i].end] != key.parts[i] { return -1; }
        }
        if vals[5].integer != 0 { return 0; }
        if blen > 0 { out_blob[..blen].move_from(payload[vals[3].start..vals[3].end]); }
        out_len = blen;
        return 1;
    }
    var row = sqlite::Row {};
    if !window_row(w,loc.leaf,loc.slot,row) || row.rowid != loc.id
        || !sqlite::valid_record(3,row.values[..],9223372036854775807,false) { return -1; }
    let blob = sqlite::bytes(row,row.values[3]);
    if blob.len > sqlite::MAX_BLOB || blob.len > out_blob.len { return -1; }
    for i in 3 { if sqlite::bytes(row,row.values[i]) != key.parts[i] { return -1; } }
    if row.values[5].integer != 0 { return 0; }
    if blob.len > 0 { out_blob[..blob.len].move_from(blob); }
    out_len = blob.len;
    return 1;
}

fn window_floor(w: Window&) -> i64 {
    let data = fetch(w,2);
    if node_count(data,true) != 1 || data[0] != 13 { return -1; }
    var pos = cell_offset(data,true,0);
    if pos < 0 { return -1; }
    let size,ok = sqlite::read_varint(data,pos);
    let id,complete = sqlite::read_varint(data,pos);
    if !ok || !complete || id != 1 || size < 1 || size > record_limit(w) { return -1; }
    if size <= sqlite::local_size(4096,size) && size <= 4096-pos {
        var vals: sqlite::Value[2] = [sqlite::Value {}; 2];
        if sqlite::decode_fixed(data[pos..pos+size],vals[..]) != 2
            || vals[0].kind != sqlite::Kind.Null
            || vals[1].kind != sqlite::Kind.Integer { return -1; }
        return vals[1].integer;
    }
    var row = sqlite::Row {};
    if !window_row(w,2,0,row) || row.rowid != 1
        || row.values.len != 2 || row.values[0].kind != sqlite::Kind.Null
        || row.values[1].kind != sqlite::Kind.Integer { return -1; }
    return row.values[1].integer;
}

// Zero-allocation floor read on an already-pinned mx == 0 snapshot when
// the shard catalog leaf is already memoized in proof. Returns >= 0 on hit,
// or -2 to fall back to the full Window path.
fn read_floor_direct<R>(r: const WalReader&, proof: const CatalogProof&, reader: R&,
                        pages: i64, read_len: i64 = 8192) -> i64 {
    if !r.pinned || r.slot != 0 || binary::u32le(r.header[..],16) != 0
        || proof.kind != sqlite::Target.Shard || pages < sqlite::root_count(sqlite::Target.Shard)
        || !sqlite::live_page(pages) || pages > WINDOW_LIMIT
        || (read_len != 8192 && read_len != 16384) { return -2; }
    batch_gen += 1;
    if !read_exact(r.db,0,batch_buf[..read_len]) { return -2; }
    let head = batch_buf[..4096];
    let parsed,err = sqlite::parse_geometry(head,pages*4096,true);
    if err.len != 0 || parsed.page_size != 4096 || parsed.usable != 4096 || head[100] != 13
        || binary::u32be(head,52) != 0 || binary::u32be(head,64) != 0
        || !reader.equal_leaf(head[100..],proof.leaf[..]) { return -2; }
    let data = batch_buf[4096..8192];
    if node_count(data,true) != 1 || data[0] != 13 { return -2; }
    var pos = cell_offset(data,true,0);
    if pos < 0 { return -2; }
    let size,ok = sqlite::read_varint(data,pos);
    let id,complete = sqlite::read_varint(data,pos);
    if !ok || !complete || id != 1 || size < 1 || size > sqlite::MAX_MUTABLE_RECORD
        || size > sqlite::local_size(4096,size) || size > 4096-pos { return -2; }
    var vals: sqlite::Value[2] = [sqlite::Value {}; 2];
    if sqlite::decode_fixed(data[pos..pos+size],vals[..]) != 2
        || vals[0].kind != sqlite::Kind.Null
        || vals[1].kind != sqlite::Kind.Integer || vals[1].integer < 0 { return -2; }
    return vals[1].integer;
}

// Zero-allocation worker_kv point read on an already-pinned mx == 0 snapshot
// when the shard catalog leaf is memoized in proof. Uses 4 KiB page reads so
// base-page I/O granularity matches the Window contract, walking index and
// table pages directly through scratch_page. Returns 1 on live hit, 0 on miss
// or deleted row, or -2 to fall back to the full Window path (including
// overflow records or any anomaly).
fn read_kv_direct<R>(r: const WalReader&, proof: const CatalogProof&, reader: R&,
                     pages: i64, key: sqlite::IndexKey, out_blob: u8[:], out_len: i64&) -> i64 {
    let roots = sqlite::root_count(sqlite::Target.Shard);
    if !r.pinned || r.slot != 0 || binary::u32le(r.header[..],16) != 0
        || proof.kind != sqlite::Target.Shard || pages < roots
        || !sqlite::live_page(pages) || pages > WINDOW_LIMIT || key.arity != 3 { return -2; }
    batch_gen += 1;
    // Preserve 4 KiB per-page base-file reads (dd_window.py physical I/O contract).
    if !read_exact(r.db,0,batch_buf[..4096]) { return -2; }
    let head = batch_buf[..4096];
    let parsed,err = sqlite::parse_geometry(head,pages*4096,true);
    if err.len != 0 || parsed.page_size != 4096 || parsed.usable != 4096 || head[100] != 13
        || binary::u32be(head,52) != 0 || binary::u32be(head,64) != 0
        || !reader.equal_leaf(head[100..],proof.leaf[..]) { return -2; }
    // Descend worker_kv index starting at root page 4.
    var n: i64 = 4;
    var rowid: i64 = 0;
    for depth in 32 {
        if !sqlite::live_page(n) || n > pages || !read_exact(r.db,(n-1)*4096,scratch_page[..]) { return -2; }
        let data = scratch_page[..];
        if data[0] != 2 && data[0] != 10 { return -2; }
        let leaf = data[0] == 10;
        let count = node_count(data,leaf);
        if count < 0 || (count == 0 && depth != 0) { return -2; }
        var lo = 0;
        var hi = count;
        var found = false;
        while lo < hi {
            let mid = (lo+hi)/2;
            let off = cell_offset(data,leaf,mid);
            if off < 0 { return -2; }
            var pos = off+(if leaf { 0 } else { 4 });
            let size,ok = sqlite::read_varint(data,pos);
            if !ok || size < 1 || size > min(1002,4096-pos) { return -2; }
            let cmp = cmp_index_record(data[pos..pos+size], key, rowid);
            if cmp == -2 { return -2; }
            if cmp < 0 { lo = mid+1; }
            else if cmp > 0 { hi = mid; }
            else {
                found = true;
                break;
            }
        }
        if found { break; }
        if leaf { return 0; }
        let ptr = if lo == count { 8 } else { cell_offset(data,false,lo) };
        if ptr < 0 { return -2; }
        n = binary::u32be(data,ptr);
        if n <= roots { return -2; }
    }
    if rowid < 1 { return -2; }
    // Descend worker_kv table starting at root page 3.
    n = 3;
    for depth in 32 {
        if !sqlite::live_page(n) || n > pages || !read_exact(r.db,(n-1)*4096,scratch_page[..]) { return -2; }
        let data = scratch_page[..];
        if data[0] != 5 && data[0] != 13 { return -2; }
        let leaf = data[0] == 13;
        let count = node_count(data,leaf);
        if count < 0 || (count == 0 && depth != 0) { return -2; }
        var lo = 0;
        var hi = count;
        while lo < hi {
            let mid = (lo+hi)/2;
            let id,ok = cell_rowid_limit(data,leaf,mid,sqlite::MAX_MUTABLE_RECORD);
            if !ok { return -2; }
            if id < rowid { lo = mid+1; } else { hi = mid; }
        }
        let slot = lo;
        if leaf {
            if slot == count { return -2; }
            let id,ok = cell_rowid_limit(data,true,slot,sqlite::MAX_MUTABLE_RECORD);
            if !ok || id != rowid { return -2; }
            if slot > 0 {
                let prev_id,pok = cell_rowid_limit(data,true,slot-1,sqlite::MAX_MUTABLE_RECORD);
                if !pok || prev_id >= id { return -2; }
            }
            var pos = cell_offset(data,true,slot);
            if pos < 0 { return -2; }
            let size,sok = sqlite::read_varint(data,pos);
            let cid,cok = sqlite::read_varint(data,pos);
            if !sok || !cok || cid != rowid || size < 1 || size > sqlite::MAX_MUTABLE_RECORD { return -2; }
            let local = sqlite::local_size(4096,size);
            // Overflow records fall back to full Window path.
            if size != local || size > 4096-pos { return -2; }
            let payload = data[pos..pos+size];
            var rvals: sqlite::Value[7] = [sqlite::Value {}; 7];
            if sqlite::decode_fixed(payload,rvals[..]) != 7
                || !sqlite::valid_record(3,rvals[..],9223372036854775807,false) { return -2; }
            let blen = rvals[3].end - rvals[3].start;
            if blen > sqlite::MAX_BLOB || blen > out_blob.len { return -2; }
            for i in 3 {
                if payload[rvals[i].start..rvals[i].end] != key.parts[i] { return -2; }
            }
            if rvals[5].integer != 0 { return 0; }
            out_blob[..blen].move_from(payload[rvals[3].start..rvals[3].end]);
            out_len = blen;
            return 1;
        }
        if slot < count && slot > 0 {
            let id,ok = cell_rowid_limit(data,false,slot,sqlite::MAX_MUTABLE_RECORD);
            let prev_id,pok = cell_rowid_limit(data,false,slot-1,sqlite::MAX_MUTABLE_RECORD);
            if !ok || !pok || prev_id >= id { return -2; }
        }
        let ptr = if slot == count { 8 } else { cell_offset(data,false,slot) };
        if ptr < 0 { return -2; }
        n = binary::u32be(data,ptr);
        if n <= roots { return -2; }
    }
    return -2;
}

// Validate a 1..64 frame pinned WAL prefix in ONE pread64 into batch_buf
// (zero mmap/munmap, zero Window/region/latest/data heap allocation), checking
// the exact same header, salts, rolling frame checksums, commit boundary,
// extent coverage, and recovered header against r.header. Populates stack
// latest[0..used] and pages_out. Returns true on valid prefix.
fn scan_wal_batch_direct<R>(r: const WalReader&, mx: i64, reader: R&,
                            latest: i64[:], used_out: i64&, pages_out: i64&) -> bool {
    if mx < 1 || mx > 64 || latest.len < 64 { return false; }
    var info = linux::FileStat {};
    if linux::stat(r.db,info) != 0 || info.size < 4096 || info.size > WINDOW_LIMIT*4096 { return false; }
    let base_pages = info.size / 4096;
    batch_gen += 1;
    let total = 32 + mx * sqlite::FRAME_SIZE;
    if !read_exact(r.log,0,batch_buf[..total]) { return false; }
    var end = sqlite::WalBoundary {};
    if sqlite::scan_wal(batch_buf[..32],end).len != 0 || end.width != 4096 { return false; }
    var sum = sqlite::WalSum {
        a: binary::u32be(batch_buf[..32],24),
        b: binary::u32be(batch_buf[..32],28),
        big: (batch_buf[3] & 1) != 0,
    };
    let salt64 = binary::u64le(batch_buf[..32],16);
    let skip = if base_pages < sqlite::LOCK_PAGE && base_pages + mx >= sqlite::LOCK_PAGE { 1 } else { 0 };
    let limit = min(WINDOW_LIMIT, base_pages + mx + skip);
    var last_page = 0;
    var used = 0;
    var ordered = true;
    var highest = 0;
    var prior = 0;
    for j in mx {
        let foff = 32 + j * sqlite::FRAME_SIZE;
        let frame = batch_buf[foff..foff + sqlite::FRAME_SIZE];
        let n: i64 = binary::u32be(frame,0);
        let pages: i64 = binary::u32be(frame,4);
        if !sqlite::live_page(n) || n > limit || binary::u64le(frame,8) != salt64 { return false; }
        if !sum.big {
            let w0 = binary::u64le(frame,0);
            let sa = ((sum.a as u64) + (sum.b as u64) + (w0 & 0xffffffff)) & 0xffffffff;
            sum.a = sa as! u32;
            sum.b = (((sum.b as u64) + sa + (w0 >> 32)) & 0xffffffff) as! u32;
        } else {
            let sa = ((sum.a as u64) + (sum.b as u64) + (n as! u64)) & 0xffffffff;
            sum.a = sa as! u32;
            sum.b = (((sum.b as u64) + sa + (pages as! u64)) & 0xffffffff) as! u32;
        }
        reader.checksum_page(sum,frame[24..]);
        if !sqlite::matches_sum(sum,frame,16) { return false; }
        end.frames += 1;
        if n < last_page { ordered = false; }
        if n != last_page { used += 1; }
        latest[used - 1] = n * FRAME_UNIT + end.frames;
        last_page = n;
        highest = max(highest, n);
        if pages != 0 {
            if !sqlite::live_page(pages) || pages < prior || pages > limit || highest > pages { return false; }
            end.commit = end.frames;
            end.pages = pages;
            prior = pages;
        }
    }
    if end.commit != mx { return false; }
    if !ordered {
        sort(latest[..used]) { a, b => a < b };
        var sz = 0;
        for i in used {
            let word = latest[i];
            if sz == 0 || latest[sz - 1] / FRAME_UNIT != word / FRAME_UNIT { sz += 1; }
            latest[sz - 1] = word;
        }
        used = sz;
    }
    if !covers_extent(info.size, end.pages, latest[..used]) { return false; }
    var reg_hdr: u8[sqlite::DIRECTORY_START] = [0; sqlite::DIRECTORY_START];
    sqlite::recovered_header(reg_hdr[..], batch_buf[..32], end, sum.a, sum.b);
    if r.header[12..40] != reg_hdr[12..40] { return false; }
    let hdr_pages: i64 = binary::u32le(r.header[..],20);
    if hdr_pages != 0 && hdr_pages != end.pages { return false; }
    used_out = used;
    pages_out = end.pages;
    return true;
}

// Zero-allocation floor read on an already-pinned 1..64 frame WAL snapshot
// with memoized shard catalog leaf. Returns >= 0 on hit, or -2 to fall back.
fn read_floor_wal_direct<R>(r: const WalReader&, proof: const CatalogProof&, reader: R&,
                            mx: i64) -> i64 {
    let roots = sqlite::root_count(sqlite::Target.Shard);
    if !r.pinned || r.slot < 1 || r.slot > 4 || proof.kind != sqlite::Target.Shard
        || mx < 1 || mx > 64 { return -2; }
    var latest: i64[64] = [0; 64];
    var used: i64 = 0;
    var pages: i64 = 0;
    if !scan_wal_batch_direct(r, mx, reader, latest[..], used, pages) || pages < roots { return -2; }
    // Verify page 1 geometry & schema leaf (serving from batch_buf if in WAL).
    let f1 = latest_frame_in(latest[..used], 1);
    let f2 = latest_frame_in(latest[..used], 2);
    if f1 == 0 && !read_exact(r.db, 0, scratch_page[..]) { return -2; }
    let head = if f1 > 0 {
        let off = 32 + (f1 - 1) * sqlite::FRAME_SIZE + 24;
        batch_buf[off..off + 4096]
    } else {
        scratch_page[..]
    };
    let parsed, err = sqlite::parse_geometry(head, pages * 4096, true);
    if err.len != 0 || parsed.page_size != 4096 || parsed.usable != 4096 || head[100] != 13
        || binary::u32be(head, 52) != 0 || binary::u32be(head, 64) != 0
        || !reader.equal_leaf(head[100..], proof.leaf[..]) { return -2; }
    // Read page 2 (state_floor) directly from batch_buf if in WAL.
    if f2 == 0 && !read_exact(r.db, 4096, scratch_page[..]) { return -2; }
    let data = if f2 > 0 {
        let off = 32 + (f2 - 1) * sqlite::FRAME_SIZE + 24;
        batch_buf[off..off + 4096]
    } else {
        scratch_page[..]
    };
    if node_count(data, true) != 1 || data[0] != 13 { return -2; }
    var pos = cell_offset(data, true, 0);
    if pos < 0 { return -2; }
    let size, ok = sqlite::read_varint(data, pos);
    let id, complete = sqlite::read_varint(data, pos);
    if !ok || !complete || id != 1 || size < 1 || size > sqlite::MAX_MUTABLE_RECORD
        || size > sqlite::local_size(4096, size) || size > 4096 - pos { return -2; }
    var vals: sqlite::Value[2] = [sqlite::Value {}; 2];
    if sqlite::decode_fixed(data[pos..pos + size], vals[..]) != 2
        || vals[0].kind != sqlite::Kind.Null
        || vals[1].kind != sqlite::Kind.Integer || vals[1].integer < 0 { return -2; }
    return vals[1].integer;
}

// Zero-allocation worker_kv point read on an already-pinned 1..64 frame WAL
// snapshot with memoized shard catalog leaf. Returns 1 hit, 0 miss/deleted, -2 fallback.
fn read_kv_wal_direct<R>(r: const WalReader&, proof: const CatalogProof&, reader: R&,
                         mx: i64, key: sqlite::IndexKey, out_blob: u8[:], out_len: i64&) -> i64 {
    let roots = sqlite::root_count(sqlite::Target.Shard);
    if !r.pinned || r.slot < 1 || r.slot > 4 || proof.kind != sqlite::Target.Shard
        || mx < 1 || mx > 64 || key.arity != 3 { return -2; }
    var latest: i64[64] = [0; 64];
    var used: i64 = 0;
    var pages: i64 = 0;
    if !scan_wal_batch_direct(r, mx, reader, latest[..], used, pages) || pages < roots { return -2; }
    let f1 = latest_frame_in(latest[..used], 1);
    if f1 == 0 && !read_exact(r.db, 0, scratch_page[..]) { return -2; }
    let head = if f1 > 0 {
        let off = 32 + (f1 - 1) * sqlite::FRAME_SIZE + 24;
        batch_buf[off..off + 4096]
    } else {
        scratch_page[..]
    };
    let parsed, err = sqlite::parse_geometry(head, pages * 4096, true);
    if err.len != 0 || parsed.page_size != 4096 || parsed.usable != 4096 || head[100] != 13
        || binary::u32be(head, 52) != 0 || binary::u32be(head, 64) != 0
        || !reader.equal_leaf(head[100..], proof.leaf[..]) { return -2; }
    var n: i64 = 4;
    var rowid: i64 = 0;
    for depth in 32 {
        if !sqlite::live_page(n) || n > pages { return -2; }
        let fn_wal = latest_frame_in(latest[..used], n);
        if fn_wal == 0 && !read_exact(r.db, (n - 1) * 4096, scratch_page[..]) { return -2; }
        let data = if fn_wal > 0 {
            let off = 32 + (fn_wal - 1) * sqlite::FRAME_SIZE + 24;
            batch_buf[off..off + 4096]
        } else {
            scratch_page[..]
        };
        if data[0] != 2 && data[0] != 10 { return -2; }
        let leaf = data[0] == 10;
        let count = node_count(data, leaf);
        if count < 0 || (count == 0 && depth != 0) { return -2; }
        var lo = 0;
        var hi = count;
        var found = false;
        while lo < hi {
            let mid = (lo + hi) / 2;
            let off = cell_offset(data, leaf, mid);
            if off < 0 { return -2; }
            var pos = off + (if leaf { 0 } else { 4 });
            let size, ok = sqlite::read_varint(data, pos);
            if !ok || size < 1 || size > min(1002, 4096 - pos) { return -2; }
            let cmp = cmp_index_record(data[pos..pos + size], key, rowid);
            if cmp == -2 { return -2; }
            if cmp < 0 { lo = mid + 1; }
            else if cmp > 0 { hi = mid; }
            else { found = true; break; }
        }
        if found { break; }
        if leaf { return 0; }
        let ptr = if lo == count { 8 } else { cell_offset(data, false, lo) };
        if ptr < 0 { return -2; }
        n = binary::u32be(data, ptr);
        if n <= roots { return -2; }
    }
    if rowid < 1 { return -2; }
    n = 3;
    for depth in 32 {
        if !sqlite::live_page(n) || n > pages { return -2; }
        let fn_wal = latest_frame_in(latest[..used], n);
        if fn_wal == 0 && !read_exact(r.db, (n - 1) * 4096, scratch_page[..]) { return -2; }
        let data = if fn_wal > 0 {
            let off = 32 + (fn_wal - 1) * sqlite::FRAME_SIZE + 24;
            batch_buf[off..off + 4096]
        } else {
            scratch_page[..]
        };
        if data[0] != 5 && data[0] != 13 { return -2; }
        let leaf = data[0] == 13;
        let count = node_count(data, leaf);
        if count < 0 || (count == 0 && depth != 0) { return -2; }
        var lo = 0;
        var hi = count;
        while lo < hi {
            let mid = (lo + hi) / 2;
            let id, ok = cell_rowid_limit(data, leaf, mid, sqlite::MAX_MUTABLE_RECORD);
            if !ok { return -2; }
            if id < rowid { lo = mid + 1; } else { hi = mid; }
        }
        let slot = lo;
        if leaf {
            if slot == count { return -2; }
            let id, ok = cell_rowid_limit(data, true, slot, sqlite::MAX_MUTABLE_RECORD);
            if !ok || id != rowid { return -2; }
            if slot > 0 {
                let prev_id, pok = cell_rowid_limit(data, true, slot - 1, sqlite::MAX_MUTABLE_RECORD);
                if !pok || prev_id >= id { return -2; }
            }
            var pos = cell_offset(data, true, slot);
            if pos < 0 { return -2; }
            let size, sok = sqlite::read_varint(data, pos);
            let cid, cok = sqlite::read_varint(data, pos);
            if !sok || !cok || cid != rowid || size < 1 || size > sqlite::MAX_MUTABLE_RECORD { return -2; }
            let local = sqlite::local_size(4096, size);
            if size != local || size > 4096 - pos { return -2; }
            let payload = data[pos..pos + size];
            var rvals: sqlite::Value[7] = [sqlite::Value {}; 7];
            if sqlite::decode_fixed(payload, rvals[..]) != 7
                || !sqlite::valid_record(3, rvals[..], 9223372036854775807, false) { return -2; }
            let blen = rvals[3].end - rvals[3].start;
            if blen > sqlite::MAX_BLOB || blen > out_blob.len { return -2; }
            for i in 3 {
                if payload[rvals[i].start..rvals[i].end] != key.parts[i] { return -2; }
            }
            if rvals[5].integer != 0 { return 0; }
            out_blob[..blen].move_from(payload[rvals[3].start..rvals[3].end]);
            out_len = blen;
            return 1;
        }
        if slot < count && slot > 0 {
            let id, ok = cell_rowid_limit(data, false, slot, sqlite::MAX_MUTABLE_RECORD);
            let prev_id, pok = cell_rowid_limit(data, false, slot - 1, sqlite::MAX_MUTABLE_RECORD);
            if !ok || !pok || prev_id >= id { return -2; }
        }
        let ptr = if slot == count { 8 } else { cell_offset(data, false, slot) };
        if ptr < 0 { return -2; }
        n = binary::u32be(data, ptr);
        if n <= roots { return -2; }
    }
    return -2;
}

// Cache the validated serial layout for one table scan, never values from
// a previous row or snapshot. Same serial codes fix offsets, kinds and
// literal 0/1 integers. Text and all variable-width integers still require
// validation from THIS record. Overflow goes through the full row reader.
root struct RevisionScan {
    layout: sqlite::Value[>..] = [],
    header: u8[81] = [0;81],
    key_end: i64 = 0,
    encoding: i64 = 0,
    encoding_end: i64 = 0,
    literal: i64 = -1,
    deleted_fixed: bool = false,
    length: i64 = 0,
    size: i64 = 0,
}

inline fn same_prefix(a: const u8[:], b: const u8[:], n: i64) -> bool {
    var i: i64 = 0;
    while i + 8 <= n {
        if binary::u64le(a,i) != binary::u64le(b,i) { return false; }
        i += 8;
    }
    if i + 4 <= n {
        if binary::u32le(a,i) != binary::u32le(b,i) { return false; }
        i += 4;
    }
    while i < n {
        if a[i] != b[i] { return false; }
        i += 1;
    }
    return true;
}

inline fn local_revision(s: RevisionScan&, data: const u8[:], root_page: i64, column: i64) -> i64 {
    if s.size != data.len || s.length == 0 || !same_prefix(data,s.header[..],s.length) {
        s.length = 0;
        if sqlite::decode_fields(data,s.layout).len != 0
            || !sqlite::valid_record(root_page,s.layout[..],9223372036854775807,false) { return -1; }
        let length = s.layout[0].start;
        if length <= s.header.len {
            s.header[..length].move_from(data[..length]);
            s.length = length;
            s.size = data.len;
            let keys = sqlite::key_arity(root_page);
            s.key_end = s.layout[keys-1].end;
            s.literal = -1;
            s.deleted_fixed = false;
            if root_page != 7 {
                s.encoding = s.layout[keys+1].start;
                s.encoding_end = s.layout[keys+1].end;
                // Serial types 8 and 9 carry the entire integer in
                // the header. Variable-width bodies must be read anew.
                if s.layout[keys+2].start == s.layout[keys+2].end {
                    s.deleted_fixed = true;
                    if s.layout[column].start == s.layout[column].end {
                        s.literal = s.layout[column].integer;
                    }
                }
            }
        }
        return s.layout[column].integer;
    }
    return reuse_revision(s,data,root_page,column);
}

// This layout has already passed valid_record. Exact serial codes fix
// every type, offset and zero-width integer. Check all variable values
// that can affect validity or the maximum, from this row only.
inline fn projected_integer(data: const u8[:], v: const sqlite::Value&) -> i64 {
    if v.start == v.end { return v.integer; }
    return sqlite::signed_integer(data[v.start..v.end]);
}

inline fn reuse_revision(s: RevisionScan&, data: const u8[:], root_page: i64, column: i64) -> i64 {
    if s.deleted_fixed && ascii_keys(data[s.length..s.key_end])
        && ascii_keys(data[s.encoding..s.encoding_end]) {
        if s.literal >= 0 { return s.literal; }
        return projected_integer(data,s.layout[column]);
    }
    let fields = s.layout[..];
    let keys = sqlite::key_arity(root_page);
    // A high byte requires independent UTF-8 checks at each field
    // boundary. Never admit a codepoint split between key components.
    if !ascii_keys(data[fields[0].start..fields[keys-1].end]) {
        for i in keys {
            if !sqlite::valid_utf8(data[fields[i].start..fields[i].end]) { return -1; }
        }
    }
    if root_page != 7 {
        if !ascii_keys(data[fields[keys+1].start..fields[keys+1].end])
            && !sqlite::valid_utf8(data[fields[keys+1].start..fields[keys+1].end]) { return -1; }
        let deleted = projected_integer(data,fields[keys+2]);
        if deleted < 0 || deleted > 1 { return -1; }
    }
    return projected_integer(data,fields[column]);
}

inline fn ascii_keys(data: const u8[:]) -> bool {
    var pos = 0;
    let n = data.len;
    while pos + 8 <= n {
        if (binary::u64le(data,pos) & 0x8080808080808080) != 0 { return false; }
        pos += 8;
    }
    if pos + 4 <= n {
        if (binary::u32le(data,pos) & 0x80808080) != 0 { return false; }
        pos += 4;
    }
    while pos < n {
        if data[pos] >= 128 { return false; }
        pos += 1;
    }
    return true;
}

// Bounded 1 MiB read-only MAP_SHARED window for immutable base pages in a
// revision scan, copying consecutive siblings into static batch_buf via
// linux::read_region with pread fallback on ENOMEM.
const SCAN_PAGES: i64 = 256;
root struct RevisionMap {
    region: linux::Region = linux::Region {},
    first: i64 = 0,
    count: i64 = 0,
    disabled: bool = false,
    start: i64 = 0,
    stop: i64 = 0,
}

fn revision_page(w: Window&, m: RevisionMap&, n: i64, parent: const u8[:], slot: i64, count: i64) -> const u8[:] {
    w.batch_mx = 0;
    batch_gen += 1;
    let base_pages = w.size / 4096;
    if w.numbers.len != 0 || m.disabled || !sqlite::live_page(n) || n > w.pages
        || n > base_pages || latest_frame(w,n) != 0 { return fetch(w,n); }
    if n >= m.start && n < m.stop {
        let offset = (n - m.start) * 4096;
        return batch_buf[offset..offset + 4096];
    }
    if n < m.first || n - m.first >= m.count {
        if m.region.token != 0 && linux::unmap(m.region) != 0 { return ""; }
        m.first = n;
        m.count = min(SCAN_PAGES, base_pages - n + 1);
        if linux::map_shared(w.db, (n - 1) * 4096, m.count * 4096, false, m.region) != 0 {
            m.disabled = true;
            return fetch(w, n);
        }
    }
    // Transfer only consecutive siblings seen in the current branch.
    // Every page must be a base page in this immutable, pinned view.
    var run = 1;
    let limit = min(64, m.first + m.count - n);
    while run < limit && slot + run <= count {
        let ptr = if slot + run == count { 8 } else { cell_offset(parent, false, slot + run) };
        if ptr < 0 || binary::u32be(parent, ptr) != n + run || !sqlite::live_page(n + run)
            || latest_frame(w, n + run) != 0 { break; }
        run += 1;
    }
    var done_bytes = 0;
    let total_bytes = run * 4096;
    while done_bytes < total_bytes {
        let take = min(total_bytes - done_bytes, 65536);
        if linux::read_region(m.region, (n - m.first) * 4096 + done_bytes, batch_buf[done_bytes..done_bytes + take]) != 0 {
            m.disabled = true;
            return fetch(w, n);
        }
        done_bytes += take;
    }
    m.start = n;
    m.stop = n + run;
    return batch_buf[..4096];
}

// DD's explicit MAX queries still require an ordered scan. Retain
// one branch in owned storage. Descending to a deeper branch evicts it.
fn window_max(w: Window&, root_page: i64, column: i64) -> i64 {
    if column != (match root_page { 3 => 6, 5 => 7, 7 => 3, _ => 0 }) || column == 0 { return -1; }
    var mapping = RevisionMap {};
    let result = scan_revisions(w,root_page,column,mapping);
    if mapping.region.token != 0 && linux::unmap(mapping.region) != 0 { return -1; }
    return result;
}

fn scan_revisions(w: Window&, root_page: i64, column: i64, mapping: RevisionMap&) -> i64 {
    var nodes: i64[32] = [0;32];
    var slots: i64[32] = [0;32];
    // A repeated nonempty subtree violates strict global rowid order.
    // Detect cycles before descending, without a bitmap of the whole file.
    var visits = 0;
    nodes[0] = root_page;
    var top = 0;
    var row = sqlite::Row {};
    var scan = RevisionScan {};
    var parent = 0;
    var entries = 0;
    var highest = 0;
    var previous = 0;
    // Scalar-hoisted cache of RevisionScan's validated fixed-width layout so
    // matching rows avoid sub-slice creation and struct reloads. Every text
    // field byte is still checked for ASCII/UTF-8 on THIS row.
    var fast_size: i64 = -1;
    var fast_hlen: i64 = 0;
    var fast_hdr0: u64 = 0;
    var fast_hdr1: u64 = 0;
    var fast_key_end: i64 = 0;
    var fast_enc: i64 = 0;
    var fast_enc_end: i64 = 0;
    var fast_lit: i64 = -1;
    while top >= 0 {
        let n = nodes[top];
        if slots[top] == 0 {
            visits += 1;
            if visits > w.pages { return -1; }
            for i in top { if nodes[i] == n { return -1; } }
        }
        let slot = slots[top];
        let cached = slot != 0 && parent == n;
        let data = if cached { scan_branch[..] } else if slot == 0 && top > 0 { revision_page(w,mapping,n,scan_branch[..],slots[top-1]-1,entries) } else { fetch(w,n) };
        if data.len != 4096 || (data[0] != 13 && data[0] != 5) { return -1; }
        let leaf = data[0] == 13;
        let count = if cached { entries } else { node_count(data,leaf) };
        if count < 0 || (count == 0 && (!leaf || top != 0)) { return -1; }
        if leaf {
            var page = data;
            // A refetch after overflow is still under this same mark.
            let first: i64 = binary::u16be(page,5);
            for i in count {
                var pos: i64 = binary::u16be(page,8+2*i);
                if pos < first || pos >= 4096 { return -1; }
                var size: i64 = page[pos];
                if size < 128 { pos += 1; }
                else if pos + 1 < 4096 && page[pos + 1] < 128 {
                    size = ((size & 127) << 7) | (page[pos + 1] as i64);
                    pos += 2;
                } else {
                    let sv,ok = sqlite::read_varint(page,pos);
                    if !ok { return -1; }
                    size = sv;
                }
                if pos >= 4096 { return -1; }
                var id: i64 = page[pos];
                if id < 128 { pos += 1; }
                else if pos + 1 < 4096 && page[pos + 1] < 128 {
                    id = ((id & 127) << 7) | (page[pos + 1] as i64);
                    pos += 2;
                } else {
                    let iv,complete = sqlite::read_varint(page,pos);
                    if !complete { return -1; }
                    id = iv;
                }
                if size <= 0 || size > sqlite::MAX_MUTABLE_RECORD || id <= previous { return -1; }
                previous = id;
                if size <= 4061 {
                    if size > 4096-pos { return -1; }
                    if size == fast_size && fast_hlen >= 8 && fast_hlen <= 16
                        && binary::u64le(page,pos) == fast_hdr0
                        && binary::u64le(page,pos+fast_hlen-8) == fast_hdr1 {
                        var ascii_ok = true;
                        let ks = pos + fast_hlen;
                        let ke = pos + fast_key_end;
                        let klen = ke - ks;
                        if klen >= 8 && klen <= 16 {
                            if ((binary::u64le(page,ks) | binary::u64le(page,ke-8)) & 0x8080808080808080) != 0 { ascii_ok = false; }
                        } else {
                            var p = ks;
                            while p + 8 <= ke {
                                if (binary::u64le(page,p) & 0x8080808080808080) != 0 { ascii_ok = false; break; }
                                p += 8;
                            }
                            while ascii_ok && p < ke {
                                if page[p] >= 128 { ascii_ok = false; break; }
                                p += 1;
                            }
                        }
                        if ascii_ok {
                            let es = pos + fast_enc;
                            let ee = pos + fast_enc_end;
                            let elen = ee - es;
                            if elen == 4 {
                                if (binary::u32le(page,es) & 0x80808080) != 0 { ascii_ok = false; }
                            } else if elen >= 8 && elen <= 16 {
                                if ((binary::u64le(page,es) | binary::u64le(page,ee-8)) & 0x8080808080808080) != 0 { ascii_ok = false; }
                            } else {
                                var p = es;
                                while p < ee {
                                    if page[p] >= 128 { ascii_ok = false; break; }
                                    p += 1;
                                }
                            }
                        }
                        if ascii_ok {
                            let rev = if fast_lit >= 0 { fast_lit } else { projected_integer(page[pos..pos+size],scan.layout[column]) };
                            if rev < 0 { return -1; }
                            if rev > highest { highest = rev; }
                            continue;
                        }
                    }
                    let revision = local_revision(scan,page[pos..pos+size],root_page,column);
                    if revision < 0 { return -1; }
                    if revision > highest { highest = revision; }
                    if scan.deleted_fixed && scan.length >= 8 && scan.length <= 16 {
                        fast_size = scan.size;
                        fast_hlen = scan.length;
                        fast_hdr0 = binary::u64le(scan.header[..],0);
                        fast_hdr1 = binary::u64le(scan.header[..],scan.length-8);
                        fast_key_end = scan.key_end;
                        fast_enc = scan.encoding;
                        fast_enc_end = scan.encoding_end;
                        fast_lit = scan.literal;
                    } else {
                        fast_size = -1;
                    }
                } else {
                    if !window_row(w,n,i,row) || row.rowid != id
                        || !sqlite::valid_record(root_page,row.values[..],9223372036854775807,false) { return -1; }
                    highest = max(highest,row.values[column].integer);
                    // Following overflow links may have evicted this leaf.
                    if i+1 < count {
                        page = fetch(w,n);
                        if page.len != 4096 { return -1; }
                    }
                }
            }
            top -= 1;
        } else if slot > count { top -= 1; }
        else {
            if top+1 >= nodes.len { return -1; }
            if !cached {
                scan_branch[..].move_from(data);
                parent = n;
                entries = count;
            }
            let ptr = if slot == count { 8 } else { cell_offset(data,false,slot) };
            if ptr < 0 { return -1; }
            slots[top] += 1;
            top += 1;
            nodes[top] = binary::u32be(data,ptr);
            if nodes[top] <= 12 { return -1; }
            slots[top] = 0;
        }
    }
    return highest;
}

// At an interior match the record itself is visible. Advance to the
// leftmost record of the right subtree before returning to the parent.
fn next_key(w: Window&, path: Path&, arity: i64, row: sqlite::Row&) -> i64 {
    while path.depth >= 0 {
        let d = path.depth;
        let slot = path.slots[d];
        let data = fetch(w,path.pages[d]);
        if data.len != 4096 || (data[0] != 2 && data[0] != 10) { return -1; }
        let leaf = data[0] == 10;
        let count = node_count(data,leaf);
        if count < 0 || slot < -1 || slot > count { return -1; }
        if slot == count { path.depth -= 1; continue; }
        path.slots[d] += 1;
        if !leaf {
            if d+1 >= path.pages.len { return -1; }
            let ptr = if slot+1 == count { 8 } else { cell_offset(data,false,slot+1) };
            if ptr < 0 { return -1; }
            let n: i64 = binary::u32be(data,ptr);
            if n <= sqlite::root_count(w.target) { return -1; }
            path.depth += 1;
            path.pages[d+1] = n;
            // -1 visits the first child before consuming key zero.
            path.slots[d+1] = -1;
        }
        if slot < 0 { continue; }
        var pos = cell_offset(data,leaf,slot);
        if pos < 0 { return -1; }
        if !leaf { pos += 4; }
        let size,ok = sqlite::read_varint(data,pos);
        if !ok || size < 1 || size > min(1002,4096-pos) { return -1; }
        row.payload.clear();
        row.payload.append(data[pos..pos+size]);
        if sqlite::decode(row).len != 0 || row.values.len != arity+1
            || row.values[arity].kind != sqlite::Kind.Integer || row.values[arity].integer <= 0 { return -1; }
        for i in arity { if row.values[i].kind != sqlite::Kind.Text { return -1; } }
        row.rowid = row.values[arity].integer;
        return 1;
    }
    return 0;
}

// Run complete shard audit over an already-pinned immutable Window using a
// bounded 2 x 1 MiB read-only MAP_SHARED window for unshadowed base pages,
// always preserving failed unmap tokens for subsequent retry.
fn audit_window_shard(w: Window&) -> bool {
    let pre_clean = audit_release_slots(w);
    w.audit_lru = 0;
    w.audit_disabled = !pre_clean;
    w.audit_active = true;
    let ok = sqlite::audit_shard(w, w.pages);
    w.audit_active = false;
    let post_clean = audit_release_slots(w);
    w.audit_lru = 0;
    w.audit_disabled = !post_clean;
    return ok && post_clean;
}

// Only on admission and recovery. Preserve the page window and avoid
// rechecking unrelated rows on every subsequent indexed statement.
fn admit_memory(w: Window&) -> bool {
    if w.target != sqlite::Target.Shard { return true; }
    let table = fetch(w,5);
    if table.len != 4096 { return false; }
    let split = table[0] != 13;
    let index = fetch(w,6);
    if index.len != 4096 { return false; }
    if !split && index[0] == 10 { return true; }
    return audit_window_shard(w) && window_floor(w) >= 0;
}

// With the complete reset lock set, backfill directly from last frames.
// A partial prior checkpoint may have copied older versions. Trust only
// unshadowed pages already known durable, and compare those before I/O.
fn verify_base(w: Window&, through: i64) -> bool {
    for word in w.latest {
        if word%FRAME_UNIT > through { continue; }
        let n = word/FRAME_UNIT;
        if !read_exact(w.db,(n-1)*4096,scratch_page[..]) || !linux::memeq(scratch_page[..],fetch(w,n)) { return false; }
    }
    return true;
}

// The compact editor and catalog validators still consume a contiguous
// database. Bound that cost by database pages, independently of mxFrame.
// Match wal_snapshot's live base and partial extension checks.
fn compact_image(w: Window&, blank: bool, image: u8[>..]&) -> bool {
    if image.len != 0 || w.pages > sqlite::MAX_PAGER_PAGES { return false; }
    var base: u8[20] = [0;20];
    if !read_exact(w.db,0,base[..]) || base[..16] != "SQLite format 3\0"
        || binary::u16be(base[..],16) != 4096 || base[18] != 2 || base[19] != 2 { return false; }
    if w.size%4096 != 0 && w.size < 8*4096 && w.pages != 8 && (!blank || w.pages < 3) { return false; }
    image.resize(w.pages*4096,0);
    for i in w.pages {
        let page = fetch(w,i+1);
        if page.len != 4096 { return false; }
        image[i*4096..(i+1)*4096].move_from(page);
    }
    let db,issue = sqlite::parse_header(image[..],true,blank);
    return issue.len == 0 && db.pages == w.pages;
}

fn copy_compact(r: const WalReader&, image: u8[>..]&, guarded: bool) -> Snapshot {
    let mx: i64 = binary::u32le(r.header[..],16);
    if !r.pinned || r.slot < 0 || r.slot > 4 { return Snapshot.Refused; }
    if r.slot == 0 || mx <= sqlite::MAX_PAGER_PAGES {
        var log: u8[>..] = [];
        return copy_pinned(r,image,log,guarded);
    }
    if !guarded {
        let rc = linux::lock_shared(r.shm,WAL_CKPT,1);
        if linux::lock_busy(rc) { return Snapshot.Busy; }
        if rc != 0 { return Snapshot.Refused; }
    }
    var w = Window { db: r.db, wal: r.log, .. };
    let ok = scan_window(w,mx,r.header[..]) && compact_image(w,r.allow_blank,image);
    if !guarded && linux::unlock(r.shm,WAL_CKPT,1) != 0 { return Snapshot.UnlockFailed; }
    return if ok { Snapshot.Ready } else { Snapshot.Refused };
}
