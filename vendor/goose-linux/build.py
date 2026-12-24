#!/usr/bin/env python3
"""Build a trusted Goose entry point as direct Wasm, then a static Linux ELF."""

import argparse
import hashlib
import importlib.util
import os
import platform
import subprocess
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
OUT = Path(os.getenv("BUILD_OUT", ROOT / "build")).resolve()
OPT = os.getenv("GOOSE_OPT", "-O2")
GOOSE = "goose-to-wasm-v2026.6-24-linux-x64"
REV = "7534163eca7fd430839d454747167433d67bfd8e"
ARCHIVES = [
    (f"https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-24/{GOOSE}.tar.gz",
     "f7b77b426273f05e1e5e1770f23d1cf6910ba47cdbbda015a4072328cbe762d3"),
    ("https://github.com/mewhhaha/wtime/releases/download/v0.18.33/"
     "wtime-aot-v0.18.33-x86_64-unknown-linux-gnu.tar.gz",
     "a1194c9dabdc6e6791ea20f54467d4c675a36ef5c734d099c8179a72f1e492fa"),
    (f"https://codeload.github.com/mewhhaha/wtime/tar.gz/{REV}",
     "90c2921261af8be8ec74d87ee25b85ab9f018ba9a5283286855c65f05538fb9b"),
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


def install_runner_bindings(wtime_root):
    """Extend a disposable, verified wtime source tree before building its linker."""
    aot = wtime_root / "src/aot"
    backend = aot / "x64_process.goose"
    text = backend.read_text()
    for marker, addition in [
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
        x64_add_ri(a,true,RAX,968);
        host_return(a,0,true);
    }
    else if name == "gl_slot" {
        x64_mov_rm(a,true,RAX,R15,SAVED_CTX);
        x64_add_ri(a,true,RAX,1016);
        host_return(a,0,true);
    }"""),
    ]:
        if text.count(marker) != 1:
            raise SystemExit("unexpected private x64 process ABI")
        text = text.replace(marker, marker + addition)
    child = "    support_leave(a);"
    if text.count(child) != 1:
        raise SystemExit("unexpected private call frame")
    text = text.replace(child, child + """
    if name == "thread_spawn" && a.gl_restart >= 0 {
        let parent = x64_new_label(a);
        x64_test_rr(a,true,RAX,RAX);
        x64_jcc(a,CC_NE,parent);
        x64_mov_rr(a,true,RSP,R15);
        x64_mov_mi32(a,true,R15,1016,0);
        x64_jmp(a,a.gl_restart);
        x64_bind(a,parent);
    }""")
    # The process ABI carries values in 64-bit stack slots. Permit float
    # bits only for the two exact FMA aliases. Keep all other checks.
    for old, new in [
        ("let slices = argc - ty.len1;", "let fused = gl_fma_binding(m,imp).len != 0;\n    let slices = argc - ty.len1;"),
        ("if k != wtype::ValKind.I64 && (i < slices", "if !fused && k != wtype::ValKind.I64 && (i < slices"),
        ("if k != wtype::ValKind.I32 && k != wtype::ValKind.I64 { x64_jmp(a, fail);",
         "if !fused && k != wtype::ValKind.I32 && k != wtype::ValKind.I64 { x64_jmp(a, fail);"),
        ("    support_enter(a, init);",
         "    if slices == 0 { gl_fast_call(a, name, fail); }\n    support_enter(a, init);"),
    ]:
        if text.count(old) != 1:
            raise SystemExit("unexpected x64 process call ABI")
        text = text.replace(old, new)
    vreg = (aot / "x64_vreg.goose").read_text()
    has_vreg_v18_21 = "fn vs_ldisp(" in vreg
    fast_x64 = (ROOT / "support/fast_x64.goose").read_text()
    if not has_vreg_v18_21:
        fast_x64 = fast_x64[:fast_x64.index("fn gl_vreg_fma(")]
    backend.write_text(text + (ROOT / "support/fma_x64.goose").read_text()
                       + (ROOT / "support/affinity.goose").read_text()
                       + (ROOT / "support/scheduler_x64.goose").read_text()
                       + fast_x64)
    # The pinned x64 launcher's context is 1024 bytes. Reserve 968..999 for
    # workers (keeping 952 free for HTTPS vDSO, 960 for wtime FAST_DISP_SLOT,
    # 1000 for HTTPS file_equal), 1008 for CPUID flags, and 1016 for private
    # mapping metadata (active cache at reg+8..31). Assert the layout on each build.
    # Also verify that wtime's conditional MEM0_LEN_SLOT=968 (used only when
    # free_r13_r14 is enabled) cannot activate on support-enabled or memory64 modules.
    host = (aot / "x64_host.goose").read_text()
    tables = (aot / "x64_tables.goose").read_text()
    asm_src = (aot / "x64_asm.goose").read_text()
    cg_src = (aot / "x64_codegen.goose").read_text()
    if "OWNER_CONTROL: i32 = 944;" not in host \
        or ("FAST_DISP_SLOT" in tables and "FAST_DISP_SLOT: i32 = 960;" not in tables) \
        or any(f"= {s};" in host or f"= {s};" in tables for s in ("952", "968", "976", "984", "992", "1000", "1008", "1016")):
        raise SystemExit("unexpected private context layout")
    if "HW_CAPS_SLOT" in asm_src and "HW_CAPS_SLOT: i32 = 48;" not in asm_src:
        raise SystemExit("unexpected HW_CAPS_SLOT layout")
    if "MEM0_LEN_SLOT" in asm_src:
        if "MEM0_LEN_SLOT: i32 = 968;" not in asm_src or "a.free_r13_r14 =" not in cg_src:
            raise SystemExit("unexpected MEM0_LEN_SLOT layout")
        free_stmt = cg_src.split("a.free_r13_r14 =", 1)[1].split(";", 1)[0]
        nosup_ok = "!needs_sup" in free_stmt
        if not nosup_ok and "can_free_r14_nosup" in free_stmt and "let can_free_r14_nosup =" in cg_src:
            nosup_stmt = cg_src.split("let can_free_r14_nosup =", 1)[1].split(";", 1)[0]
            nosup_ok = "!needs_sup" in nosup_stmt
        if not nosup_ok or "wtype::IndexType.I32" not in free_stmt:
            raise SystemExit("unexpected free_r13_r14 eligibility for MEM0_LEN_SLOT=968")
    # Match the same signature at admission, support selection and binding.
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
            ('if process && (process_import(name) ||',
             'if process && (name == "gl_expire" || name == "gl_pin_cpu" || name == "gl_fma64" || name == "gl_fma32" || name == "gl_spawn" || name == "gl_wait" || name == "gl_qput" || name == "gl_qget" || name == "gl_qpoll" || name == "gl_qlimit" || process_import(name) ||'),
            ('process_primitive(a, wdec::mod_slice(lib, imp.name_span),',
             'if wdec::mod_slice(lib, imp.name_span) == "gl_packet" { gl_packet_call(a,m,functions,code.failure); continue; }\n            process_primitive(a, wdec::mod_slice(lib, imp.name_span),'),
            ('let command = if thread >= 0', """x64_mov_mi32(a,true,R15,968,0);
    x64_mov_mi32(a,true,R15,976,0);
    if a.gl_restart >= 0 { x64_bind(a,a.gl_restart); }
    let command = if thread >= 0"""),
            ('if command >= 0 { x64_ret(a); x64_bind(a,command); }',
             'if command >= 0 { x64_ret(a); x64_bind(a,command); }\n    gl_dispatch(a,m,func_lbls,trap_lbl,exit_lbl);'),
            ('x64_add_ri(a, true, R14, 1024);      // globals at R14',
             'x64_add_ri(a, true, R14, 1024);      // globals at R14\n    x64_mov_mi32(a,true,R15,1016,0);\n    gl_probe_fma(a);'),
            ('&& mod_name == "env" && process_import(name) { return true; }',
             '&& ((mod_name == "env" && process_import(name)) || gl_binding(m, imp).len != 0) { return true; }'),
            ('if wdec::mod_slice(m, imp.module_span) == "env" && process_import(wdec::mod_slice(m, imp.name_span)) {',
             'if (wdec::mod_slice(m, imp.module_span) == "env" && process_import(wdec::mod_slice(m, imp.name_span))) || gl_binding(m, imp).len != 0 {'),
            ('if wdec::mod_slice(m, imp.module_span) != "env" || wdec::mod_slice(m, imp.name_span) != name { continue; }',
             'if gl_binding(m, imp) != name && (name == "gl_expire" || name == "gl_pin_cpu" || name == "gl_fma64" || name == "gl_fma32" || wdec::mod_slice(m, imp.module_span) != "env" || wdec::mod_slice(m, imp.name_span) != name) { continue; }'),
    ]
    cg_text = (aot / "x64_codegen.goose").read_text()
    if "if a.implicit_guards || a.implicit_guards64 { x64_install_guard_sigsegv(a, trap_lbl, guard_window); }" in cg_text:
        cg_edits.append(
            ('if a.implicit_guards || a.implicit_guards64 { x64_install_guard_sigsegv(a, trap_lbl, guard_window); }',
             'if a.implicit_guards || a.implicit_guards64 {\n        let skip_sig = x64_new_label(a);\n        x64_mov_rm(a,true,RAX,R15,976);\n        x64_test_rr(a,true,RAX,RAX);\n        x64_jcc(a,CC_NE,skip_sig);\n        x64_install_guard_sigsegv(a, trap_lbl, guard_window);\n        x64_bind(a,skip_sig);\n    }'),
        )
    elif "implicit_guards" in cg_text:
        cg_edits.append(
            ('if a.implicit_guards { x64_install_guard_sigsegv(a, trap_lbl); }',
             'if a.implicit_guards {\n        let skip_sig = x64_new_label(a);\n        x64_mov_rm(a,true,RAX,R15,976);\n        x64_test_rr(a,true,RAX,RAX);\n        x64_jcc(a,CC_NE,skip_sig);\n        x64_install_guard_sigsegv(a, trap_lbl);\n        x64_bind(a,skip_sig);\n    }'),
        )
    file_edits = {
        "standalone_imports.goose": [
            ('if group == "env" && process_import(name) {',
             'if (group == "env" && process_import(name)) || gl_binding(m, imp).len != 0 {'),
        ],
        "x64_asm.goose": [
            ('platform_call: i64 = -1,', 'platform_call: i64 = -1, gl_restart: i64 = -1, gl_fma64_idx: i64 = -1, gl_fma32_idx: i64 = -1, gl_shared_idx: i64 = -1, gl_socket_idx: i64 = -1, gl_rcopy_lbl: i64 = -1, gl_rcopy_emitted: bool = false, gl_sload_slow_lbl: i64 = -1, gl_sstore_slow_lbl: i64 = -1, gl_shared_slow_emitted: bool = false, gl_fma64_slow_lbl: i64 = -1, gl_fma32_slow_lbl: i64 = -1,'),
        ],
        "x64_codegen.goose": cg_edits,
    }
    if has_vreg_v18_21:
        file_edits["x64_vreg.goose"] = [
            ('    let cs = cold_stubs;',
             '    let gl_ok, gl_next = gl_vreg_step(a, vs, m, ip, ins_end, offsets, func_lbls);\n    if gl_ok { return true, gl_next; }\n    let cs = cold_stubs;'),
        ]
        par_path = aot / "x64_parallel.goose"
        if par_path.exists() and "let ed_mod = wdec::decode_module_opt(raw, feats, lims, m, true);" in par_path.read_text():
            file_edits["x64_parallel.goose"] = [
                ("let ed_mod = wdec::decode_module_opt(raw, feats, lims, m, true);",
                 "let ed_mod = wdec::decode_module_opt(raw, feats, lims, m, false);"),
            ]
    for file, edits in file_edits.items():
        path = aot / file
        source = path.read_text()
        for marker, replacement in edits:
            if source.count(marker) != 1:
                raise SystemExit(f"unexpected x64 import resolver in {file}")
            source = source.replace(marker, replacement)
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
        pages = "8388608" if native_runner else "1048576" if large_host else "65536"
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
