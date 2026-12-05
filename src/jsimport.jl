# `@jsimport`: functions of the page that a program or library for WebAssembly calls.
#
# `@jsimport function name(a::A, ...)::R body end` defines `name`, which calls `js_import`. In ordinary Julia, and in native programs, that runs `body`. For WebAssembly it is replaced (`replace_on_target!`) by
# `js_call`, which calls a function that the module imports. The name of the import says what is called, with what, and what it gives (`__jsimport:name:A,B:R`), so that the host needs nothing else to call the
# function of the page of that name with the values converted (`runtime/wasm_host_core.js`).

const JS_IMPORT_PREFIX = "__jsimport:"

@noinline js_import(fallback::F, ::Val{name}, ::Type{R}, args::Vararg{Any,N}) where {F,name,R,N} = R === Nothing ? (fallback(args...); nothing)::R : convert(R, fallback(args...))::R

llvm_type_name(T::Type) = T === Nothing ? "void" : T <: Ptr ? "ptr" : T === Float64 ? "double" : T === Float32 ? "float" : string("i", 8 * sizeof(T))

# what an argument can be: a number, or an array of numbers or a string, which the page is given a copy of
is_js_argument(@nospecialize(T)) = T in SLOT_TYPES || T === String || (T isa DataType && T <: Vector && eltype(T) in SLOT_TYPES)
js_type_name(@nospecialize(T)) = T <: Vector ? "Vector{$(nameof(eltype(T)))}" : string(nameof(T))

@generated function js_call(fallback, ::Val{name}, ::Type{R}, args...) where {name,R}
    symbol = string(JS_IMPORT_PREFIX, name, ":", join(map(js_type_name, args), ","), ":", nameof(R))
    # an array or a string is two arguments of the import: where its data is, and how many elements (or bytes) it has
    body = Expr(:block)
    values, passed, kept = Any[], Type[], Symbol[]
    for (i, T) in enumerate(args)
        x = Symbol(:x, i)
        push!(body.args, :($x = args[$i]))
        if T === String || T <: Vector
            P = T === String ? Ptr{UInt8} : Ptr{eltype(T)}
            push!(values, :(pointer($x)), T === String ? :(ncodeunits($x)) : :(length($x)))
            push!(passed, P, Int)
            push!(kept, x)
        else
            push!(values, x)
            push!(passed, T)
        end
    end
    result = llvm_type_name(R)
    types = [llvm_type_name(T) for T in passed]
    parameters = join((string(t, " %", i - 1) for (i, t) in enumerate(types)), ", ")
    call = string("call ", result, " @\"", symbol, "\"(", parameters, ")")
    ir_body = R === Nothing ? "$call\n  ret void" : "%result = $call\n  ret $result %result"
    ir = """
    declare $result @"$symbol"($(join(types, ", ")))
    define $result @entry($parameters) #0 {
      $ir_body
    }
    attributes #0 = { alwaysinline }
    """
    llvmcall = :(Base.llvmcall(($ir, "entry"), $R, Tuple{$(passed...)}, $(values...)))
    # (the arrays and strings are kept while the page copies them)
    push!(body.args, isempty(kept) ? llvmcall : Expr(:macrocall, GlobalRef(Base.GC, Symbol("@preserve")), LineNumberNode(@__LINE__, Symbol(@__FILE__)), kept..., llvmcall))
    return body
end

replace_on_target!(:wasm, js_import, js_call)

"""
    @jsimport function name(a::A, b::B)::R
        # what ordinary Julia does
    end

Declare `name` as a function that a page gives to a program or library for WebAssembly (`load(..., { imports: { name: (a, b) => ... } })`). The arguments are `Bool`s, integers up to 64 bits and floats, which the result is
too, or `Nothing`. An argument can also be a `Vector` of those, or a `String`, which the page is given a copy of (a typed array, a string). Each argument and the result have to be given a type. In ordinary Julia and in programs for other targets the body is run. See [A library for a page](@ref).
"""
macro jsimport(definition)
    usage = "`@jsimport function name(a::A, ...)::R body end`, with a type for each argument and for the result"
    Meta.isexpr(definition, :function, 2) || throw(ArgumentError("use $usage"))
    signature, body = definition.args
    Meta.isexpr(signature, :(::), 2) && Meta.isexpr(signature.args[1], :call) || throw(ArgumentError("use $usage"))
    call, R = signature.args
    name, arguments = call.args[1], call.args[2:end]
    name isa Symbol && all(a -> Meta.isexpr(a, :(::), 2) && a.args[1] isa Symbol, arguments) || throw(ArgumentError("use $usage"))
    names = [a.args[1] for a in arguments]
    types = [a.args[2] for a in arguments]
    fallback = gensym(name)
    return esc(quote
        function $fallback($(arguments...))
            $body
        end
        $(check_js_types)(($(types...),), $R)
        Core.@__doc__ function $name($(arguments...))
            return $(js_import)($fallback, $(Val(name)), $R, $(names...))
        end
    end)
end

function check_js_types(arguments, R)
    all(is_js_argument, arguments) && (R === Nothing || R in SLOT_TYPES) ||
        throw(ArgumentError("a function of `@jsimport` takes $(join(SLOT_TYPES, ", ")), `Vector`s of those and `String`s, and returns one of the numbers or `Nothing`: not `$arguments` and `$R`"))
    return nothing
end
