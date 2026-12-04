# A shared library of several functions, native or for WebAssembly.
#
# StaticCompiler makes a module for each function of a library and links them, and each would have a runtime of its own (what is done to the code, `llvm_postprocess`, links the runtime to each): two functions
# that allocate or throw clash in the link, and would not have one heap or one collector if they did not. So the library is made as one function, `static_library_call(k, arguments, result)`, which calls the `k`th of
# the functions with the values that are in the 8-byte slots at `arguments`, and puts what it returns in the slot at `result`: so there is one module, with one runtime. For a native library, each function is then
# a C function (made in the IR, when the code is complete) that fills the slots and calls it; the host of a library for WebAssembly does the same in JavaScript (`runtime/wasm_host_library.js`).
#
# (The functions can not be compiled as they are and given their names afterwards: the optimizer, which sees all of their callers, leaves out of a function what no caller needs, such as a result that is a constant.)

# The types that a function of such a library takes and returns (and pointers, and `nothing` as a result): those that fill a slot, and that C and JavaScript know the layout of
const SLOT_TYPES = (Bool, Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64, Float32, Float64)
is_slot_type(@nospecialize(T)) = T in SLOT_TYPES || (T isa DataType && T <: Ptr)

# the argument types and the result type of each function (as StaticCompiler checks them: they have to be concrete)
function library_signatures(funcs; method_table = method_table)
    return map(funcs) do (f, types)
        tt = Base.to_tuple_type(types)
        isconcretetype(tt) || error("input type signature `$types` is not concrete")
        rt = last(only(Base.invokelatest(static_code_typed, f, tt; method_table)))
        isconcretetype(rt) || error("`$f$types` did not infer to a concrete type. Got `$rt`")
        (collect(Any, tt.parameters), rt)
    end
end

# the dispatcher, in a module of its own
function library_dispatcher(funcs, signatures)
    m = Module(:StaticLibrary)
    body = Expr(:block)
    for (k, ((f, _), (types, ret))) in enumerate(zip(funcs, signatures))
        values = [:(unsafe_load(Ptr{$T}(arguments + $(8 * (i - 1))))) for (i, T) in enumerate(types)]
        call = Expr(:call, f, values...)
        store = ret === Nothing ? call : :(unsafe_store!(Ptr{$ret}(result), $call))
        push!(body.args, :(k == $k && ($store; return nothing)))
    end
    push!(body.args, :(return nothing))
    return Core.eval(m, Expr(:function, :(static_library_call(k::Int, arguments::Ptr{UInt8}, result::Ptr{UInt8})), body))
end
const DISPATCHER_TYPES = Tuple{Int,Ptr{UInt8},Ptr{UInt8}}

llvm_slot_type(@nospecialize(T)) = T <: Ptr ? LLVM.PointerType() : T === Float64 ? LLVM.DoubleType() : T === Float32 ? LLVM.FloatType() : LLVM.IntType(8 * sizeof(T))
# how an integer that is narrower than a register is extended, which the ABIs of some systems ask of what returns it (and of the caller, of an argument)
extension(@nospecialize(T)) = T <: Integer && sizeof(T) < 8 ? (T <: Signed ? "signext" : "zeroext") : nothing

# The C functions of a native library, `names`, each of which calls the dispatcher of the module, which is then not one of the library's symbols
function define_library_functions!(mod::LLVM.Module, names::Vector{String}, signatures)
    LLVM.context!(LLVM.context(mod)) do
        dispatcher = LLVM.functions(mod)["static_library_call"]
        i64 = LLVM.Int64Type()
        for (k, (name, (types, ret))) in enumerate(zip(names, signatures))
            haskey(LLVM.functions(mod), name) && error("a function of the library can not be called `$name`: the code of the library has a function of that name")
            returns = ret === Nothing ? LLVM.VoidType() : llvm_slot_type(ret)
            f = LLVM.Function(mod, name, LLVM.FunctionType(returns, LLVM.LLVMType[llvm_slot_type(T) for T in types]))
            for (i, T) in enumerate(types)
                extension(T) === nothing || push!(LLVM.parameter_attributes(f)[i], LLVM.EnumAttribute(extension(T)))
            end
            ret !== Nothing && extension(ret) !== nothing && push!(LLVM.return_attributes(f), LLVM.EnumAttribute(extension(ret)))
            LLVM.@dispose builder = LLVM.IRBuilder() begin
                LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(f, "entry")))
                slots = LLVM.array_alloca!(builder, i64, LLVM.ConstantInt(Int64(max(length(types), 1))))
                result = LLVM.alloca!(builder, i64)
                for (i, value) in enumerate(LLVM.parameters(f))
                    LLVM.store!(builder, value, LLVM.gep!(builder, i64, slots, LLVM.Value[LLVM.ConstantInt(Int64(i - 1))]))
                end
                LLVM.call!(builder, LLVM.function_type(dispatcher), dispatcher, LLVM.Value[LLVM.ConstantInt(Int64(k)), slots, result])
                ret === Nothing ? LLVM.ret!(builder) : LLVM.ret!(builder, LLVM.load!(builder, returns, result))
            end
        end
        LLVM.dllstorage!(dispatcher, LLVM.API.LLVMDefaultStorageClass)
        LLVM.linkage!(dispatcher, LLVM.API.LLVMInternalLinkage)
    end
    return mod
end

# `compile_shlib` of several functions: `(funcs, [path], [name])`. Their names are StaticCompiler's for `demangle` (`compiled_names`: those of the Julia functions, or with the types of the arguments, so that one
# function can be in a library for several). Functions that take or return other types than those of the slots (structs) are compiled as StaticCompiler does it, one module each.
function compile_library_of(funcs, path::AbstractString = pwd(), name::AbstractString = StaticCompiler.fix_name(first(first(funcs))); demangle = true, target = default_target(), kwargs...)
    funcs = collect(funcs)
    signatures = library_signatures(funcs; method_table = get(kwargs, :method_table, method_table))
    if !all(((types, ret),) -> all(is_slot_type, types) && (ret === Nothing || is_slot_type(ret)), signatures)
        return compile_library_as_given(funcs, String(path), String(name); demangle, target, kwargs...)
    end
    names = String.(Base.invokelatest(StaticCompiler.compiled_names, funcs; demangle, target = static_target(resolve_target(target))))
    entry = [(library_dispatcher(funcs, signatures), DISPATCHER_TYPES)]
    return run_front_end(:compile_shlib, entry, String(path), String(name); program = true, foreign = true, target, kwargs...) do entry_args, job, kw
        the_target = library_target(job.target)
        options = merge(library_hooks(the_target), (; cflags = link_flags(the_target, job.small; shared = true)), kw)
        before = get(options, :llvm_finalize, nothing)
        finalize = function (mod)
            before === nothing || before(mod)
            define_library_functions!(mod, names, signatures)
            # (a DLL exports what is marked so)
            StaticCompiler.iswindows(static_target(the_target)) && foreach(n -> LLVM.dllstorage!(LLVM.functions(mod)[n], LLVM.API.LLVMDLLExportStorageClass), names)
        end
        # (`generate_shlib` is `compile_shlib` without its check of the signature, which warns of the `nothing` that the dispatcher returns)
        StaticCompiler.generate_shlib(entry_args...; job.method_table, job.params, target = static_target(the_target), job.llvm_postprocess, job.strip, merge(options, (; llvm_finalize = finalize))...)
    end
end

# the target of a native library, which is the host's own
function library_target(target::Target)
    target = with_default_sysroot(target)
    is_foreign(target) && throw(ArgumentError("`compile_shlib` makes a library for the host's own system and architecture, or for WebAssembly: not for `$(target.triple)`"))
    return target
end
