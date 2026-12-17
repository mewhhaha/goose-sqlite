"""Relocate direct calls for the pinned memory64 module shape only.

Moving three imports to the front of the defined functions keeps every
existing definition at its old index. The only moved targets are imports
with one-byte indices. Reject other reference sites and unfamiliar opcodes.
"""
from io import BytesIO
from sql_abi import unsigned, vector


def skip_leb(stream):
    for _ in range(10):
        if stream.read(1)[0] < 128:
            return
    raise ValueError("bad immediate")


def calls(code, mapping):
    stream = BytesIO(code)
    patched = bytearray(code)
    count = unsigned(stream)
    start = stream.tell()
    for _ in range(count):
        end = unsigned(stream) + stream.tell()
        for _ in range(unsigned(stream)):
            unsigned(stream)
            if stream.read(1)[0] not in range(0x7b,0x80):
                raise ValueError("unknown local type")
        while stream.tell() < end:
            op = stream.read(1)[0]
            if op == 0x10:
                pos = stream.tell()
                index = unsigned(stream)
                if index < len(mapping):
                    if stream.tell() != pos+1:
                        raise ValueError("unexpected padded import")
                    patched[pos] = mapping[index]
            elif op in (0,1,5,11,15,26,27) or 0x45 <= op <= 0xc4:
                continue
            elif op in (2,3,4,12,13,0x41,0x42) or 0x20 <= op <= 0x24:
                skip_leb(stream)
            elif op == 14:
                for _ in range(unsigned(stream)+1):
                    unsigned(stream)
            elif 0x28 <= op <= 0x3e:
                if unsigned(stream) >= 64:
                    raise ValueError("multi-memory")
                skip_leb(stream)
            elif op in (0x3f,0x40):
                unsigned(stream)
            elif op in (0x43,0x44):
                stream.seek(4 if op == 0x43 else 8,1)
            elif op == 0xfc:
                sub = unsigned(stream)
                if sub == 10:
                    unsigned(stream)
                    unsigned(stream)
                elif sub == 11:
                    unsigned(stream)
                elif sub > 7:
                    raise ValueError(f"unsupported bulk opcode {sub}")
            elif op == 0xfd:
                sub = unsigned(stream)
                if sub <= 11 or 84 <= sub <= 93:
                    if unsigned(stream) >= 64:
                        raise ValueError("multi-memory SIMD")
                    skip_leb(stream)
                if sub in (12,13):
                    stream.seek(16,1)
                elif 21 <= sub <= 34 or 84 <= sub <= 91:
                    stream.seek(1,1)
                elif sub > 255:
                    raise ValueError(f"unsupported SIMD opcode {sub}")
            else:
                raise ValueError(f"unknown direct opcode {op:#x}")
        if stream.tell() != end or code[end-1] != 11:
            raise ValueError("bad instruction boundary")
    if stream.tell() != len(code):
        raise ValueError("trailing code bytes")
    return count,bytes(patched[start:])


def relocated(section,sections,order):
    if len(order) > 128 or sorted(order) != list(range(len(order))):
        raise ValueError("expected at most 128 imports")
    if any(k[0] not in (1,2,3,4,5,6,7,10,11) for k,_ in sections):
        raise ValueError("unsupported section with potential function references")
    # No start, element, reference initializer or re-exported import.
    globals_ = section(6)
    for _ in range(unsigned(globals_)):
        if globals_.read(2) not in (b"\x7e\1",b"\x7f\1") or globals_.read(1) not in (b"A",b"B"):
            raise ValueError("unexpected global")
        skip_leb(globals_)
        if globals_.read(1) != b"\x0b":
            raise ValueError("unexpected initializer")
    if globals_.read():
        raise ValueError("trailing global data")
    exports = section(7)
    for _ in range(unsigned(exports)):
        vector(exports)
        kind = exports.read(1)
        if unsigned(exports) < len(order) and kind == b"\0":
            raise ValueError("re-exported import")
    if exports.read():
        raise ValueError("trailing export data")
    mapping = [order.index(i) for i in range(len(order))]
    return calls(section(10).read(),mapping)
