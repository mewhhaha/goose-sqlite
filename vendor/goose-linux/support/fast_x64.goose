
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
        // Validate offset: >= 0, (offset & 3) == 0, offset <= length - 4
        x64_mov_rm(a, true, RCX, RSP, 24); // offset
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_L, ret_einval);
        x64_test_ri(a, false, RCX, 3);
        x64_jcc(a, CC_NE, ret_einval);
        x64_mov_rm(a, true, R9, RDI, 16);  // length
        x64_sub_ri(a, true, R9, 4);
        x64_cmp_rr(a, true, RCX, R9);
        x64_jcc(a, CC_G, ret_einval);
        x64_cmp_ri(a, true, RAX, 3);
        x64_jcc(a, CC_E, do_store);
        // op == 2: TSO aligned 32-bit acquire load (zero-extended into RAX)
        x64_load_idx32(a, RAX, R8, RCX);
        x64_jmp(a, done);
        // op == 3: TSO aligned 32-bit release store
        x64_bind(a, do_store);
        x64_mov_rm(a, true, RDX, RSP, 8);  // value
        x64_mov_rr(a, true, R9, RDX);
        x64_shift_imm(a, true, 5, R9, 32); // value >> 32 must be 0
        x64_test_rr(a, true, R9, R9);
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

        x64_mov_rm(a, true, RDI, R15, 1016); // reg
        x64_test_rr(a, true, RDI, RDI);
        x64_jcc(a, CC_E, ret_ebadf);
        x64_mov_rm(a, true, RCX, RSP, 24); // token
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_LE, ret_ebadf);
        x64_mov_rr(a, true, RDX, RCX);
        x64_alu_ri(a, true, 4, RDX, 127);
        x64_test_rr(a, true, RDX, RDX);
        x64_jcc(a, CC_E, ret_ebadf);
        x64_shift_imm(a, true, 4, RDX, 5);
        x64_add_rr(a, true, RDI, RDX); // p
        x64_mov_rm(a, true, R8, RDI, 8); // base
        x64_test_rr(a, true, R8, R8);
        x64_jcc(a, CC_E, ret_ebadf);
        x64_mov_rm(a, true, R9, RDI, 0);
        x64_cmp_rr(a, true, R9, RCX);
        x64_jcc(a, CC_NE, ret_ebadf);

        // Validate offset, size, write
        x64_mov_rm(a, true, RCX, RSP, 32); // size
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_L, ret_einval);
        x64_cmp_ri(a, true, RCX, 65536);
        x64_jcc(a, CC_G, ret_einval);
        x64_mov_rm(a, true, RDX, RSP, 16); // offset
        x64_test_rr(a, true, RDX, RDX);
        x64_jcc(a, CC_L, ret_einval);
        x64_mov_rm(a, true, R9, RDI, 16);  // length
        x64_sub_rr(a, true, R9, RCX);      // length - size
        x64_cmp_rr(a, true, RDX, R9);
        x64_jcc(a, CC_G, ret_einval);

        x64_mov_rm(a, true, R10, RSP, 8);  // write
        x64_cmp_ri(a, true, R10, 1);
        x64_jcc(a, CC_A, ret_einval);      // unsigned > 1 -> invalid
        x64_test_rr(a, true, R10, R10);
        x64_jcc(a, CC_E, do_read);
        x64_cmp_mi8(a, true, RDI, 24, 0);  // writable
        x64_jcc(a, CC_E, ret_eacces);

        x64_bind(a, do_read);
        x64_test_rr(a, true, RCX, RCX);
        x64_jcc(a, CC_E, ret_ok);

        // Validate guest slice [ptr, ptr+size] <= R13
        x64_mov_rm(a, true, R9, RSP, 40);  // ptr
        host_range(a, R9, RCX, fail);
        x64_add_rr(a, true, R9, R12);      // guest_addr
        x64_add_rr(a, true, R8, RDX);      // shm_addr
        // Set RDI = dst, RSI = src
        x64_test_rr(a, true, R10, R10);
        let is_write = x64_new_label(a);
        x64_jcc(a, CC_NE, is_write);
        x64_mov_rr(a, true, RDI, R9);      // dst = guest
        x64_mov_rr(a, true, RSI, R8);      // src = shm
        x64_jmp(a, copy_ready);
        x64_bind(a, is_write);
        x64_mov_rr(a, true, RDI, R8);      // dst = shm
        x64_mov_rr(a, true, RSI, R9);      // src = guest

        x64_bind(a, copy_ready);
        // If AVX2 is verified via CPUID (bit 1 of ctx[1008]) and size >= 128,
        // copy 128 bytes/iter with 4x vmovdqu ymm0..ymm3, then vzeroupper.
        let copy_64 = x64_new_label(a);
        let copy_avx2 = x64_new_label(a);
        let copy_avx2_done = x64_new_label(a);
        x64_cmp_ri(a, true, RCX, 128);
        x64_jcc(a, CC_B, copy_64);
        x64_mov_rm(a, false, RAX, R15, 1008);
        x64_test_ri(a, false, RAX, 2);
        x64_jcc(a, CC_E, copy_64);
        x64_bind(a, copy_avx2);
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
        x64_jcc(a, CC_AE, copy_avx2);
        x64_bind(a, copy_avx2_done);
        a.code.append([0xc5, 0xf8, 0x77]);             // vzeroupper

        // Fast 64-byte unrolled XMM copy loop (4x movdqu load/store per iter),
        // then 16-byte, 8-byte, and 1-byte tails.
        x64_bind(a, copy_64);
        x64_cmp_ri(a, true, RCX, 64);
        x64_jcc(a, CC_B, copy_small);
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
        x64_jmp(a, copy_64);

        x64_bind(a, copy_small);
        let copy_xmm = x64_new_label(a);
        x64_bind(a, copy_xmm);
        x64_cmp_ri(a, true, RCX, 16);
        x64_jcc(a, CC_B, copy_qword);
        x64_movdqu_rm(a, 0, RSI, 0);
        x64_movdqu_mr(a, RDI, 0, 0);
        x64_add_ri(a, true, RSI, 16);
        x64_add_ri(a, true, RDI, 16);
        x64_sub_ri(a, true, RCX, 16);
        x64_jmp(a, copy_xmm);

        x64_bind(a, copy_qword);
        x64_cmp_ri(a, true, RCX, 8);
        x64_jcc(a, CC_B, copy_tail);
        x64_mov_rm(a, true, RAX, RSI, 0);
        x64_mov_mr(a, true, RDI, 0, RAX);
        x64_add_ri(a, true, RSI, 8);
        x64_add_ri(a, true, RDI, 8);
        x64_sub_ri(a, true, RCX, 8);
        x64_jmp(a, copy_qword);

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
        host_return(a, 5, true);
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
    if vs.xmm_live_mask != 0 { return false; }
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
    // Pop z, y, x directly into XMM2, XMM1, XMM0 using x64_vreg's float popper.
    vs_pop_float(a, vs, offsets, 2, is_f64);
    vs_pop_float(a, vs, offsets, 1, is_f64);
    vs_pop_float(a, vs, offsets, 0, is_f64);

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

    // Cold fallback when host CPU lacks FMA3/OSXSAVE: preserve all volatile regs and call stub.
    x64_bind(a, slow);
    let save_regs: u8[9] = [RAX, RCX, RDX, RDI, RSI, R8, R9, R10, R11];
    for r in save_regs {
        if r != dst { x64_push(a, r); }
    }
    if is_f64 { x64_movq_gpr_xmm(a, RAX, 0); } else { x64_movd_gpr_xmm(a, RAX, 0); }
    x64_push(a, RAX);
    if is_f64 { x64_movq_gpr_xmm(a, RAX, 1); } else { x64_movd_gpr_xmm(a, RAX, 1); }
    x64_push(a, RAX);
    if is_f64 { x64_movq_gpr_xmm(a, RAX, 2); } else { x64_movd_gpr_xmm(a, RAX, 2); }
    x64_push(a, RAX);
    x64_call(a, func_lbls[fidx]);
    x64_pop(a, dst);
    var ri: i64 = 8;
    while ri >= 0 {
        let r = save_regs[ri];
        if r != dst { x64_pop(a, r); }
        ri -= 1;
    }

    x64_bind(a, done);
    vs.stack.push(VVal { kind: VK_REG, reg: dst, is64: is_f64, .. });
    return true;
}
