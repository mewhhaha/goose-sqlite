// Bottom-up repair over one writer snapshot. All changes, including
// allocation metadata, pass through a single distinct-page budget.
namespace pager_linux;
import sqlite.window;
import sqlite.index;
import linux.shared;
import binary;
import std;

// A slot is both the private dirty page and its final wire frame.
// Growth invalidates borrowed payloads. Only slot indices survive.
fn append_slot(w: Window&, n: i64, data: const u8[:]) {
    var prefix: u8[24] = [0;24];
    w.numbers.push(n);
    w.frames.append(prefix[..]);
    w.frames.append(data);
}

fn staged_payload(w: Window&, i: i64) -> u8[:] {
    return w.frames[i*sqlite::FRAME_SIZE+24..(i+1)*sqlite::FRAME_SIZE];
}

fn stage_page(w: Window&, n: i64, data: const u8[:]) -> bool {
    if n <= 1 || !sqlite::live_page(n) || n > w.pages+w.added || data.len != 4096 || w.budget > w.touched.len { return false; }
    for old,i in w.numbers {
        if old != n { continue; }
        // A later operation may rewrite a prior sibling or ancestor.
        // Two emissions within one tree repair still indicate aliasing.
        if w.touched[i] == w.operation { return false; }
        w.touched[i] = w.operation;
        staged_payload(w,i).move_from(data);
        return true;
    }
    if n <= w.pages {
        let before = pinned_page(w,n);
        if before.len != 4096 { return false; }
        if linux::memeq(before,data) { return true; }
    }
    if w.numbers.len+1 >= w.budget { return false; }
    w.touched[w.numbers.len] = w.operation;
    append_slot(w,n,data);
    return true;
}

// Validate the complete stock chain once, before the first space change.
// Mark every free page, including trunks. No free leaf needs to be read.
const SPACE_PAGES: i64 = 4*1024*1024;
fn inspect_space(w: Window&) -> bool {
    if w.ownership.len != 0 { return true; }
    let header = fetch(w,1);
    if header.len != 4096 { return false; }
    w.free_head = binary::u32be(header,32);
    w.free_left = binary::u32be(header,36);
    let roots = sqlite::root_count(w.target);
    if w.pages > SPACE_PAGES || w.free_left > w.pages-roots { return false; }
    w.ownership.resize(w.pages,0);
    var head = w.free_head;
    var left = w.free_left;
    while head != 0 {
        if head <= roots || head > w.pages || left <= 0 { return false; }
        let data = pinned_page(w,head);
        if data.len != 4096 { return false; }
        let count: i64 = binary::u32be(data,4);
        if count > 1022 || count >= left { return false; }
        for i in (count+1) {
            let n: i64 = if i == 0 { head } else { binary::u32be(data,4+4*i) };
            if n <= roots || !sqlite::live_page(n) || n > w.pages || w.ownership[n-1] != 0 { return false; }
            w.ownership[n-1] = 1;
        }
        left -= count+1;
        head = binary::u32be(data,0);
    }
    return left == 0;
}

fn take_page(w: Window&) -> i64 {
    if !inspect_space(w) { return 0; }
    if w.retired.len != 0 {
        let reused = w.retired[w.retired.len-1];
        let _ = w.retired.pop();
        w.ownership[reused-1] = 2;
        return reused;
    }
    if w.free_head == 0 {
        let number = sqlite::next_page(w.pages+w.added);
        if number > SPACE_PAGES { return 0; }
        w.added = number-w.pages;
        w.ownership.resize(number,0);
        w.ownership[number-1] = 2;
        return number;
    }
    var n = w.free_head;
    let data = pinned_page(w,n);
    if data.len != 4096 { return 0; }
    let count: i64 = binary::u32be(data,4);
    if w.consumed < count {
        n = binary::u32be(data,4+4*(count-w.consumed));
        w.consumed += 1;
    } else {
        w.free_head = binary::u32be(data,0);
        w.consumed = 0;
    }
    w.free_left -= 1;
    w.ownership[n-1] = 2;
    return n;
}

fn retire_page(w: Window&, n: i64) -> bool {
    if n <= sqlite::root_count(w.target) || !sqlite::live_page(n) || n > w.pages+w.added || !inspect_space(w)
        || (w.ownership[n-1] != 0 && w.ownership[n-1] != 2) || w.retired.len >= w.budget { return false; }
    w.ownership[n-1] = 3;
    w.retired.push(n);
    return true;
}

fn seal_space(w: Window&) -> bool {
    if w.ownership.len == 0 { return true; }
    // Retired pages may include new allocations. Preserve their slot
    // and dense extent, but never publish a superseded row as free bytes.
    w.operation += 1;
    for n,i in w.numbers {
        if w.ownership[n-1] == 1 { return false; }
        if w.ownership[n-1] == 3 {
            let image = staged_payload(w,i);
            for j in image.len { image[j] = 0; }
        }
    }
    var data: u8[4096] = [0;4096];
    if w.consumed > 0 {
        let old = pinned_page(w,w.free_head);
        if old.len != 4096 { return false; }
        data[..].move_from(old);
        let count: i64 = binary::u32be(old,4);
        sqlite::put32(data[..],4,count-w.consumed);
        if !stage_page(w,w.free_head,data[..]) { return false; }
    }
    if w.retired.len > 0 {
        for i in data.len { data[i] = 0; }
        sqlite::put32(data[..],0,w.free_head);
        sqlite::put32(data[..],4,w.retired.len-1);
        for i in 1..w.retired.len { sqlite::put32(data[..],4+4*i,w.retired[i]); }
        w.free_head = w.retired[0];
        w.free_left += w.retired.len;
        if !stage_page(w,w.free_head,data[..]) { return false; }
    }
    return true;
}

// One representation for an index leaf, index branch or table branch.
// Keys are complete encoded cells minus the child reference. The final
// link is the rightmost child. Table leaf rowids are handled separately.
root struct Node {
    kind: u8 = 0,
    links: i64[>..] = [],
    data: u8[>..] = [],
    ends: i64[>..] = [],
}

fn reset_node(node: Node&, kind: u8) {
    node.kind = kind;
    node.links.clear();
    node.data.clear();
    node.ends.clear();
}

fn start_key(node: const Node&, i: i64) -> i64 {
    return if i == 0 { 0 } else { node.ends[i-1] };
}

fn cell(node: const Node&, i: i64) -> const u8[:] {
    return node.data[start_key(node,i)..node.ends[i]];
}

fn add_key(node: Node&, bytes: const u8[:]) {
    node.data.append(bytes);
    node.ends.push(node.data.len);
}

fn load_node(w: Window&, n: i64, kind: u8, node: Node&) -> bool {
    reset_node(node,kind);
    let data = fetch(w,n);
    let leaf = kind == 10;
    let count = node_count(data,leaf);
    if count < 0 || data[0] != kind { return false; }
    var previous = 0;
    for i in count {
        var pos = cell_offset(data,leaf,i);
        if pos < 0 { return false; }
        if !leaf {
            node.links.push(binary::u32be(data,pos));
            pos += 4;
        }
        let start = pos;
        let value,ok = sqlite::read_varint(data,pos);
        if !ok || value < 1 { return false; }
        if kind == 5 {
            if value <= previous { return false; }
            previous = value;
        } else {
            if value > min(1002,4096-pos) { return false; }
            pos += value;
        }
        if node.data.len+pos-start > 4096 { return false; }
        add_key(node,data[start..pos]);
    }
    if !leaf {
        node.links.push(binary::u32be(data,8));
        for link in node.links {
            if link <= sqlite::root_count(w.target) || link > w.pages+w.added || link == n { return false; }
        }
    }
    return true;
}

fn node_size(node: const Node&, lo: i64, hi: i64) -> i64 {
    let header = if node.kind == 10 { 8 } else { 12 };
    return header+(hi-lo)*(header-6)+start_key(node,hi)-start_key(node,lo);
}

fn emit_node(w: Window&, n: i64, node: const Node&, lo: i64, hi: i64) -> bool {
    let leaf = node.kind == 10;
    if hi < lo || hi > node.ends.len || (!leaf && (node.links.len != node.ends.len+1 || lo == hi))
        || node_size(node,lo,hi) > 4096 { return false; }
    var data: u8[4096] = [0;4096];
    data[0] = node.kind;
    if !leaf { sqlite::put32(data[..],8,node.links[hi]); }
    sqlite::put16(data[..],3,hi-lo);
    var pos = 4096;
    for i in lo..hi {
        let key = cell(node,i);
        pos -= key.len;
        data[pos..pos+key.len].move_from(key);
        if !leaf {
            pos -= 4;
            sqlite::put32(data[..],pos,node.links[i]);
        }
        sqlite::put16(data[..],(if leaf { 8 } else { 12 })+2*(i-lo),pos);
    }
    sqlite::put16(data[..],5,pos);
    return stage_page(w,n,data[..]);
}

// Replace one divider, insert with a new right link or remove the
// divider with its right link. Rebuild offsets before any further reads.
fn splice(node: Node&, at: i64, drop: bool, key: const u8[:], right: i64) {
    var bytes: u8[>..] = [];
    let start = start_key(node,at);
    let stop = if drop { node.ends[at] } else { start };
    bytes.append(node.data[..start]);
    bytes.append(key);
    bytes.append(node.data[stop..]);
    node.data.clear();
    node.data.append(bytes[..]);
    let delta = start+key.len-stop;
    let old = node.ends.len;
    if !drop {
        node.ends.push(0);
        var i = old;
        while i > at { node.ends[i] = node.ends[i-1]+delta; i -= 1; }
        if node.kind != 10 {
            node.links.push(0);
            i = old+1;
            while i > at+1 { node.links[i] = node.links[i-1]; i -= 1; }
            node.links[at+1] = right;
        }
    } else if key.len == 0 {
        for i in (at+1)..old {
            node.ends[i-1] = node.ends[i]+delta;
            if node.kind != 10 { node.links[i] = node.links[i+1]; }
        }
        let _ = node.ends.pop();
        if node.kind != 10 { let _ = node.links.pop(); }
        return;
    } else {
        for i in (at+1)..old { node.ends[i] += delta; }
    }
    node.ends[at] = start+key.len;
}

fn pivot(node: const Node&) -> i64 {
    var best = -1;
    var score = 4097;
    for i in 1..(node.ends.len-1) {
        let cost = max(node_size(node,0,i),node_size(node,i+1,node.ends.len));
        if cost < score { best = i; score = cost; }
    }
    return best;
}

fn join_nodes(dst: Node&, left: const Node&, divider: const u8[:], right: const Node&) {
    reset_node(dst,left.kind);
    for i in left.ends.len { add_key(dst,cell(left,i)); }
    add_key(dst,divider);
    for i in right.ends.len { add_key(dst,cell(right,i)); }
    dst.links.append(left.links[..]);
    dst.links.append(right.links[..]);
}

fn replace_node(dst: Node&, src: const Node&) {
    reset_node(dst,src.kind);
    dst.links.append(src.links[..]);
    dst.data.append(src.data[..]);
    dst.ends.append(src.ends[..]);
}

// When deleting an interior index entry, its predecessor moves up from
// the right edge of the left subtree. Apply it before using this divider
// to join siblings. Variable-size replacement can itself cause a split.
struct Promotion {
    depth: i64 = -1,
    key: u8[>..] = [],
}

fn repair(w: Window&, path: const Path&, depth: i64,
          node: Node&, shrink: bool, replacement: const Promotion&) -> bool {
    let branch: u8 = if node.kind == 5 { 5 } else { 2 };
    var level = depth;
    var parent = Node {};
    var peer = Node {};
    var merged = Node {};
    while level >= 0 {
        let n = path.pages[level];
        let size = node_size(node,0,node.ends.len);
        let split = size > 4096;
        if !split && (level == 0 || !shrink || (level > 1 && size >= 2048)) {
            if !emit_node(w,n,node,0,node.ends.len) { return false; }
            if level <= replacement.depth || replacement.depth < 0 { return true; }
            level = replacement.depth;
            if !load_node(w,path.pages[level],branch,node) { return false; }
            splice(node,path.slots[level],true,replacement.key[..],0);
            continue;
        }
        if level > 0 {
            if !load_node(w,path.pages[level-1],branch,parent) { return false; }
            let slot = path.slots[level-1];
            if slot < 0 || slot >= parent.links.len || parent.links[slot] != n { return false; }
            if level-1 == replacement.depth { splice(parent,slot,true,replacement.key[..],0); }
        }
        if split {
            let mid = pivot(node);
            if mid < 1 { return false; }
            let a = if level == 0 { take_page(w) } else { n };
            let b = take_page(w);
            if a == 0 || b == 0 || !emit_node(w,a,node,0,mid)
                || !emit_node(w,b,node,mid+1,node.ends.len) { return false; }
            if level == 0 {
                reset_node(parent,branch);
                parent.links.push(a);
                parent.links.push(b);
                add_key(parent,cell(node,mid));
                return emit_node(w,n,parent,0,1);
            }
            splice(parent,path.slots[level-1],false,cell(node,mid),b);
        } else {
            let slot = path.slots[level-1];
            let left = min(slot,parent.links.len-2);
            let a = parent.links[left];
            let b = parent.links[left+1];
            if a == b || !load_node(w,if slot == left { b } else { a },node.kind,peer) { return false; }
            if slot == left { join_nodes(merged,node,cell(parent,left),peer); }
            else { join_nodes(merged,peer,cell(parent,left),node); }
            if node_size(merged,0,merged.ends.len) <= 4096 {
                if !retire_page(w,b) { return false; }
                if level == 1 && parent.ends.len == 1 {
                    return retire_page(w,a) && emit_node(w,path.pages[0],merged,0,merged.ends.len);
                }
                if !emit_node(w,a,merged,0,merged.ends.len) { return false; }
                splice(parent,left,true,"",0);
            } else if node.ends.len == 0 {
                let mid = pivot(merged);
                if mid < 1 || !emit_node(w,a,merged,0,mid)
                    || !emit_node(w,b,merged,mid+1,merged.ends.len) { return false; }
                splice(parent,left,true,cell(merged,mid),0);
            } else {
                // No divider changed unless the predecessor must move up.
                if !emit_node(w,n,node,0,node.ends.len) { return false; }
                if replacement.depth < 0 || replacement.depth >= level { return true; }
            }
        }
        level -= 1;
        replace_node(node,parent);
    }
    return false;
}
