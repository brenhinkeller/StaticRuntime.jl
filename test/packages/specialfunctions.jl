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

# `erfc` (the cumulative distribution of a normal distribution is made of it) has its own form with `vector_math`
# (not a number of 1e-300 or less: the `round` with `sigdigits` scales by a power of ten, which is `x^y` of two floats, and a last digit of it is what the printed number shows)
function erfc_values()
    for x in (-30.0, -6.0, -2.5, -0.7, -1.0e-9, 0.0, 1.0e-9, 0.3, 1.0, 2.9, 3.1, 8.0, 9.5, 30.0, Inf, -Inf, NaN)
        println(round(erfc(x + opaque(0)); sigdigits = 12), " ", round(Float64(erfc(Float32(x) + opaque(0))); sigdigits = 4))
    end
    return 0
end

@testset "erfc with vector_math" begin
    ext = Base.get_extension(StaticRuntime, :StaticRuntimeSpecialFunctionsExt)
    # (the error in units in the last place of the true value; Julia's, which is the math library's, is within 2.5 of them)
    ulps(x) = (b = setprecision(() -> erfc(big(x)), 300); Float64(abs(big(ext.vector_erfc(x)) - b) / big(eps(Float64(b)))))
    xs = vcat(range(-6, 6, length = 4001), 3 .* randn(4000), range(2.9, 27.3, length = 2000), range(-1, 1, length = 2001))
    @test maximum(ulps, filter(x -> erfc(x) > 1.0e-300, xs)) < 7
    @test ext.vector_erfc(0.0) === 1.0 && ext.vector_erfc(-0.0) === 1.0 && ext.vector_erfc(Inf) === 0.0 && ext.vector_erfc(-Inf) === 2.0 && isnan(ext.vector_erfc(NaN))
    @test ext.vector_erfc(30.0) === 0.0 && ext.vector_erfc(-30.0) === 2.0
    @test ext.vector_erfc(27.2) ≈ erfc(27.2) rtol = 1.0e-13
    @test all(x -> ext.vector_erfc(x) + ext.vector_erfc(-x) ≈ 2, 0.0:0.37:8.0)
    # (the call of the math library is what is there without it, and what the polynomials are there instead of with it)
    function erfc_sum()
        s = 0.0
        for i in 1:100
            s += erfc(opaque(i * 0.03 - 1.0))
        end
        println(s)
        return 0
    end
    llvm(; kwargs...) = String(read(compile_executable(StaticRuntime.make_main(erfc_sum), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = StaticRuntime.default_target().triple, output = :llvmir, optimize = false, libraries = :system, kwargs...)))
    calls_libm(code) = occursin(r"@\"?erfc\"?\(", code)
    # (the polynomials are there too with `libraries = :replace`, which does without the math library, and so with `vector_math` off)
    @test calls_libm(llvm(; vector_math = false)) && !calls_libm(llvm(; vector_math = true)) && !calls_libm(llvm(; vector_math = false, libraries = :replace))
    check_cases([erfc_values]; vector_math = false)
    check_cases([erfc_values]; vector_math = true)
end

# `erf` is the same, with the quotients of `erfc` from 1 on
function erf_special_values()
    for x in (-8.0, -3.1, -2.9, -1.0, -0.7, -1.0e-9, -0.0, 0.0, 1.0e-300, 1.0e-9, 0.3, 0.999, 1.001, 2.9, 3.1, 6.0, 30.0, Inf, -Inf, NaN)
        println(round(erf(x + opaque(0)); sigdigits = 12), " ", round(Float64(erf(Float32(x) + opaque(0))); sigdigits = 4))
    end
    return 0
end

@testset "erf with vector_math" begin
    ext = Base.get_extension(StaticRuntime, :StaticRuntimeSpecialFunctionsExt)
    # (the error in units in the last place of the true value; Julia's is within 1 of them)
    ulps(x) = (b = setprecision(() -> erf(big(x)), 300); Float64(abs(big(ext.vector_erf(x)) - b) / big(eps(Float64(b)))))
    xs = vcat(range(-8, 8, length = 4001), 3 .* randn(4000), range(-1.2, 1.2, length = 2001), 10.0 .^ range(-300, -1, length = 500))
    @test maximum(ulps, xs) < 2
    @test ext.vector_erf(0.0) === 0.0 && ext.vector_erf(-0.0) === -0.0 && ext.vector_erf(Inf) ≈ 1 && ext.vector_erf(-Inf) ≈ -1 && isnan(ext.vector_erf(NaN))
    @test ext.vector_erf(1.0e-300) === erf(1.0e-300)
    @test all(x -> ext.vector_erf(-x) === -ext.vector_erf(x), 0.0:0.37:8.0)
    function erf_sum()
        s = 0.0
        for i in 1:100
            s += erf(opaque(i * 0.03 - 1.0))
        end
        println(s)
        return 0
    end
    llvm(; kwargs...) = String(read(compile_executable(StaticRuntime.make_main(erf_sum), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = StaticRuntime.default_target().triple, output = :llvmir, optimize = false, libraries = :system, kwargs...)))
    # (Julia's `erf` of a `Float64` is Julia's own code, not a call of the math library, so it is the code that differs here)
    @test llvm(; vector_math = true) != llvm(; vector_math = false)
    @test !occursin(r"@\"?erf\"?\(", llvm(; vector_math = true, libraries = :replace))
    check_cases([erf_special_values]; vector_math = false)
    check_cases([erf_special_values]; vector_math = true)
end

@testset "SpecialFunctions" begin
    check_cases([erf_values, bessel_values])
    check_cases([erf_values, bessel_values]; libraries = :replace)
end
