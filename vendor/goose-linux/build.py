#!/usr/bin/env python3
"""Build a trusted Goose entry point as direct Wasm, then a static Linux ELF."""

import argparse
import hashlib
import importlib.util
import os
import platform
import re
import subprocess
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
OUT = Path(os.getenv("BUILD_OUT", ROOT / "build")).resolve()
OPT = os.getenv("GOOSE_OPT", "-O2")
GOOSE = "goose-to-wasm-v2026.6-40-linux-x64"
REV = "571fafc56d1f989544cdb5d97ee055a5479cf814"
ARCHIVES = [
    (f"https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-40/{GOOSE}.tar.gz",
     "a403f6e2a02e4fdeb5cc3b96187b6ff8bf26b0457ecd24e3dfb529a75a01b5d0"),
    ("https://github.com/mewhhaha/wtime/releases/download/v0.18.64/"
     "wtime-aot-v0.18.64-x86_64-unknown-linux-gnu.tar.gz",
     "f6e4558d54bc3c5685dcefefd57b246b3f464a2d158b866e3129b80c4e23aa08"),
    (f"https://codeload.github.com/mewhhaha/wtime/tar.gz/{REV}",
     "d87efc77b2ff2f59f2899738f4dac3c0e3376e8eaa939a8afd339c08d6d02adc"),
]


def unpack(stage):
    # Cache only the archives. Check each one again before running any code.
    for url, sha in ARCHIVES:
        path = OUT / (sha + ".tar.gz")
        if not path.exists():
            temp = stage / "download"
            subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", temp, url], check=True)
            if hashlib.sha256(temp.read_bytes()).hexdigest() != sha:
                raise SystemExit(f"SHA256 mismatch for {url}")
            temp.replace(path)
        if hashlib.sha256(path.read_bytes()).hexdigest() != sha:
            raise SystemExit(f"Corrupt archive. Remove {path} and retry.")
        with tarfile.open(path) as archive:
            members = archive.getmembers()
            if REV in url:
                members = [m for m in members if m.name.startswith(
                    (f"wtime-{REV}/src/", f"wtime-{REV}/scripts/"))]
            archive.extractall(stage, members=members, filter="data")


# The runner is also vendored as build.py + support/. Keep the legacy
# adapter here so that no new imports are needed by those consumers.
CONTEXT_PINS = {
    "687cd332047bcd3d7ae39fbf139927fd82901d8d042c3f52465434fe09412bc4": "c118bd54",
    "2a4ef79ee26c5a71ffa27cb00d72f7c3cd306a5c4d8956434ed63e43d28d3065": "b7bbde58",
    # wtime #133 and the subsequent wt_lanes_renew change (#135).
    "a5d26189cabd4aa47f1b9df34eaaa66f1f99931e452e14992d2d3feae98b5625": "layout-v1",
    "1504acb9c53b804a5bec06d5fa18b5547010a09dbf39c41b0317a7f7ce039681": "layout-v1",
    "039b7c84ced54a520ff62840114c6a32e947dfdffb8f20f71af9f7d15fc1a5b4": "layout-v1",  # v0.18.61
    "9065ceab63e6eec8424972f6597d9b4c31aa179f6602e4068759acb78bc013ad": "layout-v1",  # v0.18.64
}
LAYOUT_SHAS = {
    "ab1c95fbf28a80f6bdf4894a58fec437ac223a223a055098f6cc0abf335a6017",
    "ce7cc2132d0cbb082679889efd51c972ddce40f8eca0f1e4a2bd45cc28abc9af",
}
# A single owner for each word, including padding. HTTPS shares the
# feature bitmask, extending bits 0..1 with 2..5 after gl_probe_fma.
PRIVATE_CONTEXT = (
    ("GL_STATE", 840, 8), ("GL_STARTUP_PTR", 848, 8),
    ("GL_WORKER_LEN", 856, 8), ("GL_WORKER_INDEX", 864, 8),
    ("GL_HTTPS_VDSO", 872, 8), ("GL_HTTPS_SCRATCH", 880, 8),
    ("GL_RESERVED", 888, 16),
    ("GL_FEATURES", 1008, 8), ("GL_REGISTRY", 1016, 8),
)
ENV_LIMIT = (840 - 392) // 8


def context_digest(aot):
    # Include new files and indirect/raw emitters. Changing the archive pin
    # alone must never silently bless new context users. Review before repinning.
    digest = hashlib.sha256()
    for path in sorted(aot.rglob("*.goose")):
        digest.update(path.relative_to(aot).as_posix().encode() + b"\0")
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def private_constants(fields):
    # The two pre-contract revisions have no allocator. Reserve every
    # non-extension byte conservatively, including FILE_BUFFER on both.
    first_private = 392 + ENV_LIMIT * 8
    free = set(range(first_private, 904)) | set(range(1008, 1024))
    claims = {}
    declarations = []
    for name, start, size in fields:
        if (not re.fullmatch("GL_[A-Z0-9_]+", name) or name in claims
                or type(start) is not int or type(size) is not int
                or size <= 0 or start < 0 or start + size > 1024
                or start % 8 or size % 8):
            raise SystemExit(f"invalid private context field {name}: {start}, {size}")
        claims[name] = (start, size)
        for byte in range(start, start + size):
            if byte not in free:
                raise SystemExit(f"private context overlap at byte {byte} for {name}")
            free.remove(byte)
        declarations.append(f"const {name}: i32 = {start};\n")
    if free:
        raise SystemExit(f"unclaimed private context byte {min(free)}")
    # scheduler.goose writes relative to gl_runtime(), not through the
    # emitter constants. Complete byte coverage alone permits a slot swap.
    workers = ("GL_STATE", "GL_STARTUP_PTR", "GL_WORKER_LEN", "GL_WORKER_INDEX")
    for index, name in enumerate(workers):
        if claims.get(name) != (first_private + index * 8, 8):
            raise SystemExit(f"unexpected gl_runtime offset or width for {name}")
    return "".join(declarations)


def check_context_uses(owner, source, *, legacy_https=False):
    """Private snippets use one simple instruction per line involving R15.
    Reject unknown forms instead of guessing at arithmetic or register aliases.
    This convention is for the small extension surface, not arbitrary wtime.
    """
    # Each entry specifies an allowed displacement and operand width in bytes.
    allowed = {
        "fast": {("GL_FEATURES", 4), ("GL_FEATURES", 8), ("GL_REGISTRY", 8)},
        "scheduler": {("GL_STATE", 8), ("GL_STARTUP_PTR", 8), ("GL_WORKER_LEN", 4),
                      ("GL_WORKER_LEN+4", 4), ("GL_WORKER_INDEX", 8)},
        "https": {("GL_HTTPS_VDSO", 8), ("GL_HTTPS_SCRATCH", 8),
                  ("GL_FEATURES", 8), ("GL_FEATURES", 4), ("DIR_COUNT", 8), ("DIR_FDS", 8)},
        "other": set(),
    }[owner]
    if owner == "https" and legacy_https:
        # Only the integration probe for older HTTPS snapshots uses literals.
        offsets = {name: str(start) for name, start, _ in PRIVATE_CONTEXT}
        allowed = {(offsets.get(name, name), width) for name, width in allowed}
    frame = {
        "x64_push(a,R15);", "x64_pop(a,R15);",
        "x64_mov_rm(a,true,R12,R15,SAVED_BASE);", "x64_mov_rm(a,true,R13,R15,SAVED_SIZE);",
        "x64_mov_rm(a,true,R14,R15,SAVED_GLOBALS);", "x64_mov_rm(a,true,R15,R15,SAVED_CTX);",
        "x64_mov_mr(a,true,R15,SAVED_SIZE,R13);", "x64_mov_rr(a,true,R14,R15);",
        "x64_mov_rr(a,true,R12,R15);",
    }
    for line_no, line in enumerate(source.splitlines(), 1):
        code = "".join(line.partition("//")[0].split())
        if "R15" not in code or (owner == "scheduler" and code in frame):
            continue
        op, _, args = code.partition("(")
        parts = args.removesuffix(");").split(",")
        if (code.endswith(");") and op in ("x64_mov_rm", "x64_mov_mr", "x64_mov_mi32")
                and len(parts) == 5 and parts[0] == "a" and parts[1] in ("true", "false")):
            base = 3 if op == "x64_mov_rm" else 2
            width = 8 if parts[1] == "true" else 4
            slot = parts[base + 1]
            if op != "x64_mov_rm" and (owner == "scheduler" or width != 8
                    or slot in ("DIR_COUNT", "DIR_FDS", "GL_REGISTRY")):
                raise SystemExit(f"unreviewed {owner} context access at line {line_no}: {line.strip()}")
            if (parts[base] == "R15" and code.count("R15") == 1
                    and (slot, width) in allowed):
                continue
        raise SystemExit(f"unreviewed {owner} context access at line {line_no}: {line.strip()}")


def check_inline_context(snippets):
    """Check the installer's own emitter changes, absent from the source pins."""
    allowed = {
        "x64_mov_rr(a,true,RSP,R15);",
        "x64_mov_mi32(a,true,R15,GL_REGISTRY,0);",
        "x64_mov_mi32(a,true,R15,GL_STATE,0);",
        "x64_mov_mi32(a,true,R15,GL_STARTUP_PTR,0);",
        "x64_mov_rm(a,true,RAX,R15,GL_STARTUP_PTR);",
    }
    # The two exported pointers use the support frame. Check each whole
    # sequence so an offset change through RAX cannot escape the R15 check.
    for snippet in snippets:
        lines = ["".join(line.partition("//")[0].split()) for line in snippet.splitlines()]
        for i, code in enumerate(lines):
            if "R15" not in code or code in allowed:
                continue
            if code == "x64_mov_rm(a,true,RAX,R15,SAVED_CTX);" and i:
                slot = {'elseifname=="gl_runtime"{': "GL_STATE",
                        'elseifname=="gl_slot"{': "GL_REGISTRY"}.get(lines[i-1])
                if slot and lines[i+1:i+3] == [f"x64_add_ri(a,true,RAX,{slot});",
                                              "host_return(a,0,true);"]:
                    continue
            raise SystemExit(f"unreviewed inline context access: {code}")


def reserve_context(aot):
    digest = context_digest(aot)
    profile = CONTEXT_PINS.get(digest)
    if not profile:
        raise SystemExit(f"unreviewed wtime context layout (src/aot digest {digest})")
    constants = private_constants(PRIVATE_CONTEXT)
    asm = (aot / "x64_asm.goose").read_text()
    host = (aot / "x64_host.goose").read_text()
    if profile == "layout-v1":
        script = aot.parents[1] / "scripts/x64_context.py"
        source = script.read_bytes()
        if hashlib.sha256(source).hexdigest() not in LAYOUT_SHAS:
            raise SystemExit("unreviewed wtime context generator")
        module = {"__name__": "wtime_context"}
        exec(compile(source, str(script), "exec"), module)
        module["check"](aot)
        render = module["render"]
        return asm.replace(render(), render(ENV_LIMIT, PRIVATE_CONTEXT)), host, "CTX_BYTES"
    grants = "    x64_cmp_ri(a, true, R10, 64);\n    x64_jcc(a, CC_AE, invalid);"
    if host.count(grants) != 1:
        raise SystemExit("unexpected private grant bound")
    host = host.replace(grants, grants.replace("R10, 64", f"R10, {ENV_LIMIT}"))
    return asm + "\n" + constants, host, "1024"


def install_runner_bindings(wtime_root):
    """Extend a disposable, verified wtime source tree before building its linker."""
    aot = wtime_root / "src/aot"
    backend = aot / "x64_process.goose"
    asm, host, prefix = reserve_context(aot)
    text = backend.read_text()
    process_edits = [
        ('name == "wt_ctl" ||', ' name == "gl_ignore_pipe" || name == "gl_adopt" || name == "gl_supply" || name == "gl_abandoned" || name == "gl_receive" || name == "gl_reap_adopted" || name == "gl_sndbuf" || name == "gl_ofd" || name == "gl_shared" || name == "gl_region_copy" || name == "gl_wal_checksum" || name == "gl_memeq" ||'),
        ('else if name == "sys_fcntl" { process_syscall(a, 72, 3, 0); }',
         '\n    else if name == "sys_ofd_fcntl" { process_syscall(a, 72, 3, 4); }'),
        ('else if name == "sys_fstat" { process_syscall(a, 5, 2, 2); }',
         """
    else if name == "gl_frame_address" {
        x64_mov_rm(a,true,RAX,RSP,8);
        x64_add_rr(a,true,RAX,R12);
        host_return(a,1,true);
    }
    else if name == "sys_gl_sendmsg" { process_syscall(a,46,3,2); }
    else if name == "sys_gl_recvmsg" { process_syscall(a,47,3,2); }
    else if name == "sys_gl_pin" { process_syscall(a, 203, 3, 4); }
    else if name == "sys_gl_map" { process_syscall(a, 9, 6, 0); }
    else if name == "gl_runtime" {
        x64_mov_rm(a,true,RAX,R15,SAVED_CTX);
        x64_add_ri(a,true,RAX,GL_STATE);
        host_return(a,0,true);
    }
    else if name == "gl_slot" {
        x64_mov_rm(a,true,RAX,R15,SAVED_CTX);
        x64_add_ri(a,true,RAX,GL_REGISTRY);
        host_return(a,0,true);
    }"""),
    ]
    for marker, addition in process_edits:
        if text.count(marker) != 1:
            raise SystemExit("unexpected private x64 process ABI")
        text = text.replace(marker, marker + addition)
    # integration/native_build.py also uses this with an old wtime revision,
    # which has no --host modules.
    hosted = "fn host_enter(" in text
    child = "    if host { host_leave(a); } else { support_leave(a); }" if hosted else "    support_leave(a);"
    if text.count(child) != 1:
        raise SystemExit("unexpected private call frame")
    restart = """
    if name == "thread_spawn" && a.gl_restart >= 0 {
        let parent = x64_new_label(a);
        x64_test_rr(a,true,RAX,RAX);
        x64_jcc(a,CC_NE,parent);
        x64_mov_rr(a,true,RSP,R15);
        x64_mov_mi32(a,true,R15,GL_REGISTRY,0);
        x64_jmp(a,a.gl_restart);
        x64_bind(a,parent);
    }"""
    text = text.replace(child, child + restart)
    enter = "    if host { host_enter(a); } else { support_enter(a, init); }" if hosted else "    support_enter(a, init);"
    if "fn host_enter(a: X64Asm&, guest_free_r13:" in text:
        enter = enter.replace("host_enter(a)", "host_enter(a, guest_free_r13)")
    # The process ABI carries values in 64-bit stack slots. Permit float
    # bits only for the two exact FMA aliases. Keep all other checks.
    call_edits = [
        ("let slices = argc - ty.len1;", "let fused = gl_fma_binding(m,imp).len != 0;\n    let slices = argc - ty.len1;"),
        ("if k != wtype::ValKind.I64 && (i < slices", "if !fused && k != wtype::ValKind.I64 && (i < slices"),
        ("if k != wtype::ValKind.I32 && k != wtype::ValKind.I64 { x64_jmp(a, fail);",
         "if !fused && k != wtype::ValKind.I32 && k != wtype::ValKind.I64 { x64_jmp(a, fail);"),
        (enter, f"    if {'!host && ' if hosted else ''}slices == 0 {{ gl_fast_call(a, name, fail); }}\n" + enter),
    ]
    for old, new in call_edits:
        if text.count(old) != 1:
            raise SystemExit("unexpected x64 process call ABI")
        text = text.replace(old, new)
    vreg = "fn vs_ldisp(" in (aot / "x64_vreg.goose").read_text()
    fast_x64 = (ROOT / "support/fast_x64.goose").read_text()
    if not vreg:
        fast_x64 = fast_x64[:fast_x64.index("fn gl_vreg_fma(")]
    other = ((ROOT / "support/fma_x64.goose").read_text()
             + (ROOT / "support/affinity.goose").read_text())
    scheduler = (ROOT / "support/scheduler_x64.goose").read_text()
    check_context_uses("other", other)
    check_context_uses("scheduler", scheduler)
    check_context_uses("fast", fast_x64)
    cg_src = (aot / "x64_codegen.goose").read_text()
    # The bindings need R13 (memory length) and R14 (globals). wtime may only
    # give these registers to locals in modules without a support library.
    nosup = cg_src.partition("let can_free_r14_nosup =")[2].partition(";")[0]
    if "a.free_r13_r14 =" in cg_src and (
            "!needs_sup" not in nosup or cg_src.count("= !x64_optimize && can_free_r14_nosup &&") != 2):
        raise SystemExit("unexpected use of R13 or R14 for locals")
    # Since v0.18.61 R13 is also free in modules with a support library when
    # --unsafe-no-memory-checks is set. The bindings still check against it.
    free_r13 = "    a.free_r13 = !a.free_r13_r14 && x64_trusted_memory &&"
    process_test = "(host && host_import(name)) || (!host && process_import(name))" if hosted else "process_import(name)"
    known = "(process_import(name) || host_import(name))" if hosted else "process_import(name)"
    group = 'group == "env" && !hosted && process_import(name)' if hosted else 'group == "env" && process_import(name)'
    # Match the same signature at admission, support selection and binding.
    globals_init = f"x64_add_ri(a, true, R14, {prefix});      // globals at R14"
    cg_edits = [
            ('let entry_lbl = x64_new_label(a);', """let entry_lbl = x64_new_label(a);
    if !cdylib {
        var gl_fn_idx: i64 = 0;
        for imp in m.imports {
            if imp.kind == wdec::ImportKindTag.Func || imp.kind == wdec::ImportKindTag.ExactFunc {
                let gl_b = gl_binding(m,imp);
                if gl_b == "gl_spawn" && a.gl_restart < 0 { a.gl_restart = x64_new_label(a); }
                else if gl_b == "gl_fma64" { a.gl_fma64_idx = gl_fn_idx; if a.gl_fma64_slow_lbl < 0 { a.gl_fma64_slow_lbl = x64_new_label(a); } }
                else if gl_b == "gl_fma32" { a.gl_fma32_idx = gl_fn_idx; if a.gl_fma32_slow_lbl < 0 { a.gl_fma32_slow_lbl = x64_new_label(a); } }
                else if wdec::mod_slice(m, imp.module_span) == "env" && wdec::mod_slice(m, imp.name_span) == "gl_shared" && gl_signature(m, imp.type_idx, "wwwww", "w") { a.gl_shared_idx = gl_fn_idx; if a.gl_sload_slow_lbl < 0 { a.gl_sload_slow_lbl = x64_new_label(a); a.gl_sstore_slow_lbl = x64_new_label(a); } }
                else if wdec::mod_slice(m, imp.module_span) == "env" && wdec::mod_slice(m, imp.name_span) == "wt_socket" && gl_signature(m, imp.type_idx, "wwwww", "w") { a.gl_socket_idx = gl_fn_idx; }
                else if wdec::mod_slice(m, imp.module_span) == "env" && wdec::mod_slice(m, imp.name_span) == "gl_region_copy" && gl_signature(m, imp.type_idx, "wwwww", "w") && a.gl_rcopy_lbl < 0 { a.gl_rcopy_lbl = x64_new_label(a); }
                gl_fn_idx += 1;
            }
        }
    }"""),
            (f'if process && ({process_test} ||',
             'if process && (name == "gl_expire" || name == "gl_pin_cpu" || name == "gl_fma64" || name == "gl_fma32" || name == "gl_spawn" || name == "gl_wait" || name == "gl_qput" || name == "gl_qget" || name == "gl_qpoll" || name == "gl_qlimit" || ' + f'{process_test} ||'),
            ('process_primitive(a, wdec::mod_slice(lib, imp.name_span),',
             'if wdec::mod_slice(lib, imp.name_span) == "gl_packet" { gl_packet_call(a,m,functions,code.failure); continue; }\n            process_primitive(a, wdec::mod_slice(lib, imp.name_span),'),
            ('let command = if thread >= 0', """x64_mov_mi32(a,true,R15,GL_STATE,0);
    x64_mov_mi32(a,true,R15,GL_STARTUP_PTR,0);
    if a.gl_restart >= 0 { x64_bind(a,a.gl_restart); }
    let command = if thread >= 0"""),
            ('if command >= 0 { x64_ret(a); x64_bind(a,command); }',
             'if command >= 0 { x64_ret(a); x64_bind(a,command); }\n    gl_dispatch(a,m,func_lbls,trap_lbl,exit_lbl);'),
            (globals_init, globals_init + '\n    x64_mov_mi32(a,true,R15,GL_REGISTRY,0);\n    gl_probe_fma(a);'),
            (f'&& mod_name == "env" && {known} {{ return true; }}',
             f'&& ((mod_name == "env" && {known}) || gl_binding(m, imp).len != 0) {{ return true; }}'),
            ('if wdec::mod_slice(m, imp.module_span) == "env" && process_import(wdec::mod_slice(m, imp.name_span)) {',
             'if (wdec::mod_slice(m, imp.module_span) == "env" && process_import(wdec::mod_slice(m, imp.name_span))) || gl_binding(m, imp).len != 0 {'),
            ('if wdec::mod_slice(m, imp.module_span) != "env" || wdec::mod_slice(m, imp.name_span) != name { continue; }',
             'if gl_binding(m, imp) != name && (name == "gl_expire" || name == "gl_pin_cpu" || name == "gl_fma64" || name == "gl_fma32" || wdec::mod_slice(m, imp.module_span) != "env" || wdec::mod_slice(m, imp.name_span) != name) { continue; }'),
    ]
    if "a.free_r13 =" in cg_src:
        cg_edits.append((free_r13, free_r13.replace("= ", "= !needs_sup && ")))
    if "implicit_guards" in cg_src:
        cg_edits.append((
            'if a.implicit_guards || a.implicit_guards64 { x64_install_guard_sigsegv(a, trap_lbl, fault_window); }',
             """if a.implicit_guards || a.implicit_guards64 {
        let skip_sig = x64_new_label(a);
        x64_mov_rm(a,true,RAX,R15,GL_STARTUP_PTR);
        x64_test_rr(a,true,RAX,RAX);
        x64_jcc(a,CC_NE,skip_sig);
        x64_install_guard_sigsegv(a, trap_lbl, fault_window);
        x64_bind(a,skip_sig);
    }"""))
    file_edits = {
        "standalone_imports.goose": [
            (f'if {group} {{', f'if ({group}) || gl_binding(m, imp).len != 0 {{'),
        ],
        "x64_asm.goose": [
            ('platform_call: i64 = -1,', 'platform_call: i64 = -1, gl_restart: i64 = -1, gl_fma64_idx: i64 = -1, gl_fma32_idx: i64 = -1, gl_shared_idx: i64 = -1, gl_socket_idx: i64 = -1, gl_rcopy_lbl: i64 = -1, gl_rcopy_emitted: bool = false, gl_sload_slow_lbl: i64 = -1, gl_sstore_slow_lbl: i64 = -1, gl_shared_slow_emitted: bool = false, gl_fma64_slow_lbl: i64 = -1, gl_fma32_slow_lbl: i64 = -1,'),
        ],
        "x64_codegen.goose": cg_edits,
    }
    if vreg:
        file_edits["x64_vreg.goose"] = [
            ("    // Early-exit global-zero identity or void guard call",
             """    let gl_ok, gl_next = gl_vreg_step(a, vs, m, ip, ins_end, offsets, ctx.func_lbls);
    if gl_ok { return true, gl_next; }
    // Early-exit global-zero identity or void guard call"""),
        ]
        # wtime's SSA generator compiles functions with loops, and knows none
        # of the inline host calls above. Leave it the functions without any.
        cg_edits.append((
            "        if program && !x64_optimize { ssa_leave_cold(m, leave); }",
            """        if program && !x64_optimize { ssa_leave_cold(m, leave); }
        for bi in m.bodies.len { if gl_calls_host(m, bi) { leave[bi] = true; } }"""))
        file_edits["x64_parallel.goose"] = [
            # The bindings look at import names, which are in the module's bytes.
            ("    let ed = wdec::decode_module_opt(raw, feats, lims, m, true);",
             "    let ed = wdec::decode_module_opt(raw, feats, lims, m, true);\n    m.bytes.append(raw);"),
            ("use_ssa && (if deep", "use_ssa && !gl_calls_host(m, bi) && (if deep"),
            # Threads don't see the labels of the shared slow paths, so they
            # leave out some inline host calls. Compile small programs, where
            # threads save a few ms, on one.
            ("return if x64 && !options.baseline && !options.small { 8192 } else { 16384 };", "return 65536;"),
        ]
    check_inline_context([restart, *(new for _, new in process_edits + call_edits),
                          *(new for edits in file_edits.values() for _, new in edits)])
    # Resolve all markers before the first write, including the generated asm.
    pending = {backend: text + other + scheduler + fast_x64,
               aot / "x64_host.goose": host, aot / "x64_asm.goose": asm}
    for file, edits in file_edits.items():
        path = aot / file
        source = pending[path] if path in pending else path.read_text()
        for marker, replacement in edits:
            if source.count(marker) != 1:
                raise SystemExit(f"unexpected x64 import resolver in {file}")
            source = source.replace(marker, replacement)
        pending[path] = source
    for path, source in pending.items():
        path.write_text(source)
    with (aot / "support/runner.goose").open("ab") as runner:
        runner.write((ROOT / "support/fma.goose").read_bytes())
        runner.write((ROOT / "support/ofd.goose").read_bytes())
        runner.write((ROOT / "support/socket.goose").read_bytes())
        runner.write((ROOT / "support/reserve.goose").read_bytes())
        runner.write((ROOT / "support/shared.goose").read_bytes())
        runner.write((ROOT / "support/scheduler.goose").read_bytes())
        runner.write((ROOT / "support/executor.goose").read_bytes())


def build(stage, sources, native_runner=False, large_host=False, *, lower=None):
    install_runner_bindings(stage / f"wtime-{REV}")
    goosew = str(stage / GOOSE / "bin/goosew")
    bootstrap = str(stage / "wtime-aot")
    script = stage / f"wtime-{REV}/scripts/build.py"
    spec = importlib.util.spec_from_file_location("wtime_build", script)
    wtime = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(wtime)
    # Large compiler hosts include DD's bundled Scriptw compiler. goosew
    # partitions memory64 virtual space into fixed allocation regions.
    if large_host:
        wtime.AOT_PAGES = "4194304"
        # Only the private build-time linker decodes the trusted DD host.
        # DD's own config_untrusted_worker and runtime limits stay intact.
        limits = stage / f"wtime-{REV}/src/types/features.goose"
        original = limits.read_text()
        field = "max_instructions: i64 = 10000000,"
        if original.count(field) != 1:
            raise SystemExit("unexpected private decoder configuration")
        limits.write_text(original.replace(field, "max_instructions: i64 = 16000000,"))

    cache = OUT / "cache"
    cache.mkdir(exist_ok=True)
    if native_runner:
        sources = [Path("store_runner.goose")]
    for source in sources:
        wasm = OUT / (source.stem + ".wasm")
        elf = OUT / (source.stem + ".elf")
        pages = "8388608" if native_runner else "1048576" if large_host else "262144"
        # Host code passes raw memory 0 addresses, also of stack data. Since
        # v2026.6-16 goosew can otherwise put data stacks in other memories.
        flags = ["--target", "wasm-direct", "--wasm-memory64", "--wasm-fixed-regions", "--wasm-max-pages",
                 pages, "--cache-dir", str(cache), OPT, "-o", str(wasm)]
        if native_runner:
            wtime.build_linux_host(goosew, ["--reachable-program", *flags], memory_views=True)
        else:
            subprocess.run([goosew, source.resolve(), *flags], check=True)
        if lower is not None:
            raw = wasm.with_suffix(".raw.wasm")
            wasm.rename(raw)
            lower(raw, wasm)
        # This upstream helper creates a temporary linker with runner.goose
        # embedded. The release compiler alone cannot resolve wt_socket etc.
        wtime.link_linux_host(goosew, bootstrap, wtime.tool_digest(bootstrap),
                              cache, OPT, wasm, elf, "x64")
        print(elf)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--large-host", action="store_true",
                        help="use larger sparse regions for the trusted host and its build-time linker")
    parser.add_argument("--native-runner", action="store_true",
                        help="build the pinned Linux x64 wtime Store runner for trusted image tests")
    parser.add_argument("sources", nargs="*", type=Path)
    args = parser.parse_args()
    if args.native_runner and args.sources:
        parser.error("choose either a Store runner or application sources")
    if not args.sources and not args.native_runner:
        args.sources = [ROOT / "src/loopback.goose"]
    if OPT not in ("-O0", "-O2"):
        parser.error("GOOSE_OPT must be -O0 or -O2")
    if (platform.system(), platform.machine()) != ("Linux", "x86_64"):
        parser.error("this build requires Linux x86-64")
    if len({s.stem for s in args.sources}) != len(args.sources):
        parser.error("source basenames must be unique")
    OUT.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT) as directory:
        stage = Path(directory)
        unpack(stage)
        build(stage, args.sources, args.native_runner, args.large_host)


if __name__ == "__main__":
    main()
