"""Staged DD integration proposal for Linux's 64 KiB queue. No SQL changes."""
from event_loop import replace


def install(tree):
    # Each slot has a dedicated FIFO. Only one synchronous RPC can be
    # outstanding. Leave commands, requests and non-string replies alone.
    path = tree/"dd_isolates.goose"
    text = replace(path.read_text(), "            js_send_answer(slot, answer);",
                   "            send_rpc_answer(slot, answer);")
    text = replace(text, "    let result = js_get_answer(js_self);",
                   "    let result = receive_rpc_answer(js_self);")
    path.write_text(text+"""
// At most 52 packets including the last fragment in a 64-entry FIFO.
// Refuse before the first fragment. Do not cut a JSON or UTF-8 value
// into independently decoded strings.
const RPC_FRAGMENT: i64 = 61440;
const RPC_LIMIT: i64 = 3145728;

fn send_rpc_answer(slot: i64, answer: const JsPacket&) {
    if answer.kind != VK_STR || answer.data.len <= RPC_FRAGMENT {
        js_send_answer(slot, answer);
        return;
    }
    if answer.data.len > RPC_LIMIT {
        let failed = JsPacket { kind: VK_NULL, .. };
        js_send_answer(slot, failed);
        return;
    }
    var offset: i64 = 0;
    while offset < answer.data.len {
        let end = min(offset+RPC_FRAGMENT,answer.data.len);
        var piece = JsPacket { kind: VK_STR, slot: slot, first: answer.data.len, second: offset, .. };
        piece.data.append(answer.data[offset..end]);
        js_send_answer(slot, piece);
        offset = end;
    }
}

fn receive_rpc_answer(slot: i64) -> JsPacket {
    var value = js_get_answer(slot);
    if value.kind != VK_STR || value.first <= RPC_FRAGMENT { return value; }
    assert(value.slot == slot && value.first <= RPC_LIMIT && value.second == 0 && value.data.len == RPC_FRAGMENT);
    while value.data.len < value.first {
        let piece = js_get_answer(slot);
        assert(piece.slot == slot && piece.kind == VK_STR && piece.first == value.first
            && piece.second == value.data.len && piece.data.len == min(RPC_FRAGMENT,value.first-value.data.len));
        value.data.append(piece.data[..]);
    }
    return value;
}
""")
