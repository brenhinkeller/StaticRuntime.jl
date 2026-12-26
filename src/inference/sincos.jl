# The sine and the cosine of the same number, where one of them is always followed by the other (in one block, or in blocks that are always run together), are made by one call that makes both (`fuse_sincos` of
# `compile_executable`, on by default): `sincos(x)` for `sin(x)` and `cos(x)`, and `sincospi(x)` for `sinpi(x)` and `cospi(x)`. The two share the reduction of the argument (to within a quarter of a turn), which the program
# then does once. The results are those of the separate calls (the same kernels, which `sincos` of Base calls: they were compared over millions of numbers, in `Float64` and `Float32`); only the message of the error for
# an infinite `x` has the name of the function that is called.

# the pairs: the function of the sine, that of the cosine, and the one that makes both
# (with the functions of `vector_math` that are called where the sine or the cosine is not made inline: `julia_sin` and the others of overrides/vector_math.jl)
const SINCOS_PAIRS = ((sin, cos, sincos, julia_sin, julia_cos), (sinpi, cospi, sincospi, julia_sinpi, julia_cospi))

# the calls of the sine and the cosine that Julia did not inline, by the number that they are of, its type and the pair of functions: where each is (the statement and the block), and which it is (1 the sine, 2 the cosine)
function sincos_groups(ir::CC.IRCode)
    groups = Dict{Tuple{Any, DataType, Int}, Vector{NTuple{3, Int}}}()
    for pc in 1:length(ir.stmts)
        st = ir.stmts[pc][:stmt]
        st isa Expr && st.head === :invoke && length(st.args) == 3 || continue
        target = st.args[1]
        mi = target isa Core.CodeInstance ? target.def : target
        mi isa Core.MethodInstance || continue
        T = CC.widenconst(CC.argextype(st.args[3], ir))
        (T === Float64 || T === Float32) || continue
        for (k, (sine, cosine, _, julia_sine, julia_cosine)) in enumerate(SINCOS_PAIRS)
            part = mi.specTypes in (Tuple{typeof(sine), T}, Tuple{typeof(julia_sine), T}) ? 1 : mi.specTypes in (Tuple{typeof(cosine), T}, Tuple{typeof(julia_cosine), T}) ? 2 : 0
            part == 0 && continue
            push!(get!(Vector{NTuple{3, Int}}, groups, (st.args[3], T, k)), (pc, CC.block_for_inst(ir.cfg, pc), part))
        end
    end
    return groups
end

# The trees of dominators and post-dominators of the blocks, made when a number has calls in more than one block, and not before
mutable struct BlockOrder
    ir::CC.IRCode
    dominators::Union{Nothing, CC.GenericDomTree{false}}
    postdominators::Union{Nothing, CC.GenericDomTree{true}}
end
BlockOrder(ir::CC.IRCode) = BlockOrder(ir, nothing, nothing)

# whether the call at `later` is always run after the call at `first`, and the call at `first` is always followed by it: the same block (the one that is first in it), or a block that `first`'s block dominates and that
# post-dominates it (every way through the one is through the other: a call that a branch can leave out is not made where the other is, as that would be a call that the program did not make)
function runs_with(order::BlockOrder, first::NTuple{3, Int}, later::NTuple{3, Int})
    pc1, block1, _ = first
    pc2, block2, _ = later
    block1 == block2 && return pc1 < pc2
    order.dominators === nothing && (order.dominators = CC.construct_domtree(order.ir.cfg))
    CC.dominates(order.dominators, block1, block2) || return false
    order.postdominators === nothing && (order.postdominators = CC.construct_postdomtree(order.ir.cfg))
    return CC.postdominates(order.postdominators, block2, block1)
end

# The call that makes both is put where the first of the calls was (the number is known there, as it is to that), and each call that is always run with it is read from what it gives
function fuse_sincos!(ir::CC.IRCode)
    changed = false
    order = BlockOrder(ir)
    for ((arg, T, k), calls) in sincos_groups(ir)
        length(calls) >= 2 || continue
        # (a call of each kind is needed: the anchors are the calls that the others are run with, in the order of the code)
        anchors = Vector{NTuple{3, Int}}[]
        for call in sort(calls; by = c -> (c[2], c[1]))
            i = findfirst(a -> runs_with(order, first(a), call), anchors)
            i === nothing ? push!(anchors, [call]) : push!(anchors[i], call)
        end
        both_function = SINCOS_PAIRS[k][3] # (that of Base: the one that the program asked for, and not the override)
        for members in anchors
            any(c -> c[3] == 1, members) && any(c -> c[3] == 2, members) || continue
            mi = Base.method_instance(both_function, Tuple{T})
            mi isa Core.MethodInstance || continue
            both = CC.insert_node!(ir, first(members)[1], CC.NewInstruction(Expr(:invoke, mi, both_function, arg), Tuple{T, T}), false)
            for (pc, _, part) in members
                ir.stmts[pc][:stmt] = Expr(:call, Core.getfield, both, part)
                ir.stmts[pc][:info] = CC.NoCallInfo()
            end
            changed = true
        end
    end
    return changed ? CC.compact!(ir) : ir
end
