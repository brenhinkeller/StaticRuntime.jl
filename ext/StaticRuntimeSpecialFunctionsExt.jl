# `erfcx`, `erfi` and `dawson` of real numbers in Julia, for `libraries = :replace` (and so WebAssembly): SpecialFunctions
# calls OpenSpecFun for them, which such a program cannot load. (`erfcx` is what `logccdf` and `logcdf` of a `Normal`
# are made of.) The results are within a few units of the last digit of the exact ones, and so can differ from Julia's by
# that much. The Bessel and Airy functions are in `StaticRuntimeBesselsExt.jl`.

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
    StaticRuntime.replace_on_target!(:replace, SpecialFunctions._erfcx, static_erfcx)
    StaticRuntime.replace_on_target!(:replace, SpecialFunctions._erfi, static_erfi)
    StaticRuntime.replace_on_target!(:replace, SpecialFunctions._dawson, static_dawson)
end

end
