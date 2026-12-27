
// Admission and dispatch share the exact memory64 signatures. Each w denotes
// an i64, each i an i32. The trusted runner itself takes widened arguments.
fn gl_signature(m: const wdec::Module&, idx: u32, args: const u8[:], result: const u8[:]) -> bool {
    let t = m.subtypes[idx];
    if t.len1 != args.len || t.len2 != result.len { return false; }
    for i in args.len {
        if m.val_types[t.start1+i].kind != (if args[i] == 119 { wtype::ValKind.I64 } else { wtype::ValKind.I32 }) { return false; }
    }
    return result.len == 0 || m.val_types[t.start2].kind == (if result[0] == 119 { wtype::ValKind.I64 } else { wtype::ValKind.I32 });
}

fn gl_export(m: const wdec::Module&, name: const u8[:], args: const u8[:], result: const u8[:]) -> i64 {
    for ex in m.exports {
        if ex.kind != wtype::ExternalKind.Func || ex.index < m.imported_funcs || wdec::mod_slice(m,ex.name) != name { continue; }
        let idx,_ = wdec::mod_func_type_idx(m,ex.index);
        if gl_signature(m,idx,args,result) { return ex.index; }
    }
    return -1;
}

fn gl_binding(m: const wdec::Module&, imp: wdec::ImportRec) -> const u8[:] {
    if imp.kind != wdec::ImportKindTag.Func { return ""; }
    let group = wdec::mod_slice(m,imp.module_span);
    if group == "env" {
        let native = wdec::mod_slice(m,imp.name_span);
        if native == "dd_guest_interrupt" && gl_signature(m,imp.type_idx,"ww","") { return "gl_expire"; }
        if native == "posix_pin_cpu" && gl_signature(m,imp.type_idx,"w","w") { return "gl_pin_cpu"; }
        return gl_fma_binding(m,imp);
    }
    if group != "goose" { return ""; }
    if goose_cpu_count(m,imp) { return "wt_parallelism"; }
    let name = wdec::mod_slice(m,imp.name_span);
    let t = imp.type_idx;
    if name == "qput" && gl_signature(m,t,"iwi","i") { return "gl_qput"; }
    if name == "qlimit" && gl_signature(m,t,"iw","i") { return "gl_qlimit"; }
    if gl_export(m,"goose.packet_alloc","i","w") < 0 { return ""; }
    if name == "qget" && gl_signature(m,t,"iiww","i") { return "gl_qget"; }
    if name == "qpoll" && gl_signature(m,t,"iw","i") { return "gl_qpoll"; }
    if name == "thread_wait" && gl_signature(m,t,"wiw","i") { return "gl_wait"; }
    if name == "thread_spawn" && gl_signature(m,t,"iwii","w") &&
       gl_export(m,"goose.worker","iwi","") >= 0 { return "gl_spawn"; }
    return "";
}

// Like process_append, temporarily restore the application registers, then
// propagate memory growth back through the private saved register block.
fn gl_packet_call(a: X64Asm&, m: const wdec::Module&, functions: const i64[:], fail: i64) {
    let packet = gl_export(m,"goose.packet_alloc","i","w");
    if packet < 0 { x64_jmp(a,fail); return; }
    x64_mov_rm(a,false,RAX,RSP,8);
    x64_push(a,R15);
    x64_push(a,RAX);
    x64_mov_rm(a,true,R12,R15,SAVED_BASE);
    x64_mov_rm(a,true,R13,R15,SAVED_SIZE);
    x64_mov_rm(a,true,R14,R15,SAVED_GLOBALS);
    x64_mov_rm(a,true,R15,R15,SAVED_CTX);
    x64_call(a,functions[packet]);
    x64_pop(a,RAX);
    x64_pop(a,R15);
    x64_mov_mr(a,true,R15,SAVED_SIZE,R13);
    x64_mov_rr(a,true,R14,R15);
    x64_add_ri(a,true,R14,128);
    x64_mov_rr(a,true,R12,R15);
    x64_sub_ri(a,true,R12,65536);
    x64_mov_ri32(a,R13,65536);
    host_return(a,1,true);
}

// The child starts a new instance at the module's initializers. Its fork
// snapshot of the old linear memory is read only as the spawn packet source.
fn gl_dispatch(a: X64Asm&, m: const wdec::Module&, functions: const i64[:], fail: i64, done: i64) {
    if a.gl_restart < 0 { return; }
    let entry = gl_export(m,"goose.worker","iwi","");
    let packet = gl_export(m,"goose.packet_alloc","i","w");
    let parent = x64_new_label(a);
    let empty = x64_new_label(a);
    x64_mov_rm(a,true,RAX,R15,GL_STARTUP_PTR);
    x64_test_rr(a,true,RAX,RAX);
    x64_jcc(a,CC_E,parent);
    x64_mov_rm(a,false,RAX,R15,GL_WORKER_LEN);
    x64_push(a,RAX);
    x64_mov_rm(a,false,RAX,R15,GL_WORKER_LEN+4);
    x64_test_rr(a,true,RAX,RAX);
    x64_jcc(a,CC_E,empty);
    x64_push(a,RAX);
    x64_call(a,functions[packet]);
    x64_pop(a,RDI);
    x64_mov_rm(a,false,RCX,R15,GL_WORKER_LEN+4);
    host_range(a,RDI,RCX,fail);
    x64_mov_rr(a,true,RAX,RDI);
    x64_add_rr(a,true,RDI,R12);
    x64_mov_rm(a,true,RSI,R15,GL_STARTUP_PTR);
    a.code.append([0xf3,0xa4]);
    x64_bind(a,empty);
    x64_push(a,RAX);
    x64_mov_rm(a,false,RAX,R15,GL_WORKER_LEN+4);
    x64_push(a,RAX);
    x64_call(a,functions[entry]);
    // Mark worker slot+24 exiting and notify parent gl_wait via state+4080.
    let no_state = x64_new_label(a);
    x64_mov_rm(a,true,RDI,R15,GL_STATE);
    x64_test_rr(a,true,RDI,RDI);
    x64_jcc(a,CC_E,no_state);
    x64_mov_rm(a,true,RCX,R15,GL_WORKER_INDEX); // worker index (1..32) from ctx+24
    x64_sub_ri(a,true,RCX,1);
    x64_shift_imm(a,true,4,RCX,5);  // (index-1)*32
    x64_add_rr(a,true,RCX,RDI);
    x64_mov_mi32(a,true,RCX,24,1);  // slot+24 = 1 (exiting cleanly)
    x64_mov_rr(a,true,RCX,RDI);
    x64_add_ri(a,true,RDI,4080);
    // lock add dword [rdi], 1 -> f0 83 07 01 (also acts as full memory barrier before reading waiters)
    a.code.append([0xf0,0x83,0x07,0x01]);
    // Skip futex_wake syscall if no parent waiter is registered at base+4088.
    x64_mov_rm(a,true,RAX,RCX,4088);
    x64_test_rr(a,true,RAX,RAX);
    x64_jcc(a,CC_E,no_state);
    // futex(rdi, FUTEX_WAKE=1, INT32_MAX, 0, 0, 0)
    x64_mov_ri32(a,RSI,1);
    x64_mov_ri32(a,RDX,2147483647);
    x64_xor_rr(a,false,R10,R10);
    x64_xor_rr(a,false,R8,R8);
    x64_xor_rr(a,false,R9,R9);
    x64_mov_ri32(a,RAX,202);
    x64_syscall(a);
    x64_bind(a,no_state);
    x64_xor_rr(a,false,RDI,RDI);
    x64_jmp(a,done);
    x64_bind(a,parent);
}
