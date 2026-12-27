# `erfcx`, `erfi` and `dawson` of real numbers in Julia, for `libraries = :replace` (and so WebAssembly): SpecialFunctions
# calls OpenSpecFun for them, which such a program cannot load. (`erfcx` is what `logccdf` and `logcdf` of a `Normal`
# are made of.) The results are within a few units of the last digit of the exact ones, and so can differ from Julia's by
# that much. The Bessel and Airy functions are in `StaticRuntimeBesselsExt.jl`.
#
# `erfc` (what the cumulative distribution of a normal distribution is made of) is made of polynomials and an `exp` that LLVM can vectorize, in the place of
# the call of the math library, with `libraries = :replace` and with `vector_math`.

module StaticRuntimeSpecialFunctionsExt

using StaticRuntime: StaticRuntime
using SpecialFunctions: SpecialFunctions, erfc

# exp(x^2), with the rounding of `x^2` corrected for
expsq(x::Float64) = (s = x * x; exp(s) * (1 + fma(x, x, -s)))

## --- erfcx

function static_erfcx(x::Float64)
    x < -27 && return Inf # (larger than the largest number)
    x < 0 && return 2 * expsq(x) - positive_erfcx(-x)
    return positive_erfcx(x)
end

# for `x >= 0` (or `NaN`): from `erfc` of the math library where `x` is small, and by the continued fraction
# `1 / (sqrt(pi) * (x + (1/2) / (x + 1 / (x + (3/2) / (x + ...)))))` where `erfc` becomes too small
function positive_erfcx(x::Float64)
    (x < 3 || isnan(x)) && return expsq(x) * erfc(x)
    f = x
    for n in 40:-1:1
        f = x + (n / 2) / f
    end
    return inv(sqrt(pi) * f)
end

## --- erfc for `vector_math`

# `erfc(a)` for `a >= 0` (and `a` of at most 30, where it is zero): `exp(-a^2) * erfcx(a)`, with `erfcx` the quotient of two polynomials
# in `a` up to 3 and, from there on, `(1/sqrt(pi) + y * p(y) / q(y)) / a` with `y = 1/a^2`. That is written with the polynomials in `a^2` (their coefficients in
# the other order), so that both are one quotient and there is a single division. (`tools/erfc_coefficients.jl` makes the coefficients. They are fits to
# the minimum of the largest relative error, 6e-16 in the one and 4e-16 in the other, which is what the evaluation in `Float64` leaves of them)
@inline function erfc_positive(a::Float64)
    a = min(a, 30.0)
    # (`a^2` as the sum of two numbers: the error of its rounding is `exp(-a^2)`'s relative error otherwise, which is as large as `a^2` is)
    split = 134217729.0 * a
    high = split - (split - a)
    low = a - high
    square = a * a
    square_lost = ((high * high - square) + 2.0 * high * low) + low * low
    mid_numerator = evalpoly(a, (1.0, 1.402782165229128, 0.9972776423711462, 0.42328568307071496, 0.11167691984341198, 0.01722578279840611, 0.0012183143814268305, -2.4926599064731394e-9))
    mid_denominator = evalpoly(a, (1.0, 2.531161332324709, 2.853387358320961, 1.864079979647958, 0.7657517198083531, 0.19899310617986077, 0.030534513383125492, 0.0021592521911627726))
    tail_p = evalpoly(square, (-12.525616970770356, -407.23827192339155, -740.6017963047336, -411.17322493743455, -92.04896307961377, -8.663712208098145, -0.28209479177387803))
    tail_q = evalpoly(square, (1202.774468269491, 4271.801681458881, 4457.627417381338, 1906.2106588372703, 370.8731683640848, 32.21206013276073, 1.0))
    tail_numerator = muladd(0.5641895835477563 * square, tail_q, tail_p)
    tail_denominator = a * square * tail_q
    near = a < 3.0
    quotient = ifelse(near, mid_numerator, tail_numerator) / ifelse(near, mid_denominator, tail_denominator)
    return StaticRuntime.vector_exp(-square) * (1.0 - square_lost) * quotient
end

@inline function vector_erfc(x::Float64)
    positive = erfc_positive(abs(x))
    return ifelse(x < 0.0, 2.0 - positive, positive)
end

# (a method for each of the types that the quotients are for: a call of another type is `erfc` of SpecialFunctions)
@inline erfc_replacement(x::Float64) = vector_erfc(x)
@inline erfc_replacement(x::Float32) = Float32(vector_erfc(Float64(x)))

## --- Dawson's integral, `exp(-x^2)` times the integral of `exp(t^2)` from 0 to `x`

function static_dawson(x::Float64)
    a = abs(x)
    a < 1 && return dawson_series(x)
    a < 7 && return copysign(dawson_sum(a), x)
    return copysign(dawson_asymptotic(a), x)
end

# the Taylor series, `x * sum((-2x^2)^n / (2n+1)!!)`
function dawson_series(x::Float64)
    term = x
    total = x
    for n in 1:30
        term *= -2 * x * x / (2n + 1)
        total += term
    end
    return total
end

# Rybicki's sum, `sum(exp(-(x - n*h)^2) / n for odd n) / sqrt(pi)`, whose error is of the order of `exp(-(pi/2h)^2)`
function dawson_sum(x::Float64)
    h = 0.25
    even = 2 * round(Int, x / 2h)
    offset = x - even * h
    total = 0.0
    for m in -29:2:29
        total += exp(-(offset - m * h)^2) / (even + m)
    end
    return total / sqrt(pi)
end

# `sum((2k-1)!! / (2x^2)^k) / 2x`, for large `x`, where its terms become small long before they grow
function dawson_asymptotic(x::Float64)
    term = 1.0
    total = 1.0
    for k in 1:30
        term *= (2k - 1) / (2 * x * x)
        total += term
    end
    return total / (2x)
end

## --- erfi, `-i * erf(i * x)`

function static_erfi(x::Float64)
    a = abs(x)
    a > 27 && return copysign(Inf, x)
    if a < 3 || isnan(x) # the Taylor series, whose terms are all of one sign
        power = x
        total = x
        for n in 1:60
            power *= x * x / n
            total += power / (2n + 1)
        end
        return 2 / sqrt(pi) * total
    end
    # (`exp(x^2)` in two halves, as it overflows before the result does)
    s = x * x
    half = exp(s / 2)
    return half * (half * (1 + fma(x, x, -s)) * (2 / sqrt(pi) * static_dawson(x)))
end

## --- The forms of the calls

# (a complex number, or a `BigFloat`: the name of this function is in what compiling says)
not_supported_with_libraries_replace(f) = error("this function of a complex number or a `BigFloat` is not supported with `libraries = :replace`")

for f in (:static_erfcx, :static_dawson, :static_erfi)
    @eval $f(x::Union{Float32, Float16}) = oftype(x, $f(Float64(x)))
    @eval $f(x) = not_supported_with_libraries_replace(x)
end

function __init__()
    # (`erfc` of a number is a call of the math library, which `libraries = :replace` does without; and with `vector_math` it is the same quotients, which the vectorizer can use)
    StaticRuntime.replace_on_target!(:replace, SpecialFunctions.erfc, erfc_replacement)
    StaticRuntime.replace_on_target!(:vector_math, SpecialFunctions.erfc, erfc_replacement)
    StaticRuntime.replace_on_target!(:replace, SpecialFunctions._erfcx, static_erfcx)
    StaticRuntime.replace_on_target!(:replace, SpecialFunctions._erfi, static_erfi)
    StaticRuntime.replace_on_target!(:replace, SpecialFunctions._dawson, static_dawson)
end

end
