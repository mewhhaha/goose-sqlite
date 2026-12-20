
// Binary32 and binary64 FMA in the private support module. Work on raw
// bits so host FMA availability, FTZ/DAZ and extended precision cannot
// affect the result. Only the final pack rounds, to nearest, ties even.
fn gl_place(dst: u32[100]&, at: i64, digit: u32) {
    let index = at/32;
    let offset = (at%32) as u32;
    dst[index] |= digit << offset;
    if offset != 0 { dst[index+1] |= digit >> (32-offset); }
}

fn gl_fused(x: u64, y: u64, z: u64, frac: i64, bias: i64) -> u64 {
    let hidden = (1 as u64) << (frac as u64);
    let inf = ((2*bias+1) as u64) * hidden;
    let sign = inf+hidden;
    let nan = inf | (hidden >> 1);
    let ps = (x ^ y) & sign;
    let zs = z & sign;
    let ax = x & (sign-1);
    let ay = y & (sign-1);
    let az = z & (sign-1);
    if ax > inf || ay > inf || az > inf { return nan; }
    if ax == inf || ay == inf {
        if ax == 0 || ay == 0 || (az == inf && ps != zs) { return nan; }
        return ps | inf;
    }
    if az == inf { return z; }
    if ax == 0 || ay == 0 {
        if az == 0 { return ps & zs; }
        return z;
    }

    // Each finite magnitude is an integer mantissa times 2^e. The
    // least quantum of a subnormal is also its alignment for e.
    let ex = (ax >> (frac as u64)) as i64;
    let ey = (ay >> (frac as u64)) as i64;
    let ez = (az >> (frac as u64)) as i64;
    let a = (ax & (hidden-1)) | (if ex != 0 { hidden } else { 0 });
    let b = (ay & (hidden-1)) | (if ey != 0 { hidden } else { 0 });
    let c = (az & (hidden-1)) | (if ez != 0 { hidden } else { 0 });
    let quantum = 1-bias-frac;
    let pe = 2*quantum + (if ex == 0 { 0 } else { ex-1 }) + (if ey == 0 { 0 } else { ey-1 });
    let ce = quantum + (if ez == 0 { 0 } else { ez-1 });
    let base = if pe < quantum { pe } else { quantum };
    // Worst case: largest double addend over the smallest product
    // spans 3172 bits. The opposite extreme takes at most 3122 bits.
    var left: u32[100] = [0;100];
    var right: u32[100] = [0;100];
    let mask: u64 = 4294967295;
    let ll = (a & mask)*(b & mask);
    let mid = (a >> 32)*(b & mask) + (a & mask)*(b >> 32) + (ll >> 32);
    let hi = (a >> 32)*(b >> 32) + (mid >> 32);
    gl_place(left,pe-base,ll as! u32);
    gl_place(left,pe-base+32,mid as! u32);
    gl_place(left,pe-base+64,hi as! u32);
    gl_place(left,pe-base+96,(hi >> 32) as u32);
    gl_place(right,ce-base,c as! u32);
    gl_place(right,ce-base+32,(c >> 32) as u32);

    var result_sign = ps;
    var carry: u64 = 0;
    if ps == zs {
        for i in 100 {
            let v = (left[i] as u64)+(right[i] as u64)+carry;
            left[i] = v as! u32;
            carry = v >> 32;
        }
    } else {
        var n: i64 = 100;
        while n > 0 && left[n-1] == right[n-1] { n -= 1; }
        if n == 0 { return 0; }
        let reverse = left[n-1] < right[n-1];
        if reverse { result_sign = zs; }
        for i in 100 {
            let p = left[i] as u64;
            let q = right[i] as u64;
            let v = (if reverse { 4294967296+q-p } else { 4294967296+p-q }) - carry;
            left[i] = v as! u32;
            carry = 1-(v >> 32);
        }
    }

    var count: i64 = 100;
    while count > 0 && left[count-1] == 0 { count -= 1; }
    if count == 0 { return result_sign; }
    var high = count*32-1;
    while ((left[high/32] >> ((high%32) as u32)) & 1) == 0 { high -= 1; }
    let cut = if high-frac > quantum-base { high-frac } else { quantum-base };
    var mantissa: u64 = 0;
    var bit = high;
    while bit >= cut {
        mantissa = (mantissa << 1) | (((left[bit/32] >> ((bit%32) as u32)) & 1) as u64);
        bit -= 1;
    }
    if cut > 0 {
        let word = (cut-1)/32;
        let round_bit = (1 as u32) << (((cut-1)%32) as u32);
        if (left[word] & round_bit) != 0 {
            var sticky = left[word] & (round_bit-1);
            for i in word { sticky |= left[i]; }
            if sticky != 0 || (mantissa & 1) != 0 { mantissa += 1; }
        }
    }
    // The hidden bit supplies the first normal exponent. A carry also
    // promotes a rounded subnormal and handles binade transitions.
    let field = base+cut-quantum;
    if field >= 2*bias { return result_sign | inf; }
    let packed = (field as u64)*hidden+mantissa;
    return result_sign | (if packed >= inf { inf } else { packed });
}

export fn gl_fma64(x: u64, y: u64, z: u64) -> u64 { gl_fused(x,y,z,52,1023) }
export fn gl_fma32(x: u64, y: u64, z: u64) -> u64 {
    gl_fused(x & 4294967295,y & 4294967295,z & 4294967295,23,127)
}
