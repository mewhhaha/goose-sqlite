
// Compiled only into the private Linux x64 linker. Constrain the alias to
// the exact core function signature. The implementation is wt_parallelism
// in wtime's runner, including its single-CPU fallback on syscall failure.
fn goose_cpu_count(m: const wdec::Module&, imp: wdec::ImportRec) -> bool {
    if imp.kind != wdec::ImportKindTag.Func ||
       wdec::mod_slice(m, imp.module_span) != "goose" ||
       wdec::mod_slice(m, imp.name_span) != "hardware_threads" { return false; }
    let ty = m.subtypes[imp.type_idx];
    return ty.len1 == 0 && ty.len2 == 1 && m.val_types[ty.start2].kind == wtype::ValKind.I64;
}
