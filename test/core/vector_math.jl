# `vector_math`: `exp`, `log`, `sin`, `cos` and the other elementary functions of a `Float64` (and `Float32`) made of polynomials with no table and no branch (src/overrides/vector_math.jl), on by default with `optimize`.
# The results are not always Julia's, so what is tested is how far they are from the true ones, the numbers that are not ordinary ones, and that a program has them where it is asked for and not otherwise.

@testset "vector_math: elementary functions as polynomials" begin
    SR = StaticRuntime
    # (the error of `f` at `x`, in units in the last place of the true value `g(big(x))`)
    ulps(f, g, x) = (b = setprecision(() -> g(big(x)), 300); Float64(abs(big(f(x)) - b) / big(eps(Float64(b)))))
    worst(f, g, xs) = maximum(x -> ulps(f, g, x), xs)
    uniform(lo, hi, n) = lo .+ (hi - lo) .* rand(n)

    @testset "the option" begin
        stages(o) = StaticRuntime.optimize_stages(o)
        target(triple) = StaticRuntime.cross_target(triple)
        x86, wasm, arm = target("x86_64-unknown-linux-gnu"), target("wasm64-unknown-unknown"), target("aarch64-unknown-linux-gnu")
        @test StaticRuntime.resolve_vector_math(:auto, stages(false), x86) === false
        @test StaticRuntime.resolve_vector_math(true, stages(false), x86) === true && StaticRuntime.resolve_vector_math(false, stages(true), x86) === false
        @test_throws ArgumentError StaticRuntime.resolve_vector_math(:sometimes, stages(true), x86)
        # (`:O2`, `:O3` and `:llvm` are the optimizer of LLVM alone: what the program computes is Julia's)
        @test all(o -> StaticRuntime.resolve_vector_math(:auto, stages(o), x86) === false, (:O2, :O3, :llvm)) && StaticRuntime.resolve_vector_math(true, stages(:O2), x86) === true
        # (what `:auto` is for vectors of 128, 256 and 512 bits: each has the functions of the one before and more)
        group(bits) = StaticRuntime.auto_vector_math(StaticRuntime.system_of(x86), bits)
        @test group(128) == StaticRuntime.VECTOR_MATH_128 && group(256) == StaticRuntime.VECTOR_MATH_256 && group(512) == StaticRuntime.VECTOR_MATH_512
        @test issubset(group(128), group(256)) && issubset(group(256), group(512)) && length(group(128)) < length(group(256)) < length(group(512))
        @test !any(f -> f in group(512), (:asin, :acos, :tanh, :exp10)) && :exp in group(256) && !(:exp in group(128)) && :sin in group(512) && !(:sin in group(256))
        # (the width of the vectors of a program for x86-64: the CPU, or `vector_width`; AArch64 has 128)
        machine(cpu, features = "") = (; triple = "x86_64-unknown-linux-gnu", cpu, features)
        bits(args...) = StaticRuntime.x86_vector_bits(machine(args...))
        @test bits("generic") == 128 && bits("x86-64") == 128 && bits("sandybridge") == 128
        @test bits("haswell") == 256 && bits("znver3") == 256 && bits("generic", "+avx2,+fma") == 256
        @test bits("skylake-avx512") == 256 && bits("skylake-avx512", "-prefer-128-bit,-prefer-256-bit") == 512 && bits("generic", "+avx512f,-prefer-256-bit") == 512
        @test bits("skylake-avx512", "+prefer-128-bit") == 128 && bits("haswell", "+prefer-128-bit") == 128
        @test StaticRuntime.vector_bits(x86) == 128 && StaticRuntime.vector_bits(arm) == 128
        # (the CPUs of AArch64 with SVE that is wider than the 128 bits of NEON; the others, with their own, are 128)
        wide(cpu) = StaticRuntime.vector_bits(StaticRuntime.cross_target("aarch64-unknown-linux-gnu"; cpu))
        @test wide("neoverse-v1") == 256 && wide("a64fx") == 512 && wide("neoverse-n2") == 128 && wide("neoverse-v2") == 128 && wide("apple-m1") == 128 && wide("generic") == 128
        @test StaticRuntime.vector_bits(StaticRuntime.with_vector_width(StaticRuntime.cross_target("x86_64-unknown-linux-gnu"; cpu = "skylake-avx512"), 512)) == 512
        # (`:auto` on the vectors of 128 bits is the functions that are faster there, `true` is all of them, and WebAssembly has all of them: there is no `libm` there)
        picked = StaticRuntime.resolve_vector_math(:auto, stages(true), arm)
        @test picked isa Tuple{Vararg{Symbol}} && :log in picked && :sqrt in picked && !(:sin in picked) && !(:exp in picked)
        @test StaticRuntime.resolve_vector_math(true, stages(true), arm) === true && StaticRuntime.resolve_vector_math(:auto, stages(true), wasm) === true
        @test StaticRuntime.resolve_vector_math(:auto, stages(false), arm) === false
        # (the calls that are replaced are those that are named: `log` and `sqrt` are, `sin` and `exp` are not, and every one is with `true`)
        replaced(f, vm) = StaticRuntime.target_replacement(StaticRuntime.REGISTRY.replacements, arm, false, f; vector_math = vm) !== nothing
        @test replaced(Base.log, picked) && replaced(Base.sqrt, picked) && !replaced(Base.sin, picked) && !replaced(Base.exp, picked)
        @test replaced(Base.sin, true) && replaced(Base.exp, true) && !replaced(Base.sin, false) && !replaced(Base.log, false)
    end

    @testset "how far they are from the true values" begin
        Random.seed!(7)
        # (the function, the true one, the numbers to try, and the most that it may be away: Julia's own are at 0.5 to 0.8)
        angles = vcat(uniform(-4, 4, 4_000), uniform(-1000, 1000, 2_000), uniform(-1.0e8, 1.0e8, 1_000), 1.0e-5 .* rand(500), π / 2, π, 1.0e5)
        turns = vcat(uniform(-4, 4, 4_000), uniform(-1000, 1000, 2_000), 1.0e-5 .* rand(500), uniform(-1.0e12, 1.0e12, 500))
        logs = vcat(exp.(randn(4_000) .* 50), 1 .+ (rand(2_000) .- 0.5) .* 0.01, 10.0 .^ uniform(-308, 308, 2_000), 5.0e-324, 1.0e-310)
        hyper = vcat(uniform(-5, 5, 3_000), uniform(-710, 710, 2_000), 1.0e-3 .* randn(500))
        cases = [(SR.vector_exp, exp, uniform(-745, 709, 5_000), 0.7), (SR.vector_exp2, exp2, vcat(uniform(-1074, 1023, 4_000), uniform(-2, 2, 1_000)), 0.75),
                 (SR.vector_log, log, logs, 0.8), (SR.vector_exp10, exp10, vcat(uniform(-307, 308, 4_000), uniform(-2, 2, 1_000)), 0.7),
                 (SR.vector_log2, log2, logs, 1.3), (SR.vector_log10, log10, logs, 1.5), (x -> first(SR.vector_sincos(x)), sin, angles, 0.9), (x -> last(SR.vector_sincos(x)), cos, angles, 0.9),
                 (SR.vector_tan, tan, angles, 2.0), (x -> first(SR.vector_sincospi(x)), sinpi, turns, 0.9), (x -> last(SR.vector_sincospi(x)), cospi, turns, 0.9), (SR.vector_tanpi, tanpi, turns[abs.(turns) .< 1.0e8], 2.0),
                 (SR.vector_sinh, sinh, hyper, 1.6), (SR.vector_cosh, cosh, hyper, 1.2),
                 (SR.vector_atan, atan, vcat(uniform(-3, 3, 3_000), exp.(uniform(-18, 18, 3_000)), -exp.(uniform(-18, 18, 1_000))), 0.9),
                 (SR.vector_asin, asin, vcat(uniform(-1, 1, 4_000), 1 .- 10.0 .^ uniform(-16, 0, 1_000)), 0.95),
                 (SR.vector_acos, acos, vcat(uniform(-1, 1, 4_000), 1 .- 10.0 .^ uniform(-16, 0, 1_000), -1 .+ 10.0 .^ uniform(-16, 0, 1_000)), 1.0),
                 (SR.vector_tanh, tanh, vcat(uniform(-6, 6, 4_000), exp.(uniform(-20, 3, 2_000))), 1.7),
                 (SR.vector_asinh, asinh, vcat(uniform(-5, 5, 2_000), exp.(uniform(-20, 28, 3_000)), -exp.(uniform(-20, 28, 1_000))), 1.6),
                 (SR.vector_acosh, acosh, vcat(uniform(1, 5, 2_000), 1 .+ 10.0 .^ uniform(-16, 1, 2_000), exp.(uniform(1, 28, 1_000))), 2.1),
                 (SR.vector_atanh, atanh, vcat(uniform(-1, 1, 3_000), exp.(uniform(-20, -0.001, 2_000)) .* rand((-1, 1), 2_000)), 1.8),
                 (SR.vector_expm1, expm1, vcat(uniform(-38, 2, 3_000), uniform(-1, 1, 2_000), uniform(0, 709, 1_000), 10.0 .^ uniform(-18, 0, 1_000) .* rand((-1, 1), 1_000)), 1.7),
                 (SR.vector_log1p, log1p, vcat(uniform(-1, 3, 3_000), 10.0 .^ uniform(-18, 0, 1_000) .* rand((-1, 1), 1_000), 10.0 .^ uniform(0, 300, 1_000), -1 .+ 10.0 .^ uniform(-16, 0, 1_000)), 0.95),
                 (SR.vector_sind, x -> sinpi(mod(x, big(360)) / 180), vcat(uniform(-1000, 1000, 4_000), uniform(-1.0e6, 1.0e6, 1_000), 1.0e-5 .* rand(500)), 0.9),
                 (SR.vector_cosd, x -> cospi(mod(x, big(360)) / 180), vcat(uniform(-1000, 1000, 4_000), uniform(-1.0e6, 1.0e6, 1_000)), 0.9),
                 (SR.vector_tand, x -> sinpi(mod(x, big(360)) / 180) / cospi(mod(x, big(360)) / 180), uniform(-89, 89, 3_000), 2.4)]
        for (f, g, xs, bound) in cases
            @test worst(f, g, xs) < bound
        end
        # (the `Float32` ones are the `Float64` ones, rounded: they are the true values rounded, or one place from them)
        small = Float32.(uniform(-80, 80, 3_000))
        @test all(x -> SR.narrow(SR.vector_exp(Float64(x))) == Float32(exp(big(x))), small[1:200])
        @test maximum(x -> Float64(abs(big(SR.narrow(first(SR.vector_sincos(Float64(x))))) - sin(big(x))) / big(eps(Float32(sin(big(x)))))), small) < 0.51
    end

    @testset "x^y" begin
        Random.seed!(11)
        pow_ulps(x, y) = (t = setprecision(() -> big(x)^big(y), 300); Float64(abs(big(SR.vector_pow(x, y)) - t) / big(eps(Float64(t)))))
        # (the pairs, where the true value is a normal number: the same ranges that matter for a power law, an equation of state, a density, and the ends of what a result can be)
        edge(sign) = (x = exp10(6 * rand()); (x, sign * 700 / log(x) * (0.9 + 0.1 * rand())))
        pairs = vcat([(0.1 + 9.9 * rand(), 6 * rand() - 3) for _ in 1:1500], [(1 + 0.01 * (rand() - 0.5), 200 * (rand() - 0.5)) for _ in 1:500],
                     [(exp10(-3 + 6 * rand()), 40 * rand() - 20) for _ in 1:1000], [edge(1) for _ in 1:500], [edge(-1) for _ in 1:500],
                     [(exp10(-300 + 600 * rand()), 2 * rand() - 1) for _ in 1:500], [(10 * rand(), Float64(rand(-8:8))) for _ in 1:500],
                     [(100 * rand(), rand((0.5, 1 / 3, 1.5, 2.5, -0.5))) for _ in 1:500])
        normal(x, y) = (t = setprecision(() -> big(x)^big(y), 300); isfinite(Float64(t)) && Float64(t) > floatmin())
        @test maximum(p -> pow_ulps(p...), filter(p -> normal(p...), pairs)) < 1.0 # (Julia's own are within 0.52)
        # (a result that is a subnormal number, which is within one place of the true one: the spacing of those is 5e-324)
        true_value(x, y) = setprecision(() -> big(x)^big(y), 300)
        subnormal_pairs = filter(p -> 0 < true_value(p...) < floatmin(), [(0.5 * (1 + 0.005 * rand()), 1022.0 + 30 * rand()) for _ in 1:600])
        @test length(subnormal_pairs) > 100 && all(p -> 0 < SR.vector_pow(p...) < floatmin() && abs(big(SR.vector_pow(p...)) - true_value(p...)) <= 5.0e-324, subnormal_pairs)
        # (the numbers that are not ordinary ones: every pair of them has the result that Julia's has, or `NaN` where Julia's is a `DomainError`)
        specials = [0.0, -0.0, 1.0, -1.0, 0.5, -0.5, 2.0, -2.0, 3.0, -3.0, 0.3, -0.3, 1.5, -1.5, Inf, -Inf, NaN, 1.0e-310, 5.0e-324, 1.0e308, floatmax(), 2.0^52, 2.0^53, -2.0^53, 2.0^60, 1.0e-5, 1.0e5, 710.0, -710.0]
        function same_as_julia(x, y)
            a = SR.vector_pow(x, y)
            b = try; x^y; catch e; e; end
            return b isa DomainError ? isnan(a) : (a === b || (isnan(a) && isnan(b)) || abs(a - b) <= 2 * eps(abs(b)))
        end
        @test all(((x, y),) -> same_as_julia(x, y), Iterators.product(specials, specials))
        @test SR.vector_math_pow(2.0f0, 0.5f0) === Float32(sqrt(2.0)) && SR.vector_math_pow(2.0f0, 10.0f0) === 1024.0f0
    end

    @testset "the numbers that are not ordinary" begin
        Random.seed!(13)
        same(a, b) = a === b || (isnan(a) && isnan(b))
        v = SR.vector_exp
        @test v(0.0) === 1.0 && v(-0.0) === 1.0 && v(Inf) === Inf && v(-Inf) === 0.0 && isnan(v(NaN))
        @test v(710.0) === Inf && v(1.0e300) === Inf && v(-746.0) === 0.0 && v(-1.0e300) === 0.0 && v(709.78) == exp(709.78) && v(-744.0) == exp(-744.0) && v(5.0e-324) === 1.0
        @test SR.vector_exp2.([0.0, 1.0, -1.0, 1024.0, -1074.0, -1076.0, Inf, -Inf]) == [1.0, 2.0, 0.5, Inf, 5.0e-324, 0.0, Inf, 0.0] && isnan(SR.vector_exp2(NaN))
        for l in (SR.vector_log, SR.vector_log2, SR.vector_log10)
            @test l(0.0) === -Inf && l(-0.0) === -Inf && l(Inf) === Inf && l(1.0) === 0.0 && isnan(l(NaN)) && isnan(l(-1.0)) && isnan(l(-Inf))
            @test isfinite(l(5.0e-324)) && isfinite(l(floatmax()))
        end
        @test SR.vector_log2(8.0) === 3.0 && SR.vector_log10(1000.0) === 3.0 && SR.vector_log2(0.5) === -1.0
        @test SR.vector_exp10.([0.0, 1.0, -1.0, 2.0, 22.0, 308.0]) == [1.0, 10.0, 0.1, 100.0, 1.0e22, 1.0e308] && SR.vector_exp10(309.0) === Inf && SR.vector_exp10(-324.0) === 0.0
        @test SR.vector_exp10(Inf) === Inf && SR.vector_exp10(-Inf) === 0.0 && SR.vector_exp10(1.0e300) === Inf && isnan(SR.vector_exp10(NaN))
        t = SR.vector_tanpi
        @test t(0.0) === 0.0 && t(-0.0) === -0.0 && t(0.5) === tanpi(0.5) && t(1.5) === tanpi(1.5) && t(1.0) === tanpi(1.0) && t(-1.0) === tanpi(-1.0) && t(2.0^53) === 0.0 && isnan(t(Inf)) && isnan(t(NaN))
        s = SR.vector_sincos
        @test s(0.0) === (0.0, 1.0) && s(-0.0) === (-0.0, 1.0)
        @test all(isnan, s(Inf)) && all(isnan, s(-Inf)) && all(isnan, s(NaN)) && all(isnan, s(1.0e9))
        @test first(s(1.0e-300)) == 1.0e-300 && last(s(1.0e-300)) === 1.0
        # (the quadrants: a number near each multiple of pi/2, where a wrong quadrant gives the wrong function or sign)
        @test all(i -> isapprox(first(s(i * π / 2 + 0.3)), sin(i * π / 2 + 0.3); atol = 1.0e-15) && isapprox(last(s(i * π / 2 + 0.3)), cos(i * π / 2 + 0.3); atol = 1.0e-15), -8:8)
        @test SR.vector_tan(0.0) === 0.0 && SR.vector_tan(-0.0) === -0.0 && isnan(SR.vector_tan(Inf)) && isnan(SR.vector_tan(NaN)) && SR.vector_tan(1.0) ≈ tan(1.0)
        # (`sinpi` of an integer is a zero of the sign of the number, as Julia has it, and `cospi` of a half is a zero without a sign)
        p = SR.vector_sincospi
        @test all(x -> same(first(p(x)), sinpi(x)) && same(last(p(x)), cospi(x)), (0.0, -0.0, 1.0, -1.0, 2.0, 3.0, 0.5, 1.5, -0.5, 0.25, 1.0e10, -1.0e10))
        @test all(isnan, p(Inf)) && all(isnan, p(NaN))
        @test same(SR.vector_sinh(0.0), 0.0) && same(SR.vector_sinh(-0.0), -0.0) && SR.vector_sinh(710.0) ≈ sinh(710.0) && SR.vector_sinh(711.0) === Inf && SR.vector_sinh(-711.0) === -Inf && SR.vector_cosh(710.0) ≈ cosh(710.0) && SR.vector_cosh(-Inf) === Inf
        @test isnan(SR.vector_sinh(NaN)) && isnan(SR.vector_cosh(NaN)) && SR.vector_cosh(0.0) === 1.0
        # (the angle of a point: the true one is Julia's `atan` of two numbers, in `BigFloat`)
        pairs = vcat([(randn(), randn()) for _ in 1:3_000], [(rand((-1, 1)) * 10.0^rand(-20:20) * rand(), rand((-1, 1)) * 10.0^rand(-20:20) * rand()) for _ in 1:2_000])
        @test maximum(((y, x),) -> Float64(abs(big(SR.vector_atan2(y, x)) - atan(big(y), big(x))) / big(eps(Float64(atan(big(y), big(x)))))), pairs) < 1.6
        points = (0.0, -0.0, 1.0, -1.0, Inf, -Inf, NaN, 2.5)
        @test all(((y, x),) -> same(SR.vector_atan2(y, x), atan(y, x)) || isapprox(SR.vector_atan2(y, x), atan(y, x); rtol = 1.0e-15), Iterators.product(points, points))
        @test all(x -> same(SR.vector_atan(x), atan(x)), (0.0, -0.0, Inf, -Inf, NaN, 1.0e300, -1.0e-300))
        @test same(SR.vector_asin(1.0), pi / 2) && same(SR.vector_asin(-1.0), -pi / 2) && same(SR.vector_asin(-0.0), -0.0) && isnan(SR.vector_asin(1.0 + 1.0e-15)) && isnan(SR.vector_asin(NaN)) && isnan(SR.vector_asin(Inf))
        @test same(SR.vector_acos(1.0), 0.0) && same(SR.vector_acos(-1.0), Float64(pi)) && same(SR.vector_acos(0.0), pi / 2) && isnan(SR.vector_acos(-1.0 - 1.0e-15)) && isnan(SR.vector_acos(NaN))
        @test all(x -> same(SR.vector_tanh(x), tanh(x)), (0.0, -0.0, Inf, -Inf, NaN, 800.0, -800.0, 1.0e-300)) && same(SR.vector_tanh(20.0), 1.0)
        @test all(x -> same(SR.vector_asinh(x), asinh(x)), (0.0, -0.0, Inf, -Inf, NaN, 1.0e-300)) && SR.vector_asinh(1.0e300) ≈ asinh(1.0e300) && SR.vector_asinh(-1.0e300) ≈ asinh(-1.0e300)
        @test same(SR.vector_acosh(1.0), 0.0) && same(SR.vector_acosh(Inf), Inf) && isnan(SR.vector_acosh(0.999)) && isnan(SR.vector_acosh(-3.0)) && isnan(SR.vector_acosh(NaN)) && SR.vector_acosh(1.0e300) ≈ acosh(1.0e300)
        @test same(SR.vector_atanh(1.0), Inf) && same(SR.vector_atanh(-1.0), -Inf) && same(SR.vector_atanh(0.0), 0.0) && same(SR.vector_atanh(-0.0), -0.0) && isnan(SR.vector_atanh(1.5)) && isnan(SR.vector_atanh(NaN)) && isnan(SR.vector_atanh(Inf))
        # (the angles of Julia's exact ones: the multiples of 30 and 45 degrees, and the zeros with their signs)
        @test all(x -> same(SR.vector_sind(x), sind(x)) && same(SR.vector_cosd(x), cosd(x)), (0.0, -0.0, 30.0, 45.0, 60.0, 90.0, 180.0, -180.0, 270.0, 360.0, 720.0, -90.0, 150.0, 1.0e10))
        @test all(x -> same(SR.vector_tand(x), tand(x)), (0.0, -0.0, 45.0, 90.0, 270.0, 180.0, -45.0)) && all(isnan, (SR.vector_sind(Inf), SR.vector_cosd(NaN), SR.vector_tand(-Inf), SR.vector_sind(1.0e16)))
        @test all(x -> same(SR.vector_expm1(x), expm1(x)), (0.0, -0.0, Inf, -Inf, NaN, -50.0, 1.0e-300, 710.0, 1.0e300)) && SR.vector_expm1(709.7) ≈ expm1(709.7)
        @test all(x -> same(SR.vector_log1p(x), log1p(x)), (0.0, -0.0, -1.0, Inf, NaN, 1.0e-300, 5.0e-324)) && isnan(SR.vector_log1p(-2.0)) && isnan(SR.vector_log1p(-Inf))
        q = SR.vector_sqrt
        @test q(4.0) === 2.0 && q(-0.0) === -0.0 && q(Inf) === Inf && isnan(q(-1.0)) && isnan(q(NaN)) && q(2.0f0) === sqrt(2.0f0) && isnan(q(-1.0f0))
    end

    @testset "a program has them where it is asked for" begin
        host = StaticRuntime.default_target().triple
        opaque_x(x::Float64) = reinterpret(Float64, reinterpret(UInt64, x) | (time_ns() >> 63))
        function loop_math()
            s = 0.0
            for i in 1:1000
                x = opaque_x(i * 0.01 + 0.25)
                s += exp(x) + exp2(x) + log(x) + log2(x) + log10(x) + sin(x) * cos(x) + first(sincos(x)) + tan(x) + sinpi(x) + cospi(x) + first(sincospi(x)) + sinh(x * 0.1) + cosh(x * 0.1) + sqrt(x)
                s += atan(x) + atan(x, 1.5 - x) + asin(x * 0.09) + acos(x * 0.09) + tanh(x * 0.3) + asinh(x) + acosh(x + 1) + atanh(x * 0.09) + sind(x * 20) + cosd(x * 20) + tand(x * 5) + log1p(x) + expm1(x * 0.3)
                y = Float32(x)
                s += Float64(exp(y) + log(y) + sin(y) + cos(y) + sqrt(y) + atan(y) + tanh(y) + log1p(y) + expm1(y * 0.3f0) + y^0.7f0)
                s += x^(1.5 - 0.01 * x) + (-x)^2.0 + exp10(x * 0.1) + tanpi(x * 0.07)
            end
            println(s)
            return 0
        end
        build(; kwargs...) = compile_executable(StaticRuntime.make_main(loop_math), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; optimize = false, kwargs...)
        ir(vector_math) = String(read(build(; target = host, output = :llvmir, vector_math)))
        # (the ones that Julia does not inline are functions of their own that the program calls, and so are the errors of a number outside of the domain, which a loop of polynomials has none of)
        names = ("exp", "exp2", "log", "log2", "log10", "log1p", "atan", "sind", "cosd", "paynehanek", "pow_body", "exp10")
        errors = ("throw_complex_domainerror", "throw_complex_domainerror_neg1", "asin_domain_error", "acos_domain_error", "acosh_domain_error", "atanh_domain_error")
        called(f, code) = occursin(Regex("@julia_$(f)_\\d"), code)
        on, off = ir(true), ir(false)
        @test !any(f -> called(f, on), (names..., errors...)) && all(f -> called(f, off), (names..., errors...))
        first_number(s) = parse(Float64, first(split(s))) # (the second line is the status that `make_main` prints)
        function reference()
            s = 0.0
            for i in 1:1000
                x = i * 0.01 + 0.25
                s += exp(x) + exp2(x) + log(x) + log2(x) + log10(x) + sin(x) * cos(x) + first(sincos(x)) + tan(x) + sinpi(x) + cospi(x) + first(sincospi(x)) + sinh(x * 0.1) + cosh(x * 0.1) + sqrt(x)
                s += atan(x) + atan(x, 1.5 - x) + asin(x * 0.09) + acos(x * 0.09) + tanh(x * 0.3) + asinh(x) + acosh(x + 1) + atanh(x * 0.09) + sind(x * 20) + cosd(x * 20) + tand(x * 5) + log1p(x) + expm1(x * 0.3)
                y = Float32(x)
                s += Float64(exp(y) + log(y) + sin(y) + cos(y) + sqrt(y) + atan(y) + tanh(y) + log1p(y) + expm1(y * 0.3f0) + y^0.7f0)
                s += x^(1.5 - 0.01 * x) + (-x)^2.0 + exp10(x * 0.1) + tanpi(x * 0.07)
            end
            return s
        end
        # (a broadcast calls the function with a splat, `f(args...)`, which is replaced as well)
        function broadcast_math()
            x = [opaque_x(i * 0.01 + 0.25) for i in 1:200]
            println(sum(exp.(x) .+ log.(x) .+ sqrt.(x) .+ atan.(x, 2.0) .+ tanh.(x)))
            return 0
        end
        broadcast_ir(vector_math) = String(read(compile_executable(StaticRuntime.make_main(broadcast_math), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, optimize = false, vector_math)))
        # (`atan` of two numbers is inlined by Julia where the tests run with `--check-bounds=yes`, as `Pkg.test` does: only `exp` and `log` are looked for in what Julia's own would be)
        @test !any(f -> called(f, broadcast_ir(true)), ("exp", "log", "atan"))
        @test all(f -> called(f, broadcast_ir(false)), ("exp", "log"))
        @test first_number(read(`$(build(; vector_math = true))`, String)) ≈ reference() rtol = 1.0e-8 # (the `Float32` ones are rounded from `Float64`, and Julia's are not always, so a number of them is one place of 24 bits away)
        @test first_number(read(`$(build(; vector_math = false))`, String)) ≈ reference() rtol = 1.0e-15
    end

    @testset "the width of the vectors" begin
        loop(; kwargs...) = (f = x -> sin(x); main = () -> (n = 1000 + Int(time_ns() >> 63); x = Vector{Float64}(undef, n); y = Vector{Float64}(undef, n);
                             for i in 1:n; x[i] = 0.001 * i; end; @inbounds for i in 1:n; y[i] = f(x[i]); end; println(y[n]); 0);
                             String(read(compile_executable(StaticRuntime.make_main(main), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; output = :llvmir, optimize = true, vector_math = true, kwargs...))))
        count_of(code, width) = count(_ -> true, eachmatch(Regex("(fmul|fadd|fsub) [a-z ]*<$width x double>"), code))
        # (it is for x86-64: another architecture does not have the choice)
        if Sys.ARCH === :x86_64
            @test count_of(loop(; cpu = "x86-64-v3"), 4) > 20
            @test count_of(loop(; cpu = "x86-64-v3", vector_width = 128), 4) == 0
            @test count_of(loop(; cpu = "skylake-avx512"), 8) == 0
            @test count_of(loop(; cpu = "skylake-avx512", vector_width = 512), 8) > 20
        else
            @test_throws ArgumentError loop(; vector_width = 512)
        end
        @test_throws ArgumentError loop(; vector_width = 100)
    end

    @testset "the loops of them are vectorized by LLVM" begin
        # (Julia does not inline the calls that replace its functions, so that a derivative can have a rule for each: LLVM does, and then makes a loop of them work on several numbers at a time)
        host = StaticRuntime.default_target().triple
        function make_loop(f)
            function main()
                n = 1000 + Int(time_ns() >> 63)
                x = Vector{Float64}(undef, n)
                y = Vector{Float64}(undef, n)
                for i in 1:n
                    x[i] = 0.001 * i
                end
                @inbounds for i in 1:n
                    y[i] = f(x[i])
                end
                println(y[n])
                return 0
            end
            return main
        end
        loop_ir(f; vector_math) = String(read(compile_executable(StaticRuntime.make_main(make_loop(f)), (Int, Ptr{Ptr{UInt8}}), mktempdir(), "p"; target = host, output = :llvmir, optimize = true, vector_math)))
        vector_ops(code) = count(_ -> true, eachmatch(r"(fmul|fadd|fsub) [a-z ]*<[248] x (double|float)>", code))
        for (name, f) in (("sin", sin), ("exp", exp), ("log", log), ("tanh", tanh), ("x^y", x -> x^1.7), ("atan", atan))
            on = loop_ir(f; vector_math = true)
            # (What is asked is that the loop of the replacements is vectorized, which is a number of vector operations that a loop of calls has none of: the loop of Julia's own function is not compared with, as it may be vectorized better one day)
            @test vector_ops(on) > 20 # (`$name`)
            @test !occursin("@julia_vector_math_", on)
        end
    end
end
