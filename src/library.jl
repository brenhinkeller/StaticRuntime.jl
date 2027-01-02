# Libraries, and how compiled code and what calls it hand values to each other: `compile_shlib` (which is in `StaticRuntime.jl`) for several functions, native or WebAssembly; the hosts in JavaScript that are written
# for WebAssembly; and `@jsimport`, the functions of a page that compiled code calls (a program too, and not only a library).

## A shared library of several functions, native or for WebAssembly
#
#
# StaticCompiler makes a module for each function of a library and links them, and each would have a runtime of its own (what is done to the code, `llvm_postprocess`, links the runtime to each): two functions
# that allocate or throw clash in the link, and would not have one heap or one collector if they did not. So the library is made as one function, `static_library_call(k, arguments, result)`, which calls the `k`th of
# the functions with the values that are in the 8-byte slots at `arguments`, and puts what it returns in the slot at `result`: so there is one module, with one runtime. For a native library, each function is then
# a C function (made in the IR, when the code is complete) that fills the slots and calls it; the host of a library for WebAssembly does the same in JavaScript (`runtime/library.js`).
#
# (The functions can not be compiled as they are and given their names afterwards: the optimizer, which sees all of their callers, leaves out of a function what no caller needs, such as a result that is a constant.)

# The types that a function of such a library takes and returns (and pointers, and `nothing` as a result): those that fill a slot, and that C and JavaScript know the layout of
const SLOT_TYPES = (Bool, Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64, Float32, Float64)
is_slot_type(@nospecialize(T)) = T in SLOT_TYPES || (T isa DataType && T <: Ptr)

# A list of functions and their types, `[(f, types), ...]`, as a `Vector{Tuple}`, which is the same type for any functions: the list that Julia makes of what it is given has the types of the functions in its type, and what is
# made of it is compiled again for each function that is compiled (most of the time of a small program: see `StaticCompiler.entry_list`, which does this for one function)
function erase_functions(@nospecialize(list))
    out = Vector{Tuple}(undef, length(list))
    for i in eachindex(list)
        out[i] = list[i]
    end
    return out
end

# the argument types and the result type of each function (as StaticCompiler checks them: they have to be concrete)
function library_signatures(@nospecialize(funcs); method_table = method_table)
    # (a loop, and `getfield`: a `do` block over the list, and its destructuring, would be compiled again for each function)
    signatures = Tuple{Vector{Any}, Any}[]
    for i in eachindex(funcs)
        entry = funcs[i]
        f, types = getfield(entry, 1), getfield(entry, 2)
        tt = Base.to_tuple_type(types)
        isconcretetype(tt) || error("input type signature `$types` is not concrete")
        rt = last(only(Base.invokelatest(static_code_typed, f, tt; method_table)))
        isconcretetype(rt) || error("`$f$types` did not infer to a concrete type. Got `$rt`")
        push!(signatures, (collect(Any, tt.parameters), rt))
    end
    return signatures
end

# the dispatcher, in a module of its own
function library_dispatcher(@nospecialize(funcs), signatures)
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
const DISPATCHER_TYPES = Tuple{Int, Ptr{UInt8}, Ptr{UInt8}}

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
# (what `front_end` is told a library is: a program, which can be made for another target; see `EntryKind`)
library_kind() = EntryKind(; program = true, foreign = true)

function compile_library_of(options::CompilationOptions, @nospecialize(funcs), path::AbstractString = pwd(),
                            name::AbstractString = StaticCompiler.fix_name(first(first(funcs))); demangle = true, kwargs...)
    target = target_of(options)
    funcs = erase_functions(funcs)
    signatures = library_signatures(funcs; method_table = get(kwargs, :method_table, method_table))
    if !all(((types, ret),) -> all(is_slot_type, types) && (ret === Nothing || is_slot_type(ret)), signatures)
        return compile_library_as_given(options, funcs, String(path), String(name); demangle, kwargs...)
    end
    names = String.(Base.invokelatest(StaticCompiler.compiled_names, funcs; demangle, target = static_target(resolve_target(target))))
    entry = StaticCompiler.entry_list(library_dispatcher(funcs, signatures), DISPATCHER_TYPES)
    return run_front_end(:compile_shlib, options, entry, String(path), String(name); kind = library_kind(), kwargs...) do (@nospecialize entry_args), job, kw
        the_target = library_target(job.target)
        options = merge(library_hooks(the_target), (; cflags = link_flags(the_target, job.small; shared = true)), kw)
        before = get(options, :llvm_finalize, nothing)
        finalize = function (mod)
            before === nothing || before(mod)
            define_library_functions!(mod, names, signatures)
            # (a DLL exports what is marked so)
            StaticCompiler.iswindows(static_target(the_target)) && foreach(n -> LLVM.dllstorage!(LLVM.functions(mod)[n], LLVM.API.LLVMDLLExportStorageClass), names)
            hide_library_internals!(mod, names)
        end
        # (`generate_shlib` is `compile_shlib` without its check of the signature, which warns of the `nothing` that the dispatcher returns)
        StaticCompiler.generate_shlib(entry_args...; job.method_table, job.params, target = static_target(the_target), job.llvm_postprocess, job.strip, merge(options, (; llvm_finalize = finalize))...)
    end
end

# The library exports the functions that were asked for, and nothing else: the runtime's own functions (`ijl_throw`, `static_alloc`, ...) are hidden, so that a process that also has libjulia loaded does not bind them to
# its definitions (a shared object of ELF is bound by the first definition of a name that it finds). Whatever the library keeps, what is called through a pointer (the host's callbacks) is not a definition.
function hide_library_internals!(mod::LLVM.Module, keep::AbstractVector{<:AbstractString})
    for g in Iterators.flatten((LLVM.functions(mod), LLVM.globals(mod)))
        LLVM.isdeclaration(g) && continue
        LLVM.name(g) in keep && continue
        LLVM.linkage(g) in (LLVM.API.LLVMInternalLinkage, LLVM.API.LLVMPrivateLinkage) && continue
        LLVM.visibility!(g, LLVM.API.LLVMHiddenVisibility)
    end
    return mod
end

# the target of a native library (cross-built ones have the linker and the sysroot of the target; the library is loaded on that system)
function library_target(target::Target)
    target = with_default_sysroot(target)
    return target
end

# a native library of the functions as they are, with the module that StaticCompiler makes for each
function compile_library_as_given(options::CompilationOptions, args...; kwargs...)
    return run_front_end(:compile_shlib, options, args...; kind = library_kind(), kwargs...) do (@nospecialize entry_args), job, kw
        target = library_target(job.target)
        StaticCompiler.compile_shlib(entry_args...; job.method_table, job.params, target = static_target(target), job.llvm_postprocess, job.strip,
                                     merge(library_hooks(target), (; cflags = link_flags(target, job.small; shared = true)), kw)...)
    end
end

## WebAssembly: `compile_shlib`, and the hosts that load a library or run a program

# what follows the link of a program for WebAssembly: the hosts that run it (`node name.mjs`, and `import { run } from "./name.browser.mjs"` for a browser) are written next to the module
function write_wasm_hosts(wasm::AbstractString; signatures = nothing, nthreads::Int = 0)
    base = endswith(wasm, ".wasm") ? wasm[1:end-5] : wasm
    write(base * ".mjs", wasm_host_source("node"; signatures, nthreads))
    write(base * ".browser.mjs", wasm_host_source("browser"; signatures, nthreads))
    if signatures !== nothing
        write(base * ".worker.mjs", wasm_worker_source(basename(base), signatures))
        write_typescript_declarations(base, signatures)
    end
    return
end

## What TypeScript (and an editor) is told of a library: a declaration file for each module that is written (`name.mjs`, `name.browser.mjs` and `name.worker.mjs`, as `name.d.mts`, ...), and a `package.json` that
## maps the names of a package to them, so that a bundler or `import` of the folder finds the right module and its types

# what a value of a type of Julia is in TypeScript, as an argument of a function of the library (the host converts it: see `toWasm` in `runtime/wasm/library.js`)
typescript_value(::Val{:Bool}) = "boolean"
typescript_value(::Val{:Int64}) = "number | bigint"
typescript_value(::Val{:UInt64}) = "number | bigint"
typescript_value(::Val{:Nothing}) = "void"
typescript_value(::Val) = "number"

# the typed array of the element type of a pointer, if the host has one (it has none for `Bool` and `Cvoid`)
typescript_array(::Val{:Int8}) = "Int8Array"
typescript_array(::Val{:UInt8}) = "Uint8Array"
typescript_array(::Val{:Int16}) = "Int16Array"
typescript_array(::Val{:UInt16}) = "Uint16Array"
typescript_array(::Val{:Int32}) = "Int32Array"
typescript_array(::Val{:UInt32}) = "Uint32Array"
typescript_array(::Val{:Int64}) = "BigInt64Array"
typescript_array(::Val{:UInt64}) = "BigUint64Array"
typescript_array(::Val{:Float32}) = "Float32Array"
typescript_array(::Val{:Float64}) = "Float64Array"
typescript_array(::Val) = nothing

# a pointer is a typed array (copied in for the call, and written back after it), a string for the bytes of a text, null, or an address
function typescript_pointer(element::Symbol)
    array = typescript_array(Val(element))
    text = element in (:Int8, :UInt8)
    return join(filter(!isnothing, (array, text ? "string" : nothing, "bigint", "null")), " | ")
end

typescript_argument(type::AbstractString) = startswith(type, "Ptr{") ? typescript_pointer(Symbol(type[5:end-1])) : typescript_value(Val(Symbol(type)))
# (an address that a function gives back is a `bigint`; a 64-bit integer is a `number` where it is a safe one)
typescript_result(type::AbstractString) = startswith(type, "Ptr{") ? "bigint" : typescript_value(Val(Symbol(type)))

# The names that the arguments of a function have in its declaration: those of the method that is compiled, where they are names that JavaScript and TypeScript can have
# (`arg1`, `arg2`, ... for those that are not: an argument that has no name, or is a reserved word, or is the name of another)
function argument_names(f, types)
    names = try
        Base.method_argnames(which(f, Tuple{types...}))[2:end]
    catch
        Symbol[]
    end
    length(names) == length(types) || (names = Symbol[])
    taken = Set{String}()
    given = String[]
    for i in eachindex(types)
        name = isempty(names) ? "" : string(names[i])
        usable = occursin(r"^[A-Za-z_][A-Za-z0-9_]*$", name) && !(name in TYPESCRIPT_RESERVED) && !(name in taken)
        name = usable ? name : "arg$i"
        push!(taken, name)
        push!(given, name)
    end
    return given
end

const TYPESCRIPT_RESERVED = ("break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "function", "if", "import",
                             "in", "instanceof", "new", "null", "return", "super", "switch", "this", "throw", "true", "try", "typeof", "var", "void", "while", "with", "yield", "let", "static", "await", "async",
                             "implements", "interface", "package", "private", "protected", "public", "arguments", "eval")

# the functions of a library, as the members of an interface (`arguments` of each, named as in Julia)
function typescript_functions(signatures, returns)
    lines = String[]
    for (name, args, ret, given) in signatures
        parameters = join(("$(given[i]): $(typescript_argument(type))" for (i, type) in enumerate(args)), ", ")
        push!(lines, "  $name($parameters): $(returns(ret));")
    end
    return join(lines, "\n")
end

const TYPESCRIPT_NOTE = "// Written by `compile_shlib` (StaticRuntime.jl), with the library: the types of its functions, as Julia has them (its arguments are named as in Julia, or `arg1`, ... in order).\n"

# the declarations of the host for a browser (`load(source, options)`), for Node.js (`load(options)`), and the worker with its client
function typescript_declarations(signatures)
    functions = typescript_functions(signatures, typescript_result)
    asynchronous = typescript_functions(signatures, ret -> "Promise<{ value: $(typescript_result(ret)); seconds: number }>")
    options = """
    export interface LoadOptions {
      /** the functions of the page that Julia calls (`@jsimport`), by their names */
      imports?: Record<string, (...args: any[]) => any>;
      stdout?: (text: string) => void;
      stderr?: (text: string) => void;
      env?: Record<string, string>;
    }
    """
    library = "export interface Library {\n$functions\n  /** the files that the library has, which are in memory */\n  files: { readFile(path: string): Uint8Array; list(path?: string): string[]; fs: unknown };\n}\n"
    browser = TYPESCRIPT_NOTE * options * "\n" * library * """

    /** the module of the library, as a URL or a path to fetch, a `Response`, or its bytes */
    export function load(source: string | URL | Response | ArrayBuffer | Uint8Array | WebAssembly.Module, options?: LoadOptions): Promise<Library>;
    /** throws where the engine has no relaxed `fma` that fuses (which the library needs) */
    export function checkRelaxedFma(bytes: Uint8Array): void;
    """
    node = TYPESCRIPT_NOTE * "export interface Library {\n$functions\n}\n\n" * "/** loads the library that is next to this file */\nexport function load(options?: { imports?: Record<string, (...args: any[]) => any> }): Promise<Library>;\n"
    worker = TYPESCRIPT_NOTE * """
    export interface Result<T> { value: T; seconds: number }
    export interface WorkerOptions {
      /** one library for every call, so that what a call leaves in it is there for the next */ keep?: boolean;
      /** where the files of the library are, for a page that has them under other names */ files?: { browser?: string; wasm?: string };
    }
    export type Latest<T> = Result<T> | { superseded: true }

    """ * "export class Julia {\n  constructor(handlers?: Record<string, (...args: any[]) => void>, options?: WorkerOptions);\n" * asynchronous *
        "\n  /** a function of the library by its name: a typed array that is given is written into when the promise is resolved */\n  call(name: string, ...args: unknown[]): Promise<Result<unknown>>;\n  /** the same for a slider: one call runs at a time, and of those made while it runs only the last is made, the others being answered with `{ superseded: true }` */\n  latest(name: string, ...args: unknown[]): Promise<Latest<unknown>>;\n  /** a function that is called again when an input (an element of a form, an `Observable` of Bonito, or a function) changes: `render` is given each result that is not replaced, and the values of the call */\n  bind(name: string, args: unknown[], options?: { render?: (result: Result<unknown>, ...values: unknown[]) => void; on?: unknown[]; onerror?: (error: Error) => void }): { update(): Promise<void>; stop(): void };\n  /** stops what runs, and fails what waits */\n  terminate(): void;\n}\n"
    return (; browser, node, worker)
end

# `name.d.mts` for each module of the library (`name.mjs`, `name.browser.mjs`, `name.worker.mjs`), and the `package.json` of the folder
function write_typescript_declarations(base::AbstractString, signatures)
    declarations = typescript_declarations(signatures)
    write(base * ".d.mts", declarations.node)
    write(base * ".browser.d.mts", declarations.browser)
    write(base * ".worker.d.mts", declarations.worker)
    name = basename(base)
    write(joinpath(dirname(base), "package.json"), wasm_package_json(name))
    return
end

# the package of the folder: `import { load } from "name"` is the module for a browser and a bundler (`name/worker` is the worker, and `name/node` the module for Node.js), and the file `name.wasm` is in it
function wasm_package_json(name::AbstractString)
    return """
    {
      "name": "$name",
      "version": "0.0.0",
      "description": "A library of Julia for WebAssembly, made by StaticRuntime.jl",
      "type": "module",
      "private": true,
      "main": "./$name.browser.mjs",
      "types": "./$name.browser.d.mts",
      "exports": {
        ".": { "types": "./$name.browser.d.mts", "default": "./$name.browser.mjs" },
        "./worker": { "types": "./$name.worker.d.mts", "default": "./$name.worker.mjs" },
        "./node": { "types": "./$name.d.mts", "default": "./$name.mjs" },
        "./$name.wasm": "./$name.wasm"
      },
      "files": ["$name.wasm", "$name.mjs", "$name.browser.mjs", "$name.worker.mjs", "*.d.mts"]
    }
    """
end

# The worker of a library for a browser, and the client that the page has of it (`runtime/wasm/worker.mjs`): the names of the functions of the library, and how many arguments each takes
function wasm_worker_source(name::AbstractString, signatures)
    exports = join(("$(repr(n)): $(length(args))" for (n, args, _...) in signatures), ", ")
    return replace(read(joinpath(@__DIR__, "runtime", "wasm", "worker.mjs"), String), "__NAME__" => name, "__EXPORTS__" => "{ $exports }")
end

# The host of a program for WebAssembly: the function that has the C library and the system (`core.js`), after the shell of the platform that gives it files, the clock and the streams.
# For a library (`signatures`: see `wasm_signature`), the functions that load it follow, in place of those that run a program.
function wasm_host_source(platform::AbstractString; signatures = nothing, nthreads::Int = 0)
    part(name) = read(joinpath(@__DIR__, "runtime", "wasm", name), String)
    # (`NTHREADS`: how many threads the program has, of which a page keeps the others as workers that are started before it runs: see `browser.mjs`)
    parts = [part("$platform.mjs"), "const NTHREADS = $nthreads;\n", part("core.js")]
    if signatures === nothing
        # (what is exported, or run: the shell of the platform has what a program and a library do)
        push!(parts, platform == "node" ? "runMain();\n" : "export { run, checkRelaxedFma };\n")
    else
        entries = join(("  $(repr(name)): { args: [$(join(map(repr, args), ", "))], ret: $(repr(ret)) }," for (name, args, ret, _...) in signatures), "\n")
        push!(parts, part("library.js"), "const SIGNATURES = {\n$entries\n};\n", platform == "node" ? "threadMain();\n" : "", "export { load, checkRelaxedFma };\n")
    end
    return join(parts, "\n")
end

# The name in Julia of a type that a function of a library can take or return, which is what the host converts values by. Others are refused: JavaScript would have to know how they are laid out
function wasm_type_name(@nospecialize(T), what::AbstractString)
    T in SLOT_TYPES && return string(nameof(T))
    T === Nothing && what == "return" && return "Nothing"
    is_slot_type(T) && return eltype(T) in SLOT_TYPES ? "Ptr{$(nameof(eltype(T)))}" : "Ptr{Cvoid}"
    throw(ArgumentError("a function of a library for WebAssembly can not $(what == "return" ? "return" : "take") a `$T`: only $(join(SLOT_TYPES, ", ")), pointers, and `nothing` as a result (pass arrays as a pointer and a length)"))
end

# The function that the host calls once when it has loaded a library: what `main` of a program does first
function add_library_initializer!(mod::LLVM.Module)
    LLVM.context!(LLVM.context(mod)) do
        f = LLVM.Function(mod, "__static_init", LLVM.FunctionType(LLVM.VoidType(), LLVM.LLVMType[]))
        LLVM.@dispose builder = LLVM.IRBuilder() begin
            LLVM.position!(builder, LLVM.at_end(LLVM.BasicBlock(f, "entry")))
            wasm_stack_top_prologue(builder, mod)
            LLVM.ret!(builder)
        end
    end
    return mod
end

# `compile_shlib` for WebAssembly. StaticCompiler has no shared libraries for it: `lld` links a module that has no `main`, and the hosts that load it are written next to it
function compile_wasm_library(options::CompilationOptions, @nospecialize(args...); demangle = true, kwargs...)
    target = target_of(options)
    funcs, rest = args[1] isa Function ? (StaticCompiler.entry_list(args[1], args[2]), args[3:end]) : (erase_functions(args[1]), args[2:end])
    path = length(rest) >= 1 ? String(rest[1]) : pwd()
    name = length(rest) >= 2 ? String(rest[2]) : StaticCompiler.fix_name(first(first(funcs)))
    # (what JavaScript calls them: the names that the symbols of a native library would be, as `demangle` says)
    names = String.(Base.invokelatest(StaticCompiler.compiled_names, funcs; demangle, target = static_target(resolve_target(target))))
    types = library_signatures(funcs; method_table = get(kwargs, :method_table, method_table))
    signatures = [(n, [wasm_type_name(T, "argument") for T in args], wasm_type_name(ret, "return"), argument_names(f, args)) for (n, (args, ret), (f, _)) in zip(names, types, funcs)]
    entry = StaticCompiler.entry_list(library_dispatcher(funcs, types), DISPATCHER_TYPES)
    return run_front_end(:compile_shlib, options, entry, path, name; kind = library_kind(), kwargs...) do (@nospecialize entry_args), job, kw
        make_wasm_library(entry_args...; signatures, job..., kw...)
    end
end

function make_wasm_library(funcs, path, name; signatures, target::Target{WebAssembly}, small::Bool = false, optimize::Bool = false, cflags = ``, kwargs...)
    target = with_llc(target)
    before_link(target)
    mkpath(path)
    hooks = target_hooks(target)
    finalize = mod -> (hooks.llvm_finalize(mod); add_library_initializer!(mod))
    objects = extra_objects(target, path, name)
    try
        StaticCompiler.generate_obj(funcs, path, name; target = target.static, demangle = true, kwargs..., llvm_finalize = finalize)
        object = joinpath(path, "$name.o")
        wasm = joinpath(abspath(path), "$name.wasm")
        exports = ["--export=__static_init", "--export=static_library_call"]
        run(`$(StaticCompiler.lld()) -flavor wasm -mwasm64 --no-entry $exports --export-memory --allow-undefined -o $wasm $object $objects $(target.static.toolchain.flags) $(link_flags(target, small)) $cflags`)
        optimize && wasm_opt!(wasm)
        write_wasm_hosts(wasm; signatures, nthreads = wasm_nthreads(target))
        return wasm
    finally
        foreach(o -> rm(o; force = true), objects)
    end
end

## `@jsimport`

# `@jsimport`: functions of the page that a program or library for WebAssembly calls.
#
# `@jsimport function name(a::A, ...)::R body end` defines `name`, which calls `js_import`. In ordinary Julia, and in native programs, that runs `body`. For WebAssembly it is replaced (`replace_on_target!`) by
# `js_call`, which calls a function that the module imports. The name of the import says what is called, with what, and what it gives (`__jsimport:name:A,B:R`), so that the host needs nothing else to call the
# function of the page of that name with the values converted (`runtime/wasm/core.js`).

const JS_IMPORT_PREFIX = "__jsimport:"
# (what takes the array or string that a function of the page returned: it is held by the host, and copied to where Julia has made room for it)
const JS_TAKE_SYMBOL = string(JS_IMPORT_PREFIX, "%result:Ptr,Int:Nothing")

@noinline js_import(fallback::F, ::Val{name}, ::Type{R}, args::Vararg{Any, N}) where {F, name, R, N} = R === Nothing ? (fallback(args...); nothing)::R : convert(R, fallback(args...))::R

llvm_type_name(T::Type) = T === Nothing ? "void" : T <: Ptr ? "ptr" : T === Float64 ? "double" : T === Float32 ? "float" : string("i", 8 * sizeof(T))

# what an argument can be: a number, or an array of numbers or a string, which the page is given a copy of
is_js_argument(@nospecialize(T)) = T in SLOT_TYPES || T === String || (T isa DataType && T <: Vector && eltype(T) in SLOT_TYPES)
js_type_name(@nospecialize(T)) = T <: Vector ? "Vector{$(nameof(eltype(T)))}" : string(nameof(T))
# what a function of the page can return: a number, `Nothing`, or an array of numbers or a string (which the page makes, and Julia is given a copy of)
is_js_result(@nospecialize(R)) = R === Nothing || is_js_argument(R)
js_element(@nospecialize(R)) = R === String ? UInt8 : eltype(R)

@generated function js_call(fallback, ::Val{name}, ::Type{R}, args...) where {name, R}
    symbol = string(JS_IMPORT_PREFIX, name, ":", join(map(js_type_name, args), ","), ":", js_type_name(R))
    # an array or a string that the page returns is made in two calls: the first gives how many elements it has (the page keeps it), and Julia makes room for them and has the second copy them there
    returns_array = R === String || R <: Vector
    answer = returns_array ? Int : R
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
    result = llvm_type_name(answer)
    types = [llvm_type_name(T) for T in passed]
    parameters = join((string(t, " %", i - 1) for (i, t) in enumerate(types)), ", ")
    call = string("call ", result, " @\"", symbol, "\"(", parameters, ")")
    ir_body = answer === Nothing ? "$call\n  ret void" : "%result = $call\n  ret $result %result"
    ir = """
    declare $result @"$symbol"($(join(types, ", ")))
    define $result @entry($parameters) #0 {
      $ir_body
    }
    attributes #0 = { alwaysinline }
    """
    llvmcall = :(Base.llvmcall(($ir, "entry"), $answer, Tuple{$(passed...)}, $(values...)))
    # (the arrays and strings are kept while the page copies them)
    call_page = isempty(kept) ? llvmcall : Expr(:macrocall, GlobalRef(Base.GC, Symbol("@preserve")), LineNumberNode(@__LINE__, Symbol(@__FILE__)), kept..., llvmcall)
    if !returns_array
        push!(body.args, call_page)
        return body
    end
    E = js_element(R)
    take_ir = """
    declare void @"$JS_TAKE_SYMBOL"(ptr, i64)
    define void @entry(ptr %0, i64 %1) #0 {
      call void @"$JS_TAKE_SYMBOL"(ptr %0, i64 %1)
      ret void
    }
    attributes #0 = { alwaysinline }
    """
    push!(body.args, :(n = $call_page),
          :(out = Vector{$E}(undef, n)),
          :(GC.@preserve out Base.llvmcall(($take_ir, "entry"), Nothing, Tuple{Ptr{$E}, Int}, pointer(out), n)),
          R === String ? :(String(out)) : :(out))
    return body
end

replace_on_target!(:wasm, js_import, js_call)

"""
    @jsimport function name(a::A, b::B)::R
        # what ordinary Julia does
    end

Declare `name` as a function that a page gives to a program or library for WebAssembly (`load(..., { imports: { name: (a, b) => ... } })`). The arguments are `Bool`s, integers up to 64 bits and floats, which the result is
too, or `Nothing`. An argument can also be a `Vector` of those, or a `String`, which the page is given a copy of (a typed array, a string), and so can the result: the page returns a typed array (or a string), and Julia is given a copy of it. Each argument and the result have to be given a type. In ordinary Julia and in programs for other targets the body is run. See [A library for a page](@ref).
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
    all(is_js_argument, arguments) && is_js_result(R) ||
        throw(ArgumentError("a function of `@jsimport` takes and returns $(join(SLOT_TYPES, ", ")), `Vector`s of those and `String`s (and a result can be `Nothing`): not `$arguments` and `$R`"))
    return nothing
end


## A library for WebAssembly, as a value that a package can use to put it in a page (see `ext/StaticRuntimeBonitoExt.jl`)

"""
    WasmLibrary(signatures, name; directory = mktempdir(), kwargs...)

Compile the functions of `signatures` (as in [`compile_shlib`](@ref): a list of `(f, types)`) to a library for WebAssembly, `name.wasm`, with the modules that load it
(`name.browser.mjs`, and `name.worker.mjs`, the client that runs it in a Web Worker: see [A library for a page](@ref)), in `directory`. The keywords are those of `compile_shlib`.

With [Bonito](https://github.com/SimonDanisch/Bonito.jl) loaded, a `WasmLibrary` can be interpolated in the JavaScript of a page, where it is a `Promise` of the client
(`const julia = await \$(library)`, and then `await julia.f(x)`, or `julia.latest("f", x)` for a slider: see [Worked examples](@ref)), and the files are served
or exported with the page. `files(library)` names them.
"""
# What a library is, for what is done with one (put in a page, compared with its Julia code): where it is, and the functions that it was made from.
# `WasmLibrary` is for WebAssembly and `NativeLibrary` for this machine; a function of one has a counterpart for the other.
abstract type CompiledLibrary end

struct WasmLibrary <: CompiledLibrary
    name::String
    directory::String
    signatures::Vector{Tuple} # `(f, types)` of each function, in the order of the library
    # (no constructor that takes just these: what makes one is `WasmLibrary(signatures, name)` and `WasmLibrary(script)`)
    WasmLibrary(::Val{:made}, name::AbstractString, directory::AbstractString, signatures) = new(String(name), String(directory), erase_functions(signatures))
end

function WasmLibrary(signatures, name::AbstractString; directory::AbstractString = mktempdir(), kwargs...)
    compile_shlib(signatures, directory, name; target = "wasm64-unknown-unknown", kwargs...)
    return WasmLibrary(Val(:made), name, directory, signatures)
end

"""
    WasmLibrary(script, [name]; directory = mktempdir(), kwargs...)

The same from a script (a path of a `.jl` file, as for [`compile_script`](@ref)): its definitions (`using`, functions, types, `const`, `include`) are done when compiling, in a module of their own, with the
variables that are worked out from literals (and `@comptime`), as they are for a script, and the script has to define `SIGNATURES`, the list of `(f, types)` of the functions of the library. What a script does
when it runs, printing and the like, is not done by a library. `name` is that of the file by default.
"""
function WasmLibrary(script::AbstractString, name::AbstractString = first(splitext(basename(script))); kwargs...)
    return WasmLibrary(script_signatures(script), name; kwargs...)
end

# the `SIGNATURES` of a script, which is worked out as `compile_script` does it
function script_signatures(script::AbstractString)
    isfile(script) || throw(ArgumentError("there is no file $script"))
    main = lower_script(read(script, String), script)
    mod = parentmodule(main)
    # (the script was evaluated after this function began to run, so what it defined is in a later world)
    Base.invokelatest(isdefined, mod, :SIGNATURES) || throw(ArgumentError("the script $script has to define `SIGNATURES`, the list of `(f, types)` of the functions of the library (as `const SIGNATURES = [(f, (Float64, Int))]`)"))
    return Base.invokelatest(getfield, mod, :SIGNATURES)
end

"""
    files(library::WasmLibrary)

The paths of the files of a library for a page: a `NamedTuple` of `browser` (the module that loads it in a page), `worker` (the client, which runs it in a Web Worker) and `wasm`.
"""
files(library::WasmLibrary) = (browser = joinpath(library.directory, library.name * ".browser.mjs"),
                               worker = joinpath(library.directory, library.name * ".worker.mjs"),
                               wasm = joinpath(library.directory, library.name * ".wasm"))

"""
    NativeLibrary(signatures, name; directory = mktempdir(), kwargs...)
    NativeLibrary(script, [name]; directory = mktempdir(), kwargs...)

The counterpart of [`WasmLibrary`](@ref) for this machine: the functions of `signatures` (or of the `SIGNATURES` of a script) compiled to a shared library, `name.so` (`.dylib`, `.dll`), in `directory`.
The keywords are those of `compile_shlib`. What it is for is checking it: [`compare_library`](@ref) calls it and the Julia code that it was made from with the same arguments.
"""
struct NativeLibrary <: CompiledLibrary
    name::String
    directory::String
    signatures::Vector{Tuple} # `(f, types)` of each function, in the order of the library
    names::Vector{String}     # the symbols that they have in it
    NativeLibrary(::Val{:made}, name::AbstractString, directory::AbstractString, signatures, names) = new(String(name), String(directory), erase_functions(signatures), String.(names))
end

function NativeLibrary(signatures, name::AbstractString; directory::AbstractString = mktempdir(), demangle = true, kwargs...)
    compile_shlib(signatures, directory, name; demangle, kwargs...)
    names = Base.invokelatest(StaticCompiler.compiled_names, erase_functions(signatures); demangle, target = StaticCompiler.StaticTarget())
    return NativeLibrary(Val(:made), name, directory, signatures, names)
end

function NativeLibrary(script::AbstractString, name::AbstractString = first(splitext(basename(script))); kwargs...)
    return NativeLibrary(script_signatures(script), name; kwargs...)
end

"""
    files(library::NativeLibrary)

The path of the shared library, as a `NamedTuple` of `library`.
"""
files(library::NativeLibrary) = (library = joinpath(library.directory, library.name * "." * (Sys.isapple() ? "dylib" : Sys.iswindows() ? "dll" : "so")),)
