# SpecialFunctions: the functions that it takes from libraries (OpenSpecFun, AMOS, the math library), which
# `libraries = :replace` has in Julia: `erfcx`, `erfi` and `dawson` here, and the Bessel and Airy functions from
# Bessels.jl.

using SpecialFunctions
import Bessels # (its names are those of SpecialFunctions: loading it is what gives them with `libraries = :replace`)

function erf_values()
    for x in (-30.0, -8.0, -5.5, -0.5, 0.0, 0.5, 0.99, 1.0, 2.9, 3.0, 6.9, 7.0, 12.0, 26.0, 1.0e10, Inf, -Inf, NaN)
        println(round(erfcx(x + opaque(0)); sigdigits = 12), " ", round(dawson(x + opaque(0)); sigdigits = 12), " ", round(erfi(x + opaque(0)); sigdigits = 12))
    end
    println(round(Float64(erf(0.7f0 + opaque(0))); sigdigits = 6), " ", round(Float64(gamma(4.5f0 + opaque(0))); sigdigits = 6))
    println(round(Float64(erfi(1.5f0 + opaque(0))); sigdigits = 6), " ", round(Float64(dawson(1.5f0 + opaque(0))); sigdigits = 6))
    return round(Float64(erfcx(1.5f0 + opaque(0))); sigdigits = 6)
end

short(x::Real) = round(x; sigdigits = 9)
short(x::Complex) = complex(short(real(x)), short(imag(x)))

# (negative orders and arguments among them, where Bessels.jl's own `besselix` and `besselkx` are not those of AMOS)
function bessel_values()
    for x in (0.1, 1.7, 12.3)
        x += opaque(0)
        println(short(besselj0(x)), " ", short(besselj1(x)), " ", short(bessely0(x)), " ", short(bessely1(x)))
        println(short(besselj(0.5, x)), " ", short(besselj(-2, x)), " ", short(bessely(2.3, x)), " ", short(besseli(-3, x)), " ", short(besselk(-2.3, x)))
        println(short(besselix(1, x)), " ", short(besselix(-3, -x)), " ", short(besselix(20, -x)), " ", short(besselkx(-2, x)), " ", short(besselkx(-0.5, x)))
        println(short(hankelh1(1, x)), " ", short(hankelh2(0.5, x)), " ", short(sphericalbesselj(1, x)))
        println(short(airyai(x)), " ", short(airybi(-x)), " ", short(airyaiprime(x)), " ", short(airybiprime(x)))
    end
    return 0
end

@testset "SpecialFunctions" begin
    check_cases([erf_values, bessel_values])
    check_cases([erf_values, bessel_values]; libraries = :replace)
end
