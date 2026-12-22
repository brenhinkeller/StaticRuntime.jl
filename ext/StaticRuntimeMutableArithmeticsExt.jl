# Broadcasts of MutableArithmetics, which JuMP makes of `@constraint(m, x .<= b)` and `@constraint(m, A * x .<= b)`.
#
# MutableArithmetics asks whether a broadcast can be done in its first argument (`broadcast_mutability`), and it does that
# with the types of the arguments as values: `broadcast_mutability(typeof(x), op, typeof.(args)...)`, and then the type
# of the result of `op` for them (`combine_eltypes`, which is `Base._return_type`: Julia asks the compiler when the program
# runs). Where a method takes `Type`s and only passes them on, Julia does not specialize it for the types that it is
# given, so inside the method they are `DataType`s that are not known, and that question can not be answered
# when compiling (it is asked of every type that the program has). The answer depends only on the types, and is the same
# every time, so it is found when the method is generated, by Julia, and is a constant of the code.

module StaticRuntimeMutableArithmeticsExt

using StaticRuntime: @override
using MutableArithmetics: MutableArithmetics

@override @generated function MutableArithmetics.broadcast_mutability(x::AbstractArray, op::F, args::Vararg{Any, N}) where {F, N}
    if isdefined(F, :instance) # (a function that is not a closure)
        answer = MutableArithmetics.broadcast_mutability(x, F.instance, args...) # (Julia's method, with the types of the arguments)
        return :($(typeof(answer)()))
    end
    return :(MutableArithmetics.broadcast_mutability(typeof(x), op, map(typeof, args)...))
end

end
