# The state of the process that compiles: what a compilation is made of and leaves behind (`src/inference/compilation.jl`, `src/registry.jl`). This file is the last of the tests, so that what it looks at is
# what all of the others left.

# A compilation that takes long says so, and says where it is (`STATIC_RUNTIME_PROGRESS` is the seconds that it waits; `0` is never), also when it is interrupted
@testset "A compilation that takes long says so" begin
    if Threads.nthreads(:interactive) > 0
        withenv("STATIC_RUNTIME_PROGRESS" => "0.3") do
            @test_logs (:info, r"StaticRuntime is still compiling: \d+ s so far, in pass 0") match_mode = :any StaticRuntime.with_compilation(c -> sleep(1.2))
        end
        withenv("STATIC_RUNTIME_PROGRESS" => "0") do
            @test_logs StaticRuntime.with_compilation(c -> sleep(0.8))
        end
    end
    c = StaticRuntime.Compilation()
    @test occursin("inference was last in nothing yet", StaticRuntime.progress_report(c))
    c.current = first(methods(sum, (Vector{Int},)))
    c.pass = 3
    @test occursin(r"in pass 3 .* inference was last in `Base\.sum`", StaticRuntime.progress_report(c))
    Sys.iswindows() || @testset "interrupted" begin
        out = mktemp() do path, io
            redirect_stderr(io) do
                try
                    StaticRuntime.with_compilation(d -> StaticRuntime.run_passes(d, _ -> throw(InterruptException())))
                catch e
                    e isa InterruptException || rethrow()
                end
            end
            flush(io)
            read(path, String)
        end
        @test occursin("StaticRuntime was interrupted: ", out) && occursin("in pass 1", out)
    end
end

@testset "A compilation is its own" begin
    StaticRuntime.with_compilation() do c
        @test StaticRuntime.compilation() === c
        @test isempty(c.closures.functions) && isempty(c.closures.noted) && isempty(c.boxes.types) && isempty(c.slots.types) && isempty(c.slots.universe)
        StaticRuntime.with_compilation() do d # (a compilation that is made inside another is its own, and the other is there again when it ends)
            @test StaticRuntime.compilation() === d
            @test d !== c
        end
        @test StaticRuntime.compilation() === c
    end
    @test StaticRuntime.CURRENT_COMPILATION[] === nothing
    @test_throws ErrorException StaticRuntime.compilation() # (the hooks of inference are only run by a compilation)
    @test_throws DomainError StaticRuntime.with_compilation(c -> throw(DomainError(1)))
    @test StaticRuntime.CURRENT_COMPILATION[] === nothing # (also when it ends with an error)
    @test !islocked(StaticRuntime.COMPILATION_LOCK)
end

# What inference depends on is in the key of what it infers, by what it is: a state that it reads and the key does not have would make a compilation use what another one inferred for something else
struct StateProbe; x::Int; end
@testset "The key of what is inferred is made of all that it depends on" begin
    key(f) = (c = StaticRuntime.Compilation(); f(c); StaticRuntime.inference_key(c))
    base = StaticRuntime.Compilation().key
    @test key(c -> nothing) == base # (the same state is the same key, in every compilation)
    changes = [
        "a function candidate"   => c -> push!(c.closures.functions, typeof(sin)),
        "a callback"             => c -> StaticRuntime.add_noted!(c.closures, Int, typeof(sin)),
        "a box"                  => c -> (c.boxes.types[(Tuple{typeof(sin), Float64}, 1)] = Int),
        "the type of a slot"     => c -> (c.slots.types[(:elem, Any, nothing)] = Int),
        "the universe"           => c -> push!(c.slots.universe, StateProbe),
        "the mode of the slots"  => c -> (c.slots.mode = :off),
    ]
    for (name, change) in changes
        @testset "$name" begin
            @test key(change) != base
        end
    end
    # a setting: the check of the reads of the slots is on for a compilation that is `strict`, and not for one that is not
    @test StaticRuntime.inference_key(StaticRuntime.Compilation(StaticRuntime.Settings(; strict = false))) != base
    # (the types of a slot are told apart: `hash` of a `Union` does not)
    @test key(c -> (c.slots.types[(:elem, Any, nothing)] = Union{Int, String})) != key(c -> (c.slots.types[(:elem, Any, nothing)] = Union{Int, Symbol}))
    # what is registered: a registration is in the key of the compilations that are made after it, and not of one that was made before
    before = StaticRuntime.Compilation()
    StaticRuntime.add_dispatch_candidates!(StateProbe)
    after = StaticRuntime.Compilation()
    @test after.key != before.key
    @test StateProbe in after.registered.dispatch && !(StateProbe in before.registered.dispatch)
    StaticRuntime.add_dispatch_candidates!(StateProbe) # (again: nothing changes)
    @test StaticRuntime.Compilation().key == after.key
end

# `clear_dispatch_candidates!` takes away what was registered (the tests of packages clear it between files), and a state that has the same types has the same key as before: what was inferred for it is found again
struct ClearProbe; x::Int; end
@testset "Registered types can be cleared" begin
    here = copy(StaticRuntime.REGISTRY.show) # (what the other tests have registered: put back at the end)
    try
        StaticRuntime.clear_dispatch_candidates!(Int, String)
        base = StaticRuntime.Compilation()
        @test Set(base.registered.dispatch) == Set([Int, String])
        StaticRuntime.add_dispatch_candidates!(ClearProbe)
        added = StaticRuntime.Compilation()
        @test ClearProbe in added.registered.dispatch && added.key != base.key
        StaticRuntime.clear_dispatch_candidates!(Int, String)
        cleared = StaticRuntime.Compilation()
        @test !(ClearProbe in cleared.registered.dispatch) && cleared.key == base.key
        StaticRuntime.clear_dispatch_candidates!()
        @test isempty(StaticRuntime.Compilation().registered.dispatch)
        @test_throws ArgumentError StaticRuntime.clear_dispatch_candidates!(Real)
    finally
        StaticRuntime.clear_dispatch_candidates!(here...)
    end
end

# `clear_assumptions!` takes away what `@assume` stated (the tests of packages clear it between packages), and the key is what it was before them again
@testset "Assumptions can be cleared" begin
    R = StaticRuntime.REGISTRY
    saved = (copy(R.returns), copy(R.fields), copy(R.embedded)) # (what the other tests have registered: put back at the end)
    try
        StaticRuntime.clear_assumptions!()
        base = StaticRuntime.Compilation().key
        push!(R.returns, (Tuple{typeof(sin), Int}, Int))
        R.fields[(:field, ClearProbe, :x)] = Int
        push!(R.embedded, (:field, ClearProbe, :x))
        R.version = StaticRuntime.registry_version(R)
        @test StaticRuntime.Compilation().key != base
        StaticRuntime.clear_assumptions!()
        @test isempty(R.returns) && isempty(R.fields) && isempty(R.embedded)
        @test StaticRuntime.Compilation().key == base
    finally
        StaticRuntime.clear_assumptions!()
        append!(R.returns, saved[1])
        merge!(R.fields, saved[2])
        union!(R.embedded, saved[3])
        R.version = StaticRuntime.registry_version(R)
    end
end

# The key is the same in every process (the `objectid` of a type is not): so what a workload infers when the package is compiled is found by the sessions that load it. The same state, of types that every process has, is made
# here and in another process, and what its key is made of has to be the same.
const KEY_PROBE = """
    using StaticRuntime
    S = StaticRuntime
    c = S.Compilation()
    append!(c.closures.functions, [typeof(sin), typeof(cos), typeof(identity)])
    StaticRuntime.add_noted!(c.closures, Int, typeof(sin))
    c.boxes.types[(Tuple{typeof(sin),Float64}, 1)] = Union{Int,String}
    c.boxes.types[(typeof(sin), :contents)] = Float64
    c.slots.types[(:elem, Any, nothing)] = Union{Int,String,Vector{Int}}
    c.slots.types[(:field, Base.RefValue{Any}, :x)] = Float64
    union!(c.slots.universe, [Vector{Int}, Tuple{Int,Float64}, Dict{Symbol,Any}])
    join((S.closures_hash(c.closures), S.boxes_hash(c.boxes), S.slots_hash(c.slots)), ",")
    """
@testset "The key is the same in every process" begin
    here = Base.invokelatest(include_string, Module(:KeyProbe), KEY_PROBE)
    code = string("print(begin\n", KEY_PROBE, "\nend)")
    there = read(`$(Base.julia_cmd()) --project=$(Base.active_project()) -e $code`, String)
    @test here == there
    # (and a union is told from another: the `hash` of one is not)
    @test StaticRuntime.type_hash(Union{Int, String}) != StaticRuntime.type_hash(Union{Int, Symbol})
    @test StaticRuntime.type_hash(Union{Int, String}) == StaticRuntime.type_hash(Union{String, Int})
end

# The version of the registry is a hash of what it has: the same content is the same version, in any order of registering and in any process (what was inferred for a version is found by every session that has it), and
# another content is another version. (A registry of its own is used here, not the one of the process.)
const REGISTRY_PROBE = """
    using StaticRuntime
    S = StaticRuntime
    r = S.Registry()
    for T in (Vector{Int}, Tuple{Int,Float64}, Dict{Symbol,Any}); S.register_new!(r, r.show, T); end
    S.register_new!(r, r.deepcopy, Tuple{typeof(deepcopy),Val{3}})
    string(r.version)
    """
@testset "The version of the registry is made of what it has" begin
    S = StaticRuntime
    registry(types) = (r = S.Registry(); for T in types; S.register_new!(r, r.show, T); end; r)
    @test registry([Int8, Int16]).version == registry([Int16, Int8]).version  # (the order does not matter)
    @test registry([Int8, Int16]).version != registry([Int8, Int32]).version  # (another content)
    @test registry([Int8]).version != registry([Int8, Int16]).version
    @test registry([Int8, Int8]).version == registry([Int8]).version          # (a type that is there is not added again)
    @test S.Registry().version == 0
    here = Base.invokelatest(include_string, Module(:RegistryProbe), REGISTRY_PROBE)
    there = read(`$(Base.julia_cmd()) --project=$(Base.active_project()) -e $(string("print(begin\n", REGISTRY_PROBE, "\nend)"))`, String)
    @test here == there                                                       # (nor does the process)
end

# What a program shows of a value of the type `Any` is made over the registered types (`show_element`), by a generator whose code Julia could keep from the time that it was first made: what is registered after a program
# that has it was compiled has to be what the next one has, as the registry is in the key of what is inferred, and what is inferred is made again when it is not the same
struct RegHolder; v::Any; end
struct RegShown; v::Int; end
@testset "A type that is registered after another program was compiled is shown by the next one" begin
    holder(x) = () -> (println(RegHolder(Base.inferencebarrier(x))); 0)
    @test static_status(holder(1))[1] == :ok                        # (the generated code for `Any` is made, with what is registered now)
    @test static_status(holder(RegShown(7)))[1] == :runtime_error   # (a type that is not registered is not shown: it says so when the program runs)
    StaticRuntime.add_dispatch_candidates!(RegShown)
    @test static_status(holder(RegShown(7)))[1] == :ok
end

# What the workload inferred when the package was compiled is found by the programs that are the same, and the slots of such a program are analyzed all the same (what is true of its inference, `SlotFactsResult`,
# is kept with it): a program of the workload that is compiled in another process has more than one pass, as it did when the workload compiled it
@testset "What is found of the programs of the workload is found whole" begin
    code = """
        using StaticRuntime
        compile_executable(StaticRuntime.PrecompileWorkload.showing, (Int, Ptr{Ptr{UInt8}}), mktempdir(), "showing")
        c = StaticRuntime.LAST_COMPILATION[]
        print(c.slots.passes, ",", length(c.slots.types))
        """
    passes, known = parse.(Int, split(read(`$(Base.julia_cmd()) --project=$(Base.active_project()) -e $code`, String), ','))
    @test passes > 0 && known > 0
end

# A global that can be changed is state that is shared by all that is compiled (and by the programs, which start with what it holds): there are only these, and a new one is added here on purpose. What a program keeps
# is an object of its own (`per_program`), what a compilation keeps is in the `Compilation`, and what is found out about the process is in `Runtime.ProcessCache`.
@testset "The globals that can be changed are these" begin
    allowed = Dict(
        "StaticRuntime" => [:REGISTRY, :method_table,                                           # what is registered, and Julia's overlay table
                            :CURRENT_COMPILATION, :LAST_COMPILATION, :COMPILATION_COUNT, :COMPILATION_LOCK, # (the compiler's: to be passed on)
                            :DISPATCH_STATS, :DISPATCH_STATS_ON, :CRASH_REPORTS, :wrapper_counter, # (diagnostics and the testing helpers)
                            :CRC32C_TABLE],                                                      # (only read)
        "StaticRuntime.Runtime" => [:PROCESS])
    changeable(v) = v isa Union{Base.RefValue, AbstractDict, AbstractSet, Array, Threads.Atomic, Base.Lockable} && !(v isa Base.ImmutableDict) ||
                    !(v isa Union{String, Symbol, Type, Module, Function, Core.SimpleVector}) && ismutable(v)
    function globals(m::Module, seen = Set{Module}(), found = Tuple{String, Symbol}[])
        m in seen && return found
        push!(seen, m)
        for name in names(m; all = true)
            (startswith(string(name), "#") || name in (:eval, :include) || !isdefined(m, name) || Base.binding_module(m, name) !== m) && continue
            v = getglobal(m, name)
            if v isa Module
                parentmodule(v) === m && v !== m && globals(v, seen, found)
            elseif !isconst(m, name) || changeable(v)
                push!(found, (string(m), name))
            end
        end
        return found
    end
    found = globals(StaticRuntime)
    @test [(m, n) for (m, n) in found if !(n in get(allowed, m, Symbol[]))] == []
    # (the extensions that these tests load have none of their own: what their programs keep is `per_program`)
    for ext in (:StaticRuntimeRandomExt, :StaticRuntimeSparseArraysExt)
        m = Base.get_extension(StaticRuntime, ext)
        m === nothing || @test globals(m) == []
    end
end


# Types that no value has (`STATIC_RUNTIME_TRACE` says which calls give no value and have an argument of one)
@testset "Types with Union{} as a parameter" begin
    @test StaticRuntime.has_bottom_parameter(Base.Pairs{Symbol, Union{}, Nothing, @NamedTuple{}})
    @test StaticRuntime.has_bottom_parameter(Type{Union{}})
    @test !StaticRuntime.has_bottom_parameter(Vector{Int})
    @test !StaticRuntime.has_bottom_parameter(Tuple{Int, Union{Nothing, String}})
end

# the replacements that a target is given are in the version of the registry (what is inferred is found by it), which is kept as they are added and taken away
@testset "Replacements are in the version of the registry" begin
    S = StaticRuntime
    v0 = S.REGISTRY.version
    f, g, h = () -> 1, () -> 2, () -> 3
    try
        S.replace_on_target!(:cross, f, g)
        v1 = S.REGISTRY.version
        @test v1 != v0
        S.replace_on_target!(:cross, f, g)
        @test S.REGISTRY.version == v1                # (the same again: nothing changed)
        S.replace_on_target!(:cross, f, h)
        @test S.REGISTRY.version != v1                # (another function for the same one)
        S.remove_replacement!(:cross, f)
        @test S.REGISTRY.version == v0                # (taken away: what it was)
        @test S.Registered().version == S.REGISTRY.version
    finally
        S.remove_replacement!(:cross, f)
    end
end

# A second definition of a name replaces the first without an error (for a `const`, since Julia 1.12; a Windows host was taken for another system for this reason), so no module has two. Methods are not looked at:
# overwriting one is an error when the package is precompiled.
@testset "No name is defined twice in a module" begin
    # the definitions that the statement `ex` at the top level of `mod` makes, as `(mod, name) => file`; the branches of an `if` are alternatives, so a name that is in several of them counts once
    function definitions(ex, mod, file)
        none = Pair{Tuple{String, Symbol}, String}[]
        ex isa Expr || return none
        each(args, mod = mod) = reduce(vcat, (definitions(a, mod, file) for a in args); init = none)
        ex.head === :module && return each(ex.args[end].args, string(mod, '.', ex.args[end - 1]))
        ex.head in (:toplevel, :block, :const, :global) && return each(ex.args)
        ex.head === :macrocall && return each(ex.args[2:end]) # (a documented definition)
        ex.head in (:if, :elseif) && return unique(first, each(ex.args[2:end]))
        if ex.head === :(=)
            lhs = ex.args[1]
            lhs isa Expr && lhs.head === :(::) && (lhs = lhs.args[1])
            names = lhs isa Symbol ? [lhs] : lhs isa Expr && lhs.head === :tuple ? filter(n -> n isa Symbol, lhs.args) : []
            return [(mod, n) => basename(file) for n in names]
        end
        ex.head === :call && ex.args[1] === :include && ex.args[end] isa String && return scan(joinpath(dirname(file), ex.args[end]), mod)
        return none
    end
    scan(file, mod) = definitions(Meta.parseall(read(file, String); filename = file), mod, file)
    found = scan(joinpath(pkgdir(StaticRuntime), "src", "StaticRuntime.jl"), "")
    @test length(found) > 100
    files = Dict{Tuple{String, Symbol}, Vector{String}}()
    foreach(((key, file),) -> push!(get!(Vector{String}, files, key), file), found)
    @test [key => fs for (key, fs) in files if length(fs) > 1] == []
end

@testset "The objects of a program are its compilation's own" begin
    S = StaticRuntime
    a, b = S.Compilation(), S.Compilation()
    T = Vector{Tuple{UInt, Int}}
    @test S.program_object(a, T, :site) === S.program_object(a, T, :site)
    @test S.program_object(a, T, :site) !== S.program_object(b, T, :site)
    # (the table of the programs of the patterns has what is registered when the compilation starts)
    @test S.program_object(a, S.RegexTable, S.RegexTable) !== S.program_object(b, S.RegexTable, S.RegexTable)
end
