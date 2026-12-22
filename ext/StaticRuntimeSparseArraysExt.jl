# What a compiled program needs in SparseArrays' factorizations that Base does not give the program: SuiteSparse keeps a
# "common" (its settings and workspace) for each task, in the storage of the task, which a program does not have, and
# calls back into Julia when something fails, through a function that Julia makes a C function of. Here the program has
# one common for each size of integer, and the error is not given back by that function: the code of the failure is, in
# the `status` of the common, which is what `check_status` looks at (the message that Julia keeps there is what the
# function was for, so the exception says the code instead).
module StaticRuntimeSparseArraysExt

using StaticRuntime: StaticRuntime
using StaticRuntime: @override
using SparseArrays: SparseArrays
using SparseArrays: LibSuiteSparse
const ishermitian = SparseArrays.LinearAlgebra.ishermitian

const CHOLMOD = SparseArrays.CHOLMOD
const Common = Base.RefValue{CHOLMOD.cholmod_common}

# the settings of CHOLMOD for the index type `T`, made when first asked for
mutable struct CommonCache{T}
    common::Union{Nothing, Common}
end
CommonCache{T}() where {T} = CommonCache{T}(nothing)

function static_common(::Type{Int32})
    common = Ref(CHOLMOD.cholmod_common())
    result = CHOLMOD.cholmod_start(common)
    result == LibSuiteSparse.TRUE || error("failed to run `cholmod_start`")
    common[].print = 0 # (no printing from CHOLMOD)
    return common
end
function static_common(::Type{Int64})
    common = Ref(CHOLMOD.cholmod_common())
    result = CHOLMOD.cholmod_l_start(common)
    result == LibSuiteSparse.TRUE || error("failed to run `cholmod_l_start`")
    common[].print = 0
    return common
end

common_cache(::Type{T}) where {T} = StaticRuntime.per_program(CommonCache{T})

# What `LibSuiteSparse.init_suitesparse` (a `OncePerProcess`, which the factorizations ask for first) does, without the check of the version of the library that is linked: it compares what the library says
# with the version that Julia was built with, and warns (with the path of the library, in a message that is made with the logging code) if they differ. A program is linked with the library that it
# was made with. That comparison is a call of `ident_cmp` over the types that a tuple of identifiers can have, which is most of the cases of the calls that are split in a program that solves with a
# `cholesky`. What is left is the start of the library and the functions that allocate memory. (Base also registers `SuiteSparse_finish` to run when the program ends, which frees the workspace of the library: the program ends right after, and a function of `atexit` that is made here is one more type of the hooks, which the call that runs them over all of them does not have a method for with two of them.)
const InitSuiteSparse = typeof(LibSuiteSparse.init_suitesparse.initializer)
@override function (::InitSuiteSparse)()
    LibSuiteSparse.SuiteSparse_start()
    LibSuiteSparse.SuiteSparse_config_malloc_func_set(cglobal(:jl_malloc, Ptr{Cvoid}))
    LibSuiteSparse.SuiteSparse_config_calloc_func_set(cglobal(:jl_calloc, Ptr{Cvoid}))
    LibSuiteSparse.SuiteSparse_config_realloc_func_set(cglobal(:jl_realloc, Ptr{Cvoid}))
    LibSuiteSparse.SuiteSparse_config_free_func_set(cglobal(:jl_free, Ptr{Cvoid}))
    return nothing
end

@override function CHOLMOD.getcommon(::Type{T}) where {T<:Union{Int32, Int64}}
    LibSuiteSparse.init_suitesparse()
    cache = common_cache(T)
    common = cache.common
    if common === nothing
        common = static_common(T)
        cache.common = common
    end
    return common::Common
end

@override function CHOLMOD.check_status(common::Common)
    status = common[].status
    if status < 0
        common[].status = CHOLMOD.CHOLMOD_OK
        throw(CHOLMOD.CHOLMODException(string("CHOLMOD error (status ", status, ")")))
    end
    return nothing
end

# `eltype(A) <: Union{Integer, Complex{<:Integer}}` makes the type that is the `Union` when the program runs (a
# `Complex{T} where T<:Integer` has a type variable in it)
Base.@assume_effects :foldable integer_eltype(::Type{T}) where {T} = T <: Union{Integer, Complex{<:Integer}}
@override SparseArrays._hermitian_solve(A::SparseArrays.AbstractSparseMatrixCSC) = !integer_eltype(eltype(A)) && ishermitian(A)

# A matrix of numbers written out (`[1.0 2.0; 3.0 4.0]`, which is `hvcat` of the rows and the numbers) is, with SparseArrays loaded, a call
# of the method of Base through `invoke(hvcat, signature, rows, n1, ns...)`: a splat of all the numbers, which inference does not unroll
# for more than 32 of them (a table of quadrature points), and then needs the runtime. This is what Base's method does, with the numbers
# read from the tuple that they are given in.
function dense_hvcat(::Type{T}, rows::Tuple{Vararg{Int}}, n1, ns::Tuple) where {T}
    nr = length(rows)
    nc = rows[1]
    a = Matrix{T}(undef, nr, nc)
    length(a) == 1 + length(ns) || throw(ArgumentError("argument count does not match specified shape (expected $(length(a)), got $(1 + length(ns)))"))
    k = 0
    @inbounds for i in 1:nr
        nc == rows[i] || throw(DimensionMismatch("row $(i) has mismatched number of columns (expected $nc, got $(rows[i]))"))
        for j in 1:nc
            a[i, j] = k == 0 ? n1 : ns[k]
            k += 1
        end
    end
    return a
end
@override Base.hvcat(rows::Tuple{Vararg{Int}}, n1::Number, ns::Vararg{Number}) = dense_hvcat(Base.promote_typeof(n1, ns...), rows, n1, ns)
@override Base.hvcat(rows::Tuple{Vararg{Int}}, n1::N, ns::Vararg{N}) where {N<:Number} = dense_hvcat(N, rows, n1, ns)

end
