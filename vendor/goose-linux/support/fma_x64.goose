
// Wasm operand slots contain the bits unchanged. Admit only the exact
// float triples. The private integer helper returns the packed bits.
fn gl_fma_binding(m: const wdec::Module&, imp: wdec::ImportRec) -> const u8[:] {
    if imp.kind != wdec::ImportKindTag.Func || wdec::mod_slice(m,imp.module_span) != "env" { return ""; }
    let name = wdec::mod_slice(m,imp.name_span);
    if name != "gs_mul_add" && name != "gs_mul_addf" { return ""; }
    let kind = if name == "gs_mul_add" { wtype::ValKind.F64 } else { wtype::ValKind.F32 };
    let t = m.subtypes[imp.type_idx];
    if t.len1 != 3 || t.len2 != 1 || m.val_types[t.start2].kind != kind { return ""; }
    for i in 3 {
        if m.val_types[t.start1+i].kind != kind { return ""; }
    }
    return if name == "gs_mul_add" { "gl_fma64" } else { "gl_fma32" };
}
