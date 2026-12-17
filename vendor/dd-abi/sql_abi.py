"""Check DD's SQL boundary on emitted memory64 Wasm before the full link."""
from io import BytesIO
from pathlib import Path
import re
import sys

CATALOG = Path(__file__).with_name("sql_abi.tsv")


def unsigned(stream):
    n = 0
    for shift in range(0, 35, 7):
        b = stream.read(1)
        if not b:
            break
        n |= (b[0] & 127) << shift
        if b[0] < 128 and n < 2**32:
            return n
    raise ValueError("invalid u32 LEB")


def vector(stream):
    size = unsigned(stream)
    value = stream.read(size)
    if len(value) != size:
        raise ValueError("short Wasm vector")
    return value


def imports(module):
    # This is a pin check, intentionally reject an unfamiliar module shape.
    if module.read(8) != b"\x00asm\x01\0\0\0":
        raise ValueError("missing direct Wasm")
    types = []
    while tag := module.read(1):
        body = BytesIO(vector(module))
        if tag == b"\0":
            continue
        if tag == b"\1" and not types:
            for _ in range(unsigned(body)):
                if body.read(1) != b"\x60":
                    raise ValueError("unexpected non-function type")
                types.append((vector(body), vector(body)))
            if body.read():
                raise ValueError("trailing type data")
        elif tag == b"\2" and types:
            out = {}
            for _ in range(unsigned(body)):
                namespace = vector(body).decode()
                name = vector(body).decode()
                if body.read(1) != b"\0":
                    raise ValueError("unexpected non-function import")
                signature = types[unsigned(body)]
                if name.startswith(("sql_", "dd_db_")):
                    if namespace != "env" or name in out:
                        raise ValueError((namespace, name))
                    out[name] = signature
            if body.read():
                raise ValueError("trailing imports")
            return out
        else:
            raise ValueError("expected direct type/import sections")
    raise ValueError("no import section")


def check(wasm, src):
    with wasm.open("rb") as f:
        actual = imports(f)
    declarations = (src / "sqlite/host.goose").read_text()
    declared = re.findall(r'^extern fn \w+\(.*?\).*? = "(.*?)";$', declarations, re.M)
    expected = {}
    for row in CATALOG.read_text().splitlines()[1:]:
        name, args, result, owner = row.split("\t")
        fields = args.split(",")
        if name in expected or not all(fields) or not owner or result not in {"i64", "void"}:
            raise ValueError(row)
        expected[name] = (b"\x7e"*len(fields), b"\x7e" if result == "i64" else b"")
    if not expected or sorted(declared) != sorted(expected) or actual != expected:
        raise ValueError(f"SQL ABI drift. declarations={declared} imports={actual} expected={expected}")
    print(f"DD SQL ABI: {len(actual)} exact env function imports. Runtime semantics untested here.")


if __name__ == "__main__":
    check(Path(sys.argv[1]), Path(sys.argv[2]))
