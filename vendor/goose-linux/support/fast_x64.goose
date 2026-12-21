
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
    x64_mov_mi32(a, true, R15, 1008, 0);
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
    x64_mov_mr(a, true, R15, 1008, R10);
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
        x64_mov_rm(a, false, RAX, R15, 1008);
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
        x64_mov_rm(a, true, RDI, R15, 1016);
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

        x64_push(a, RSI);
        x64_push(a, R8);
        x64_mov_rr(a, true, R8, RAX);        // R8 = ptr

        x64_mov_rm(a, true, RSI, R15, 1016); // reg table
        x64_test_rr(a, true, RSI, RSI);
        x64_jcc(a, CC_E, ret_ebadf);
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
        x64_mov_rm(a, false, RAX, R15, 1008);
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
        x64_mov_rm(a, false, RAX, R15, 1008);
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

// Local copy of x64_vreg's float popper so support/fast_x64.goose builds cleanly
// against both wtime v0.18.4 and the older pinned native_build.py wtime revision.
fn gl_vs_pop_float(a: X64Asm&, vs: X64VState&, offsets: const i32[:], x: u8, wide: bool) {
    let v = vs_pop_raw(a, vs, offsets);
    let r, owned = vs_vval_to_readonly(a, vs, offsets, v, wide);
    if wide { x64_movq_xmm_gpr(a, x, r); }
    else { x64_movd_xmm_gpr(a, x, r); }
    if owned { vs_free_reg(vs, r); }
}

// Inline CPUID-gated FMA3 directly inside x64_vreg for env::gs_mul_add / gs_mul_addf.
// Preserves exact IEEE-754 canonical quiet NaN and portable fallback when FMA3 is absent.
fn gl_vreg_fma(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    func_lbls: const i64[:],
    fidx: u32,
) -> bool {
    if vs.xmm_live_mask != 0 || vs.xmm_pinned_mask != 0 { return false; }
    let idx = fidx as i64;
    if idx != a.gl_fma64_idx && idx != a.gl_fma32_idx { return false; }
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
    if !matched_fma { return false; }
    let is_f64 = idx == a.gl_fma64_idx;
    // Pop z, y, x directly into XMM2, XMM1, XMM0 using the float popper.
    gl_vs_pop_float(a, vs, offsets, 2, is_f64);
    gl_vs_pop_float(a, vs, offsets, 1, is_f64);
    gl_vs_pop_float(a, vs, offsets, 0, is_f64);

    let dst = vs_alloc_reg(a, vs, offsets, 0);
    let slow = x64_new_label(a);
    let nan_lbl = x64_new_label(a);
    let done = x64_new_label(a);

    x64_mov_rm(a, false, dst, R15, 1008);
    x64_test_ri(a, false, dst, 1);
    x64_jcc(a, CC_E, slow);
    x64_vex_rrr(a, 2, 1, is_f64, 0xa9, 0, 1, 2); // vfmadd213s[d|s] xmm0, xmm1, xmm2
    if is_f64 { x64_ucomisd(a, 0, 0); } else { x64_ucomiss(a, 0, 0); }
    x64_jcc(a, 0x0a, nan_lbl); // jp (NaN)
    if is_f64 { x64_movq_gpr_xmm(a, dst, 0); } else { x64_movd_gpr_xmm(a, dst, 0); }
    x64_jmp(a, done);

    x64_bind(a, nan_lbl);
    if is_f64 { x64_mov_ri64(a, dst, 0x7ff8000000000000); }
    else { x64_mov_ri32(a, dst, 0x7fc00000); }
    x64_jmp(a, done);

    // Cold fallback when host CPU lacks FMA3/OSXSAVE: preserve all volatile GPRs
    // and any active write-back vcache XMM registers across the portable stub call.
    x64_bind(a, slow);
    let save_regs: u8[10] = [RAX, RBX, RCX, RDX, RDI, RSI, R8, R9, R10, R11];
    for r in save_regs {
        if r != dst { x64_push(a, r); }
    }
    var saved_vc: i32 = 0;
    for vi in 0..vs.vcache_count {
        if vs.vcache_locals[vi] >= 0 { saved_vc += 1; }
    }
    if saved_vc > 0 {
        x64_sub_ri(a, true, RSP, saved_vc * 16);
        var voff: i32 = 0;
        for vi in 0..vs.vcache_count {
            if vs.vcache_locals[vi] >= 0 {
                x64_movdqu_mr(a, RSP, voff, vs.vcache_regs[vi] as! u8);
                voff += 16;
            }
        }
    }
    if is_f64 { x64_movq_gpr_xmm(a, RAX, 0); } else { x64_movd_gpr_xmm(a, RAX, 0); }
    x64_push(a, RAX);
    if is_f64 { x64_movq_gpr_xmm(a, RAX, 1); } else { x64_movd_gpr_xmm(a, RAX, 1); }
    x64_push(a, RAX);
    if is_f64 { x64_movq_gpr_xmm(a, RAX, 2); } else { x64_movd_gpr_xmm(a, RAX, 2); }
    x64_push(a, RAX);
    x64_call(a, func_lbls[fidx]);
    x64_pop(a, dst);
    if saved_vc > 0 {
        var voff: i32 = 0;
        for vi in 0..vs.vcache_count {
            if vs.vcache_locals[vi] >= 0 {
                x64_movdqu_rm(a, vs.vcache_regs[vi] as! u8, RSP, voff);
                voff += 16;
            }
        }
        x64_add_ri(a, true, RSP, saved_vc * 16);
    }
    var ri: i64 = 9;
    while ri >= 0 {
        let r = save_regs[ri];
        if r != dst { x64_pop(a, r); }
        ri -= 1;
    }

    x64_bind(a, done);
    vs.stack.push(VVal { kind: VK_REG, reg: dst, is64: is_f64, .. });
    return true;
}

// Keep scalar float comparisons (f32/f64 eq/ne/lt/gt/le/ge) on the virtual stack,
// avoiding legacy stack-flush + partial-store STLF stalls on f64.const literals.
fn gl_vreg_fcmp(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    ip: i64,
    ins_end: i64,
    offsets: const i32[:],
) -> bool {
    let op = m.insns[ip].opcode;
    if vs.xmm_live_mask != 0 { return false; }
    if !((op >= 0x5B && op <= 0x66)) { return false; }
    let wide = op >= 0x61;
    let k = if wide { op - 0x61 } else { op - 0x5B }; // 0=eq,1=ne,2=lt,3=gt,4=le,5=ge
    // Let x64_vreg's built-in ordered fcmp + scalar select fusion handle select pairs.
    if k >= 2 && ip + 1 < ins_end && m.insns[ip + 1].opcode == 0x1B && m.insns[ip + 1].aux != 1 {
        return false;
    }
    let swap = k == 2 || k == 4; // lt / le swap operands so unordered -> false under A / AE
    gl_vs_pop_float(a, vs, offsets, if swap { 0 } else { 1 }, wide);
    gl_vs_pop_float(a, vs, offsets, if swap { 1 } else { 0 }, wide);
    let dst = vs_alloc_reg(a, vs, offsets, 0);
    if k == 0 {
        // eq: ZF=1 && PF=0
        let done = x64_new_label(a);
        x64_xor_rr(a, false, dst, dst);
        if wide { x64_ucomisd(a, 0, 1); } else { x64_ucomiss(a, 0, 1); }
        x64_jcc(a, 0x0a, done); // jp -> NaN stays 0
        x64_setcc(a, CC_E, dst);
        x64_bind(a, done);
    } else if k == 1 {
        // ne: ZF=0 || PF=1
        let done = x64_new_label(a);
        x64_mov_ri32(a, dst, 1);
        if wide { x64_ucomisd(a, 0, 1); } else { x64_ucomiss(a, 0, 1); }
        x64_jcc(a, 0x0a, done); // jp -> NaN stays 1
        x64_setcc(a, CC_NE, dst);
        x64_bind(a, done);
    } else {
        // ordered: lt/gt -> CC_A (CF=0 && ZF=0), le/ge -> CC_AE (CF=0)
        if wide { x64_ucomisd(a, 0, 1); } else { x64_ucomiss(a, 0, 1); }
        x64_setcc(a, if k == 2 || k == 3 { CC_A } else { CC_AE }, dst);
        x64_movzx_r8(a, dst, dst);
    }
    vs.stack.push(VVal { kind: VK_REG, reg: dst, is64: false, .. });
    return true;
}

// Inline env::gl_shared for constant op 2 (load_acquire), 3 (store_release), 4 (barrier).
// Uses only scratch GPRs (RAX, RCX, RDX, RDI, R11), preserving all pinned locals and XMM regs
// and enforcing the exact same token, generation, alignment, bounds, and writable checks.
fn gl_vreg_shared(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    fidx: u32,
) -> bool {
    let idx = fidx as i64;
    if idx != a.gl_shared_idx || vs.stack.len < 5 { return false; }
    let op_v = vs.stack[vs.stack.len - 5];
    if op_v.kind != VK_IMM || op_v.imm < 2 || op_v.imm > 4 { return false; }
    let op_imm = op_v.imm;
    var imp_fn: i64 = 0;
    var matched = false;
    for imp in m.imports {
        if imp.kind == wdec::ImportKindTag.Func || imp.kind == wdec::ImportKindTag.ExactFunc {
            if imp_fn == idx {
                matched = wdec::mod_slice(m, imp.module_span) == "env"
                    && wdec::mod_slice(m, imp.name_span) == "gl_shared"
                    && gl_signature(m, imp.type_idx, "wwwww", "w");
                break;
            }
            imp_fn += 1;
        }
    }
    if !matched { return false; }

    // Spill any values below the 5 call arguments and flush cached scratch locals.
    if vs.stack.len > 5 { vs_spill_prefix(a, vs, offsets, vs.stack.len - 5); }
    vs_gpcache_flush(a, vs, offsets);
    vs_gpcache_clear(vs);

    let v_val = vs.stack.pop();
    let v_size = vs.stack.pop();
    let v_off = vs.stack.pop();
    let v_tok = vs.stack.pop();
    let _ = vs.stack.pop();

    if op_imm == 4 {
        vs.live_mask = 0;
        a.code.append([0x0f, 0xae, 0xf0]); // mfence
        x64_xor_rr(a, false, RAX, RAX);
        vs.live_mask = vs_reg_bit(RAX);
        vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
        return true;
    }

    // Place needed arguments into fixed scratch registers: RDX=token, RCX=offset, R11=value.
    let n_args: i64 = if op_imm == 3 { 3 } else { 2 };
    var args: VVal[3] = [v_tok, v_off, v_val];
    let dsts: u8[3] = [RDX, RCX, R11];
    var src_r: i8[3] = [-1, -1, -1];
    var done_m: bool[3] = [false, false, false];
    for i in 0..n_args {
        if args[i].kind == VK_REG {
            src_r[i] = args[i].reg as! i8;
            if args[i].reg == dsts[i] { done_m[i] = true; }
        } else {
            done_m[i] = true;
        }
    }
    // Resolve parallel register-to-register moves using RAX as cycle breaker.
    for _ in 0..6 {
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
            for i in 0..n_args {
                if !done_m[i] {
                    x64_mov_rr(a, true, RAX, src_r[i] as! u8);
                    src_r[i] = RAX as! i8;
                    break;
                }
            }
        }
    }
    // Load non-VK_REG (VK_IMM / VK_LOCAL) arguments directly into dsts[i].
    for i in 0..n_args {
        if args[i].kind == VK_IMM {
            if args[i].imm == 0 { x64_xor_rr(a, false, dsts[i], dsts[i]); }
            else if args[i].imm <= 0x7fffffff { x64_mov_ri32(a, dsts[i], args[i].imm as! u32); }
            else { x64_mov_ri64(a, dsts[i], args[i].imm); }
        } else if args[i].kind == VK_LOCAL {
            let lr = vs.local_reg[args[i].local_idx];
            if lr >= 0 { x64_mov_rr(a, true, dsts[i], lr as! u8); }
            else { x64_mov_rm(a, true, dsts[i], RBP, vs_local_disp(offsets, args[i].local_idx)); }
        }
    }
    vs.live_mask = 0;

    let ret_ebadf = x64_new_label(a);
    let ret_einval = x64_new_label(a);
    let ret_eacces = if op_imm == 3 { x64_new_label(a) } else { -1 };
    let done = x64_new_label(a);

    x64_mov_rm(a, true, RDI, R15, 1016); // reg table
    x64_test_rr(a, true, RDI, RDI);
    x64_jcc(a, CC_E, ret_ebadf);
    x64_test_rr(a, true, RDX, RDX);      // token > 0
    x64_jcc(a, CC_LE, ret_ebadf);
    x64_mov_rr(a, true, RAX, RDX);
    x64_alu_ri(a, true, 4, RAX, 127);    // idx = token & 127 (sets ZF)
    x64_jcc(a, CC_E, ret_ebadf);
    x64_shift_imm(a, true, 4, RAX, 5);   // idx * 32
    x64_add_rr(a, true, RDI, RAX);       // p = reg + idx*32
    x64_mov_rm(a, true, RAX, RDI, 0);    // stored token
    x64_cmp_rr(a, true, RAX, RDX);
    x64_jcc(a, CC_NE, ret_ebadf);
    x64_mov_rm(a, true, RDX, RDI, 8);    // base (token no longer needed)
    x64_test_rr(a, true, RDX, RDX);
    x64_jcc(a, CC_E, ret_ebadf);
    x64_test_ri(a, false, RCX, 3);       // (offset & 3) == 0
    x64_jcc(a, CC_NE, ret_einval);
    x64_mov_rm(a, true, RAX, RDI, 16);   // length (> 0, multiple of 4096)
    x64_cmp_rr(a, true, RCX, RAX);       // rejects offset < 0 and offset >= length
    x64_jcc(a, CC_AE, ret_einval);

    if op_imm == 2 {
        x64_load_idx32(a, RAX, RDX, RCX);
        x64_jmp(a, done);
    } else {
        x64_mov_rr(a, false, RAX, R11);  // zero-extend low 32 bits
        x64_cmp_rr(a, true, RAX, R11);   // value >> 32 must be 0
        x64_jcc(a, CC_NE, ret_einval);
        x64_cmp_mi8(a, true, RDI, 24, 0);   // writable
        x64_jcc(a, CC_E, ret_eacces);
        x64_store_idx32(a, RDX, RCX, R11);
        x64_xor_rr(a, false, RAX, RAX);
        x64_jmp(a, done);
    }

    x64_bind(a, ret_ebadf);
    x64_mov_ri64(a, RAX, 0xfffffffffffffff7); // -9
    x64_jmp(a, done);
    x64_bind(a, ret_einval);
    x64_mov_ri64(a, RAX, 0xffffffffffffffea); // -22
    if op_imm == 3 {
        x64_jmp(a, done);
        x64_bind(a, ret_eacces);
        x64_mov_ri64(a, RAX, 0xfffffffffffffff3); // -13
    }
    x64_bind(a, done);
    vs.live_mask = vs_reg_bit(RAX);
    vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
    return true;
}

// Fast register-ABI call to env::gl_region_copy inside x64_vreg.
// Avoids spilling pinned locals (R8, R9, R10, RSI) and Wasm stack pushes/pops.
fn gl_vreg_region_copy(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    offsets: const i32[:],
    fidx: u32,
) -> bool {
    if a.gl_rcopy_lbl < 0 || vs.xmm_live_mask != 0 || vs.stack.len < 5 { return false; }
    let idx = fidx as i64;
    if idx >= (m.imported_funcs as i64) { return false; }
    var imp_fn: i64 = 0;
    var matched = false;
    for imp in m.imports {
        if imp.kind == wdec::ImportKindTag.Func || imp.kind == wdec::ImportKindTag.ExactFunc {
            if imp_fn == idx {
                matched = wdec::mod_slice(m, imp.module_span) == "env"
                    && wdec::mod_slice(m, imp.name_span) == "gl_region_copy"
                    && gl_signature(m, imp.type_idx, "wwwww", "w");
                break;
            }
            imp_fn += 1;
        }
    }
    if !matched { return false; }

    if vs.stack.len > 5 { vs_spill_prefix(a, vs, offsets, vs.stack.len - 5); }
    vs_gpcache_flush(a, vs, offsets);
    vs_gpcache_clear(vs);

    let v_write = vs.stack.pop();
    let v_off = vs.stack.pop();
    let v_tok = vs.stack.pop();
    let v_size = vs.stack.pop();
    let v_ptr = vs.stack.pop();

    var args: VVal[5] = [v_ptr, v_size, v_tok, v_off, v_write];
    let dsts: u8[5] = [RAX, RCX, RDX, RDI, R11];
    var src_r: i8[5] = [-1, -1, -1, -1, -1];
    var done_m: bool[5] = [false, false, false, false, false];
    for i in 0..5 {
        if args[i].kind == VK_REG {
            src_r[i] = args[i].reg as! i8;
            if args[i].reg == dsts[i] { done_m[i] = true; }
        } else {
            done_m[i] = true;
        }
    }
    // Resolve any parallel move / permutation cycle over {RAX, RCX, RDX, RDI, R11} using xchg.
    for _ in 0..10 {
        var all_done = true;
        for i in 0..5 { if !done_m[i] { all_done = false; } }
        if all_done { break; }
        var moved = false;
        for i in 0..5 {
            if done_m[i] { continue; }
            var busy = false;
            for j in 0..5 {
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
            for i in 0..5 {
                if done_m[i] { continue; }
                let ra = src_r[i] as! u8;
                let rb = dsts[i];
                // xchg r64, r64 swaps ra and rb in place with zero temp registers.
                x64_rex(a, true, ra, 0, rb);
                a.code.push(0x87);
                x64_modrm_reg(a, ra, rb);
                for j in 0..5 {
                    if !done_m[j] && j != i && src_r[j] == (rb as! i8) {
                        src_r[j] = ra as! i8;
                        if ra == dsts[j] { done_m[j] = true; }
                        break;
                    }
                }
                src_r[i] = rb as! i8;
                done_m[i] = true;
                break;
            }
        }
    }
    for i in 0..5 {
        if args[i].kind == VK_IMM {
            if args[i].imm == 0 { x64_xor_rr(a, false, dsts[i], dsts[i]); }
            else if args[i].imm <= 0x7fffffff { x64_mov_ri32(a, dsts[i], args[i].imm as! u32); }
            else { x64_mov_ri64(a, dsts[i], args[i].imm); }
        } else if args[i].kind == VK_LOCAL {
            let lr = vs.local_reg[args[i].local_idx];
            if lr >= 0 { x64_mov_rr(a, true, dsts[i], lr as! u8); }
            else { x64_mov_rm(a, true, dsts[i], RBP, vs_local_disp(offsets, args[i].local_idx)); }
        }
    }
    vs.live_mask = 0;
    x64_call(a, a.gl_rcopy_lbl);
    vs.live_mask = vs_reg_bit(RAX);
    vs.stack.push(VVal { kind: VK_REG, reg: RAX, is64: true, .. });
    return true;
}

fn gl_vreg_step(
    a: X64Asm&,
    vs: X64VState&,
    m: const wdec::Module&,
    ip: i64,
    ins_end: i64,
    offsets: const i32[:],
    func_lbls: const i64[:],
) -> bool {
    let ins = m.insns[ip];
    if ins.opcode == 0x10 {
        if gl_vreg_fma(a, vs, m, offsets, func_lbls, ins.a) { return true; }
        if gl_vreg_shared(a, vs, m, offsets, ins.a) { return true; }
        if gl_vreg_region_copy(a, vs, m, offsets, ins.a) { return true; }
        return false;
    }
    return gl_vreg_fcmp(a, vs, m, ip, ins_end, offsets);
}
