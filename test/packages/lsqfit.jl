# LsqFit: `curve_fit`, whose derivatives and solver an extension has in place of those that need Julia

using LsqFit

lsq_model(t, p) = p[1] .* exp.(-p[2] .* t)
lsq_model!(F, t, p) = (F .= p[1] .* exp.(-p[2] .* t))
lsq_data() = (t = collect(0.0:0.5:5.0); (t, (3.0 + opaque(0)) .* exp.(-0.7 .* t) .+ 0.01 .* sin.(7 .* t)))
lsq_print(fit) = println(round.(fit.param; sigdigits = 7), " ", fit.converged, " ", round(sum(abs2, fit.resid); sigdigits = 7))

function lsq_fits()
    t, y = lsq_data()
    p0 = [1.0, 1.0]
    lsq_print(curve_fit(lsq_model, t, y, p0))
    lsq_print(curve_fit(lsq_model, t, y, 1 ./ (1 .+ t), p0))
    lsq_print(curve_fit(lsq_model, t, y, p0; autodiff = AutoFiniteDiff(fdjtype = Val(:central))))
    lsq_print(curve_fit(lsq_model, t, y, p0; autodiff = AutoFiniteDiff()))
    lsq_print(curve_fit(lsq_model!, t, y, p0; inplace = true))
    lsq_print(curve_fit(lsq_model, t, y, p0; lower = [0.0, 0.0], upper = [2.5, 5.0]))
    lsq_print(curve_fit(lsq_model, t, y, p0; maxIter = 2))
    return 0
end

function lsq_errors()
    t, y = lsq_data()
    fit = curve_fit(lsq_model, t, y, [1.0, 1.0])
    println(round.(stderror(fit); sigdigits = 5), " ", dof(fit), " ", round.(coef(fit); sigdigits = 6))
    return 0
end

@testset "LsqFit" begin
    check_cases([lsq_fits, lsq_errors])
    check_cases([lsq_fits, lsq_errors]; libraries = :replace)
end
