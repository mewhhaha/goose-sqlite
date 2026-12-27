
// Direct x86-64 fast paths for hot Linux host primitives.
// Every path preserves the exact argument checks, error codes, memory bounds,
// and portable fallback behavior without paying the 64 KiB support_enter frame.

// Probe CPUID for FMA3 (bit 0) and AVX2 (bit 1) with OSXSAVE + XGETBV(0)
// verifying OS XMM/YMM state (bits 1..2). Store feature bitmask at ctx[1008].
fn gl_probe_fma(a: X64Asm&) {
    let no_avx = x64_new_label(a);
    let no_avx2 = x64_new_label(a);
    let done = x64_new_label(a);
    x64_push(a, RBX);
    x64_push(a, R8);
    x64_push(a, R9);
    x64_push(a, R10);
    x64_mov_mi32(a, true, R15, GL_FEATURES, 0);
    x64_xor_rr(a, false, RAX, RAX);
    a.code.append([0x0f, 0xa2]); // cpuid leaf 0
    x64_mov_rr(a, false, R8, RAX); // max leaf
    x64_cmp_ri(a, false, R8, 1);
    x64_jcc(a, CC_B, done);
    x64_mov_ri32(a, RAX, 1);
    a.code.append([0x0f, 0xa2]); // cpuid leaf 1
    x64_mov_rr(a, false, R9, RCX); // save leaf 1 ECX
    // Require OSXSAVE (bit 27) + AVX (bit 28) = 0x18000000
    x64_mov_rr(a, false, RCX, R9);
    x64_alu_ri(a, false, 4, RCX, 0x18000000);
    x64_cmp_ri(a, false, RCX, 0x18000000);
    x64_jcc(a, CC_NE, done);
    x64_xor_rr(a, false, RCX, RCX);
    a.code.append([0x0f, 0x01, 0xd0]); // xgetbv(0)
    x64_alu_ri(a, false, 4, RAX, 6);
    x64_cmp_ri(a, false, RAX, 6);
    x64_jcc(a, CC_NE, done);
    x64_xor_rr(a, false, R10, R10); // mask
    x64_test_ri(a, false, R9, 0x1000); // FMA3 (bit 12)
    x64_jcc(a, CC_E, no_avx);
    x64_alu_ri(a, false, 1, R10, 1); // bit 0: FMA3
    x64_bind(a, no_avx);
    x64_cmp_ri(a, false, R8, 7);
    x64_jcc(a, CC_B, no_avx2);
    x64_mov_ri32(a, RAX, 7);
    x64_xor_rr(a, false, RCX, RCX);
    a.code.append([0x0f, 0xa2]); // cpuid leaf 7, subleaf 0
    x64_test_ri(a, false, RBX, 0x20); // AVX2 (bit 5)
    x64_jcc(a, CC_E, no_avx2);
    x64_alu_ri(a, false, 1, R10, 2); // bit 1: AVX2
    x64_bind(a, no_avx2);
    x64_mov_mr(a, true, R15, GL_FEATURES, R10);
    x64_bind(a, done);
    x64_pop(a, R10);
    x64_pop(a, R9);
    x64_pop(a, R8);
    x64_pop(a, RBX);
}

// Emit direct fast path before support_enter for memory64 calls (slices == 0).
// If a slow/rare operation is requested, execution falls through to support_enter.
fn gl_fast_call(a: X64Asm&, name: const u8[:], fail: i64) {
    if name == "gs_mul_add" || name == "gs_mul_addf" {
        let is_f64 = name == "gs_mul_add";
        let slow = x64_new_label(a);
        let nan_lbl = x64_new_label(a);
        let done = x64_new_label(a);
        x64_mov_rm(a, false, RAX, R15, GL_FEATURES);
        x64_test_ri(a, false, RAX, 1);
        x64_jcc(a, CC_E, slow);
        let pfx: u8 = if is_f64 { 0xf2 } else { 0xf3 };
        x64_sse_op_rm(a, pfx, 0x10, 0, RSP, 24); // x -> xmm0
        x64_sse_op_rm(a, pfx, 0x10, 1, RSP, 16); // y -> xmm1
        x64_sse_op_rm(a, pfx, 0x10, 2, RSP, 8);  // z -> xmm2
        x64_vex_rrr(a, 2, 1, is_f64, 0xa9, 0, 1, 2); // vfmadd213s[d|s] xmm0, xmm1, xmm2
        if is_f64 { x64_ucomisd(a, 0, 0); } else { x64_ucomiss(a, 0, 0); }
        x64_jcc(a, 0x0a, nan_lbl); // jp (NaN -> canonical positive quiet NaN)
        if is_f64 { x64_movq_gpr_xmm(a, RAX, 0); } else { x64_movd_gpr_xmm(a, RAX, 0); }
        x64_jmp(a, done);
        x64_bind(a, nan_lbl);
        if is_f64 { x64_mov_ri64(a, RAX, 0x7ff8000000000000); }
        else { x64_mov_ri32(a, RAX, 0x7fc00000); }
        x64_bind(a, done);
        host_return(a, 3, true);
        // Shared out-of-line slow fallback for gl_vreg_fma: inputs XMM0=x, XMM1=y, XMM2=z; output XMM0.
        // Preserves all volatile GPRs (except none — preserves all 10!) and XMM1..XMM15.
        let fma_slow_lbl = if is_f64 { a.gl_fma64_slow_lbl } else { a.gl_fma32_slow_lbl };
        if fma_slow_lbl >= 0 {
            x64_bind(a, fma_slow_lbl);
            let save_regs: u8[10] = [RAX, RBX, RCX, RDX, RDI, RSI, R8, R9, R10, R11];
            for r in save_regs { x64_push(a, r); }
            x64_sub_ri(a, true, RSP, 15 * 16);
            for xi in 1..16 {
                x64_movdqu_mr(a, RSP, ((xi - 1) * 16) as! i32, xi as! u8);
            }
            if is_f64 { x64_movq_gpr_xmm(a, RAX, 0); } else { x64_movd_gpr_xmm(a, RAX, 0); }
            x64_push(a, RAX);
            if is_f64 { x64_movq_gpr_xmm(a, RAX, 1); } else { x64_movd_gpr_xmm(a, RAX, 1); }
            x64_push(a, RAX);
            if is_f64 { x64_movq_gpr_xmm(a, RAX, 2); } else { x64_movd_gpr_xmm(a, RAX, 2); }
            x64_push(a, RAX);
            x64_call(a, slow);
            x64_pop(a, RAX);
            for xi in 1..16 {
                x64_movdqu_rm(a, xi as! u8, RSP, ((xi - 1) * 16) as! i32);
            }
            x64_add_ri(a, true, RSP, 15 * 16);
            if is_f64 { x64_movq_xmm_gpr(a, 0, RAX); } else { x64_movd_xmm_gpr(a, 0, RAX); }
            var ri: i64 = 9;
            while ri >= 0 {
                x64_pop(a, save_regs[ri]);
                ri -= 1;
            }
            x64_ret(a);
        }
        x64_bind(a, slow);
        return;
    }

    if name == "gl_shared" {
        // Args: [RSP+40]=op, [RSP+32]=id, [RSP+24]=offset, [RSP+16]=size, [RSP+8]=value
        let slow = x64_new_label(a);
        let not_barrier = x64_new_label(a);
        let do_store = x64_new_label(a);
        let ret_ebadf = x64_new_label(a);
        let ret_einval = x64_new_label(a);
        let ret_eacces = x64_new_label(a);
        let done = x64_new_label(a);
        x64_mov_rm(a, true, RAX, RSP, 40); // op
        x64_cmp_ri(a, true, RAX, 4);
        x64_jcc(a, CC_NE, not_barrier);
        a.code.append([0x0f, 0xae, 0xf0]); // mfence
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);
        x64_bind(a, not_barrier);
        // Handle op == 2 (load_acquire) and op == 3 (store_release) directly.
        x64_cmp_ri(a, true, RAX, 2);
        x64_jcc(a, CC_B, slow);
        x64_cmp_ri(a, true, RAX, 3);
        x64_jcc(a, CC_A, slow);
        // Lookup reg = [R15 + 1016]
        x64_mov_rm(a, true, RDI, R15, GL_REGISTRY);
        x64_test_rr(a, true, RDI, RDI);
        x64_jcc(a, CC_E, ret_ebadf);
        // Validate token > 0 and (token & 127) != 0
        x64_mov_rm(a, true, RCX, RSP, 32); // id (token)
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_LE, ret_ebadf);
        x64_mov_rr(a, true, RDX, RCX);
        x64_alu_ri(a, true, 4, RDX, 127); // idx = token & 127
        x64_test_rr(a, true, RDX, RDX);
        x64_jcc(a, CC_E, ret_ebadf);
        x64_shift_imm(a, true, 4, RDX, 5); // idx * 32
        x64_add_rr(a, true, RDI, RDX);     // p = reg + idx*32
        x64_mov_rm(a, true, R8, RDI, 8);   // base = [p+8]
        x64_test_rr(a, true, R8, R8);
        x64_jcc(a, CC_E, ret_ebadf);
        x64_mov_rm(a, true, R9, RDI, 0);
        x64_cmp_rr(a, true, R9, RCX);
        x64_jcc(a, CC_NE, ret_ebadf);
        // Refill 1-slot active-region cache at [reg+8..31] so parallel-compiled
        // callers hitting gl_shared on a second mapping warm the inline fast path.
        let fs_cache_done = x64_new_label(a);
        x64_mov_rm(a, true, R10, R15, GL_REGISTRY);
        x64_mov_mi32(a, true, R10, 24, 0);
        x64_mov_mr(a, true, R10, 16, R8);
        x64_mov_mr(a, true, R10, 8, RCX);
        x64_mov_rm(a, false, R9, RDI, 16);
        x64_mov_mr(a, false, R10, 24, R9);
        x64_cmp_mi8(a, true, RDI, 24, 0);
        x64_jcc(a, CC_E, fs_cache_done);
        x64_mov_mr(a, false, R10, 28, R9);
        x64_bind(a, fs_cache_done);
        // Validate offset: (offset & 3) == 0 and unsigned offset < length
        // (gl_open enforces length > 0 and length % 4096 == 0, so this is
        // equivalent to 0 <= offset <= length - 4 && (offset & 3) == 0).
        x64_mov_rm(a, true, RCX, RSP, 24); // offset
        x64_test_ri(a, false, RCX, 3);
        x64_jcc(a, CC_NE, ret_einval);
        x64_mov_rm(a, true, R9, RDI, 16);  // length
        x64_cmp_rr(a, true, RCX, R9);
        x64_jcc(a, CC_AE, ret_einval);
        x64_cmp_ri(a, true, RAX, 3);
        x64_jcc(a, CC_E, do_store);
        // op == 2: TSO aligned 32-bit acquire load (zero-extended into RAX)
        x64_load_idx32(a, RAX, R8, RCX);
        x64_jmp(a, done);
        // op == 3: TSO aligned 32-bit release store
        x64_bind(a, do_store);
        x64_mov_rm(a, true, RDX, RSP, 8);  // value
        x64_mov_rr(a, false, R9, RDX);     // zero-extend low 32 bits
        x64_cmp_rr(a, true, R9, RDX);      // value >> 32 must be 0
        x64_jcc(a, CC_NE, ret_einval);
        x64_cmp_mi8(a, true, RDI, 24, 0);  // writable flag
        x64_jcc(a, CC_E, ret_eacces);
        x64_store_idx32(a, R8, RCX, RDX);
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);
        x64_bind(a, ret_ebadf);
        x64_mov_ri64(a, RAX, 0xfffffffffffffff7); // -9
        x64_jmp(a, done);
        x64_bind(a, ret_einval);
        x64_mov_ri64(a, RAX, 0xffffffffffffffea); // -22
        x64_jmp(a, done);
        x64_bind(a, ret_eacces);
        x64_mov_ri64(a, RAX, 0xfffffffffffffff3); // -13
        x64_bind(a, done);
        host_return(a, 5, true);
        if !a.gl_shared_slow_emitted && a.gl_sload_slow_lbl >= 0 {
            a.gl_shared_slow_emitted = true;
            // Shared out-of-line slow helpers for gl_vreg_shared (keeps hot loops compact & straight-line).
            // Inputs: RDX=token, RCX=offset, R11=value (for store). Output: RAX.
            // Preserves all pinned regs (RBX, R8..R10, RSI, R12..R15, XMM4..XMM15).
            for is_st in 0..2 {
                x64_bind(a, if is_st == 0 { a.gl_sload_slow_lbl } else { a.gl_sstore_slow_lbl });
                let s_ebadf = x64_new_label(a);
                let s_einval = x64_new_label(a);
                let s_eacces = x64_new_label(a);
                let s_cache_done = x64_new_label(a);
                x64_mov_rm(a, true, RDI, R15, GL_REGISTRY);
                x64_test_rr(a, true, RDI, RDI);
                x64_jcc(a, CC_E, s_ebadf);
                x64_test_rr(a, true, RDX, RDX);
                x64_jcc(a, CC_LE, s_ebadf);
                x64_mov_rr(a, true, RAX, RDX);
                x64_alu_ri(a, true, 4, RAX, 127);
                x64_jcc(a, CC_E, s_ebadf);
                x64_shift_imm(a, true, 4, RAX, 5);
                x64_add_rr(a, true, RDI, RAX);
                x64_mov_rm(a, true, RAX, RDI, 0);
                x64_cmp_rr(a, true, RAX, RDX);
                x64_jcc(a, CC_NE, s_ebadf);
                x64_mov_rm(a, true, RDX, RDI, 8);
                x64_test_rr(a, true, RDX, RDX);
                x64_jcc(a, CC_E, s_ebadf);
                // Refill 1-slot active-region cache in reg slot 0 ([reg+8]=tok, [reg+16]=base, [reg+24]=rlen, [reg+28]=wlen).
                x64_mov_rm(a, true, RAX, R15, GL_REGISTRY); // reg base
                x64_mov_mi32(a, true, RAX, 24, 0);
                x64_mov_mr(a, true, RAX, 16, RDX);   // base
                x64_mov_rm(a, true, RDX, RDI, 0);    // token
                x64_mov_mr(a, true, RAX, 8, RDX);    // token
                x64_mov_rm(a, false, RDX, RDI, 16);  // length
                x64_mov_mr(a, false, RAX, 24, RDX);  // r_len
                x64_cmp_mi8(a, true, RDI, 24, 0);
                x64_jcc(a, CC_E, s_cache_done);
                x64_mov_mr(a, false, RAX, 28, RDX);  // w_len
                x64_bind(a, s_cache_done);
                x64_mov_rm(a, true, RDX, RDI, 8);    // restore base in RDX
                x64_test_ri(a, false, RCX, 3);
                x64_jcc(a, CC_NE, s_einval);
                x64_mov_rm(a, true, RAX, RDI, 16);
                x64_cmp_rr(a, true, RCX, RAX);
                x64_jcc(a, CC_AE, s_einval);
                if is_st == 0 {
                    x64_load_idx32(a, RAX, RDX, RCX);
                    x64_ret(a);
                } else {
                    x64_mov_rr(a, false, RAX, R11);
                    x64_cmp_rr(a, true, RAX, R11);
                    x64_jcc(a, CC_NE, s_einval);
                    x64_cmp_mi8(a, true, RDI, 24, 0);
                    x64_jcc(a, CC_E, s_eacces);
                    x64_store_idx32(a, RDX, RCX, R11);
                    x64_xor_rr(a, false, RAX, RAX);
                    x64_ret(a);
                }
                x64_bind(a, s_ebadf);
                x64_mov_ri64(a, RAX, 0xfffffffffffffff7);
                x64_ret(a);
                x64_bind(a, s_einval);
                x64_mov_ri64(a, RAX, 0xffffffffffffffea);
                x64_ret(a);
                x64_bind(a, s_eacces);
                x64_mov_ri64(a, RAX, 0xfffffffffffffff3);
                x64_ret(a);
            }
        }
        x64_bind(a, slow);
        return;
    }

    if name == "gl_region_copy" {
        // Args: [RSP+40]=ptr, [RSP+32]=size, [RSP+24]=token, [RSP+16]=offset, [RSP+8]=write
        if a.gl_rcopy_lbl < 0 { a.gl_rcopy_lbl = x64_new_label(a); }
        x64_mov_rm(a, true, RAX, RSP, 40); // ptr
        x64_mov_rm(a, true, RCX, RSP, 32); // size
        x64_mov_rm(a, true, RDX, RSP, 24); // token
        x64_mov_rm(a, true, RDI, RSP, 16); // offset
        x64_mov_rm(a, true, R11, RSP, 8);  // write
        x64_call(a, a.gl_rcopy_lbl);
        host_return(a, 5, true);
        if a.gl_rcopy_emitted { return; }
        a.gl_rcopy_emitted = true;

        // Shared register-ABI helper for both gl_fast_call and gl_vreg_region_copy.
        // Inputs: RAX=ptr, RCX=size, RDX=token, RDI=offset, R11=write.
        // Preserves RBX, RBP, RSP, R8, R9, R10, RSI, R12..R15, XMM4..XMM15.
        x64_bind(a, a.gl_rcopy_lbl);
        let ret_ebadf = x64_new_label(a);
        let ret_einval = x64_new_label(a);
        let ret_eacces = x64_new_label(a);
        let ret_ok = x64_new_label(a);
        let done = x64_new_label(a);
        let do_read = x64_new_label(a);
        let copy_ready = x64_new_label(a);
        let copy_small = x64_new_label(a);
        let copy_qword = x64_new_label(a);
        let copy_tail = x64_new_label(a);
        let copy_byte = x64_new_label(a);
        let rcopy_slow_tok = x64_new_label(a);
        let rcopy_checked_tok = x64_new_label(a);
        let rcopy_push = x64_new_label(a);
        let rcopy_push_r0 = x64_new_label(a);
        let rcopy_push_r0_tok = x64_new_label(a);

        // Ultra-fast zero-push path for small reads (write==0, 1<=size<=128, active cache hit).
        x64_test_rr(a, true, R11, R11);
        x64_jcc(a, CC_NE, rcopy_push);
        x64_cmp_ri(a, true, RCX, 128);
        x64_jcc(a, CC_A, rcopy_push);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, rcopy_push);
        x64_mov_rm(a, true, R11, R15, GL_REGISTRY); // reg table
        x64_test_rr(a, true, R11, R11);
        x64_jcc(a, CC_E, rcopy_push_r0);
        x64_alu_rm(a, true, 0x3B, RDX, R11, 8); // cmp token, [reg+8]
        x64_jcc(a, CC_NE, rcopy_push_r0);
        x64_mov_rm(a, false, RDX, R11, 24); // r_len (0 if cache empty); token no longer needed on hit
        x64_sub_rr(a, true, RDX, RCX);
        x64_jcc(a, CC_B, rcopy_push_r0_tok);
        x64_cmp_rr(a, true, RDI, RDX);
        x64_jcc(a, CC_A, rcopy_push_r0_tok);
        // Guest buffer bounds check [RAX, RAX+RCX] <= R13 (overflow-proof).
        x64_mov_rr(a, true, RDX, R13);
        x64_sub_rr(a, true, RDX, RCX);
        x64_jcc(a, CC_B, rcopy_push_r0_tok);
        x64_cmp_rr(a, true, RAX, RDX);
        x64_jcc(a, CC_A, rcopy_push_r0_tok);
        // RAX = guest dst, RDI = shm src, RCX = size (1..128). Zero pushes!
        x64_add_rr(a, true, RAX, R12);
        x64_alu_rm(a, true, 0x03, RDI, R11, 16); // offset + [reg+16] (base)
        let z_gt96 = x64_new_label(a);
        let z_32 = x64_new_label(a);
        let z_16 = x64_new_label(a);
        let z_8 = x64_new_label(a);
        let z_1 = x64_new_label(a);
        let z_done = x64_new_label(a);
        x64_cmp_ri(a, true, RCX, 64);
        x64_jcc(a, CC_B, z_32);
        // Overlapping zero-loop SSE2 for 64..128 bytes (disjoint guest/shm mappings).
        x64_movdqu_rm(a, 0, RDI, 0);
        x64_movdqu_rm(a, 1, RDI, 16);
        x64_movdqu_rm(a, 2, RDI, 32);
        x64_movdqu_rm(a, 3, RDI, 48);
        x64_movdqu_mr(a, RAX, 0, 0);
        x64_movdqu_mr(a, RAX, 16, 1);
        x64_movdqu_mr(a, RAX, 32, 2);
        x64_movdqu_mr(a, RAX, 48, 3);
        x64_cmp_ri(a, true, RCX, 96);
        x64_jcc(a, CC_A, z_gt96);
        x64_movdqu_idx_d(a, 0, RDI, RCX, -32);
        x64_movdqu_idx_d(a, 1, RDI, RCX, -16);
        x64_movdqu_store_idx_d(a, RAX, RCX, 0, -32);
        x64_movdqu_store_idx_d(a, RAX, RCX, 1, -16);
        x64_jmp(a, z_done);
        x64_bind(a, z_gt96);
        x64_movdqu_idx_d(a, 0, RDI, RCX, -64);
        x64_movdqu_idx_d(a, 1, RDI, RCX, -48);
        x64_movdqu_idx_d(a, 2, RDI, RCX, -32);
        x64_movdqu_idx_d(a, 3, RDI, RCX, -16);
        x64_movdqu_store_idx_d(a, RAX, RCX, 0, -64);
        x64_movdqu_store_idx_d(a, RAX, RCX, 1, -48);
        x64_movdqu_store_idx_d(a, RAX, RCX, 2, -32);
        x64_movdqu_store_idx_d(a, RAX, RCX, 3, -16);
        x64_jmp(a, z_done);
        x64_bind(a, z_32);
        x64_cmp_ri(a, true, RCX, 32);
        x64_jcc(a, CC_B, z_16);
        x64_movdqu_rm(a, 0, RDI, 0);
        x64_movdqu_rm(a, 1, RDI, 16);
        x64_movdqu_mr(a, RAX, 0, 0);
        x64_movdqu_mr(a, RAX, 16, 1);
        x64_add_ri(a, true, RDI, 32);
        x64_add_ri(a, true, RAX, 32);
        x64_sub_ri(a, true, RCX, 32);
        x64_jcc(a, CC_E, z_done);
        x64_bind(a, z_16);
        x64_cmp_ri(a, true, RCX, 16);
        x64_jcc(a, CC_B, z_8);
        x64_movdqu_rm(a, 0, RDI, 0);
        x64_movdqu_mr(a, RAX, 0, 0);
        x64_add_ri(a, true, RDI, 16);
        x64_add_ri(a, true, RAX, 16);
        x64_sub_ri(a, true, RCX, 16);
        x64_jcc(a, CC_E, z_done);
        x64_bind(a, z_8);
        x64_cmp_ri(a, true, RCX, 8);
        x64_jcc(a, CC_B, z_1);
        x64_mov_rm(a, true, RDX, RDI, 0);
        x64_mov_mr(a, true, RAX, 0, RDX);
        x64_add_ri(a, true, RDI, 8);
        x64_add_ri(a, true, RAX, 8);
        x64_sub_ri(a, true, RCX, 8);
        x64_jcc(a, CC_E, z_done);
        x64_bind(a, z_1);
        x64_load_disp8_zx(a, RDX, RDI, 0);
        x64_store_disp8(a, RAX, 0, RDX);
        x64_add_ri(a, true, RDI, 1);
        x64_add_ri(a, true, RAX, 1);
        x64_sub_ri(a, true, RCX, 1);
        x64_jcc(a, CC_NE, z_1);
        x64_bind(a, z_done);
        x64_xor_rr(a, false, RAX, RAX);
        x64_ret(a);

        x64_bind(a, rcopy_push_r0_tok);
        x64_mov_rm(a, true, RDX, R11, 8);    // restore token from [reg+8]
        x64_bind(a, rcopy_push_r0);
        x64_xor_rr(a, false, R11, R11);
        x64_bind(a, rcopy_push);
        // Full path for >128B, write==1, cache miss, or error/trap.
        x64_push(a, RSI);
        x64_push(a, R8);
        x64_mov_rr(a, true, R8, RAX);        // R8 = ptr

        // Fast 1-slot cache check in [reg+8..31].
        x64_mov_rm(a, true, RSI, R15, GL_REGISTRY); // reg table
        x64_test_rr(a, true, RSI, RSI);
        x64_jcc(a, CC_E, ret_ebadf);
        x64_alu_rm(a, true, 0x3B, RDX, RSI, 8);
        x64_jcc(a, CC_NE, rcopy_slow_tok);
        x64_cmp_ri(a, true, R11, 1);         // write in {0, 1}
        x64_jcc(a, CC_A, ret_einval);
        x64_mov_rm(a, false, RAX, RSI, 24);  // r_len (0 if cache empty)
        let rcopy_chk_rw = x64_new_label(a);
        x64_test_rr(a, true, R11, R11);
        x64_jcc(a, CC_E, rcopy_chk_rw);
        x64_mov_rm(a, false, RAX, RSI, 28);  // w_len (0 if read-only or cache empty)
        x64_bind(a, rcopy_chk_rw);
        x64_test_rr(a, true, RAX, RAX);
        x64_jcc(a, CC_E, rcopy_slow_tok);
        x64_cmp_ri(a, true, RCX, 65536);
        x64_jcc(a, CC_A, ret_einval);
        x64_sub_rr(a, true, RAX, RCX);       // len - size
        x64_jcc(a, CC_B, ret_einval);
        x64_cmp_rr(a, true, RDI, RAX);
        x64_jcc(a, CC_A, ret_einval);
        x64_mov_rm(a, true, RDX, RSI, 16);   // base
        x64_jmp(a, do_read);

        x64_bind(a, rcopy_slow_tok);
        x64_test_rr(a, true, RDX, RDX);      // token > 0
        x64_jcc(a, CC_LE, ret_ebadf);
        x64_mov_rr(a, true, RAX, RDX);
        x64_alu_ri(a, true, 4, RAX, 127);    // idx = token & 127 (sets ZF)
        x64_jcc(a, CC_E, ret_ebadf);
        x64_shift_imm(a, true, 4, RAX, 5);   // idx * 32
        x64_add_rr(a, true, RSI, RAX);       // p
        x64_mov_rm(a, true, RAX, RSI, 0);    // stored token
        x64_cmp_rr(a, true, RAX, RDX);
        x64_jcc(a, CC_NE, ret_ebadf);
        x64_mov_rm(a, true, RDX, RSI, 8);    // base (token no longer needed)
        x64_test_rr(a, true, RDX, RDX);
        x64_jcc(a, CC_E, ret_ebadf);

        // Populate 1-slot cache at [reg+8..31]: RAX=token, RDX=base, [RSI+16]=length, [RSI+24]=writable.
        x64_mov_rm(a, true, RAX, R15, GL_REGISTRY); // reg base
        x64_mov_mi32(a, true, RAX, 24, 0);
        x64_mov_mr(a, true, RAX, 16, RDX);   // base
        x64_mov_rm(a, true, RDX, RSI, 0);    // token
        x64_mov_mr(a, true, RAX, 8, RDX);    // token
        x64_mov_rm(a, false, RDX, RSI, 16);  // length (<= 1 GiB)
        x64_mov_mr(a, false, RAX, 24, RDX);  // r_len
        x64_cmp_mi8(a, true, RSI, 24, 0);
        x64_jcc(a, CC_E, rcopy_checked_tok);
        x64_mov_mr(a, false, RAX, 28, RDX);  // w_len
        x64_bind(a, rcopy_checked_tok);
        x64_mov_rm(a, true, RDX, RSI, 8);    // restore base in RDX

        // Validate size (unsigned <= 65536), offset (unsigned <= length - size), write, writable.
        x64_cmp_ri(a, true, RCX, 65536);     // rejects size < 0 and size > 65536
        x64_jcc(a, CC_A, ret_einval);
        x64_mov_rm(a, true, RAX, RSI, 16);   // length (> 0)
        x64_sub_rr(a, true, RAX, RCX);       // length - size
        x64_jcc(a, CC_B, ret_einval);        // size > length
        x64_cmp_rr(a, true, RDI, RAX);       // rejects offset < 0 and offset > length - size
        x64_jcc(a, CC_A, ret_einval);

        x64_cmp_ri(a, true, R11, 1);         // write in {0, 1}
        x64_jcc(a, CC_A, ret_einval);
        x64_test_rr(a, true, R11, R11);
        x64_jcc(a, CC_E, do_read);
        x64_cmp_mi8(a, true, RSI, 24, 0);    // writable
        x64_jcc(a, CC_E, ret_eacces);

        x64_bind(a, do_read);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, ret_ok);

        // Validate guest slice [R8, R8+RCX] <= R13 (clobbers RAX, preserves R8).
        host_range(a, R8, RCX, fail);
        x64_add_rr(a, true, R8, R12);        // guest_addr
        x64_add_rr(a, true, RDX, RDI);       // shm_addr
        // Set RDI = dst, RSI = src
        x64_test_rr(a, true, R11, R11);
        let is_write = x64_new_label(a);
        x64_jcc(a, CC_NE, is_write);
        x64_mov_rr(a, true, RDI, R8);        // dst = guest
        x64_mov_rr(a, true, RSI, RDX);       // src = shm
        x64_jmp(a, copy_ready);
        x64_bind(a, is_write);
        x64_mov_rr(a, true, RDI, RDX);       // dst = shm
        x64_mov_rr(a, true, RSI, R8);        // src = guest

        x64_bind(a, copy_ready);
        // For < 128B skip CPUID load and vzeroupper completely: use non-overlapping
        // SSE2 64B/32B/16B/8B/1B steps with early exit when RCX reaches 0.
        // For >= 128B with CPUID AVX2 (bit 1 of ctx[1008]): align RDI to 32B,
        // run 128B/iter + 32B/iter vmovdqu loops, vzeroupper, then early-exit on 0.
        let copy_64 = x64_new_label(a);
        let copy_32 = x64_new_label(a);
        let copy_avx2_128 = x64_new_label(a);
        let copy_avx2_32 = x64_new_label(a);
        let copy_avx2_done = x64_new_label(a);
        x64_cmp_ri(a, true, RCX, 128);
        x64_jcc(a, CC_B, copy_64);
        x64_mov_rm(a, false, RAX, R15, GL_FEATURES);
        x64_test_ri(a, false, RAX, 2);
        x64_jcc(a, CC_E, copy_64);
        // Copy initial 32 bytes unaligned, then advance to 32-byte aligned RDI.
        // Guest linear memory and MAP_SHARED regions are disjoint mappings.
        a.code.append([0xc5, 0xfe, 0x6f, 0x06]); // vmovdqu ymm0, [rsi]
        a.code.append([0xc5, 0xfe, 0x7f, 0x07]); // vmovdqu [rdi], ymm0
        x64_mov_rr(a, true, RAX, RDI);
        x64_alu_ri(a, true, 4, RAX, 31);         // rdi & 31
        x64_mov_ri32(a, R11, 32);
        x64_sub_rr(a, true, R11, RAX);           // delta = 32 - (rdi & 31) in [1..32]
        x64_add_rr(a, true, RSI, R11);
        x64_add_rr(a, true, RDI, R11);
        x64_sub_rr(a, true, RCX, R11);
        x64_cmp_ri(a, true, RCX, 128);
        x64_jcc(a, CC_B, copy_avx2_32);
        x64_bind(a, copy_avx2_128);
        a.code.append([0xc5, 0xfe, 0x6f, 0x06]);       // vmovdqu ymm0, [rsi]
        a.code.append([0xc5, 0xfe, 0x6f, 0x4e, 0x20]); // vmovdqu ymm1, [rsi+32]
        a.code.append([0xc5, 0xfe, 0x6f, 0x56, 0x40]); // vmovdqu ymm2, [rsi+64]
        a.code.append([0xc5, 0xfe, 0x6f, 0x5e, 0x60]); // vmovdqu ymm3, [rsi+96]
        a.code.append([0xc5, 0xfe, 0x7f, 0x07]);       // vmovdqu [rdi], ymm0
        a.code.append([0xc5, 0xfe, 0x7f, 0x4f, 0x20]); // vmovdqu [rdi+32], ymm1
        a.code.append([0xc5, 0xfe, 0x7f, 0x57, 0x40]); // vmovdqu [rdi+64], ymm2
        a.code.append([0xc5, 0xfe, 0x7f, 0x5f, 0x60]); // vmovdqu [rdi+96], ymm3
        x64_add_ri(a, true, RSI, 128);
        x64_add_ri(a, true, RDI, 128);
        x64_sub_ri(a, true, RCX, 128);
        x64_cmp_ri(a, true, RCX, 128);
        x64_jcc(a, CC_AE, copy_avx2_128);
        x64_bind(a, copy_avx2_32);
        x64_cmp_ri(a, true, RCX, 32);
        x64_jcc(a, CC_B, copy_avx2_done);
        a.code.append([0xc5, 0xfe, 0x6f, 0x06]);       // vmovdqu ymm0, [rsi]
        a.code.append([0xc5, 0xfe, 0x7f, 0x07]);       // vmovdqu [rdi], ymm0
        x64_add_ri(a, true, RSI, 32);
        x64_add_ri(a, true, RDI, 32);
        x64_sub_ri(a, true, RCX, 32);
        x64_jmp(a, copy_avx2_32);
        x64_bind(a, copy_avx2_done);
        a.code.append([0xc5, 0xf8, 0x77]);             // vzeroupper
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, ret_ok);

        // Fast non-overlapping SSE2 copy: 64B loop, 32B, 16B, 8B, 1B tails.
        x64_bind(a, copy_64);
        x64_cmp_ri(a, true, RCX, 64);
        x64_jcc(a, CC_B, copy_32);
        x64_movdqu_rm(a, 0, RSI, 0);
        x64_movdqu_rm(a, 1, RSI, 16);
        x64_movdqu_rm(a, 2, RSI, 32);
        x64_movdqu_rm(a, 3, RSI, 48);
        x64_movdqu_mr(a, RDI, 0, 0);
        x64_movdqu_mr(a, RDI, 16, 1);
        x64_movdqu_mr(a, RDI, 32, 2);
        x64_movdqu_mr(a, RDI, 48, 3);
        x64_add_ri(a, true, RSI, 64);
        x64_add_ri(a, true, RDI, 64);
        x64_sub_ri(a, true, RCX, 64);
        x64_jcc(a, CC_E, ret_ok);
        x64_cmp_ri(a, true, RCX, 64);
        x64_jcc(a, CC_AE, copy_64);

        x64_bind(a, copy_32);
        x64_cmp_ri(a, true, RCX, 32);
        x64_jcc(a, CC_B, copy_small);
        x64_movdqu_rm(a, 0, RSI, 0);
        x64_movdqu_rm(a, 1, RSI, 16);
        x64_movdqu_mr(a, RDI, 0, 0);
        x64_movdqu_mr(a, RDI, 16, 1);
        x64_add_ri(a, true, RSI, 32);
        x64_add_ri(a, true, RDI, 32);
        x64_sub_ri(a, true, RCX, 32);
        x64_jcc(a, CC_E, ret_ok);

        x64_bind(a, copy_small);
        x64_cmp_ri(a, true, RCX, 16);
        x64_jcc(a, CC_B, copy_qword);
        x64_movdqu_rm(a, 0, RSI, 0);
        x64_movdqu_mr(a, RDI, 0, 0);
        x64_add_ri(a, true, RSI, 16);
        x64_add_ri(a, true, RDI, 16);
        x64_sub_ri(a, true, RCX, 16);
        x64_jcc(a, CC_E, ret_ok);

        x64_bind(a, copy_qword);
        x64_cmp_ri(a, true, RCX, 8);
        x64_jcc(a, CC_B, copy_tail);
        x64_mov_rm(a, true, RAX, RSI, 0);
        x64_mov_mr(a, true, RDI, 0, RAX);
        x64_add_ri(a, true, RSI, 8);
        x64_add_ri(a, true, RDI, 8);
        x64_sub_ri(a, true, RCX, 8);
        x64_jcc(a, CC_E, ret_ok);

        x64_bind(a, copy_tail);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, ret_ok);
        x64_bind(a, copy_byte);
        x64_load_disp8_zx(a, RAX, RSI, 0);
        x64_store_disp8(a, RDI, 0, RAX);
        x64_add_ri(a, true, RSI, 1);
        x64_add_ri(a, true, RDI, 1);
        x64_sub_ri(a, true, RCX, 1);
        x64_jcc(a, CC_NE, copy_byte);

        x64_bind(a, ret_ok);
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);
        x64_bind(a, ret_ebadf);
        x64_mov_ri64(a, RAX, 0xfffffffffffffff7);
        x64_jmp(a, done);
        x64_bind(a, ret_einval);
        x64_mov_ri64(a, RAX, 0xffffffffffffffea);
        x64_jmp(a, done);
        x64_bind(a, ret_eacces);
        x64_mov_ri64(a, RAX, 0xfffffffffffffff3);
        x64_bind(a, done);
        x64_pop(a, R8);
        x64_pop(a, RSI);
        x64_ret(a);
        return;
    }

    if name == "wt_read" || name == "wt_write" {
        // Args: [RSP+40]=ptr, [RSP+32]=size, [RSP+24]=fd, [RSP+16]=offset, [RSP+8]=op
        let slow = x64_new_label(a);
        x64_mov_rm(a, true, RAX, RSP, 8); // op
        if name == "wt_read" {
            let not_pread = x64_new_label(a);
            let fstat_ret = x64_new_label(a);
            x64_test_rr(a, true, RAX, RAX);
            x64_jcc(a, CC_NE, not_pread);
            x64_mov_rm(a, true, RSI, RSP, 40); // ptr
            x64_mov_rm(a, true, RDX, RSP, 32); // size
            host_range(a, RSI, RDX, fail);
            x64_add_rr(a, true, RSI, R12);     // guest buffer
            x64_mov_rm(a, true, RDI, RSP, 24); // fd
            x64_mov_rm(a, true, R10, RSP, 16); // offset
            x64_mov_ri32(a, RAX, 17);          // pread64
            x64_syscall(a);
            host_return(a, 5, true);

            x64_bind(a, not_pread);
            x64_cmp_ri(a, true, RAX, 3);       // fstat
            x64_jcc(a, CC_NE, slow);
            x64_mov_rm(a, true, RDX, RSP, 32); // size
            x64_cmp_ri(a, true, RDX, 144);
            x64_jcc(a, CC_L, slow);
            x64_mov_rm(a, true, RSI, RSP, 40); // ptr
            x64_mov_ri32(a, RDX, 144);
            host_range(a, RSI, RDX, fail);
            x64_add_rr(a, true, RSI, R12);     // guest stat buffer
            x64_mov_rm(a, true, RDI, RSP, 24); // fd
            x64_mov_ri32(a, RAX, 5);           // fstat
            x64_syscall(a);
            x64_test_rr(a, true, RAX, RAX);
            x64_jcc(a, CC_L, fstat_ret);
            x64_mov_ri32(a, RAX, 144);
            x64_bind(a, fstat_ret);
            host_return(a, 5, true);
            x64_bind(a, slow);
            return;
        }
        x64_test_rr(a, true, RAX, RAX);
        x64_jcc(a, CC_NE, slow);
        x64_mov_rm(a, true, RSI, RSP, 40); // ptr
        x64_mov_rm(a, true, RDX, RSP, 32); // size
        host_range(a, RSI, RDX, fail);
        // Preserve wtime's 4096-byte per-call write chunk contract (L8 partial I/O
        // and rollback-journal fault boundaries) while still avoiding the 64 KiB
        // support_enter bounce copy.
        let write_ok = x64_new_label(a);
        x64_cmp_ri(a, true, RDX, 4096);
        x64_jcc(a, CC_BE, write_ok);
        x64_mov_ri32(a, RDX, 4096);
        x64_bind(a, write_ok);
        x64_add_rr(a, true, RSI, R12);     // guest buffer
        x64_mov_rm(a, true, RDI, RSP, 24); // fd
        x64_mov_rm(a, true, R10, RSP, 16); // offset
        x64_mov_ri32(a, RAX, 18);          // pwrite64
        x64_syscall(a);
        host_return(a, 5, true);
        x64_bind(a, slow);
        return;
    }

    if name == "wt_ctl" {
        // Args: [RSP+24]=fd, [RSP+16]=op, [RSP+8]=arg
        let slow = x64_new_label(a);
        let not_close = x64_new_label(a);
        let not_trunc = x64_new_label(a);
        let not_fsync = x64_new_label(a);
        let do_sys = x64_new_label(a);
        x64_mov_rm(a, true, RAX, RSP, 16); // op
        x64_mov_rm(a, true, RDI, RSP, 24); // fd
        x64_test_rr(a, true, RAX, RAX);
        x64_jcc(a, CC_NE, not_close);
        x64_mov_ri32(a, RAX, 3);           // close
        x64_jmp(a, do_sys);

        x64_bind(a, not_close);
        x64_cmp_ri(a, true, RAX, 2);
        x64_jcc(a, CC_NE, not_trunc);
        x64_mov_rm(a, true, RSI, RSP, 8);  // size
        x64_mov_ri32(a, RAX, 77);          // ftruncate
        x64_jmp(a, do_sys);

        x64_bind(a, not_trunc);
        x64_cmp_ri(a, true, RAX, 3);
        x64_jcc(a, CC_NE, not_fsync);
        x64_mov_ri32(a, RAX, 74);          // fsync
        x64_jmp(a, do_sys);

        x64_bind(a, not_fsync);
        x64_cmp_ri(a, true, RAX, 4);
        x64_jcc(a, CC_NE, slow);
        x64_mov_ri32(a, RAX, 75);          // fdatasync

        x64_bind(a, do_sys);
        x64_syscall(a);
        host_return(a, 3, true);
        x64_bind(a, slow);
        return;
    }

    if name == "wt_open" {
        // Fast path for single-component leaf names (1..255 bytes, no '/', '\', NUL, ".", "..").
        // Args: [RSP+32]=ptr, [RSP+24]=len, [RSP+16]=fd, [RSP+8]=flags
        let slow = x64_new_label(a);
        let slow_pop = x64_new_label(a);
        let copy_loop = x64_new_label(a);
        let not_dot = x64_new_label(a);
        let no_creat = x64_new_label(a);
        let retry = x64_new_label(a);
        let done_open = x64_new_label(a);
        x64_mov_rm(a, true, RCX, RSP, 24); // len
        x64_cmp_ri(a, true, RCX, 1);
        x64_jcc(a, CC_L, slow);
        x64_cmp_ri(a, true, RCX, 255);
        x64_jcc(a, CC_G, slow);
        x64_mov_rm(a, true, RSI, RSP, 32); // ptr
        host_range(a, RSI, RCX, fail);
        x64_add_rr(a, true, RSI, R12);     // guest path
        x64_mov_rm(a, true, R8, RSP, 16);  // fd
        x64_mov_rm(a, true, R9, RSP, 8);   // flags
        x64_mov_rr(a, true, RDX, RCX);     // save len

        // Stack layout: [RSP+0..24]=open_how, [RSP+24]=retry_count, [RSP+32..288]=path
        x64_sub_ri(a, true, RSP, 288);
        x64_mov_rr(a, true, RDI, RSP);
        x64_add_ri(a, true, RDI, 32);
        x64_bind(a, copy_loop);
        x64_load_disp8_zx(a, RAX, RSI, 0);
        x64_test_rr(a, false, RAX, RAX);
        x64_jcc(a, CC_E, slow_pop);
        x64_cmp_ri(a, false, RAX, 47);     // '/'
        x64_jcc(a, CC_E, slow_pop);
        x64_cmp_ri(a, false, RAX, 92);     // '\'
        x64_jcc(a, CC_E, slow_pop);
        x64_store_disp8(a, RDI, 0, RAX);
        x64_add_ri(a, true, RSI, 1);
        x64_add_ri(a, true, RDI, 1);
        x64_sub_ri(a, true, RCX, 1);
        x64_jcc(a, CC_NE, copy_loop);
        x64_xor_rr(a, false, RAX, RAX);
        x64_store_disp8(a, RDI, 0, RAX);   // NUL terminator

        // Fall back to slow path for "." or ".."
        x64_load_disp8_zx(a, RAX, RSP, 32);
        x64_cmp_ri(a, false, RAX, 46);     // '.'
        x64_jcc(a, CC_NE, not_dot);
        x64_cmp_ri(a, true, RDX, 1);
        x64_jcc(a, CC_E, slow_pop);
        x64_cmp_ri(a, true, RDX, 2);
        x64_jcc(a, CC_NE, not_dot);
        x64_load_disp8_zx(a, RAX, RSP, 33);
        x64_cmp_ri(a, false, RAX, 46);     // ".."
        x64_jcc(a, CC_E, slow_pop);
        x64_bind(a, not_dot);

        // open_how: { flags | O_CLOEXEC, (flags & O_CREAT) ? 0666 : 0, RESOLVE_BENEATH|RESOLVE_NO_MAGICLINKS }
        x64_mov_rr(a, true, RAX, R9);
        x64_alu_ri(a, true, 1, RAX, 0x80000);
        x64_mov_mr(a, true, RSP, 0, RAX);
        x64_xor_rr(a, false, RAX, RAX);
        x64_test_ri(a, false, R9, 64);
        x64_jcc(a, CC_E, no_creat);
        x64_mov_ri32(a, RAX, 438);
        x64_bind(a, no_creat);
        x64_mov_mr(a, true, RSP, 8, RAX);
        x64_mov_ri32(a, RAX, 10);
        x64_mov_mr(a, true, RSP, 16, RAX);
        x64_mov_ri32(a, RAX, 8);
        x64_mov_mr(a, true, RSP, 24, RAX);

        x64_bind(a, retry);
        x64_mov_rr(a, true, RDI, R8);      // dirfd
        x64_mov_rr(a, true, RSI, RSP);
        x64_add_ri(a, true, RSI, 32);      // path
        x64_mov_rr(a, true, RDX, RSP);     // &how
        x64_mov_ri32(a, R10, 24);          // sizeof(open_how)
        x64_mov_ri32(a, RAX, 437);         // openat2
        x64_syscall(a);
        let not_exdev = x64_new_label(a);
        x64_cmp_ri(a, true, RAX, -18);
        x64_jcc(a, CC_NE, not_exdev);
        x64_mov_ri64(a, RAX, 0xffffffffffffffff);
        x64_jmp(a, done_open);
        x64_bind(a, not_exdev);
        x64_cmp_ri(a, true, RAX, -11);
        x64_jcc(a, CC_NE, done_open);
        x64_mov_rm(a, true, RCX, RSP, 24);
        x64_sub_ri(a, true, RCX, 1);
        x64_mov_mr(a, true, RSP, 24, RCX);
        x64_jcc(a, CC_NE, retry);

        x64_bind(a, done_open);
        x64_add_ri(a, true, RSP, 288);
        host_return(a, 4, true);

        x64_bind(a, slow_pop);
        x64_add_ri(a, true, RSP, 288);
        x64_bind(a, slow);
        return;
    }

    if name == "wt_send" || name == "wt_recv" {
        // Args: [RSP+40]=fd, [RSP+32]=ptr, [RSP+24]=size, [RSP+16]=addr, [RSP+8]=len
        let slow = x64_new_label(a);
        x64_mov_rm(a, true, RAX, RSP, 8); // addr len
        x64_test_rr(a, true, RAX, RAX);
        x64_jcc(a, CC_NE, slow);
        x64_mov_rm(a, true, RSI, RSP, 32); // ptr
        x64_mov_rm(a, true, RDX, RSP, 24); // size
        host_range(a, RSI, RDX, fail);
        x64_add_rr(a, true, RSI, R12);
        x64_mov_rm(a, true, RDI, RSP, 40); // fd
        if name == "wt_send" { x64_mov_ri32(a, R10, 0x4000); } // MSG_NOSIGNAL
        else { x64_xor_rr(a, false, R10, R10); }
        x64_xor_rr(a, false, R8, R8);
        x64_xor_rr(a, false, R9, R9);
        x64_mov_ri32(a, RAX, if name == "wt_send" { 44 } else { 45 }); // sendto / recvfrom
        x64_syscall(a);
        host_return(a, 5, true);
        x64_bind(a, slow);
        return;
    }

    if name == "wt_socket" {
        // Args: [RSP+40]=op, [RSP+32]=fd, [RSP+24]=arg, [RSP+16]=ptr, [RSP+8]=size
        let slow = x64_new_label(a);
        let ret_einval = x64_new_label(a);
        let done = x64_new_label(a);
        x64_mov_rm(a, true, RAX, RSP, 40); // op
        x64_cmp_ri(a, true, RAX, 9);       // POLL
        x64_jcc(a, CC_NE, slow);
        x64_mov_rm(a, true, RCX, RSP, 8);  // size
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_L, ret_einval);
        x64_test_ri(a, false, RCX, 7);
        x64_jcc(a, CC_NE, ret_einval);
        x64_mov_rm(a, true, RDI, RSP, 16); // ptr
        host_range(a, RDI, RCX, fail);
        x64_add_rr(a, true, RDI, R12);     // fds
        x64_mov_rr(a, true, RSI, RCX);
        x64_shift_imm(a, true, 5, RSI, 3); // nfds = size / 8
        x64_mov_rm(a, true, RDX, RSP, 24); // timeout_ms
        x64_mov_ri32(a, RAX, 7);           // poll
        x64_syscall(a);
        x64_jmp(a, done);
        x64_bind(a, ret_einval);
        x64_mov_ri64(a, RAX, 0xffffffffffffffea);
        x64_bind(a, done);
        host_return(a, 5, true);
        x64_bind(a, slow);
        return;
    }

    if name == "gl_ofd" {
        // Args: [RSP+32]=fd, [RSP+24]=start, [RSP+16]=size, [RSP+8]=op
        let ret_ebadf = x64_new_label(a);
        let ret_einval = x64_new_label(a);
        let done = x64_new_label(a);
        x64_mov_rm(a, true, RDI, RSP, 32); // fd
        x64_test_rr(a, true, RDI, RDI);
        x64_jcc(a, CC_L, ret_ebadf);
        x64_cmp_ri(a, true, RDI, 2147483647);
        x64_jcc(a, CC_G, ret_ebadf);
        x64_mov_rm(a, true, R8, RSP, 24);  // start
        x64_test_rr(a, true, R8, R8);
        x64_jcc(a, CC_L, ret_einval);
        x64_mov_rm(a, true, R9, RSP, 16);  // size
        x64_test_rr(a, true, R9, R9);
        x64_jcc(a, CC_LE, ret_einval);
        x64_mov_ri64(a, RAX, 9223372036854775807);
        x64_sub_rr(a, true, RAX, R9);
        x64_cmp_rr(a, true, R8, RAX);
        x64_jcc(a, CC_G, ret_einval);
        x64_mov_rm(a, true, R10, RSP, 8);  // op
        x64_cmp_ri(a, true, R10, 3);
        x64_jcc(a, CC_A, ret_einval);

        // Build Linux x86-64 struct flock (32 bytes) on stack
        x64_sub_ri(a, true, RSP, 32);
        x64_mov_rr(a, true, RAX, R10);
        let not_get = x64_new_label(a);
        x64_mov_ri32(a, RSI, 37); // F_OFD_SETLK
        x64_cmp_ri(a, true, R10, 3);
        x64_jcc(a, CC_NE, not_get);
        x64_mov_ri32(a, RAX, 1);  // F_WRLCK
        x64_mov_ri32(a, RSI, 36); // F_OFD_GETLK
        x64_bind(a, not_get);
        x64_mov_mr(a, true, RSP, 0, RAX);
        x64_mov_mr(a, true, RSP, 8, R8);
        x64_mov_mr(a, true, RSP, 16, R9);
        x64_mov_mi32(a, true, RSP, 24, 0);
        x64_mov_rr(a, true, RDX, RSP);
        x64_mov_ri32(a, RAX, 72); // fcntl
        x64_syscall(a);
        let skip_get = x64_new_label(a);
        x64_cmp_ri(a, true, R10, 3);
        x64_jcc(a, CC_NE, skip_get);
        x64_test_rr(a, true, RAX, RAX);
        x64_jcc(a, CC_L, skip_get);
        x64_load_disp16_zx(a, RCX, RSP, 0);
        x64_xor_rr(a, false, RAX, RAX);
        x64_cmp_ri(a, false, RCX, 2); // F_UNLCK
        x64_setcc(a, CC_NE, RAX);
        x64_bind(a, skip_get);
        x64_add_ri(a, true, RSP, 32);
        x64_jmp(a, done);

        x64_bind(a, ret_ebadf);
        x64_mov_ri64(a, RAX, 0xfffffffffffffff7);
        x64_jmp(a, done);
        x64_bind(a, ret_einval);
        x64_mov_ri64(a, RAX, 0xffffffffffffffea);
        x64_bind(a, done);
        host_return(a, 4, true);
        return;
    }

    if name == "gl_wal_checksum" {
        // Args: [RSP+40]=ptr, [RSP+32]=len, [RSP+24]=s0, [RSP+16]=s1, [RSP+8]=big
        // Returns packed (s0 & 0xffffffff) | ((s1 & 0xffffffff) << 32) over complete 8-byte pairs.
        let avx2_page = x64_new_label(a);
        let avx2_inner = x64_new_label(a);
        let avx2_combine = x64_new_label(a);
        let scalar_le = x64_new_label(a);
        let loop_le32 = x64_new_label(a);
        let tail_le = x64_new_label(a);
        let tail_le_loop = x64_new_label(a);
        let loop_be = x64_new_label(a);
        let pack = x64_new_label(a);

        x64_mov_rm(a, true, RSI, RSP, 40);  // ptr
        x64_mov_rm(a, true, RCX, RSP, 32);  // len
        host_range(a, RSI, RCX, fail);
        x64_add_rr(a, true, RSI, R12);      // guest data address
        x64_mov_rm(a, false, R8, RSP, 24);  // r8d = s0 (zero-extended to 64b)
        x64_mov_rm(a, false, R9, RSP, 16);  // r9d = s1 (zero-extended to 64b)
        x64_mov_rm(a, true, R10, RSP, 8);   // big
        x64_alu_ri(a, true, 4, RCX, -8);    // len &= ~7 (complete 8-byte pairs)
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, pack);
        x64_test_rr(a, true, R10, R10);
        x64_jcc(a, CC_NE, loop_be);

        // CPUID AVX2-gated 8-stream x 512 B = 4096 B page fast path (little-endian).
        // Each lane k in 0..7 runs the exact SQLite recurrence over 64 pairs (512 B),
        // then combines sequentially via M^64 mod 2^32 = [[0x9bcca01d, 0xaedf2ac5],
        // [0xaedf2ac5, 0x4aabcae2]]. Uses only YMM0..YMM7 and 64 B stack scratch.
        x64_cmp_ri(a, true, RCX, 4096);
        x64_jcc(a, CC_B, scalar_le);
        x64_mov_rm(a, false, RAX, R15, GL_FEATURES);
        x64_test_ri(a, false, RAX, 2);
        x64_jcc(a, CC_E, scalar_le);

        x64_sub_ri(a, true, RSP, 64);
        x64_bind(a, avx2_page);
        a.code.append([0xc4, 0xc1, 0x79, 0x6e, 0xf0]); // vmovd xmm6, r8d (zeroes upper 224b)
        a.code.append([0xc4, 0xc1, 0x79, 0x6e, 0xf9]); // vmovd xmm7, r9d (zeroes upper 224b)
        x64_mov_ri32(a, RDI, 32);                      // 32 x 16 B per stream = 512 B x 8 = 4096 B
        x64_bind(a, avx2_inner);
        a.code.append([0xc5, 0xfa, 0x6f, 0x06]);                               // vmovdqu xmm0, [rsi]
        a.code.append([0xc4, 0xe3, 0x7d, 0x38, 0x86, 0x00, 0x08, 0x00, 0x00, 0x01]); // vinserti128 ymm0, ymm0, [rsi+2048], 1
        a.code.append([0xc5, 0xfa, 0x6f, 0x8e, 0x00, 0x02, 0x00, 0x00]);       // vmovdqu xmm1, [rsi+512]
        a.code.append([0xc4, 0xe3, 0x75, 0x38, 0x8e, 0x00, 0x0a, 0x00, 0x00, 0x01]); // vinserti128 ymm1, ymm1, [rsi+2560], 1
        a.code.append([0xc5, 0xfa, 0x6f, 0x96, 0x00, 0x04, 0x00, 0x00]);       // vmovdqu xmm2, [rsi+1024]
        a.code.append([0xc4, 0xe3, 0x6d, 0x38, 0x96, 0x00, 0x0c, 0x00, 0x00, 0x01]); // vinserti128 ymm2, ymm2, [rsi+3072], 1
        a.code.append([0xc5, 0xfa, 0x6f, 0x9e, 0x00, 0x06, 0x00, 0x00]);       // vmovdqu xmm3, [rsi+1536]
        a.code.append([0xc4, 0xe3, 0x65, 0x38, 0x9e, 0x00, 0x0e, 0x00, 0x00, 0x01]); // vinserti128 ymm3, ymm3, [rsi+3584], 1
        a.code.append([0xc5, 0xfd, 0x62, 0xe1]); // vpunpckldq ymm4, ymm0, ymm1
        a.code.append([0xc5, 0xfd, 0x6a, 0xc1]); // vpunpckhdq ymm0, ymm0, ymm1
        a.code.append([0xc5, 0xed, 0x62, 0xeb]); // vpunpckldq ymm5, ymm2, ymm3
        a.code.append([0xc5, 0xed, 0x6a, 0xd3]); // vpunpckhdq ymm2, ymm2, ymm3
        a.code.append([0xc5, 0xdd, 0x6c, 0xcd]); // vpunpcklqdq ymm1, ymm4, ymm5 (X0)
        a.code.append([0xc5, 0xdd, 0x6d, 0xdd]); // vpunpckhqdq ymm3, ymm4, ymm5 (Y0)
        a.code.append([0xc5, 0xfd, 0x6c, 0xe2]); // vpunpcklqdq ymm4, ymm0, ymm2 (X1)
        a.code.append([0xc5, 0xfd, 0x6d, 0xea]); // vpunpckhqdq ymm5, ymm0, ymm2 (Y1)
        a.code.append([0xc5, 0xcd, 0xfe, 0xf7]); // vpaddd ymm6, ymm6, ymm7
        a.code.append([0xc5, 0xcd, 0xfe, 0xf1]); // vpaddd ymm6, ymm6, ymm1
        a.code.append([0xc5, 0xc5, 0xfe, 0xfe]); // vpaddd ymm7, ymm7, ymm6
        a.code.append([0xc5, 0xc5, 0xfe, 0xfb]); // vpaddd ymm7, ymm7, ymm3
        a.code.append([0xc5, 0xcd, 0xfe, 0xf7]); // vpaddd ymm6, ymm6, ymm7
        a.code.append([0xc5, 0xcd, 0xfe, 0xf4]); // vpaddd ymm6, ymm6, ymm4
        a.code.append([0xc5, 0xc5, 0xfe, 0xfe]); // vpaddd ymm7, ymm7, ymm6
        a.code.append([0xc5, 0xc5, 0xfe, 0xfd]); // vpaddd ymm7, ymm7, ymm5
        x64_add_ri(a, true, RSI, 16);
        x64_sub_ri(a, true, RDI, 1);
        x64_jcc(a, CC_NE, avx2_inner);

        a.code.append([0xc5, 0xfe, 0x7f, 0x34, 0x24]);       // vmovdqu [rsp], ymm6
        a.code.append([0xc5, 0xfe, 0x7f, 0x7c, 0x24, 0x20]); // vmovdqu [rsp+32], ymm7
        x64_mov_rm(a, false, R8, RSP, 0);
        x64_mov_rm(a, false, R9, RSP, 32);
        x64_mov_ri32(a, RDI, 4);
        x64_bind(a, avx2_combine);
        a.code.append([0x41, 0x69, 0xc0, 0x1d, 0xa0, 0xcc, 0x9b]); // imul eax, r8d, 0x9bcca01d
        a.code.append([0x41, 0x69, 0xd1, 0xc5, 0x2a, 0xdf, 0xae]); // imul edx, r9d, 0xaedf2ac5
        x64_add_rr(a, false, RAX, RDX);
        a.code.append([0x03, 0x04, 0x3c]);                         // add eax, dword [rsp+rdi]
        a.code.append([0x45, 0x69, 0xc0, 0xc5, 0x2a, 0xdf, 0xae]); // imul r8d, r8d, 0xaedf2ac5
        a.code.append([0x45, 0x69, 0xc9, 0xe2, 0xca, 0xab, 0x4a]); // imul r9d, r9d, 0x4aabcae2
        x64_add_rr(a, false, R9, R8);
        a.code.append([0x44, 0x03, 0x4c, 0x3c, 0x20]);             // add r9d, dword [rsp+rdi+32]
        x64_mov_rr(a, false, R8, RAX);
        x64_add_ri(a, true, RDI, 4);
        x64_cmp_ri(a, true, RDI, 32);
        x64_jcc(a, CC_B, avx2_combine);

        x64_add_ri(a, true, RSI, 3584);
        x64_sub_ri(a, true, RCX, 4096);
        x64_cmp_ri(a, true, RCX, 4096);
        x64_jcc(a, CC_AE, avx2_page);
        a.code.append([0xc5, 0xf8, 0x77]);             // vzeroupper
        x64_add_ri(a, true, RSP, 64);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, pack);

        x64_bind(a, scalar_le);
        // Little-endian 4x unrolled (32 bytes/iter)
        x64_cmp_ri(a, true, RCX, 32);
        x64_jcc(a, CC_B, tail_le);
        x64_bind(a, loop_le32);
        for k in 0..4 {
            let d = (k * 8) as! i32;
            x64_mov_rm(a, false, RAX, RSI, d);
            x64_mov_rm(a, false, RDX, RSI, d + 4);
            x64_add_rr(a, false, R8, RAX);
            x64_add_rr(a, false, R8, R9);
            x64_add_rr(a, false, R9, RDX);
            x64_add_rr(a, false, R9, R8);
        }
        x64_add_ri(a, true, RSI, 32);
        x64_sub_ri(a, true, RCX, 32);
        x64_cmp_ri(a, true, RCX, 32);
        x64_jcc(a, CC_AE, loop_le32);

        x64_bind(a, tail_le);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, pack);
        x64_bind(a, tail_le_loop);
        x64_mov_rm(a, false, RAX, RSI, 0);
        x64_mov_rm(a, false, RDX, RSI, 4);
        x64_add_rr(a, false, R8, RAX);
        x64_add_rr(a, false, R8, R9);
        x64_add_rr(a, false, R9, RDX);
        x64_add_rr(a, false, R9, R8);
        x64_add_ri(a, true, RSI, 8);
        x64_sub_ri(a, true, RCX, 8);
        x64_jcc(a, CC_NE, tail_le_loop);
        x64_jmp(a, pack);

        // Big-endian (bswap32 per word)
        x64_bind(a, loop_be);
        x64_mov_rm(a, false, RAX, RSI, 0);
        a.code.append([0x0f, 0xc8]);        // bswap eax
        x64_mov_rm(a, false, RDX, RSI, 4);
        a.code.append([0x0f, 0xca]);        // bswap edx
        x64_add_rr(a, false, R8, RAX);
        x64_add_rr(a, false, R8, R9);
        x64_add_rr(a, false, R9, RDX);
        x64_add_rr(a, false, R9, R8);
        x64_add_ri(a, true, RSI, 8);
        x64_sub_ri(a, true, RCX, 8);
        x64_jcc(a, CC_NE, loop_be);

        x64_bind(a, pack);
        x64_shift_imm(a, true, 4, R9, 32);  // r9 <<= 32
        x64_mov_rr(a, true, RAX, R8);
        x64_alu_rr(a, true, 1, RAX, R9);    // rax |= r9
        host_return(a, 5, true);
        return;
    }

    if name == "gl_memeq" {
        // Non-secret byte equality: [RSP+32]=ap, [RSP+24]=al, [RSP+16]=bp, [RSP+8]=bl.
        // Returns 1 if equal, 0 otherwise. Never use for secret MACs/tags.
        let ret_zero = x64_new_label(a);
        let ret_zero_vzero = x64_new_label(a);
        let ret_one = x64_new_label(a);
        let done = x64_new_label(a);
        let cmp_avx2 = x64_new_label(a);
        let cmp_avx2_64 = x64_new_label(a);
        let cmp_avx2_done = x64_new_label(a);
        let cmp32 = x64_new_label(a);
        let cmp8 = x64_new_label(a);
        let cmp1 = x64_new_label(a);

        x64_mov_rm(a, true, RCX, RSP, 24);  // al
        x64_mov_rm(a, true, RDX, RSP, 8);   // bl
        x64_cmp_rr(a, true, RCX, RDX);
        x64_jcc(a, CC_NE, ret_zero);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, ret_one);
        x64_mov_rm(a, true, RSI, RSP, 32);  // ap
        x64_mov_rm(a, true, RDI, RSP, 16);  // bp
        host_range(a, RSI, RCX, fail);
        host_range(a, RDI, RCX, fail);
        x64_add_rr(a, true, RSI, R12);
        x64_add_rr(a, true, RDI, R12);
        x64_cmp_rr(a, true, RSI, RDI);
        x64_jcc(a, CC_E, ret_one);

        // CPUID-gated AVX2 128B/iter + 64B tail (bit 1 of ctx[1008]).
        x64_mov_rm(a, false, RAX, R15, GL_FEATURES);
        x64_test_ri(a, false, RAX, 2);
        x64_jcc(a, CC_E, cmp32);
        x64_cmp_ri(a, true, RCX, 128);
        x64_jcc(a, CC_B, cmp_avx2_64);
        x64_bind(a, cmp_avx2);
        a.code.append([0xc5, 0xfe, 0x6f, 0x06]);       // vmovdqu ymm0, [rsi]
        a.code.append([0xc5, 0xfe, 0x6f, 0x0f]);       // vmovdqu ymm1, [rdi]
        a.code.append([0xc5, 0xfd, 0x74, 0xc1]);       // vpcmpeqb ymm0, ymm0, ymm1
        a.code.append([0xc5, 0xfe, 0x6f, 0x56, 0x20]); // vmovdqu ymm2, [rsi+32]
        a.code.append([0xc5, 0xfe, 0x6f, 0x5f, 0x20]); // vmovdqu ymm3, [rdi+32]
        a.code.append([0xc5, 0xed, 0x74, 0xd3]);       // vpcmpeqb ymm2, ymm2, ymm3
        a.code.append([0xc5, 0xfe, 0x6f, 0x66, 0x40]); // vmovdqu ymm4, [rsi+64]
        a.code.append([0xc5, 0xfe, 0x6f, 0x6f, 0x40]); // vmovdqu ymm5, [rdi+64]
        a.code.append([0xc5, 0xdd, 0x74, 0xe5]);       // vpcmpeqb ymm4, ymm4, ymm5
        a.code.append([0xc5, 0xfe, 0x6f, 0x76, 0x60]); // vmovdqu ymm6, [rsi+96]
        a.code.append([0xc5, 0xfe, 0x6f, 0x7f, 0x60]); // vmovdqu ymm7, [rdi+96]
        a.code.append([0xc5, 0xcd, 0x74, 0xf7]);       // vpcmpeqb ymm6, ymm6, ymm7
        a.code.append([0xc5, 0xfd, 0xdb, 0xc2]);       // vpand ymm0, ymm0, ymm2
        a.code.append([0xc5, 0xdd, 0xdb, 0xe6]);       // vpand ymm4, ymm4, ymm6
        a.code.append([0xc5, 0xfd, 0xdb, 0xc4]);       // vpand ymm0, ymm0, ymm4
        a.code.append([0xc5, 0xfd, 0xd7, 0xc0]);       // vpmovmskb eax, ymm0
        x64_cmp_ri(a, false, RAX, -1);
        x64_jcc(a, CC_NE, ret_zero_vzero);
        x64_add_ri(a, true, RSI, 128);
        x64_add_ri(a, true, RDI, 128);
        x64_sub_ri(a, true, RCX, 128);
        x64_cmp_ri(a, true, RCX, 128);
        x64_jcc(a, CC_AE, cmp_avx2);

        x64_bind(a, cmp_avx2_64);
        x64_cmp_ri(a, true, RCX, 64);
        x64_jcc(a, CC_B, cmp_avx2_done);
        a.code.append([0xc5, 0xfe, 0x6f, 0x06]);
        a.code.append([0xc5, 0xfe, 0x6f, 0x0f]);
        a.code.append([0xc5, 0xfd, 0x74, 0xc1]);
        a.code.append([0xc5, 0xfe, 0x6f, 0x56, 0x20]);
        a.code.append([0xc5, 0xfe, 0x6f, 0x5f, 0x20]);
        a.code.append([0xc5, 0xed, 0x74, 0xd3]);
        a.code.append([0xc5, 0xfd, 0xdb, 0xc2]);
        a.code.append([0xc5, 0xfd, 0xd7, 0xc0]);
        x64_cmp_ri(a, false, RAX, -1);
        x64_jcc(a, CC_NE, ret_zero_vzero);
        x64_add_ri(a, true, RSI, 64);
        x64_add_ri(a, true, RDI, 64);
        x64_sub_ri(a, true, RCX, 64);
        x64_bind(a, cmp_avx2_done);
        a.code.append([0xc5, 0xf8, 0x77]);             // vzeroupper

        x64_bind(a, cmp32);
        x64_cmp_ri(a, true, RCX, 32);
        x64_jcc(a, CC_B, cmp8);
        x64_movdqu_rm(a, 0, RSI, 0);
        x64_movdqu_rm(a, 1, RDI, 0);
        x64_sse_op(a, 0x66, 0x74, 0, 1);    // pcmpeqb xmm0, xmm1
        x64_movdqu_rm(a, 2, RSI, 16);
        x64_movdqu_rm(a, 3, RDI, 16);
        x64_sse_op(a, 0x66, 0x74, 2, 3);    // pcmpeqb xmm2, xmm3
        x64_sse_op(a, 0x66, 0xdb, 0, 2);    // pand xmm0, xmm2
        x64_pmovmskb(a, RAX, 0);
        x64_cmp_ri(a, false, RAX, 0xffff);
        x64_jcc(a, CC_NE, ret_zero);
        x64_add_ri(a, true, RSI, 32);
        x64_add_ri(a, true, RDI, 32);
        x64_sub_ri(a, true, RCX, 32);
        x64_jmp(a, cmp32);

        x64_bind(a, cmp8);
        x64_cmp_ri(a, true, RCX, 8);
        x64_jcc(a, CC_B, cmp1);
        x64_mov_rm(a, true, RAX, RSI, 0);
        x64_mov_rm(a, true, RDX, RDI, 0);
        x64_cmp_rr(a, true, RAX, RDX);
        x64_jcc(a, CC_NE, ret_zero);
        x64_add_ri(a, true, RSI, 8);
        x64_add_ri(a, true, RDI, 8);
        x64_sub_ri(a, true, RCX, 8);
        x64_jmp(a, cmp8);

        x64_bind(a, cmp1);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, ret_one);
        x64_load_disp8_zx(a, RAX, RSI, 0);
        x64_load_disp8_zx(a, RDX, RDI, 0);
        x64_cmp_rr(a, false, RAX, RDX);
        x64_jcc(a, CC_NE, ret_zero);
        x64_add_ri(a, true, RSI, 1);
        x64_add_ri(a, true, RDI, 1);
        x64_sub_ri(a, true, RCX, 1);
        x64_jmp(a, cmp1);

        x64_bind(a, ret_zero_vzero);
        a.code.append([0xc5, 0xf8, 0x77]);             // vzeroupper
        x64_bind(a, ret_zero);
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);
        x64_bind(a, ret_one);
        x64_mov_ri32(a, RAX, 1);
        x64_bind(a, done);
        host_return(a, 4, true);
        return;
    }
}

// Inline CPUID-gated FMA3 directly inside x64_vreg for env::gs_mul_add / gs_mul_addf,
// keeping operands and results natively in XMM (VK_F64/VK_F32) with zero GPR roundtrips.
// Preserves exact IEEE-754 canonical quiet NaN and portable fallback when FMA3 is absent.
fn gl_vreg_fma(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    ip: i64,
    ins_end: i64,
    offsets: const i32[:],
    func_lbls: const i64[:],
    fidx: u32,
) -> bool, i64 {
    let idx = fidx as i64;
    if idx != a.gl_fma64_idx && idx != a.gl_fma32_idx { return false, ip; }
    // Verify the current module actually imports env::gs_mul_add[f] at fidx
    // so support modules (runner.wasm / numbers.wasm) compiled into the same
    // X64Asm are never matched by guest import indices.
    var imp_fn: i64 = 0;
    var matched_fma = false;
    for imp in m.imports {
        if imp.kind == wdec::ImportKindTag.Func || imp.kind == wdec::ImportKindTag.ExactFunc {
            if imp_fn == idx {
                matched_fma = gl_fma_binding(m, imp).len != 0;
                break;
            }
            imp_fn += 1;
        }
    }
    if !matched_fma { return false, ip; }
    let is_f64 = idx == a.gl_fma64_idx;

    let vz = vs_pop_float_raw(a, vs, offsets, is_f64);
    let vy = vs_pop_float_raw(a, vs, offsets, is_f64);
    let vx = vs_pop_float_raw(a, vs, offsets, is_f64);

    // Fuse `c = mul_add(a, b, c)` directly into the pinned float local register
    // when the next instruction is local.set/local.tee to the same local, removing
    // both SSE<->VEX movaps roundtrips from the loop-carried FMA dependency chain.
    var in_place = false;
    var in_place_tee = false;
    var in_place_local: u32 = 0;
    if vz.kind == VK_LOCAL && (vz.local_idx as i64) < vs.flocal_reg.len
        && vs.flocal_reg[vz.local_idx] >= 0 && ip + 1 < ins_end
        && (m.insns[ip + 1].opcode == 0x21 || m.insns[ip + 1].opcode == 0x22)
        && m.insns[ip + 1].a == vz.local_idx
        && !vs_local_below(vs, vz.local_idx, vs.stack.len) {
        in_place = true;
        in_place_tee = m.insns[ip + 1].opcode == 0x22;
        in_place_local = vz.local_idx;
    }

    let avoid_xy: u32 = (if vx.kind == VK_F32 || vx.kind == VK_F64 { vs_reg_bit(vx.reg) } else { 0 })
        | (if vy.kind == VK_F32 || vy.kind == VK_F64 { vs_reg_bit(vy.reg) } else { 0 });
    let dst_x = if in_place { vs.flocal_reg[in_place_local] as! u8 }
        else { vs_fval_to_xmm_rw(a, vs, offsets, vz, is_f64, avoid_xy) };
    let avoid_x: u32 = vs_reg_bit(dst_x) | (if vy.kind == VK_F32 || vy.kind == VK_F64 { vs_reg_bit(vy.reg) } else { 0 });
    let rx, rx_own = vs_fval_to_xmm_ro(a, vs, offsets, vx, is_f64, avoid_x);
    let ry, ry_own = vs_fval_to_xmm_ro(a, vs, offsets, vy, is_f64, vs_reg_bit(dst_x) | vs_reg_bit(rx));

    let tmp = vs_alloc_reg(a, vs, offsets, 0);
    let slow = x64_new_label(a);
    let nan_lbl = x64_new_label(a);
    let done = x64_new_label(a);

    x64_mov_rm(a, false, tmp, R15, GL_FEATURES);
    x64_test_ri(a, false, tmp, 1);
    x64_jcc(a, CC_E, slow);
    // vfmadd231s[d|s] dst_x, rx, ry  =>  dst_x = rx * ry + dst_x
    x64_vex_rrr(a, 2, 1, is_f64, 0xb9, dst_x, rx, ry);
    if is_f64 { x64_ucomisd(a, dst_x, dst_x); } else { x64_ucomiss(a, dst_x, dst_x); }
    x64_jcc(a, 0x0a, nan_lbl); // jp (NaN)
    x64_jmp(a, done);

    x64_bind(a, nan_lbl);
    if is_f64 {
        x64_movsd_rip(a, dst_x, x64_add_u64_rodata(a, 0x7ff8000000000000));
    } else {
        x64_movss_rip(a, dst_x, x64_add_u32_rodata(a, 0x7fc00000));
    }
    x64_jmp(a, done);

    // Cold fallback when host CPU lacks FMA3/OSXSAVE: pack (rx, ry, dst_x) into (XMM0, XMM1, XMM2)
    // and call the shared out-of-line slow helper (keeps hot loops tiny & straight-line!).
    let fma_slow_lbl = if is_f64 { a.gl_fma64_slow_lbl } else { a.gl_fma32_slow_lbl };
    x64_bind(a, slow);
    if fma_slow_lbl >= 0 {
        x64_sub_ri(a, true, RSP, 48);
        x64_movdqu_mr(a, RSP, 0, 0);
        x64_movdqu_mr(a, RSP, 16, 1);
        x64_movdqu_mr(a, RSP, 32, 2);
        // Move rx->XMM0, ry->XMM1, dst_x->XMM2 safely via stack temps (zero aliasing risk).
        x64_sub_ri(a, true, RSP, 48);
        x64_movdqu_mr(a, RSP, 0, rx);
        x64_movdqu_mr(a, RSP, 16, ry);
        x64_movdqu_mr(a, RSP, 32, dst_x);
        x64_movdqu_rm(a, 0, RSP, 0);
        x64_movdqu_rm(a, 1, RSP, 16);
        x64_movdqu_rm(a, 2, RSP, 32);
        x64_add_ri(a, true, RSP, 48);
        x64_call(a, fma_slow_lbl);
        if dst_x != 0 { x64_sse_op(a, 0, 0x28, dst_x, 0); }
        if dst_x != 0 { x64_movdqu_rm(a, 0, RSP, 0); }
        if dst_x != 1 { x64_movdqu_rm(a, 1, RSP, 16); }
        if dst_x != 2 { x64_movdqu_rm(a, 2, RSP, 32); }
        x64_add_ri(a, true, RSP, 48);
    } else {
        let save_regs: u8[10] = [RAX, RBX, RCX, RDX, RDI, RSI, R8, R9, R10, R11];
        for r in save_regs { x64_push(a, r); }
        x64_sub_ri(a, true, RSP, 16 * 16);
        for xi in 0..16 {
            x64_movdqu_mr(a, RSP, (xi * 16) as! i32, xi as! u8);
        }
        if is_f64 { x64_movq_gpr_xmm(a, RAX, rx); } else { x64_movd_gpr_xmm(a, RAX, rx); }
        x64_push(a, RAX);
        if is_f64 { x64_movq_gpr_xmm(a, RAX, ry); } else { x64_movd_gpr_xmm(a, RAX, ry); }
        x64_push(a, RAX);
        if is_f64 { x64_movq_gpr_xmm(a, RAX, dst_x); } else { x64_movd_gpr_xmm(a, RAX, dst_x); }
        x64_push(a, RAX);
        x64_call(a, func_lbls[fidx]);
        x64_pop(a, RAX);
        for xi in 0..16 {
            if (xi as! u8) != dst_x {
                x64_movdqu_rm(a, xi as! u8, RSP, (xi * 16) as! i32);
            }
        }
        x64_add_ri(a, true, RSP, 16 * 16);
        if is_f64 { x64_movq_xmm_gpr(a, dst_x, RAX); } else { x64_movd_xmm_gpr(a, dst_x, RAX); }
        var ri: i64 = 9;
        while ri >= 0 {
            x64_pop(a, save_regs[ri]);
            ri -= 1;
        }
    }

    x64_bind(a, done);
    vs_free_reg(vs, tmp);
    if rx_own { vs_free_xmm(vs, rx); }
    if ry_own { vs_free_xmm(vs, ry); }
    if in_place {
        if in_place_tee {
            vs.stack.push(VVal { kind: VK_LOCAL, local_idx: in_place_local, is64: is_f64, .. });
        }
        return true, ip + 2;
    }
    vs.stack.push(VVal { kind: if is_f64 { VK_F64 } else { VK_F32 }, reg: dst_x, is64: is_f64, .. });
    return true, ip + 1;
}

// Shared helpers for inline x64_vreg host-call lowering.
fn gl_match_env_import(
    m: const wdec::Module&,
    idx: i64,
    name: const u8[:],
    args_sig: const u8[:],
    ret_sig: const u8[:],
) -> bool {
    if idx < 0 || idx >= (m.imported_funcs as i64) || m.bytes.len == 0 { return false; }
    var imp_fn: i64 = 0;
    for imp in m.imports {
        if imp.kind == wdec::ImportKindTag.Func || imp.kind == wdec::ImportKindTag.ExactFunc {
            if imp_fn == idx {
                if (imp.module_span.end as i64) > m.bytes.len
                    || (imp.name_span.end as i64) > m.bytes.len { return false; }
                return wdec::mod_slice(m, imp.module_span) == "env"
                    && wdec::mod_slice(m, imp.name_span) == name
                    && gl_signature(m, imp.type_idx, args_sig, ret_sig);
            }
            imp_fn += 1;
        }
    }
    return false;
}

// Move up to 5 popped VVal arguments into fixed scratch registers without
// flushing unrelated gp_const locals, tracking both VK_REG and register-pinned
// VK_LOCAL sources (including volatile-pinned RDI/R11) in the
// parallel-move graph and breaking cycles via a free scratch register first.
fn gl_vreg_place_args(
    a: X64Asm&,
    vs: X64VState&,
    offsets: const i32[:],
    args: const VVal[:],
    dsts: const u8[:],
    n_args: i64,
    clobber_r11: bool,
) {
    vs_gpcache_evict_reg(a, vs, offsets, RAX);
    vs_gpcache_evict_reg(a, vs, offsets, RCX);
    vs_gpcache_evict_reg(a, vs, offsets, RDX);
    vs_gpcache_evict_reg(a, vs, offsets, RDI);
    if clobber_r11 { vs_gpcache_evict_reg(a, vs, offsets, R11); }

    var src_r: i8[5] = [-1, -1, -1, -1, -1];
    var done_m: bool[5] = [false, false, false, false, false];
    for i in 0..n_args {
        if args[i].kind == VK_REG {
            src_r[i] = args[i].reg as! i8;
            if args[i].reg == dsts[i] { done_m[i] = true; }
        } else if args[i].kind == VK_LOCAL && vs.local_reg[args[i].local_idx] >= 0 {
            let lr = vs.local_reg[args[i].local_idx];
            src_r[i] = lr;
            if lr == (dsts[i] as! i8) { done_m[i] = true; }
        } else {
            done_m[i] = true;
        }
    }
    let scratch_pool: u8[5] = [RAX, RCX, RDX, RDI, R11];
    let pool_n: i64 = if clobber_r11 { 5 } else { 4 };
    for _ in 0..16 {
        var all_done = true;
        for i in 0..n_args { if !done_m[i] { all_done = false; } }
        if all_done { break; }
        var moved = false;
        for i in 0..n_args {
            if done_m[i] { continue; }
            var busy = false;
            for j in 0..n_args {
                if !done_m[j] && src_r[j] == (dsts[i] as! i8) { busy = true; break; }
            }
            if !busy {
                x64_mov_rr(a, true, dsts[i], src_r[i] as! u8);
                src_r[i] = dsts[i] as! i8;
                done_m[i] = true;
                moved = true;
                break;
            }
        }
        if !moved {
            // Try breaking a cycle with any unused scratch register first.
            var free_r: i8 = -1;
            for pi in 0..pool_n {
                let cand = scratch_pool[pi] as! i8;
                var in_use = false;
                for j in 0..n_args {
                    if src_r[j] == cand { in_use = true; break; }
                }
                if !in_use { free_r = cand; break; }
            }
            // Only pick a source strictly inside a remaining cycle (src_r[i] == dsts[m]
            // for some !done_m[m]), never a callee-saved or already-placed register.
            for i in 0..n_args {
                if done_m[i] { continue; }
                var on_cycle = false;
                for m in 0..n_args {
                    if !done_m[m] && (dsts[m] as! i8) == src_r[i] { on_cycle = true; break; }
                }
                if !on_cycle { continue; }
                if free_r >= 0 {
                    x64_mov_rr(a, true, free_r as! u8, src_r[i] as! u8);
                    src_r[i] = free_r;
                } else {
                    let ra = src_r[i] as! u8;
                    let rb = dsts[i];
                    x64_rex(a, true, ra, 0, rb);
                    a.code.push(0x87);
                    x64_modrm_reg(a, ra, rb);
                    for j in 0..n_args {
                        if !done_m[j] && j != i {
                            if src_r[j] == (rb as! i8) {
                                src_r[j] = ra as! i8;
                                if ra == dsts[j] { done_m[j] = true; }
                            } else if src_r[j] == (ra as! i8) {
                                src_r[j] = rb as! i8;
                                if rb == dsts[j] { done_m[j] = true; }
                            }
                        }
                    }
                    src_r[i] = rb as! i8;
                    done_m[i] = true;
                }
                break;
            }
        }
    }
    for i in 0..n_args {
        if args[i].kind == VK_IMM {
            if args[i].imm == 0 { x64_xor_rr(a, false, dsts[i], dsts[i]); }
            else if args[i].imm <= 0x7fffffff { x64_mov_ri32(a, dsts[i], args[i].imm as! u32); }
            else { x64_mov_ri64(a, dsts[i], args[i].imm); }
        } else if args[i].kind == VK_LOCAL && vs.local_reg[args[i].local_idx] < 0 {
            vs_gpcache_flush_local(a, vs, offsets, args[i].local_idx);
            x64_mov_rm(a, true, dsts[i], RBP, vs_ldisp(vs, offsets, args[i].local_idx));
        }
    }
    vs.live_mask = 0;
}

// Inline env::gl_shared for constant op 2 (load_acquire), 3 (store_release), 4 (barrier).
// Uses the private mapping registry at [R15+1016] (with active-slot cache at reg+8..31,
// maintained on map/unmap and repopulated on cold miss) for a short hot path while
// enforcing the exact same token, generation, alignment, bounds, and writable checks.
// Context slots [R15+840..871] belong to gl_runtime().
fn gl_vreg_shared(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    func_lbls: const i64[:],
    fidx: u32,
) -> bool {
    let idx = fidx as i64;
    if vs.stack.len < 5 { return false; }
    let has_slow_lbl = a.gl_sload_slow_lbl >= 0 && a.gl_sstore_slow_lbl >= 0;
    if !has_slow_lbl && vs.xmm_live_mask != 0 { return false; }
    if has_slow_lbl && idx != a.gl_shared_idx { return false; }
    let op_v = vs.stack[vs.stack.len - 5];
    if op_v.kind != VK_IMM || op_v.imm < 2 || op_v.imm > 4 { return false; }
    let op_imm = op_v.imm;
    if !gl_match_env_import(m, idx, "gl_shared", "wwwww", "w") { return false; }

    // Spill any values below the 5 call arguments.
    if vs.stack.len > 5 { vs_spill_prefix(a, vs, offsets, vs.stack.len - 5); }

    let v_val = vs.stack.pop();
    let v_size = vs.stack.pop();
    let v_off = vs.stack.pop();
    let v_tok = vs.stack.pop();
    let _ = vs.stack.pop();

    if op_imm == 4 {
        vs_gpcache_evict_reg(a, vs, offsets, RAX);
        vs.live_mask = 0;
        a.code.append([0x0f, 0xae, 0xf0]); // mfence
        x64_xor_rr(a, false, RAX, RAX);
        vs.live_mask = vs_reg_bit(RAX);
        vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
        return true;
    }

    // Place needed arguments into fixed scratch registers: RDX=token, RCX=offset, R11=value.
    // Always evict R11 because the cold slow-path call clobbers all volatile registers.
    let n_args: i64 = if op_imm == 3 { 3 } else { 2 };
    var args: VVal[3] = [v_tok, v_off, v_val];
    let dsts: u8[3] = [RDX, RCX, R11];
    gl_vreg_place_args(a, vs, offsets, args, dsts, n_args, true);

    // Fast-path straight-line fallthrough; only call out-of-line slow stub on cache miss/error.
    // RDI is free here (inputs are RDX=token, RCX=offset, R11=value).
    let slow = x64_new_label(a);
    let done = x64_new_label(a);

    x64_mov_rm(a, true, RDI, R15, GL_REGISTRY);
    x64_test_rr(a, true, RDI, RDI);
    x64_jcc(a, CC_E, slow);
    x64_alu_rm(a, true, 0x3B, RDX, RDI, 8);
    x64_jcc(a, CC_NE, slow);
    x64_test_ri(a, false, RCX, 3);
    x64_jcc(a, CC_NE, slow);
    x64_mov_rm(a, false, RAX, RDI, if op_imm == 2 { 24 } else { 28 });
    x64_cmp_rr(a, true, RCX, RAX);
    x64_jcc(a, CC_AE, slow);
    if op_imm == 2 {
        x64_mov_rm(a, true, RDX, RDI, 16);
        x64_load_idx32(a, RAX, RDX, RCX);
        x64_jmp(a, done);
        x64_bind(a, slow);
        if has_slow_lbl {
            x64_call(a, a.gl_sload_slow_lbl);
        } else {
            x64_push(a, RSI);
            x64_push(a, R8);
            x64_push(a, R9);
            x64_push(a, R10);
            x64_sub_ri(a, true, RSP, 12 * 16);
            for xi in 4..16 { x64_movdqu_mr(a, RSP, ((xi - 4) * 16) as! i32, xi as! u8); }
            x64_mov_ri32(a, RAX, 2);
            x64_push(a, RAX);
            x64_push(a, RDX);
            x64_push(a, RCX);
            x64_xor_rr(a, false, RAX, RAX);
            x64_push(a, RAX);
            x64_push(a, RAX);
            x64_call(a, func_lbls[fidx]);
            x64_pop(a, RAX);
            for xi in 4..16 { x64_movdqu_rm(a, xi as! u8, RSP, ((xi - 4) * 16) as! i32); }
            x64_add_ri(a, true, RSP, 12 * 16);
            x64_pop(a, R10);
            x64_pop(a, R9);
            x64_pop(a, R8);
            x64_pop(a, RSI);
        }
    } else {
        let need_u32_chk = !(v_val.zext32 || v_val.ubound != 0
            || (v_val.kind == VK_IMM && v_val.imm <= 0xffffffff));
        if need_u32_chk {
            x64_mov_rr(a, false, RAX, R11);
            x64_cmp_rr(a, true, RAX, R11);
            x64_jcc(a, CC_NE, slow);
        }
        x64_mov_rm(a, true, RDX, RDI, 16);
        x64_store_idx32(a, RDX, RCX, R11);
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);
        x64_bind(a, slow);
        if has_slow_lbl {
            x64_call(a, a.gl_sstore_slow_lbl);
        } else {
            x64_push(a, RSI);
            x64_push(a, R8);
            x64_push(a, R9);
            x64_push(a, R10);
            x64_sub_ri(a, true, RSP, 12 * 16);
            for xi in 4..16 { x64_movdqu_mr(a, RSP, ((xi - 4) * 16) as! i32, xi as! u8); }
            x64_mov_ri32(a, RAX, 3);
            x64_push(a, RAX);
            x64_push(a, RDX);
            x64_push(a, RCX);
            x64_xor_rr(a, false, RAX, RAX);
            x64_push(a, RAX);
            x64_push(a, R11);
            x64_call(a, func_lbls[fidx]);
            x64_pop(a, RAX);
            for xi in 4..16 { x64_movdqu_rm(a, xi as! u8, RSP, ((xi - 4) * 16) as! i32); }
            x64_add_ri(a, true, RSP, 12 * 16);
            x64_pop(a, R10);
            x64_pop(a, R9);
            x64_pop(a, R8);
            x64_pop(a, RSI);
        }
    }
    x64_bind(a, done);
    vs.live_mask = vs_reg_bit(RAX);
    vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
    return true;
}

// Fast register-ABI call (and inline small <=128B copy) for env::gl_region_copy inside x64_vreg.
// Avoids spilling pinned locals (R8, R9, R10, RSI) and Wasm stack pushes/pops.
fn gl_vreg_region_copy(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    func_lbls: const i64[:],
    fidx: u32,
) -> bool {
    if vs.xmm_live_mask != 0 || vs.stack.len < 5 { return false; }
    let has_rcopy = a.gl_rcopy_lbl >= 0;
    let v_wr_peek = vs.stack[vs.stack.len - 1];
    // In parallel workers (no cross-chunk gl_rcopy_lbl), only inline constant
    // read/write paths that benefit from the inline <=128B fast path.
    if !has_rcopy && !(v_wr_peek.kind == VK_IMM && (v_wr_peek.imm == 0 || v_wr_peek.imm == 1)) {
        return false;
    }
    if !gl_match_env_import(m, fidx as i64, "gl_region_copy", "wwwww", "w") { return false; }

    if vs.stack.len > 5 { vs_spill_prefix(a, vs, offsets, vs.stack.len - 5); }

    let v_write = vs.stack.pop();
    let v_off = vs.stack.pop();
    let v_tok = vs.stack.pop();
    let v_size = vs.stack.pop();
    let v_ptr = vs.stack.pop();

    var args: VVal[5] = [v_ptr, v_size, v_tok, v_off, v_write];
    let dsts: u8[5] = [RAX, RCX, RDX, RDI, R11];
    gl_vreg_place_args(a, vs, offsets, args, dsts, 5, true);

    // Inline constant small copy (1..128 bytes) directly via active-region cache + SSE2 XMM0..XMM3
    // with zero call/ret, push/pop, or vzeroupper overhead; any miss/error/trap falls back to gl_rcopy_lbl.
    if v_size.kind == VK_IMM && v_size.imm >= 1 && v_size.imm <= 128
        && v_write.kind == VK_IMM && (v_write.imm == 0 || v_write.imm == 1) {
        let sz = v_size.imm as i32;
        let is_wr = v_write.imm == 1;
        let slow = x64_new_label(a);
        let done = x64_new_label(a);
        // RAX=ptr, RCX=size (const sz), RDX=token, RDI=offset, R11=write (const is_wr).
        // Use RCX for reg table base on fast path; restore RCX=sz and R11=is_wr on slow fallback.
        x64_mov_rm(a, true, RCX, R15, GL_REGISTRY);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, slow);
        x64_alu_rm(a, true, 0x3B, RDX, RCX, 8);
        x64_jcc(a, CC_NE, slow);
        x64_mov_rm(a, false, R11, RCX, if is_wr { 28 } else { 24 });
        x64_sub_ri(a, true, R11, sz);
        x64_jcc(a, CC_B, slow);
        x64_cmp_rr(a, true, RDI, R11);
        x64_jcc(a, CC_A, slow);
        // Overflow-proof guest buffer check: [RAX, RAX+sz] <= R13
        x64_mov_rr(a, true, R11, R13);
        x64_sub_ri(a, true, R11, sz);
        x64_jcc(a, CC_B, slow);
        x64_cmp_rr(a, true, RAX, R11);
        x64_jcc(a, CC_A, slow);

        // Compute addresses in scratch regs: RAX=guest_addr, RDI=shm_addr.
        x64_add_rr(a, true, RAX, R12);
        x64_alu_rm(a, true, 0x03, RDI, RCX, 16);
        let src_reg = if is_wr { RAX } else { RDI };
        let dst_reg = if is_wr { RDI } else { RAX };
        var off: i32 = 0;
        while off + 64 <= sz {
            x64_movdqu_rm(a, 0, src_reg, off);
            x64_movdqu_rm(a, 1, src_reg, off + 16);
            x64_movdqu_rm(a, 2, src_reg, off + 32);
            x64_movdqu_rm(a, 3, src_reg, off + 48);
            x64_movdqu_mr(a, dst_reg, off, 0);
            x64_movdqu_mr(a, dst_reg, off + 16, 1);
            x64_movdqu_mr(a, dst_reg, off + 32, 2);
            x64_movdqu_mr(a, dst_reg, off + 48, 3);
            off += 64;
        }
        while off + 16 <= sz {
            x64_movdqu_rm(a, 0, src_reg, off);
            x64_movdqu_mr(a, dst_reg, off, 0);
            off += 16;
        }
        if off + 8 <= sz {
            x64_mov_rm(a, true, RCX, src_reg, off);
            x64_mov_mr(a, true, dst_reg, off, RCX);
            off += 8;
        }
        if off + 4 <= sz {
            x64_mov_rm(a, false, RCX, src_reg, off);
            x64_mov_mr(a, false, dst_reg, off, RCX);
            off += 4;
        }
        while off < sz {
            x64_load_disp8_zx(a, RCX, src_reg, off);
            x64_store_disp8(a, dst_reg, off, RCX);
            off += 1;
        }
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);

        x64_bind(a, slow);
        // Restore RCX=sz and R11=write (were used as scratch) before fallback.
        x64_mov_ri32(a, RCX, sz as! u32);
        if is_wr { x64_mov_ri32(a, R11, 1); } else { x64_xor_rr(a, false, R11, R11); }
        if has_rcopy {
            x64_call(a, a.gl_rcopy_lbl);
        } else {
            x64_push(a, RSI);
            x64_push(a, R8);
            x64_push(a, R9);
            x64_push(a, R10);
            x64_sub_ri(a, true, RSP, 12 * 16);
            for xi in 4..16 { x64_movdqu_mr(a, RSP, ((xi - 4) * 16) as! i32, xi as! u8); }
            x64_push(a, RAX);
            x64_push(a, RCX);
            x64_push(a, RDX);
            x64_push(a, RDI);
            x64_push(a, R11);
            x64_call(a, func_lbls[fidx]);
            x64_pop(a, RAX);
            for xi in 4..16 { x64_movdqu_rm(a, xi as! u8, RSP, ((xi - 4) * 16) as! i32); }
            x64_add_ri(a, true, RSP, 12 * 16);
            x64_pop(a, R10);
            x64_pop(a, R9);
            x64_pop(a, R8);
            x64_pop(a, RSI);
        }
        x64_bind(a, done);
        vs.live_mask = vs_reg_bit(RAX);
        vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
        return true;
    }

    // Inline dynamic-size 64..128B read_region (write==0) using zero-loop
    // overlapping SSE2; slices packed through v128 arrive with VK_REG size.
    if v_write.kind == VK_IMM && v_write.imm == 0 {
        let slow_tok = x64_new_label(a);
        let slow = x64_new_label(a);
        let gt96 = x64_new_label(a);
        let done = x64_new_label(a);
        x64_mov_rr(a, true, R11, RCX);
        x64_sub_ri(a, true, R11, 64);
        x64_cmp_ri(a, true, R11, 64);
        x64_jcc(a, CC_A, slow);
        x64_mov_rm(a, true, R11, R15, GL_REGISTRY);
        x64_test_rr(a, true, R11, R11);
        x64_jcc(a, CC_E, slow);
        x64_alu_rm(a, true, 0x3B, RDX, R11, 8);
        x64_jcc(a, CC_NE, slow);
        x64_mov_rm(a, false, RDX, R11, 24);
        x64_sub_rr(a, true, RDX, RCX);
        x64_jcc(a, CC_B, slow_tok);
        x64_cmp_rr(a, true, RDI, RDX);
        x64_jcc(a, CC_A, slow_tok);
        x64_mov_rr(a, true, RDX, R13);
        x64_sub_rr(a, true, RDX, RCX);
        x64_jcc(a, CC_B, slow_tok);
        x64_cmp_rr(a, true, RAX, RDX);
        x64_jcc(a, CC_A, slow_tok);

        x64_add_rr(a, true, RAX, R12);
        x64_alu_rm(a, true, 0x03, RDI, R11, 16);
        x64_movdqu_rm(a, 0, RDI, 0);
        x64_movdqu_rm(a, 1, RDI, 16);
        x64_movdqu_rm(a, 2, RDI, 32);
        x64_movdqu_rm(a, 3, RDI, 48);
        x64_movdqu_mr(a, RAX, 0, 0);
        x64_movdqu_mr(a, RAX, 16, 1);
        x64_movdqu_mr(a, RAX, 32, 2);
        x64_movdqu_mr(a, RAX, 48, 3);
        x64_cmp_ri(a, true, RCX, 96);
        x64_jcc(a, CC_A, gt96);
        x64_movdqu_idx_d(a, 0, RDI, RCX, -32);
        x64_movdqu_idx_d(a, 1, RDI, RCX, -16);
        x64_movdqu_store_idx_d(a, RAX, RCX, 0, -32);
        x64_movdqu_store_idx_d(a, RAX, RCX, 1, -16);
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);
        x64_bind(a, gt96);
        x64_movdqu_idx_d(a, 0, RDI, RCX, -64);
        x64_movdqu_idx_d(a, 1, RDI, RCX, -48);
        x64_movdqu_idx_d(a, 2, RDI, RCX, -32);
        x64_movdqu_idx_d(a, 3, RDI, RCX, -16);
        x64_movdqu_store_idx_d(a, RAX, RCX, 0, -64);
        x64_movdqu_store_idx_d(a, RAX, RCX, 1, -48);
        x64_movdqu_store_idx_d(a, RAX, RCX, 2, -32);
        x64_movdqu_store_idx_d(a, RAX, RCX, 3, -16);
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);

        x64_bind(a, slow_tok);
        x64_mov_rm(a, true, RDX, R11, 8);
        x64_bind(a, slow);
        x64_xor_rr(a, false, R11, R11);
        if has_rcopy {
            x64_call(a, a.gl_rcopy_lbl);
        } else {
            x64_push(a, RSI);
            x64_push(a, R8);
            x64_push(a, R9);
            x64_push(a, R10);
            x64_sub_ri(a, true, RSP, 12 * 16);
            for xi in 4..16 { x64_movdqu_mr(a, RSP, ((xi - 4) * 16) as! i32, xi as! u8); }
            x64_push(a, RAX);
            x64_push(a, RCX);
            x64_push(a, RDX);
            x64_push(a, RDI);
            x64_push(a, R11);
            x64_call(a, func_lbls[fidx]);
            x64_pop(a, RAX);
            for xi in 4..16 { x64_movdqu_rm(a, xi as! u8, RSP, ((xi - 4) * 16) as! i32); }
            x64_add_ri(a, true, RSP, 12 * 16);
            x64_pop(a, R10);
            x64_pop(a, R9);
            x64_pop(a, R8);
            x64_pop(a, RSI);
        }
        x64_bind(a, done);
        vs.live_mask = vs_reg_bit(RAX);
        vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
        return true;
    }

    if has_rcopy {
        x64_call(a, a.gl_rcopy_lbl);
    } else {
        x64_push(a, RSI);
        x64_push(a, R8);
        x64_push(a, R9);
        x64_push(a, R10);
        x64_sub_ri(a, true, RSP, 12 * 16);
        for xi in 4..16 { x64_movdqu_mr(a, RSP, ((xi - 4) * 16) as! i32, xi as! u8); }
        x64_push(a, RAX);
        x64_push(a, RCX);
        x64_push(a, RDX);
        x64_push(a, RDI);
        x64_push(a, R11);
        x64_call(a, func_lbls[fidx]);
        x64_pop(a, RAX);
        for xi in 4..16 { x64_movdqu_rm(a, xi as! u8, RSP, ((xi - 4) * 16) as! i32); }
        x64_add_ri(a, true, RSP, 12 * 16);
        x64_pop(a, R10);
        x64_pop(a, R9);
        x64_pop(a, R8);
        x64_pop(a, RSI);
    }
    vs.live_mask = vs_reg_bit(RAX);
    vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
    return true;
}

// Inline env::wt_socket(POLL=9, fd, timeout_ms, ptr, size) directly inside x64_vreg.
// Saves 5-arg Wasm stack frame + stub call/ret overhead on every poll syscall.
fn gl_vreg_poll(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    func_lbls: const i64[:],
    fidx: u32,
) -> bool {
    let idx = fidx as i64;
    if vs.stack.len < 5 { return false; }
    if a.gl_socket_idx >= 0 && idx != a.gl_socket_idx { return false; }
    let op_v = vs.stack[vs.stack.len - 5];
    if op_v.kind != VK_IMM || op_v.imm != 9 { return false; }
    if !gl_match_env_import(m, idx, "wt_socket", "wwwww", "w") { return false; }

    if vs.stack.len > 5 { vs_spill_prefix(a, vs, offsets, vs.stack.len - 5); }

    let v_size = vs.stack.pop();
    let v_ptr = vs.stack.pop();
    let v_timeout = vs.stack.pop();
    let _ = vs.stack.pop(); // fd (unused by POLL)
    let _ = vs.stack.pop(); // op == 9

    var args: VVal[3] = [v_ptr, v_size, v_timeout];
    let dsts: u8[3] = [RDI, RCX, RDX];
    gl_vreg_place_args(a, vs, offsets, args, dsts, 3, true);

    let ret_einval = x64_new_label(a);
    let trap_stub = x64_new_label(a);
    let done = x64_new_label(a);

    x64_test_rr(a, true, RCX, RCX);
    x64_jcc(a, CC_L, ret_einval);
    x64_test_ri(a, false, RCX, 7);
    x64_jcc(a, CC_NE, ret_einval);
    // Overflow-proof guest slice check: [RDI, RDI+RCX] <= R13.
    x64_mov_rr(a, true, RAX, RDI);
    x64_add_rr(a, true, RAX, RCX);
    x64_jcc(a, CC_B, trap_stub);
    x64_cmp_rr(a, true, RAX, R13);
    x64_jcc(a, CC_A, trap_stub);

    x64_push(a, RSI); // RSI is in VS_PIN_REGS!
    x64_add_rr(a, true, RDI, R12);
    x64_mov_rr(a, true, RSI, RCX);
    x64_shift_imm(a, true, 5, RSI, 3); // nfds = size / 8
    x64_mov_ri32(a, RAX, 7);           // poll
    x64_syscall(a);
    x64_pop(a, RSI);
    x64_jmp(a, done);

    x64_bind(a, ret_einval);
    x64_mov_ri64(a, RAX, 0xffffffffffffffea);
    x64_jmp(a, done);

    // Delegate out-of-bounds trap cleanly to the standard wt_socket stub.
    x64_bind(a, trap_stub);
    x64_mov_ri32(a, RAX, 9);
    x64_push(a, RAX);
    x64_xor_rr(a, false, RAX, RAX);
    x64_push(a, RAX);
    x64_push(a, RDX);
    x64_push(a, RDI);
    x64_push(a, RCX);
    x64_call(a, func_lbls[fidx]);
    x64_pop(a, RAX);

    x64_bind(a, done);
    vs.live_mask = vs_reg_bit(RAX);
    vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
    return true;
}

// Inline env::gl_ofd(fd, start, size, op) for constant F_OFD_SETLK ops (0..2).
// Preserves all pinned registers (R8..R10, XMM4..XMM15) and skips stub call/ret.
fn gl_vreg_ofd(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    fidx: u32,
) -> bool {
    if vs.stack.len < 4 { return false; }
    let op_v = vs.stack[vs.stack.len - 1];
    if op_v.kind != VK_IMM || op_v.imm > 2 { return false; }
    if !gl_match_env_import(m, fidx as i64, "gl_ofd", "wwww", "w") { return false; }

    let op_imm = op_v.imm as! i32;
    if vs.stack.len > 4 { vs_spill_prefix(a, vs, offsets, vs.stack.len - 4); }

    let _ = vs.stack.pop(); // op (0..2)
    let v_size = vs.stack.pop();
    let v_start = vs.stack.pop();
    let v_fd = vs.stack.pop();

    var args: VVal[3] = [v_fd, v_start, v_size];
    let dsts: u8[3] = [RDI, RCX, R11];
    gl_vreg_place_args(a, vs, offsets, args, dsts, 3, true);

    let ret_ebadf = x64_new_label(a);
    let ret_einval = x64_new_label(a);
    let done = x64_new_label(a);

    x64_test_rr(a, true, RDI, RDI);
    x64_jcc(a, CC_L, ret_ebadf);
    x64_cmp_ri(a, true, RDI, 2147483647);
    x64_jcc(a, CC_G, ret_ebadf);
    x64_test_rr(a, true, RCX, RCX);
    x64_jcc(a, CC_L, ret_einval);
    x64_test_rr(a, true, R11, R11);
    x64_jcc(a, CC_LE, ret_einval);
    x64_mov_ri64(a, RAX, 9223372036854775807);
    x64_sub_rr(a, true, RAX, R11);
    x64_cmp_rr(a, true, RCX, RAX);
    x64_jcc(a, CC_G, ret_einval);

    x64_push(a, RSI);
    x64_sub_ri(a, true, RSP, 32);
    x64_mov_mi32(a, true, RSP, 0, op_imm);
    x64_mov_mr(a, true, RSP, 8, RCX);
    x64_mov_mr(a, true, RSP, 16, R11);
    x64_mov_mi32(a, true, RSP, 24, 0);
    x64_mov_ri32(a, RSI, 37); // F_OFD_SETLK
    x64_mov_rr(a, true, RDX, RSP);
    x64_mov_ri32(a, RAX, 72); // fcntl
    x64_syscall(a);
    x64_add_ri(a, true, RSP, 32);
    x64_pop(a, RSI);
    x64_jmp(a, done);

    x64_bind(a, ret_ebadf);
    x64_mov_ri64(a, RAX, 0xfffffffffffffff7);
    x64_jmp(a, done);
    x64_bind(a, ret_einval);
    x64_mov_ri64(a, RAX, 0xffffffffffffffea);
    x64_bind(a, done);

    vs.live_mask = vs_reg_bit(RAX);
    vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
    return true;
}

// Inline env::wt_read(op=0 pread64) and env::wt_write(op=0 pwrite64) inside x64_vreg.
// Preserves the exact 4096-byte per-call write chunk contract and OOB trap behavior.
fn gl_vreg_rw(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    func_lbls: const i64[:],
    fidx: u32,
) -> bool {
    if vs.stack.len < 5 { return false; }
    let op_v = vs.stack[vs.stack.len - 1];
    if op_v.kind != VK_IMM || op_v.imm != 0 { return false; }
    let idx = fidx as i64;
    let is_rd = gl_match_env_import(m, idx, "wt_read", "wwwww", "w");
    let is_wr = !is_rd && gl_match_env_import(m, idx, "wt_write", "wwwww", "w");
    if !is_rd && !is_wr { return false; }

    if vs.stack.len > 5 { vs_spill_prefix(a, vs, offsets, vs.stack.len - 5); }

    let _ = vs.stack.pop(); // op == 0
    let v_off = vs.stack.pop();
    let v_fd = vs.stack.pop();
    let v_size = vs.stack.pop();
    let v_ptr = vs.stack.pop();

    var args: VVal[4] = [v_ptr, v_size, v_fd, v_off];
    let dsts: u8[4] = [RAX, RDX, RDI, RCX];
    gl_vreg_place_args(a, vs, offsets, args, dsts, 4, true);

    let trap_stub = x64_new_label(a);
    let done = x64_new_label(a);

    // Overflow-proof guest buffer check: [RAX, RAX+RDX] <= R13.
    x64_mov_rr(a, true, R11, RAX);
    x64_add_rr(a, true, R11, RDX);
    x64_jcc(a, CC_B, trap_stub);
    x64_cmp_rr(a, true, R11, R13);
    x64_jcc(a, CC_A, trap_stub);

    if is_wr {
        let write_ok = x64_new_label(a);
        x64_cmp_ri(a, true, RDX, 4096);
        x64_jcc(a, CC_BE, write_ok);
        x64_mov_ri32(a, RDX, 4096);
        x64_bind(a, write_ok);
    }

    x64_push(a, RSI);
    x64_push(a, R10);
    x64_mov_rr(a, true, RSI, RAX);
    x64_add_rr(a, true, RSI, R12);
    x64_mov_rr(a, true, R10, RCX);
    x64_mov_ri32(a, RAX, if is_rd { 17 } else { 18 }); // pread64 / pwrite64
    x64_syscall(a);
    x64_pop(a, R10);
    x64_pop(a, RSI);
    x64_jmp(a, done);

    // Delegate OOB trap cleanly to the standard wt_read / wt_write stub.
    x64_bind(a, trap_stub);
    x64_push(a, RAX);
    x64_push(a, RDX);
    x64_push(a, RDI);
    x64_push(a, RCX);
    x64_xor_rr(a, false, R11, R11);
    x64_push(a, R11);
    x64_call(a, func_lbls[fidx]);
    x64_pop(a, RAX);

    x64_bind(a, done);
    vs.live_mask = vs_reg_bit(RAX);
    vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
    return true;
}

// Inline env::wt_send and env::wt_recv inside x64_vreg for connected sockets
// (addr_len == 0). Falls back cleanly (preserving all pinned regs) for UDP or OOB.
fn gl_vreg_net(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    func_lbls: const i64[:],
    fidx: u32,
) -> bool {
    if vs.xmm_live_mask != 0 || vs.stack.len < 5 { return false; }
    let idx = fidx as i64;
    let is_send = gl_match_env_import(m, idx, "wt_send", "wwwww", "w");
    let is_recv = !is_send && gl_match_env_import(m, idx, "wt_recv", "wwwww", "w");
    if !is_send && !is_recv { return false; }

    if vs.stack.len > 5 { vs_spill_prefix(a, vs, offsets, vs.stack.len - 5); }

    let v_alen = vs.stack.pop();
    let v_addr = vs.stack.pop();
    let v_size = vs.stack.pop();
    let v_ptr = vs.stack.pop();
    let v_fd = vs.stack.pop();

    var args: VVal[5] = [v_fd, v_ptr, v_size, v_addr, v_alen];
    let dsts: u8[5] = [RDI, RAX, RDX, RCX, R11];
    gl_vreg_place_args(a, vs, offsets, args, dsts, 5, true);

    let udp_fallback = x64_new_label(a);
    let trap_stub = x64_new_label(a);
    let done = x64_new_label(a);

    x64_test_rr(a, true, R11, R11);
    x64_jcc(a, CC_NE, udp_fallback);
    // Overflow-proof guest buffer check: [RAX, RAX+RDX] <= R13.
    x64_mov_rr(a, true, R11, RAX);
    x64_add_rr(a, true, R11, RDX);
    x64_jcc(a, CC_B, trap_stub);
    x64_cmp_rr(a, true, R11, R13);
    x64_jcc(a, CC_A, trap_stub);

    x64_push(a, RSI);
    x64_push(a, R8);
    x64_push(a, R9);
    x64_push(a, R10);
    x64_mov_rr(a, true, RSI, RAX);
    x64_add_rr(a, true, RSI, R12);
    if is_send { x64_mov_ri32(a, R10, 0x4000); } // MSG_NOSIGNAL
    else { x64_xor_rr(a, false, R10, R10); }
    x64_xor_rr(a, false, R8, R8);
    x64_xor_rr(a, false, R9, R9);
    x64_mov_ri32(a, RAX, if is_send { 44 } else { 45 }); // sendto / recvfrom
    x64_syscall(a);
    x64_pop(a, R10);
    x64_pop(a, R9);
    x64_pop(a, R8);
    x64_pop(a, RSI);
    x64_jmp(a, done);

    // Delegate out-of-bounds trap cleanly with exact addr_len == 0.
    x64_bind(a, trap_stub);
    x64_xor_rr(a, false, R11, R11);

    // Cold fallback for addr_len != 0 (UDP) or OOB trap, preserving pinned regs.
    x64_bind(a, udp_fallback);
    x64_push(a, RSI);
    x64_push(a, R8);
    x64_push(a, R9);
    x64_push(a, R10);
    x64_sub_ri(a, true, RSP, 12 * 16);
    for xi in 4..16 {
        x64_movdqu_mr(a, RSP, ((xi - 4) * 16) as! i32, xi as! u8);
    }
    x64_push(a, RDI);
    x64_push(a, RAX);
    x64_push(a, RDX);
    x64_push(a, RCX);
    x64_push(a, R11);
    x64_call(a, func_lbls[fidx]);
    x64_pop(a, RAX);
    for xi in 4..16 {
        x64_movdqu_rm(a, xi as! u8, RSP, ((xi - 4) * 16) as! i32);
    }
    x64_add_ri(a, true, RSP, 12 * 16);
    x64_pop(a, R10);
    x64_pop(a, R9);
    x64_pop(a, R8);
    x64_pop(a, RSI);

    x64_bind(a, done);
    vs.live_mask = vs_reg_bit(RAX);
    vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
    return true;
}

// Whether a function calls the host itself, so that gl_vreg_step can matter.
fn gl_calls_host(m: const wdec::Module&, bi: i64) -> bool {
    let body = m.bodies[bi];
    for ip in body.insns_start..body.insns_start + body.insns_len {
        if m.insns[ip].opcode == 0x10 && m.insns[ip].a < m.imported_funcs { return true; }
    }
    return false;
}

fn gl_vreg_step(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    ip: i64,
    ins_end: i64,
    offsets: const i32[:],
    func_lbls: const i64[:],
) -> bool, i64 {
    let ins = m.insns[ip];
    if ins.opcode == 0x10 {
        let fma_ok, fma_next = gl_vreg_fma(a, vs, m, ip, ins_end, offsets, func_lbls, ins.a);
        if fma_ok { return true, fma_next; }
        if gl_vreg_shared(a, vs, m, offsets, func_lbls, ins.a) { return true, ip + 1; }
        if gl_vreg_region_copy(a, vs, m, offsets, func_lbls, ins.a) { return true, ip + 1; }
        if gl_vreg_poll(a, vs, m, offsets, func_lbls, ins.a) { return true, ip + 1; }
        if gl_vreg_ofd(a, vs, m, offsets, ins.a) { return true, ip + 1; }
        if gl_vreg_rw(a, vs, m, offsets, func_lbls, ins.a) { return true, ip + 1; }
        if gl_vreg_net(a, vs, m, offsets, func_lbls, ins.a) { return true, ip + 1; }
    }
    return false, ip;
}
