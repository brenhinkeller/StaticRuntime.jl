# The coefficients of `erfc` and `erf` for `vector_math` (in `ext/StaticRuntimeSpecialFunctionsExt.jl`): fits of the scaled complementary error function
# `erfcx(a) = exp(a^2) * erfc(a)` to the minimum of the largest relative error (the Remez exchange, in `BigFloat`), changed to polynomials in `a`
# (the fit is in Chebyshev polynomials), and then moved a few units in the last place at a time to what is best once they are `Float64` numbers.
#
#   julia --project=test/packages tools/erfc_coefficients.jl
#
# It prints the coefficients (lowest power first). `erfcx(a)` is `mid_numerator / mid_denominator` for `a` from 0 to 3, and, from there on,
# `(1/sqrt(pi) + y * phi(y)) / a` with `y = 1/a^2` and `phi` the quotient of the second two (what is printed is the order that the code has, for `a^2`).

using SpecialFunctions
setprecision(BigFloat, 300)

function chebvals(u, K)       # T_0..T_K at u
    t = Vector{typeof(u)}(undef, K + 1); t[1] = one(u); K >= 1 && (t[2] = u)
    for k in 2:K; t[k + 1] = 2u * t[k] - t[k - 1]; end
    t
end
evalcheb(c, u) = (T = chebvals(u, length(c) - 1); sum(c .* T))
# relative error function of the rational with Chebyshev coefficients p, q
relerr(f, p, q, a, b, u) = (x = (a + b) / 2 + (b - a) / 2 * u; fx = f(x); (evalcheb(p, u) / evalcheb(q, u) - fx) / fx)
function remez(f, a, b, n, m; iters = 30, grid = 3000, verbose = false)
    a, b = BigFloat(a), BigFloat(b)
    N = n + m + 2
    ref = [cos(big(pi) * (N - 1 - i) / (N - 1)) for i in 0:N - 1]   # increasing from -1 to 1
    p = zeros(BigFloat, n + 1); q = zeros(BigFloat, m + 1); q[1] = 1
    uu = [cos(big(pi) * (j + big(0.5)) / grid) for j in 0:grid - 1]; sort!(uu)
    xs(u) = (a + b) / 2 + (b - a) / 2 * u
    fvals = [f(xs(u)) for u in uu]
    Tgrid = [chebvals(u, max(n, m)) for u in uu]
    best = nothing; bestmax = Inf
    for it in 1:iters
        fr = [f(xs(u)) for u in ref]
        Tr = [chebvals(u, max(n, m)) for u in ref]
        E = big(0)
        for inner in 1:8
            Qprev = [sum(q .* Tr[i][1:m + 1]) for i in 1:N]
            A = zeros(BigFloat, N, N); rhs = zeros(BigFloat, N)
            for i in 1:N
                for k in 0:n; A[i, k + 1] = Tr[i][k + 1]; end
                for j in 1:m; A[i, n + 1 + j] = -fr[i] * Tr[i][j + 1]; end
                A[i, N] = (-1)^i * fr[i] * Qprev[i]
                rhs[i] = fr[i]
            end
            sol = A \ rhs
            p = sol[1:n + 1]; q = vcat(big(1), sol[n + 2:n + 1 + m]); E = sol[N]
        end
        # error on the grid
        err = [(sum(p .* Tgrid[j][1:n + 1]) / sum(q .* Tgrid[j][1:m + 1]) - fvals[j]) / fvals[j] for j in 1:grid]
        mx = maximum(abs.(err))
        verbose && println(it, "  |E|=", Float64(abs(E)), "  max=", Float64(mx))
        if mx < bestmax; bestmax = mx; best = (copy(p), copy(q)); end
        # new reference: extrema of err with alternating signs
        ext = Int[]
        for j in 1:grid
            l = j == 1 ? -err[j] : err[j - 1]; r = j == grid ? -err[j] : err[j + 1]   # end points count as extrema candidates
            if (abs(err[j]) >= abs(l) || j == 1) && (abs(err[j]) >= abs(r) || j == grid) && (sign(err[j]) != 0)
                push!(ext, j)
            end
        end
        # enforce alternating signs, keep largest in runs
        alt = Int[]
        for j in ext
            if !isempty(alt) && sign(err[alt[end]]) == sign(err[j])
                abs(err[j]) > abs(err[alt[end]]) && (alt[end] = j)
            else
                push!(alt, j)
            end
        end
        while length(alt) > N
            # drop the smaller of the two end points
            abs(err[alt[1]]) < abs(err[alt[end]]) ? popfirst!(alt) : pop!(alt)
        end
        length(alt) < N && (verbose && println("fewer extrema: ", length(alt)); break)
        newref = uu[alt]
        if maximum(abs.(newref .- ref)) < big(10)^(-30); break; end
        ref = newref
        if abs(mx - abs(E)) < 1e-3 * abs(E); break; end
    end
    p, q = best
    Float64(bestmax), p, q
end

## --- from the Chebyshev form to polynomials in the variable itself

# the coefficients in `u` of `sum(c[k + 1] * T_k(u))`
function chebyshev_to_monomial(c)
    T = [[big(1)], [big(0), big(1)]]
    for k in 2:length(c) - 1
        t = vcat(big(0), 2 .* T[k])
        t[1:length(T[k - 1])] .-= T[k - 1]
        push!(T, t)
    end
    monomial = zeros(BigFloat, length(c))
    for k in 0:length(c) - 1
        monomial[1:k + 1] .+= c[k + 1] .* T[k + 1]
    end
    return monomial
end

# the coefficients in `x` of a polynomial in `u = alpha * x + beta`
function substitute(monomial, alpha, beta)
    result = zeros(BigFloat, length(monomial))
    power = [big(1)]
    for k in 0:length(monomial) - 1
        result[1:length(power)] .+= monomial[k + 1] .* power
        power = vcat(power .* beta, big(0)) .+ vcat(big(0), power .* alpha)
    end
    return result
end

horner(c, x) = foldr((coefficient, accumulated) -> muladd(accumulated, x, coefficient), c; init = zero(x))

## --- the fit, and the rounded coefficients that are best

# `f` on `[a, b]` as the quotient of polynomials of degrees `n` and `m`, with the constant of the denominator 1
function fit(f, a, b, n, m)
    _, p, q = remez(f, a, b, n, m)
    alpha = 2 / (big(b) - big(a))
    beta = -(big(a) + big(b)) / (big(b) - big(a))
    numerator = substitute(chebyshev_to_monomial(p), alpha, beta)
    denominator = substitute(chebyshev_to_monomial(q), alpha, beta)
    return Float64.(numerator ./ denominator[1]), Float64.(denominator ./ denominator[1])
end

# the largest relative error of the quotient, in `Float64`, on `points` of `[a, b]`
function worst_error(f, a, b, numerator, denominator; points = 3000)
    worst = 0.0
    for i in 0:points
        x = Float64(a + (b - a) * i / points)
        truth = f(big(x))
        error = Float64(abs(big(horner(numerator, x) / horner(denominator, x)) - truth) / abs(truth))
        worst = max(worst, error)
    end
    return worst
end

# the coefficients moved one, two and four steps of `Float64` each way, as long as that lowers the largest error (`fixed_constant`: the constant of the numerator stays)
function polish(f, a, b, numerator, denominator; fixed_constant = false)
    best = worst_error(f, a, b, numerator, denominator)
    for _ in 1:6
        improved = false
        for (which, coefficients) in ((:numerator, numerator), (:denominator, denominator)), k in eachindex(coefficients)
            which === :denominator && k == 1 && continue
            which === :numerator && k == 1 && fixed_constant && continue
            for steps in (1, 2, 4), direction in (prevfloat, nextfloat)
                trial = copy(coefficients)
                for _ in 1:steps
                    trial[k] = direction(trial[k])
                end
                n2, d2 = which === :numerator ? (trial, denominator) : (numerator, trial)
                error = worst_error(f, a, b, n2, d2)
                if error < best
                    best, numerator, denominator, improved = error, n2, d2, true
                    coefficients = trial
                end
            end
        end
        improved || break
    end
    return best, numerator, denominator
end

## --- erfc

erfcx_exact(x) = exp(x^2) * erfc(x)

# what the tail is made of: `erfcx(x) = (1/sqrt(pi) + y * phi(y)) / x`, with `y = 1/x^2`
tail_function(y) = (x = 1 / sqrt(y); (x * erfcx_exact(x) - 1 / sqrt(big(pi))) / y)

# (the constant of the numerator is 1, as `erfc(0)` is, and so is a half for the normal distribution's cumulative distribution at 0)
mid_numerator, mid_denominator = fit(erfcx_exact, 0.0, 3.0, 7, 7)
mid_numerator[1] = 1.0
error, mid_numerator, mid_denominator = polish(erfcx_exact, 0.0, 3.0, mid_numerator, mid_denominator; fixed_constant = true)
println("a in [0, 3]: largest relative error ", error)
println("mid_numerator = ", Tuple(mid_numerator))
println("mid_denominator = ", Tuple(mid_denominator))

tail_p, tail_q = fit(tail_function, 1 / 27.4^2, 1 / 9.0, 6, 6)
println("a in [3, 27.4]: largest relative error ", worst_error(tail_function, 1 / 27.4^2, 1 / 9.0, tail_p, tail_q))
println("tail_p = ", Tuple(reverse(tail_p)))
println("tail_q = ", Tuple(reverse(tail_q)))

## --- erf (`vector_erf`)

# `erf(a) = a * polynomial(a^2)` for `a` up to 1 (`erf(a) / a` as a function of `u = a^2`, in the Chebyshev form of degree 11, with its first coefficient `2 / sqrt(pi)`),
# and from there on `1 - exp(-a^2) * erfcx(a)`, where `erfcx` is the quotient on `[1, 3]` and, for `a` up to 6 (where `erfc` is under 3e-17), the tail with fewer terms
erf_over_x(u) = u == 0 ? 2 / sqrt(big(pi)) : erf(sqrt(u)) / sqrt(u)
near_coefficients, _ = fit(erf_over_x, 0.0, 1.0, 11, 0)
near_coefficients[1] = Float64(2 / sqrt(big(pi)))
println("erf, a in [0, 1]: largest relative error ", worst_error(erf_over_x, 0.0, 1.0, near_coefficients, [1.0]))
println("near = ", Tuple(near_coefficients))

erf_mid_numerator, erf_mid_denominator = fit(erfcx_exact, 1.0, 3.0, 6, 6)
error, erf_mid_numerator, erf_mid_denominator = polish(erfcx_exact, 1.0, 3.0, erf_mid_numerator, erf_mid_denominator)
println("erf, a in [1, 3]: largest relative error of erfcx ", error)
println("mid_numerator = ", Tuple(erf_mid_numerator))
println("mid_denominator = ", Tuple(erf_mid_denominator))

erf_tail_p, erf_tail_q = fit(tail_function, 1 / 36, 1 / 9.0, 4, 4)
println("erf, a in [3, 6]: largest relative error of the tail ", worst_error(tail_function, 1 / 36, 1 / 9.0, erf_tail_p, erf_tail_q))
println("tail_p = ", Tuple(reverse(erf_tail_p)))
println("tail_q = ", Tuple(reverse(erf_tail_q)))
