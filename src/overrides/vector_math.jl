# `vector_math` (on by default with `optimize`): `exp`, `exp2`, `log`, `log2`, `log10`, `sin`, `cos`, `sincos`, `tan`, `sinpi`, `cospi`, `sincospi`, `sinh`, `cosh`, `tanh`, `atan` (of one number and of two), `asin`, `acos`, `asinh`, `acosh`, `atanh`, `sind`, `cosd`, `tand`, `log1p`, `expm1` and `sqrt` of a `Float64` (and the same of a `Float32`,
# which are made by those and rounded) are made of polynomials of the argument, with no table and no branch, so that the vectorizer of LLVM can make a loop of them work on two or four numbers at a time (Julia's look
# up tables, branch on the quadrant, and are not inlined, so that a loop of them is not done a vector at a time). The time of a loop over an array of random numbers, for a number, in ns, native and WebAssembly:
# `exp` 1.9 for 2.8 (3.6 for 6.7), `log` 2.0 for 4.1 (3.4 for 8.4), `sin` 3.7 for 12.7 (5.8 for 18), `tan` 5.3 for 15, `sinh` 2.9 for 15, `sqrt` 0.31 for 0.93; and the code of `exp` is a sixth of the size (about 2 KB of
# the tables and the code of Julia's `exp` less in a program that uses it). `exp2` is as fast as Julia's on a CPU (and 1.6 times as fast on WebAssembly), and `exp10`, which has no gain, is not made. The results are
# not always those of Julia, so they are only made where the program is optimized, as `wide_rng`: the error, in units in the last place of the true value, is at most 0.65 for `exp`, 0.8 for `log`, `sin`, `cos`, `sinpi`
# and `cospi` (Julia's are 0.5 to 0.8), 1.3 for `log2`, 1.5 for `log10` and `sinh`, 1.1 for `cosh`, and 1.8 for `tan`; 0.9 for `atan`, `asin`, `acos`, `sind` and `cosd`, 1.5 for `atan` of two numbers and `tanh`, 1.6 for `asinh`, 1.7 for `atanh`, 2.1 for `acosh` and 2.4 for `tand`.
# (`asin`, `acos`, `acosh` and `atanh` of a number outside of their domain are `NaN`, and `sind`, `cosd` and `tand` of a number of more than 1e15 as well.) `log1p` and `expm1` are made too (1.0 and 1.6 units): their methods are one for each type, so there is nothing generic to call without `vector_math`, and their fallbacks are copies of Julia's methods, which the tests check to give the same bits.
#
# What is different from Julia's, because a branch that throws keeps a loop from being vectorized: `log`, `log2`, `log10` and `sqrt` of a negative number are `NaN` (they are a `DomainError` in Julia), and so are
# `sin`, `cos`, `sincos` and `tan` of an infinity and of a number of more than 1e8 (which is the most that the reduction of the argument is exact for), and `sinpi`, `cospi` and `sincospi` of an infinity and of a number
# of more than 1e15.
#
# `exp(x)` is `2^k * exp(r)`, with `k` the integer that is nearest to `x / log(2)` and `r` what is left (at most half of `log(2)` either way). `k` is found by adding and taking away `1.5 * 2^52`, which rounds
# a number to an integer without an instruction that converts (a vector has none for that), and its bits are in the low bits of the sum, so the power of two is made from them as an integer: in two factors,
# so that a result that is a subnormal number, or `k = 1024`, is made without a branch. `exp(r) - 1` is `r + r^2 * q(r)`, with `q` the Taylor series, of the degree that makes its error less than a unit in the last
# place of one. `r` is kept with the part that its rounding left out, and the sum `1 + r + ...` is made as a pair of numbers, so that the one rounding that is as large as the result is the last one.
# (`reassoc = true` lets the compiler take that pair apart, and the error is then 0.85 units.)
#
# `log(x)` is `k * log(2) + log(m)`, with `x = 2^k * m` and `m` between `sqrt(2)/2` and `sqrt(2)`: they are found from the bits of `x`, and the series of `log(1 + f)` is the one of FreeBSD's (`e_log.c`), in `s = f / (2 + f)`.
# `sin` and `cos` reduce the argument by `k` quarters of `pi`/2, which are taken from it in five pieces of 26 bits (the products are exact), with what is left kept as two numbers, and then make the sine or the cosine of
# it by the series of FreeBSD's (`k_sin.c` and `k_cos.c`); the quadrant (`k` modulo 4) says which of them is the result and its sign.

# What `exp` and `log` (the two halves of `log(2)`: the high half has its low bits zero, so that `k` times it is exact) and the reductions share
const ROUNDER = 1.5 * 2.0^52 # (adding it to a number of up to 2^51 and taking it away rounds it to an integer, which is in the low bits of the sum)
const LN2_HIGH = 0.693147180369123816490
const LN2_LOW = 1.90821492927058770002e-10

# the product of two numbers as the sum of two numbers, the rounded one and its error (Dekker's: it needs no `fma`, which WebAssembly does not have for one number)
@inline function two_product(a::Float64, b::Float64)
    split_a = 134217729.0 * a
    a_high = split_a - (split_a - a)
    a_low = a - a_high
    split_b = 134217729.0 * b
    b_high = split_b - (split_b - b)
    b_low = b - b_high
    product = a * b
    return product, ((a_high * b_high - product) + a_high * b_low + a_low * b_high) + a_low * b_low
end

## exp, exp2, sinh, cosh

# `x` (already cut to the numbers that `exp` is not zero or infinite for) is `k * log(2) + r + lost`: `r`, what its rounding left out, and the bits of the sum that has `k` in its low bits
@inline function exp_reduce(x::Float64)
    shifted = muladd(x, 1.4426950408889634, ROUNDER)
    k = shifted - ROUNDER
    reduced = muladd(-k, LN2_HIGH, x)
    r = muladd(-k, LN2_LOW, reduced)
    lost = muladd(-k, LN2_LOW, reduced - r) # (what the rounding of `r` left out, which is a few units in the last place of `r`: it is added back after)
    return r, lost, reinterpret(Int64, shifted)
end

# `exp(r + lost) - 1 - r`
@inline function exp_tail(r::Float64, lost::Float64)
    # (`q(r) = 1/2! + r/3! + r^2/4! + ... + r^11/13!`)
    q = evalpoly(r, (1 / 2, 1 / 6, 1 / 24, 1 / 120, 1 / 720, 1 / 5040, 1 / 40320, 1 / 362880, 1 / 3628800, 1 / 39916800, 1 / 479001600, 1 / 6227020800))
    return muladd(r * r, q, lost)
end

# `exp(r + lost) * 2^k`, with `k` in the low bits of `bits` and `r` at most `log(2)`/2 either way
@inline function exp_scale(r::Float64, lost::Float64, bits::Int64)
    tail = exp_tail(r, lost)
    # `1 + (r + tail)` as the sum of two numbers that are made without a rounding that is lost (the sums of `Fast2Sum`), and one rounding of that
    series = r + tail
    series_lost = tail - (series - r)
    high = 1.0 + series
    low = (series - (high - 1.0)) + series_lost
    total = high + low
    half = bits >> 1
    scale1 = reinterpret(Float64, (half << 52) + 0x3ff0000000000000)
    scale2 = reinterpret(Float64, ((bits - half) << 52) + 0x3ff0000000000000)
    return total * scale1 * scale2
end

@inline function vector_exp(x::Float64)
    r, lost, bits = exp_reduce(clamp(x, -745.2, 709.8)) # (below and above this `exp` is zero and infinite: the numbers are only cut here, and the scaling gives the result. A NaN stays a NaN)
    return exp_scale(r, lost, bits)
end

# `2^x = 2^k * exp(r * log(2))`, with `k` the nearest integer and `r` what is left (which is exact)
@inline function vector_exp2(x::Float64)
    c = clamp(x, -1080.0, 1025.0)
    shifted = c + ROUNDER
    r = c - (shifted - ROUNDER)
    z, z_lost = two_product(r, 0.6931471805599453)
    return exp_scale(z, z_lost + r * 2.3190468138462996e-17, reinterpret(Int64, shifted))
end

# `exp(x) - 1`, which is `2^k * (1 + s) - 1` with `s` the series of `exp(r) - 1`: `2^k - 1` is added to `2^k * s`, in two factors of the power of two as `exp` has them, and with
# the power of two taken away from the other one (its inverse), so that for `k = 0` (where `x` is small) the result is `s`, which has no rounding that is lost
@inline function vector_expm1(x::Float64)
    r, lost, bits = exp_reduce(clamp(x, -40.0, 709.8)) # (`exp` is within a unit of `-1` below)
    s = r + exp_tail(r, lost)
    half = bits >> 1
    scale1 = reinterpret(Float64, (half << 52) + 0x3ff0000000000000)
    scale2 = reinterpret(Float64, ((bits - half) << 52) + 0x3ff0000000000000)
    inverse1 = reinterpret(Float64, ((-half) << 52) + 0x3ff0000000000000)
    return ifelse(x == 0.0, x, scale1 * muladd(scale2, s, scale2 - inverse1))
end

# `exp(x) / 2` for the `x` that `sinh` and `cosh` are made of (it is finite where `exp(x)` is not, up to `x` of 710.5)
@inline function exp_half(x::Float64)
    r, lost, bits = exp_reduce(clamp(x, -745.2, 712.0))
    return exp_scale(r, lost, bits - 1)
end

@inline function vector_cosh(x::Float64)
    h = exp_half(abs(x))
    return h + 0.25 / h
end

# `sinh(x)` is `exp(x)/2 - exp(-x)/2` where that does not lose digits, and the series where it does
@inline function vector_sinh(x::Float64)
    h = exp_half(abs(x))
    z = x * x
    series = x * muladd(z, evalpoly(z, (1 / 6, 1 / 120, 1 / 5040, 1 / 362880, 1 / 39916800, 1 / 6227020800, 1 / 1307674368000, 1 / 355687428096000)), 1.0)
    return ifelse(abs(x) < 1.0, series, copysign(h - 0.25 / h, x))
end

## log, log2, log10

# what `log(x)`, `log2(x)` and `log10(x)` are made of for a positive `x`: `x = 2^k * m` with `m` between `sqrt(2)/2` and `sqrt(2)`, `f = m - 1`, and the pieces of the series of `log(1 + f)` in `s = f / (2 + f)`
@inline function log_reduce(x::Float64)
    small = x < 2.2250738585072014e-308 # (a subnormal number is made a normal one, and its exponent is corrected)
    scaled = ifelse(small, x * 2.0^54, x)
    bits = reinterpret(UInt64, scaled)
    # (`0x3fe6a09e667f3bcd` is `sqrt(2)/2`)
    shifted = bits - 0x3fe6a09e667f3bcd
    k = reinterpret(Int64, shifted) >> 52
    m = reinterpret(Float64, bits - (shifted & 0xfff0000000000000))
    kf = reinterpret(Float64, reinterpret(UInt64, ROUNDER) + reinterpret(UInt64, k)) - ROUNDER - ifelse(small, 54.0, 0.0)
    f = m - 1.0
    s = f / (2.0 + f)
    z = s * s
    w = z * z
    t1 = w * muladd(w, muladd(w, 1.531383769920937332e-01, 2.222219843214978396e-01), 3.999999999940941908e-01)
    t2 = z * muladd(w, muladd(w, muladd(w, 1.479819860511658591e-01, 1.818357216161805012e-01), 2.857142874366239149e-01), 6.666666666666735130e-01)
    return kf, f, s, 0.5 * f * f, t2 + t1
end

# zero, infinity, a negative number and NaN, which `m` and `k` do not say: the logarithm of a negative number is NaN here, as is that of NaN
@inline log_limits(x::Float64, result::Float64) = ifelse(x >= 0.0, ifelse(x == Inf, Inf, ifelse(x == 0.0, -Inf, result)), NaN)

# `log(x) + c` for a small `c` (which is added where the rounding of the sum cannot lose it: `-0.0` is no change)
@inline function log_plus(x::Float64, c::Float64)
    kf, f, s, hfsq, R = log_reduce(x)
    return log_limits(x, kf * LN2_HIGH - ((hfsq - (s * (hfsq + R) + kf * LN2_LOW + c)) - f))
end

@inline vector_log(x::Float64) = log_plus(x, -0.0)

# (`log1p(x)` has the sign of a zero, and a number of less than -1 is NaN as `log` has it)
@inline function vector_log1p(x::Float64)
    z, c = log1p_parts(x)
    return ifelse(x == 0.0, x, log_plus(z, c))
end

# `1 + u` as a number and what its rounding left out (relative to it), for the `log1p` of what the inverse hyperbolic functions are made of
@inline function log1p_parts(u::Float64)
    z = 1.0 + u
    return z, ifelse(z == Inf, 0.0, (u - (z - 1.0)) / z)
end

@inline function vector_log2(x::Float64)
    kf, f, s, hfsq, R = log_reduce(x)
    lm = f - (hfsq - s * (hfsq + R)) # (`log(m)`)
    return log_limits(x, kf + muladd(lm, 1.4426950408889634, lm * 2.0355273740931033e-17))
end

@inline function vector_log10(x::Float64)
    kf, f, s, hfsq, R = log_reduce(x)
    lm = f - (hfsq - s * (hfsq + R))
    # (`log10(2)` in two pieces, the first with 40 bits so that `kf` times it is exact)
    return log_limits(x, kf * 0.3010299956640665 + muladd(kf, -8.532344317057107e-14, muladd(lm, 0.4342944819032518, lm * 1.098319650216765e-17)))
end

## sin, cos, sincos, tan, sinpi, cospi, sincospi

# the sine and the cosine of `hi + lo` (`lo` is much less than `hi`, which is at most about `pi`/4), by the series of FreeBSD's `k_sin.c` and `k_cos.c`
@inline function sincos_kernels(hi::Float64, lo::Float64)
    z = hi * hi
    v = z * hi
    r = muladd(z, muladd(z, muladd(z, muladd(z, 1.58969099521155010221e-10, -2.50507602534068634195e-08), 2.75573137070700676789e-06), -1.98412698298579493134e-04), 8.33333333332248946124e-03)
    sine = hi - ((z * muladd(-v, r, 0.5 * lo) - lo) - v * -1.66666666666666324348e-01)
    q = z * muladd(z, muladd(z, muladd(z, muladd(z, muladd(z, -1.13596475577881948265e-11, 2.08757232129817482790e-09), -2.75573143513906633035e-07), 2.48015872894767294178e-05), -1.38888888888741095749e-03), 4.16666666666666019037e-02)
    # (`1 - qx` is exact, and the rounding of the rest is less than the one of `1 - ...` for the larger `hi`: `qx` is a quarter of `hi` with the low half of its bits zero, or 0.28125 for the largest)
    magnitude = abs(hi)
    quarter = reinterpret(Float64, (reinterpret(UInt64, magnitude) - 0x0020000000000000) & 0xffffffff00000000)
    qx = ifelse(magnitude > 0.78125, 0.28125, ifelse(magnitude > 0.3, quarter, 0.0))
    return sine, (1.0 - qx) - ((0.5 * z - qx) - (z * q - hi * lo))
end

# the sine and the cosine of the number that was reduced, for the quadrant that is in the low bits of `shifted`
@inline function sincos_quadrant(sine::Float64, cosine::Float64, shifted::Float64)
    quadrant = reinterpret(UInt64, shifted) & 0x3
    odd = (quadrant & 0x1) == 0x1
    sin_value = ifelse(odd, cosine, sine)
    cos_value = ifelse(odd, sine, cosine)
    return ifelse((quadrant & 0x2) == 0x2, -sin_value, sin_value), ifelse(((quadrant + 0x1) & 0x2) == 0x2, -cos_value, cos_value)
end

# `x` less `k` quarters of a turn (`k` is in the low bits of `shifted`), as the sum of two numbers: `pi`/2 is `1.5707963407039642 - 1.3909067675399456e-8 + 6.123233932053594e-17 + 6.368317178484799e-25 - 1.497384905065873e-33`,
# in pieces of 26 bits, as `k` has at most 27 and so the products are exact
@inline function reduce_pio2(x::Float64)
    shifted = muladd(x, 0.6366197723675814, ROUNDER)
    k = shifted - ROUNDER
    a = x - k * 1.5707963407039642
    b = k * 1.3909067675399456e-8
    s = a + b
    bb = s - a
    e = (a - (s - bb)) + (b - bb) # (the sum of `a` and `b`, which is not exact, without its rounding)
    rest = ((e - k * 6.123233932053594e-17) - k * 6.368317178484799e-25) + k * 1.497384905065873e-33
    hi = s + rest
    return hi, rest - (hi - s), shifted
end

# the same for `x` in half turns (`sinpi(x)` and `cospi(x)`: `x - k/2` is exact), as the angle in radians
@inline function reduce_halfturns(x::Float64)
    shifted = muladd(x, 2.0, ROUNDER)
    r = x - 0.5 * (shifted - ROUNDER)
    z, z_lost = two_product(r, 3.141592653589793)
    z_lost = muladd(r, 1.2246467991473532e-16, z_lost)
    hi = z + z_lost
    return hi, z_lost - (hi - z), shifted
end

# (a number of more than 1e8 has the angle of its reduction wrong, and one of more than 1e15 the half turns: they are NaN, as are the infinities)
@inline function vector_sincos(x::Float64)
    hi, lo, shifted = reduce_pio2(x)
    sine, cosine = sincos_kernels(hi, lo)
    sin_value, cos_value = sincos_quadrant(sine, cosine, shifted)
    inside = abs(x) < 1.0e8
    return ifelse(inside, ifelse(x == 0.0, x, sin_value), NaN), ifelse(inside, cos_value, NaN)
end

@inline function vector_tan(x::Float64)
    hi, lo, shifted = reduce_pio2(x)
    sine, cosine = sincos_kernels(hi, lo)
    odd = (reinterpret(UInt64, shifted) & 0x1) == 0x1
    numerator = ifelse(odd, -cosine, sine)
    denominator = ifelse(odd, sine, cosine)
    # (the quotient, and the correction of it by the rounding of its product with the denominator)
    quotient = numerator / denominator
    product, product_lost = two_product(quotient, denominator)
    refined = quotient + ((numerator - product) - product_lost) / denominator
    return ifelse(abs(x) < 1.0e8, ifelse(x == 0.0, x, refined), NaN)
end

# (`sinpi` of an integer is a zero that has the sign of the number, and `cospi` of a half of an odd integer a zero without one)
@inline function vector_sincospi(x::Float64)
    hi, lo, shifted = reduce_halfturns(x)
    sine, cosine = sincos_kernels(hi, lo)
    sin_value, cos_value = sincos_quadrant(sine, cosine, shifted)
    inside = abs(x) < 1.0e15
    return ifelse(inside, ifelse(sin_value == 0.0, copysign(0.0, x), sin_value), NaN), ifelse(inside, ifelse(cos_value == 0.0, 0.0, cos_value), NaN)
end

# (the sine and the cosine alone: functions of their own, as a composed function is not always inlined, and then the loop that calls it is not vectorized)
@inline vector_sin(x::Float64) = first(vector_sincos(x))
@inline vector_cos(x::Float64) = last(vector_sincos(x))
@inline vector_sinpi(x::Float64) = first(vector_sincospi(x))
@inline vector_cospi(x::Float64) = last(vector_sincospi(x))

## atan, atan2, asin, acos

# `atan(a)` for `a >= 0` (and NaN) as FreeBSD's `s_atan.c` has it, with the range that `a` is in chosen by selects: the argument is `t = (a - c) / (1 + a * c)`
# for the nearest of 0, 1/2, 1, 3/2 and (for the largest) `-1/a`, and `atan(c)` is added to `atan(t)` as two numbers
@inline function atan_positive(a::Float64)
    k1 = a >= 0.4375
    k2 = a >= 0.6875
    k3 = a >= 1.1875
    k4 = a >= 2.4375
    numerator = ifelse(k4, -1.0, ifelse(k3, a - 1.5, ifelse(k2, a - 1.0, ifelse(k1, muladd(2.0, a, -1.0), a))))
    denominator = ifelse(k4, a, ifelse(k3, muladd(1.5, a, 1.0), ifelse(k2, a + 1.0, ifelse(k1, a + 2.0, 1.0))))
    high = ifelse(k4, 1.57079632679489655800, ifelse(k3, 9.82793723247329054082e-01, ifelse(k2, 7.85398163397448278999e-01, ifelse(k1, 4.63647609000806093515e-01, 0.0))))
    low = ifelse(k4, 6.12323399573676603587e-17, ifelse(k3, 1.39033110312309984516e-17, ifelse(k2, 3.06161699786838301793e-17, ifelse(k1, 2.26987774529616870924e-17, 0.0))))
    t = numerator / denominator
    w = t * t
    v = w * w
    odd = w * evalpoly(v, (3.33333333333329318027e-01, 1.42857142725034663711e-01, 9.09088713343650656196e-02, 6.66107313738753120669e-02, 4.97687799461593236017e-02, 1.62858201153657823623e-02))
    even = v * evalpoly(v, (-1.99999999998764832476e-01, -1.11111104054623557880e-01, -7.69187620504482999495e-02, -5.83357013379057348645e-02, -3.65315727442169155270e-02))
    return high - ((t * (odd + even) - low) - t)
end

@inline vector_atan(x::Float64) = copysign(atan_positive(abs(x)), x)

# the angle of `(x, y)`: of the smaller of `|x|` and `|y|` over the larger, which is at most 1 (and 0 for 0 over 0, and 1 for infinity over infinity), moved to the quadrant
@inline function vector_atan2(y::Float64, x::Float64)
    larger = max(abs(x), abs(y))
    smaller = min(abs(x), abs(y))
    ratio = ifelse(larger == 0.0, 0.0, ifelse(smaller == larger, 1.0, smaller / larger))
    angle = atan_positive(ratio)
    steep = abs(y) > abs(x)
    behind = signbit(x)
    # (a quarter turn or a half, with `angle` taken from it or added to it)
    turns = ifelse(steep, 1.5707963267948966, ifelse(behind, 3.141592653589793, 0.0))
    turns_lost = ifelse(steep, 6.123233995736766e-17, ifelse(behind, 1.2246467991473532e-16, 0.0))
    return copysign((turns + ifelse(steep != behind, -angle, angle)) + turns_lost, y)
end

# `asin(t^(1/2))` is `sqrt(t) * (1 + R(t))`, with `R` this quotient (`t` is `x^2` for a small `x`, and `(1 - |x|)/2` for the others)
@inline function arc_ratio(t::Float64)
    p = t * evalpoly(t, (1.66666666666666657415e-01, -3.25565818622400915405e-01, 2.01212532134862925881e-01, -4.00555345006794114027e-02, 7.91534994289814532176e-04, 3.47933107596021167570e-05))
    q = evalpoly(t, (1.0, -2.40339491173441421878e+00, 2.02094576023350569471e+00, -6.88283971605453293030e-01, 7.70381505559019352791e-02))
    return p / q
end

# (the part of the number that is its high 32 bits: the square of it is exact)
@inline high_word(x::Float64) = reinterpret(Float64, (reinterpret(UInt64, x) >> 32) << 32)

# `asin` and `acos` as FreeBSD's `e_asin.c` and `e_acos.c` have them: a polynomial quotient for `|x| < 1/2`, and the square root of `(1 - |x|)/2` for the others. A number of more than 1 is `NaN` (the square root of a negative number)
@inline function vector_asin(x::Float64)
    a = abs(x)
    small = a < 0.5
    t = ifelse(small, x * x, (1.0 - a) * 0.5)
    ratio = arc_ratio(t)
    s = Base.sqrt_llvm(t)
    near_one = 1.5707963267948966 - (2.0 * (s + s * ratio) - 6.123233995736766e-17)
    s_high = high_word(s)
    c = (t - s_high * s_high) / (s + s_high)
    p = 2.0 * s * ratio - (6.123233995736766e-17 - 2.0 * c)
    elsewhere = 0.7853981633974483 - (p - (0.7853981633974483 - 2.0 * s_high))
    return ifelse(small, muladd(x, ratio, x), copysign(ifelse(a >= 0.975, near_one, elsewhere), x))
end

@inline function vector_acos(x::Float64)
    a = abs(x)
    small = a < 0.5
    z = ifelse(small, x * x, (1.0 - a) * 0.5)
    ratio = arc_ratio(z)
    s = Base.sqrt_llvm(z)
    s_high = high_word(s)
    c = (z - s_high * s_high) / (s + s_high)
    negative = 3.141592653589793 - 2.0 * (s + (ratio * s - 6.123233995736766e-17))
    positive = ifelse(x == 1.0, 0.0, 2.0 * (s_high + (ratio * s + c)))
    middle = 1.5707963267948966 - (x - (6.123233995736766e-17 - x * ratio))
    return ifelse(small, middle, ifelse(x < 0.0, negative, positive))
end

## tanh, asinh, acosh, atanh

# `tanh(x)` is `x` times a polynomial of `x^2` (Julia's) up to a half, and `1 - 2 / (exp(2x) + 1)` from there on (which is 1 where the `exp` is infinite)
@inline function vector_tanh(x::Float64)
    z = x * x
    series = x * evalpoly(z, (1.0, -0.33333333333332904, 0.13333333333267555, -0.05396825393066753, 0.02186948742242217, -0.008863215974794633, 0.003591910693118715, -0.0014542587440487815, 0.0005825521659411748, -0.00021647574085351332, 5.5752458452673005e-5))
    return ifelse(abs(x) <= 0.5, series, copysign(1.0 - 2.0 / (vector_exp(2.0 * abs(x)) + 1.0), x))
end

# the three inverses are `log` of a number and a small correction to it, for each of its ranges (with the number and the correction chosen by selects, so that there is one `log`):
# `asinh(a)` is `log1p(a + a^2 / (1 + sqrt(1 + a^2)))`, and `log(a) + log(2)` where `a^2` is too large for that
@inline function vector_asinh(x::Float64)
    a = abs(x)
    large = a > 2.68435456e8
    w = a * a
    z, c = log1p_parts(a + w / (1.0 + Base.sqrt_llvm(1.0 + w)))
    return copysign(log_plus(ifelse(large, a, z), ifelse(large, 0.6931471805599453, c)), x)
end

# `acosh(x)` is `log(2x - 1 / (x + sqrt(x^2 - 1)))` from 2 on, `log1p(t + sqrt(2t + t^2))` with `t = x - 1` below that, and `log(x) + log(2)` where `x^2` is too large; it is `NaN` below 1
@inline function vector_acosh(x::Float64)
    large = x > 2.68435456e8
    t = x - 1.0
    z_near, c_near = log1p_parts(t + Base.sqrt_llvm(muladd(t, t, 2.0 * t)))
    from_two = x >= 2.0
    z_two = muladd(2.0, x, -1.0 / (x + Base.sqrt_llvm(muladd(x, x, -1.0))))
    z = ifelse(large, x, ifelse(from_two, z_two, z_near))
    c = ifelse(large, 0.6931471805599453, ifelse(from_two, 0.0, c_near))
    return ifelse(x < 1.0, NaN, log_plus(z, c))
end

# `atanh(x)` is half of `log1p(2|x| / (1 - |x|))` (infinite at 1, `NaN` above it)
@inline function vector_atanh(x::Float64)
    a = abs(x)
    z, c = log1p_parts(2.0 * a / (1.0 - a))
    return copysign(0.5 * log_plus(z, c), x)
end

## sind, cosd, tand: the angle in degrees is reduced by a quarter turn (90 degrees, so that the reduced number is exact), then made radians as two numbers

@inline function reduce_degrees(x::Float64)
    shifted = muladd(x, 0.011111111111111112, ROUNDER)
    r = x - (shifted - ROUNDER) * 90.0
    z, z_lost = two_product(r, 0.017453292519943295)
    z_lost = muladd(r, 2.9486522708701687e-19, z_lost)
    hi = z + z_lost
    return hi, z_lost - (hi - z), shifted
end

# (as for `sinpi`: the sign of a zero, and `NaN` where the reduction is not exact)
@inline function vector_sincosd(x::Float64)
    hi, lo, shifted = reduce_degrees(x)
    sine, cosine = sincos_kernels(hi, lo)
    sin_value, cos_value = sincos_quadrant(sine, cosine, shifted)
    inside = abs(x) < 1.0e15
    return ifelse(inside, ifelse(sin_value == 0.0, copysign(0.0, x), sin_value), NaN), ifelse(inside, ifelse(cos_value == 0.0, 0.0, cos_value), NaN)
end

@inline vector_sind(x::Float64) = first(vector_sincosd(x))
@inline vector_cosd(x::Float64) = last(vector_sincosd(x))
@inline function vector_tand(x::Float64)
    sine, cosine = vector_sincosd(x)
    return sine / cosine
end

## sqrt

# (the square root of a negative number is NaN here, as a branch that throws keeps a loop from being vectorized)
@inline vector_sqrt(x::T) where {T <: Union{Float32, Float64}} = ifelse(x < zero(T), T(NaN), Base.sqrt_llvm(x))

## the `Float32` ones are the `Float64` ones, rounded: a number of 24 bits gets a result that is as near the true one as the one of 53 allows

@inline narrow(y::Float64) = Float32(y)
@inline narrow(y::Tuple{Float64, Float64}) = (Float32(y[1]), Float32(y[2]))

## what Julia's functions are, for the programs that do not have `vector_math` (not inlined, as they are not there)

for f in (:exp, :exp2, :sin, :cos, :sincos, :tan, :sinh, :cosh, :sinpi, :cospi, :sincospi, :sqrt)
    @eval @noinline $(Symbol(:julia_, f))(x::Union{Float32, Float64}) = @invoke Base.$f(x::Union{Float32, Float64})
end
for f in (:tanh, :asin, :acos, :atan, :asinh, :acosh, :atanh)
    @eval @noinline $(Symbol(:julia_, f))(x::Union{Float32, Float64}) = @invoke Base.$f(x::Union{Float32, Float64})
end
for f in (:sind, :cosd, :tand)
    @eval @noinline $(Symbol(:julia_, f))(x::Union{Float32, Float64}) = @invoke Base.$f(x::Real)
end
# `log1p` and `expm1` are methods of each type, so that there is nothing generic to call past the ones of the table: these are theirs (Julia 1.14's `special/log.jl` and `special/exp.jl`),
# with the functions of `Base.Math` that they are made of
@noinline function julia_log1p(x::Float64)
    if x > -1.0
        x == Inf && return x
        if -1.1102230246251565e-16 < x < 1.1102230246251565e-16
            return x
        elseif -0.06058693718652422 < x < 0.06449445891785943
            return Base.Math.log_proc2(x)
        end
        z = 1.0 + x
        zu = reinterpret(UInt64, z)
        s = reinterpret(Float64, 0x7fe0_0000_0000_0000 - (zu & 0xfff0_0000_0000_0000))
        m = ((zu >> 52) % Int) & 0x07ff - 1023
        c = m > 0 ? 1.0 - (z - x) : x - (z - 1.0)
        y = reinterpret(Float64, (zu & 0x000f_ffff_ffff_ffff) | 0x3ff0_0000_0000_0000)
        mf = Float64(m)
        F = (y + 3.5184372088832e13) - 3.5184372088832e13
        f = (y - F) + c * s
        return Base.Math.log_proc1(y, mf, F, f)
    elseif x == -1.0
        return -Inf
    elseif isnan(x)
        return NaN
    end
    Base.Math.throw_complex_domainerror_neg1(:log1p, x)
end

@noinline function julia_log1p(x::Float32)
    if x > -1.0f0
        x == Inf32 && return x
        if -5.9604645f-8 < x < 5.9604645f-8
            return x
        elseif -0.06058694f0 < x < 0.06449446f0
            return Base.Math.log_proc2(x)
        end
        z = 1.0f0 + x
        zu = reinterpret(UInt32, z)
        s = reinterpret(Float32, 0x7f000000 - (zu & 0xff80_0000))
        m = Int(zu >> 23) & 0x00ff - 127
        c = m > 0 ? 1.0f0 - (z - x) : x - (z - 1.0f0)
        y = reinterpret(Float32, (zu & 0x007f_ffff) | 0x3f80_0000)
        mf = Float32(m)
        F = (y + 65536.0f0) - 65536.0f0
        f = (y - F) + s * c
        return Base.Math.log_proc1(y, mf, F, f)
    elseif x == -1.0f0
        return -Inf32
    elseif isnan(x)
        return NaN32
    end
    Base.Math.throw_complex_domainerror_neg1(:log1p, x)
end

@noinline function julia_expm1(x::Float64)
    T = Float64
    if -0.2876820724517809 <= x <= 0.22314355131420976
        return Base.Math.expm1_small(x)
    elseif !(abs(x) <= Base.Math.MIN_EXP(Float64))
        isnan(x) && return x
        x > Base.Math.MAX_EXP(Float64) && return Inf
        x < Base.Math.MIN_EXP(Float64) && return -1.0
    end
    N_float = muladd(x, Base.Math.LogBo256INV(Val(:ℯ), T), Base.Math.MAGIC_ROUND_CONST(T))
    N = reinterpret(UInt64, N_float) % Int32
    N_float -= Base.Math.MAGIC_ROUND_CONST(T)
    r = muladd(N_float, Base.Math.LogBo256U(Val(:ℯ), T), x)
    r = muladd(N_float, Base.Math.LogBo256L(Val(:ℯ), T), r)
    k = Int64(N >> 8)
    jU, jL = Base.Math.table_unpack(N)
    p = Base.Math.expm1b_kernel(Val(:ℯ), r)
    twopk = reinterpret(Float64, (1023 + k) << 52)
    twopnk = reinterpret(Float64, (1023 - k) << 52)
    k >= 106 && return reinterpret(Float64, (1022 + k) << 52) * (jU + muladd(jU, p, jL)) * 2
    k >= 53 && return twopk * (jU + muladd(jU, p, (jL - twopnk)))
    k <= -2 && return twopk * (jU + muladd(jU, p, jL)) - 1
    return twopk * ((jU - twopnk) + fma(jU, p, jL))
end

@noinline function julia_expm1(x::Float32)
    x > Base.Math.MAX_EXP(Float32) && return Inf32
    x < Base.Math.MIN_EXP(Float32) && return -1.0f0
    if -0.2876821f0 <= x <= 0.22314355f0
        return Base.Math.expm1_small(x)
    end
    x = Float64(x)
    N_float = round(x * Base.Math.Ln2INV(Float64))
    N = unsafe_trunc(Int64, N_float)
    r = muladd(N_float, Base.Math.Ln2(Float64), x)
    hi = evalpoly(r, (1.0, 0.5, 0.16666667546642386, 0.041666183019487026, 0.008332997481506921, 0.0013966479175977883, 0.0002004037059220124))
    small_part = r * hi
    twopk = reinterpret(Float64, (N + 1023) << 52)
    return Float32(muladd(twopk, small_part, twopk - 1.0))
end

# (the method of two numbers of the same type: its type is what finds it past the ones of the table)
const ATAN2_SIGNATURE = Tuple{T, T} where T <: Union{Float32, Float64}
@noinline julia_atan2(y::Union{Float32, Float64}, x::Union{Float32, Float64}) = invoke(Base.atan, ATAN2_SIGNATURE, y, x)
# (these are methods of their own for each type, so that what is called is the function of `Base.Math` that they call)
@noinline julia_log(x::Union{Float32, Float64}) = Base.Math._log(x, Val(:ℯ), :log)
@noinline julia_log2(x::Union{Float32, Float64}) = Base.Math._log(x, Val(2), :log2)
@noinline julia_log10(x::Union{Float32, Float64}) = Base.Math._log(x, Val(10), :log10)

for (f, kernel) in ((:exp, :vector_exp), (:exp2, :vector_exp2), (:log, :vector_log), (:log2, :vector_log2), (:log10, :vector_log10),
                    (:sin, :vector_sin), (:cos, :vector_cos), (:sincos, :vector_sincos), (:tan, :vector_tan), (:sinh, :vector_sinh), (:cosh, :vector_cosh),
                    (:sinpi, :vector_sinpi), (:cospi, :vector_cospi), (:sincospi, :vector_sincospi),
                    (:tanh, :vector_tanh), (:asin, :vector_asin), (:acos, :vector_acos), (:atan, :vector_atan), (:asinh, :vector_asinh), (:acosh, :vector_acosh), (:atanh, :vector_atanh),
                    (:sind, :vector_sind), (:cosd, :vector_cosd), (:tand, :vector_tand), (:log1p, :vector_log1p), (:expm1, :vector_expm1))
    julia_f = Symbol(:julia_, f)
    @eval begin
        @override @inline Base.$f(x::Float64) = program_vector_math() ? $kernel(x) : $julia_f(x)
        @override @inline Base.$f(x::Float32) = program_vector_math() ? narrow($kernel(Float64(x))) : $julia_f(x)
    end
end
@override @inline Base.sqrt(x::Float64) = program_vector_math() ? vector_sqrt(x) : julia_sqrt(x)
@override @inline Base.sqrt(x::Float32) = program_vector_math() ? vector_sqrt(x) : julia_sqrt(x)
@override @inline Base.atan(y::Float64, x::Float64) = program_vector_math() ? vector_atan2(y, x) : julia_atan2(y, x)
@override @inline Base.atan(y::Float32, x::Float32) = program_vector_math() ? Float32(vector_atan2(Float64(y), Float64(x))) : julia_atan2(y, x)
