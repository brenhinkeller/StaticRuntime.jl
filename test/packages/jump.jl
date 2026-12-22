# JuMP and MathOptInterface, solved with HiGHS (a library that the program opens, at the path that it has when compiling). What works: MOI's functions called on the optimizer
# (`HiGHS.Optimizer`) itself, and a JuMP model made with `direct_model`, whose backend is the optimizer. `Model(HiGHS.Optimizer)` is made with the optimizer as its backend, as `direct_model` is
# (see `ext/StaticRuntimeJuMPExt.jl`). A constraint that is a broadcast (`@constraint(m, A * x .<= b)`) is
# made by MutableArithmetics (see `ext/StaticRuntimeMutableArithmeticsExt.jl`).
using JuMP, HiGHS
const MOI = JuMP.MOI

jp_terms(cs, vs) = MOI.ScalarAffineFunction([MOI.ScalarAffineTerm(c, v) for (c, v) in zip(cs, vs)], 0.0)

# max x + y, x + 2y <= 4, 3x + y <= 6, x, y >= 0 (the answer is 2.8, at x = 1.6, y = 1.2)
function jp_moi_lp(rhs)
    o = HiGHS.Optimizer()
    MOI.set(o, MOI.Silent(), true)
    x = MOI.add_variable(o); y = MOI.add_variable(o)
    MOI.add_constraint(o, x, MOI.GreaterThan(0.0)); MOI.add_constraint(o, y, MOI.GreaterThan(0.0))
    MOI.add_constraint(o, jp_terms((1.0, 2.0), (x, y)), MOI.LessThan(rhs))
    MOI.add_constraint(o, jp_terms((3.0, 1.0), (x, y)), MOI.LessThan(6.0))
    MOI.set(o, MOI.ObjectiveSense(), MOI.MAX_SENSE)
    MOI.set(o, MOI.ObjectiveFunction{MOI.ScalarAffineFunction{Float64}}(), jp_terms((1.0, 1.0), (x, y)))
    MOI.optimize!(o)
    println(MOI.get(o, MOI.TerminationStatus()), " ", round(MOI.get(o, MOI.ObjectiveValue()); digits = 4), " ",
            round(MOI.get(o, MOI.VariablePrimal(), x); digits = 4), " ", round(MOI.get(o, MOI.VariablePrimal(), y); digits = 4))
    return 0
end

function jp_direct_lp(rhs)
    m = direct_model(HiGHS.Optimizer())
    set_silent(m)
    @variable(m, x >= 0)
    @variable(m, y >= 0)
    @constraint(m, x + 2y <= rhs)
    @constraint(m, 3x + y <= 6)
    @objective(m, Max, x + y)
    optimize!(m)
    println(termination_status(m), " ", round(objective_value(m); digits = 4), " ", round(value(x); digits = 4), " ", round(value(y); digits = 4))
    return 0
end

jp_direct() = (m = direct_model(HiGHS.Optimizer()); set_silent(m); m)
jp_model() = (m = Model(HiGHS.Optimizer); set_silent(m); m)

@testset "JuMP" begin
    check_cases([
        "MOI on HiGHS, LP"           => () -> jp_moi_lp(4.0 + opaque(0.0)),
        "direct_model, LP"           => () -> jp_direct_lp(4.0 + opaque(0.0)),
        "vector variables, sum"      => () -> (m = jp_direct(); @variable(m, x[1:3] >= 0); @constraint(m, sum(x) <= 3.0 + opaque(0.0)); @objective(m, Max, x[1] + 2x[2] + 3x[3]); optimize!(m); println(round.(value.(x); digits = 4)); 0),
        "constraints by index"       => () -> (m = jp_direct(); A = [1.0 2.0; 3.0 1.0]; b = [4.0 + opaque(0.0), 6.0]; @variable(m, x[1:2] >= 0); @constraint(m, [i = 1:2], A[i, 1] * x[1] + A[i, 2] * x[2] <= b[i]); @objective(m, Max, x[1] + x[2]); optimize!(m); println(round.(value.(x); digits = 4)); 0),
        "sum over a range"           => () -> (m = jp_direct(); A = [1.0 2.0; 3.0 1.0]; b = [4.0 + opaque(0.0), 6.0]; @variable(m, x[1:2] >= 0); @constraint(m, [i = 1:2], sum(A[i, j] * x[j] for j in 1:2) <= b[i]); @objective(m, Max, sum(x)); optimize!(m); println(round.(value.(x); digits = 4)); 0),
        "constraints by broadcast"   => () -> (m = jp_direct(); b = [4.0 + opaque(0.0), 6.0]; @variable(m, x[1:2] >= 0); @constraint(m, x .<= b); @objective(m, Max, x[1] + x[2]); optimize!(m); println(round.(value.(x); digits = 4)); 0),
        "matrix constraint, A * x .<= b" => () -> (m = jp_direct(); A = [1.0 2.0; 3.0 1.0]; b = [4.0 + opaque(0.0), 6.0]; @variable(m, x[1:2] >= 0); @constraint(m, A * x .<= b); @objective(m, Max, x[1] + x[2]); optimize!(m); println(round.(value.(x); digits = 4)); 0),
        "matrix constraint, .>= and .==" => () -> (m = jp_direct(); A = [1.0 2.0; 3.0 1.0]; b = [1.0 + opaque(0.0), 2.0]; @variable(m, x[1:2] >= 0); @constraint(m, A * x .>= b); @constraint(m, x[1] .== 0.5); @objective(m, Min, x[1] + x[2]); optimize!(m); println(round.(value.(x); digits = 4)); 0),
        "Model(HiGHS.Optimizer), LP"  => () -> (m = jp_model(); @variable(m, x >= 0); @variable(m, y >= 0); @constraint(m, x + 2y <= 4.0 + opaque(0.0)); @constraint(m, 3x + y <= 6.0); @objective(m, Max, x + y); optimize!(m); println(termination_status(m), " ", round(objective_value(m); digits = 4), " ", round(value(x); digits = 4), " ", round(value(y); digits = 4)); 0),
        "Model(() -> HiGHS.Optimizer())" => () -> (m = Model(() -> HiGHS.Optimizer()); set_silent(m); @variable(m, x >= 0); @constraint(m, x <= 3.0 + opaque(0.0)); @objective(m, Max, 1.0x); optimize!(m); println(value(x)); 0),
        "Model(optimizer_with_attributes)" => () -> (m = Model(optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false)); @variable(m, x >= 0); @constraint(m, x <= 3.0 + opaque(0.0)); @objective(m, Max, 1.0x); optimize!(m); println(value(x)); 0),
        "direct_model(optimizer_with_attributes)" => () -> (m = direct_model(optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false, "presolve" => "off")); @variable(m, x >= 0); @constraint(m, x <= 3.0 + opaque(0.0)); @objective(m, Max, 1.0x); optimize!(m); println(value(x)); 0),
        "Model, attributes by name"  => () -> (m = jp_model(); set_attribute(m, "presolve", "off"); set_optimizer_attribute(m, "time_limit", 60.0 + opaque(0.0)); @variable(m, x >= 0); @constraint(m, x <= 3.0 + opaque(0.0)); @objective(m, Max, 1.0x); optimize!(m); println(value(x)); 0),
        "Model, integer and binary"  => () -> (m = jp_model(); @variable(m, z >= 0, Int); @variable(m, w, Bin); @constraint(m, 2z + 3w <= 7.0 + opaque(0.0)); @objective(m, Max, z + 2w); optimize!(m); println(value(z), " ", value(w)); 0),
        "Model, matrix constraint"   => () -> (m = jp_model(); A = [1.0 2.0; 3.0 1.0]; b = [4.0 + opaque(0.0), 6.0]; @variable(m, x[1:2] >= 0); @constraint(m, A * x .<= b); @objective(m, Max, sum(x)); optimize!(m); println(round.(value.(x); digits = 4)); 0),
        "Model, duals and status"    => () -> (m = jp_model(); @variable(m, x >= 0); @constraint(m, c, x <= 3.0 + opaque(0.0)); @objective(m, Max, 1.0x); optimize!(m); println(primal_status(m), " ", dual_status(m), " ", dual(c)); 0),
        "integer variable"           => () -> (m = jp_direct(); @variable(m, z >= 0, Int); @constraint(m, 2z <= 7.0 + opaque(0.0)); @objective(m, Max, 1.0z); optimize!(m); println(value(z)); 0),
        "binary variables"           => () -> (m = jp_direct(); @variable(m, w[1:3], Bin); @constraint(m, w[1] + w[2] + w[3] <= 2.0 + opaque(0.0)); @objective(m, Max, 3w[1] + 2w[2] + w[3]); optimize!(m); println(round.(value.(w); digits = 4)); 0),
        "quadratic objective"        => () -> (m = jp_direct(); @variable(m, x); @variable(m, y); @constraint(m, x + y >= 2.0 + opaque(0.0)); @objective(m, Min, x^2 + y^2); optimize!(m); println(round(value(x); digits = 4), " ", round(value(y); digits = 4)); 0),
        "expression"                 => () -> (m = jp_direct(); @variable(m, x >= 0); @variable(m, y >= 0); @expression(m, e, x + 2y); @constraint(m, e <= 4.0 + opaque(0.0)); @objective(m, Max, x + y); optimize!(m); println(round(value(e); digits = 4)); 0),
        "duals, primal status"       => () -> (m = jp_direct(); @variable(m, x >= 0); @constraint(m, c, x <= 3.0 + opaque(0.0)); @objective(m, Max, 1.0x); optimize!(m); println(primal_status(m), " ", dual(c)); 0),
        "shadow price"               => () -> (m = jp_direct(); @variable(m, x >= 0); @variable(m, y >= 0); @constraint(m, c, x + y <= 4.0 + opaque(0.0)); @objective(m, Max, x + 2y); optimize!(m); println(round(objective_value(m); digits = 4), " ", round(shadow_price(c); digits = 4)); 0),
        "infeasible"                 => () -> (m = jp_direct(); @variable(m, x >= 0); @constraint(m, x <= -1.0 + opaque(0.0)); @objective(m, Max, 1.0x); optimize!(m); println(termination_status(m)); 0),
    ])
end

# (a program of its own: the model of `Model()` has a cache, and a program that has models of both kinds is not supported yet)
@testset "JuMP, Model() with no optimizer" begin
    check_cases([
        "Model(), then variables" => () -> (m = Model(); @variable(m, x >= 0); @variable(m, y[1:2] >= 1); @constraint(m, x + y[1] <= 3.0 + opaque(0.0)); @objective(m, Max, x + y[2]); println(num_variables(m)); 0),
    ])
end
