# The Bessel and Airy functions of SpecialFunctions for `libraries = :replace` (and so WebAssembly), by those of
# Bessels.jl, which is Julia code: SpecialFunctions calls AMOS (in OpenSpecFun) and the math library, which such a
# program cannot load. This is used when both packages are loaded, and is for real orders and arguments. Differences from
# Julia: the last digits (more of them for large arguments), and where AMOS throws (an infinite result at zero, or an
# overflow) these give `Inf`.

module StaticRuntimeBesselsExt

using StaticRuntime: StaticRuntime
using SpecialFunctions: SpecialFunctions
using Bessels: Bessels

# (as in the SpecialFunctions extension: the name is in what compiling says)
real_arguments_only(args...) = error("with `libraries = :replace`, the Bessel and Airy functions are only of real orders and arguments")

for f in (:besselj0, :besselj1, :bessely0, :bessely1, :airyai, :airyaiprime, :airybi, :airybiprime)
    g = Symbol(:static_, f)
    @eval $g(x::Real) = Bessels.$f(float(x))
    @eval $g(x) = real_arguments_only(x)
end

for f in (:besselj, :bessely, :hankelh1, :hankelh2)
    g = Symbol(:static_, f)
    @eval $g(nu::Real, x::Real) = Bessels.$f(nu, float(x))
    @eval $g(nu, x) = real_arguments_only(nu, x)
end

# The modified functions, with what Bessels.jl (0.2) gets wrong for them put right by their symmetries:
# `K(-nu, x) = K(nu, x)`, `I(-n, x) = I(n, x)` for a whole number `n`, and `I(n, -x) = (-1)^n * I(n, x)`
static_besselk(nu::Real, x::Real) = Bessels.besselk(abs(nu), float(x))
static_besselkx(nu::Real, x::Real) = Bessels.besselkx(abs(nu), float(x))
static_besseli(nu::Real, x::Real) = Bessels.besseli(isinteger(nu) ? abs(nu) : nu, float(x))
function static_besselix(nu::Real, x::Real)
    isinteger(nu) || return Bessels.besselix(nu, float(x))
    value = Bessels.besselix(abs(nu), abs(float(x)))
    return x < 0 && isodd(Int(abs(nu))) ? -value : value
end
for f in (:static_besselk, :static_besselkx, :static_besseli, :static_besselix)
    @eval $f(nu, x) = real_arguments_only(nu, x)
end

function __init__()
    for (f, g) in ((SpecialFunctions.besselj0, static_besselj0), (SpecialFunctions.besselj1, static_besselj1),
                   (SpecialFunctions.bessely0, static_bessely0), (SpecialFunctions.bessely1, static_bessely1),
                   (SpecialFunctions.airyai, static_airyai), (SpecialFunctions.airyaiprime, static_airyaiprime),
                   (SpecialFunctions.airybi, static_airybi), (SpecialFunctions.airybiprime, static_airybiprime),
                   (SpecialFunctions.besselj, static_besselj), (SpecialFunctions.bessely, static_bessely),
                   (SpecialFunctions.hankelh1, static_hankelh1), (SpecialFunctions.hankelh2, static_hankelh2),
                   (SpecialFunctions.besselk, static_besselk), (SpecialFunctions.besselkx, static_besselkx),
                   (SpecialFunctions.besseli, static_besseli), (SpecialFunctions.besselix, static_besselix))
        StaticRuntime.replace_on_target!(:replace, f, g)
    end
end

end
