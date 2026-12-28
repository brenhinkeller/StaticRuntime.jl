# Enzyme: automatic differentiation. `Enzyme.autodiff` of a function that is in the program is compiled with the code of the derivative in it (as `autodiff_deferred`, see `ext/StaticRuntimeEnzymeExt.jl`):
# forward and reverse modes, with numbers, structs and vectors (`Duplicated`), loops, allocation in the function that is differentiated, the functions of the math library, and `x^y`.
# Enzyme needs its `main` branch for Julia 1.14 (the release does not load: see `test/packages/Project.toml`).
using Enzyme

en_f(x) = x^3 + sin(x)
en_rosen(x::Vector{Float64}) = sum(100 * (x[i + 1] - x[i]^2)^2 + (1 - x[i])^2 for i in 1:length(x)-1)
struct EnParams; a::Float64; b::Float64; end
en_energy(p::EnParams, x) = p.a * x^2 + p.b * exp(-x)
function en_loop(x, n)
    s = 0.0
    for i in 1:n
        s += sin(i * x) / i
    end
    return s
end
en_alloc(n::Int, x) = (v = Vector{Float64}(undef, n); for i in 1:n; v[i] = sin(i * x); end; sum(v))
en_math(x) = exp(x) + log(x + 2) + sqrt(x + 1) + tanh(x) + atan(x) + cbrt(x + 3) + abs(x) + max(x, 0.2)
# (the functions that `vector_math` replaces with polynomials, which Enzyme has rules for: see `ext/StaticRuntimeEnzymeExt.jl`)
en_vector(x) = exp(x) + log(x + 1) + sin(x) * cos(x) + tan(x) + first(sincos(x)) + atan(x, 2.0) + x^1.3 + asinh(x) + log10(x + 1) + expm1(x)
en_pow_int(x, n::Int) = x^n
en_pow(x, y) = x^y
en_f32(x::Float32) = x^2 * sin(x)

# gradient descent on the Rosenbrock function, with a derivative in each step
function en_descent(steps::Int)
    x = [opaque(-1.0), 1.0]
    dx = zeros(2)
    for _ in 1:steps
        fill!(dx, 0.0)
        Enzyme.autodiff(Reverse, en_rosen, Active, Duplicated(x, dx))
        x .-= 1e-3 .* dx
    end
    println(round.(x; digits = 5), " ", round(en_rosen(x); digits = 5))
    return 0
end

en_show(x) = (println(round.(x; digits = 6)); 0)

# (Not on Windows: the expected values are Julia's own, from Enzyme running in this process, and there Enzyme's JIT fails before the program is compiled: "JIT session error: Symbols not found: [ jl_get_pgcstack_resolved ]"
# with Julia 1.14.0-beta2 on CI. What a compiled program does there is not tested.)
@testset "Enzyme" begin
    Sys.iswindows() ? (@test_skip false) : check_cases([
        "reverse, a number"         => () -> en_show(Enzyme.autodiff(Reverse, en_f, Active, Active(opaque(1.5)))[1][1]),
        "reverse, Const and Active" => () -> en_show(Enzyme.autodiff(Reverse, en_energy, Active, Const(EnParams(2.0, 3.0)), Active(opaque(0.7)))[1][2]),
        "reverse, a vector"         => () -> (x = [opaque(1.0), 2.0, 3.0, 0.5]; dx = zeros(4); Enzyme.autodiff(Reverse, en_rosen, Active, Duplicated(x, dx)); en_show(dx)),
        "reverse, a loop"           => () -> en_show(Enzyme.autodiff(Reverse, en_loop, Active, Active(opaque(0.3)), Const(50))[1][1]),
        "reverse, allocation"       => () -> en_show(Enzyme.autodiff(Reverse, en_alloc, Active, Const(8), Active(opaque(0.9)))[1][2]),
        "reverse, math functions"   => () -> en_show(Enzyme.autodiff(Reverse, en_math, Active, Active(opaque(0.4)))[1][1]),
        "reverse, vector math"      => () -> en_show(Enzyme.autodiff(Reverse, en_vector, Active, Active(opaque(0.6)))[1][1]),
        "forward, vector math"      => () -> en_show(Enzyme.autodiff(Forward, en_vector, Duplicated(opaque(0.6), 1.0))[1]),
        "reverse, x^n"              => () -> en_show(Enzyme.autodiff(Reverse, en_pow_int, Active, Active(opaque(0.9)), Const(5))[1][1]),
        "reverse, x^n, large n"     => () -> en_show(Enzyme.autodiff(Reverse, en_pow_int, Active, Active(opaque(1.0001)), Const(5000))[1][1]),
        "reverse, x^y"              => () -> (g = Enzyme.autodiff(Reverse, en_pow, Active, Active(opaque(0.9)), Active(1.7))[1]; en_show([g[1], g[2]])),
        "reverse, x^y, x only"      => () -> en_show(Enzyme.autodiff(Reverse, en_pow, Active, Active(opaque(0.9)), Const(1.7))[1][1]),
        "forward, a number"         => () -> en_show(Enzyme.autodiff(Forward, en_f, Duplicated(opaque(1.5), 1.0))[1]),
        "forward, x^y"              => () -> en_show(Enzyme.autodiff(Forward, en_pow, Duplicated, Duplicated(opaque(0.9), 1.0), Const(1.7))[1]),
        "forward, y of x^y"         => () -> en_show(Enzyme.autodiff(Forward, en_pow, Duplicated, Const(opaque(0.9)), Duplicated(1.7, 1.0))[1]),
        "autodiff_deferred"         => () -> en_show(Enzyme.autodiff_deferred(Reverse, Const(en_f), Active, Active(opaque(1.5)))[1][1]),
        "Float32"                   => () -> en_show(Enzyme.autodiff(Reverse, en_f32, Active, Active(opaque(1.5f0)))[1][1]),
        "gradient descent"          => () -> en_descent(200),
    ]; batch = false)
end
