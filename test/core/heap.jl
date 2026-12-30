# The heap that allocation comes from, and the garbage collector (src/runtime/heap.jl): the allocators themselves, on the host, what they do to programs, and what the runtime does with
# the memory of a program (the header of its objects, sizes that are refused, the limit of the stack).

const Heap = StaticRuntime.Runtime.Heap

@testset "Heap: allocator that never frees" begin
    sizes = [0, 1, 8, 15, 16, 17, 100, 1000, 70_000, 300_000, 2_000_000, 24, 24, 24]
    before = Heap.sget(:nogc_bytes)
    ptrs = [Heap.alloc_nogc(sz, Heap.NORMAL) for sz in sizes]
    # 16-byte aligned (as objects are), with room for the header of 16 bytes, and distinct
    @test all(p -> UInt(p) % 16 == 0, ptrs)
    @test length(unique(ptrs)) == length(ptrs)
    # the bytes that were handed out: the header, and the size rounded up to 16
    @test Heap.sget(:nogc_bytes) - before == sum(sz -> (sz + 31) & ~15, sizes)
    # zero, and not overlapping: each is written to the end, and read back after all were
    @test all(((p, sz),) -> sz == 0 || all(i -> unsafe_load(p, i) == 0x00, 1:sz), zip(ptrs, sizes))
    for (k, (p, sz)) in enumerate(zip(ptrs, sizes))
        sz > 0 && foreach(i -> unsafe_store!(p, UInt8(k), i), 1:sz)
    end
    @test all(k -> sizes[k] == 0 || all(i -> unsafe_load(ptrs[k], i) == UInt8(k), 1:sizes[k]), eachindex(sizes))
    # an object that doesn't fit in the chunk starts the next one
    chunks = Heap.sget(:nogc_chunks)
    Heap.alloc_nogc(Heap.CHUNK_SIZE, Heap.NORMAL)
    @test Heap.sget(:nogc_chunks) == chunks + 1
end

# The collector, with the roots that a test chooses (and not the stack, which the host's Julia has its own references on): graphs of
# objects of random sizes, kinds and references (also to the inside of objects), of which the oracle knows what is reached
@testset "Heap: collector" begin
    cell_bytes(sz) = (total = UInt(sz) + 16; total <= Heap.MAX_SMALL ? Heap.class_size(Heap.size_class(total)) : total)
    struct Node
        ptr::UInt
        size::Int
        atomic::Bool
        id::UInt
    end
    function make_node(rng, id, kind)
        sz = rand(rng) < 0.03 ? rand(rng, 5000:60000) : rand(rng, 16:3000)
        sz = (sz ÷ 8) * 8
        p = UInt(Heap.alloc(sz, kind))
        # (an object that can hold references is zero; one that cannot, and is large, is not: see `alloc_large`)
        unzeroed = kind == Heap.ATOMIC && sz > Heap.MAX_SMALL - 16 # (the sizes of the large ones: see `alloc`)
        p % 16 == 0 && (unzeroed || all(i -> unsafe_load(Ptr{UInt}(p), i) == 0, 1:sz÷8)) || error("not aligned and zero")
        unsafe_store!(Ptr{UInt}(p), 0xC0DE000000000000 | id, 1)
        return Node(p, sz, kind == Heap.ATOMIC, id)
    end
    function round_of(rng; n = 1500, nroots = 25)
        Heap.configure(typemax(UInt) >> 1, 0) # (it doesn't collect by itself while the graph is made)
        nodes = [make_node(rng, UInt(id), rand(rng) < 0.3 ? Heap.ATOMIC : Heap.NORMAL) for id in 1:n]
        slots = [Dict{Int, Int}() for _ in 1:n] # (what a slot holds is the last edge stored in it)
        for (i, node) in enumerate(nodes)
            node.atomic && continue
            nw = node.size ÷ 8
            nw >= 2 || continue
            for _ in 1:rand(rng, 0:3)
                j = rand(rng, 1:n)
                target = nodes[j]
                off = rand(rng) < 0.5 ? 0 : 8 * rand(rng, 0:max(target.size ÷ 8 - 1, 0)) # (also into the object)
                slot = rand(rng, 2:nw)
                unsafe_store!(Ptr{UInt}(node.ptr), target.ptr + off, slot)
                slots[i][slot] = j
            end
        end
        for node in nodes # (the addresses that an object that can't refer to others holds are not references)
            node.atomic && node.size >= 16 && unsafe_store!(Ptr{UInt}(node.ptr), rand(rng, nodes).ptr, rand(rng, 2:node.size÷8))
        end
        edges = [collect(values(d)) for d in slots]
        roots = rand(rng, 1:n, nroots)
        xr = Ptr{UInt}(Libc.calloc(nroots, 8))
        for (k, r) in enumerate(roots)
            unsafe_store!(xr, nodes[r].ptr + (rand(rng) < 0.3 ? 8 * rand(rng, 0:max(nodes[r].size ÷ 8 - 1, 0)) : 0), k)
        end
        Heap.sset(:xroots, UInt(xr)); Heap.sset(:xroots_n, UInt(nroots))
        seen = falses(n)
        stack = unique(roots)
        foreach(r -> seen[r] = true, stack)
        while !isempty(stack)
            for j in edges[pop!(stack)]
                seen[j] || (seen[j] = true; push!(stack, j))
            end
        end
        expected = sum(cell_bytes(nodes[i].size) for i in 1:n if seen[i])
        Heap.collect_now(0)
        live = Heap.sget(:live)
        # the memory that was freed is used by what is allocated now, and what is alive has to be as it was
        for _ in 1:1000
            p = UInt(Heap.alloc(rand(rng, 16:600), rand(rng) < 0.5 ? Heap.ATOMIC : Heap.NORMAL))
            unsafe_store!(Ptr{UInt}(p), 0xBAD0BAD0BAD0BAD0, 1); unsafe_store!(Ptr{UInt}(p), 0xBAD0BAD0BAD0BAD0, 2)
        end
        lost = count(i -> seen[i] && unsafe_load(Ptr{UInt}(nodes[i].ptr), 1) != (0xC0DE000000000000 | nodes[i].id), 1:n)
        Libc.free(xr)
        Heap.sset(:xroots, UInt(0))
        Heap.sset(:xroots_n, UInt(0))
        return live, expected, lost, count(seen)
    end
    rng = MersenneTwister(2024)
    @testset "random graph $k" for k in 1:5
        live, expected, lost, reached = round_of(rng)
        @test lost == 0           # nothing that is reached was freed
        @test live == expected    # and nothing else is kept (what an atomic object holds is not a reference)
        @test reached > 0
    end

    @testset "what keeps an object" begin
        Heap.configure(typemax(UInt) >> 1, 0)
        Heap.collect_now(0) # (what is there is not alive: the roots are chosen)
        base = Heap.sget(:live)
        keep(words) = (xr = Ptr{UInt}(Libc.calloc(length(words), 8)); foreach(((i, w),) -> unsafe_store!(xr, w, i), enumerate(words));
                       Heap.sset(:xroots, UInt(xr)); Heap.sset(:xroots_n, UInt(length(words))); xr)
        release(xr) = (Heap.sset(:xroots, UInt(0)); Heap.sset(:xroots_n, UInt(0)); Libc.free(xr))
        a = UInt(Heap.alloc(200, Heap.NORMAL)); b = UInt(Heap.alloc(200, Heap.ATOMIC)); c = UInt(Heap.alloc(100_000, Heap.NORMAL))
        # the address of an object, or of the inside of it, keeps it
        xr = keep([a + 8, b + 100, c + 50_000])
        Heap.collect_now(0)
        @test Heap.sget(:live) == cell_bytes(200) * 2 + cell_bytes(100_000)
        release(xr)
        # an address just after the end of an object does (a loop over an array that has gone past its end)
        xr = keep([a + 200])
        Heap.collect_now(0)
        @test Heap.sget(:live) >= cell_bytes(200)
        release(xr)
        # a number that is not an address of the heap does not
        xr = keep([UInt(12345), UInt(0xdeadbeef), UInt(1) << 62, ~UInt(0)])
        Heap.collect_now(0)
        @test Heap.sget(:live) == 0
        release(xr)
        # an object that refers to another keeps it, if it can refer to others, and does not if it can't
        t = UInt(Heap.alloc(64, Heap.NORMAL))
        m = UInt(Heap.alloc(64, Heap.ATOMIC)); unsafe_store!(Ptr{UInt}(m), t, 2) # (an atomic object that holds the address of `t`)
        xr = keep([m])
        Heap.collect_now(0)
        @test Heap.sget(:live) == cell_bytes(64)      # only the atomic one
        release(xr)
        # (n1 and t were freed by that: new ones)
        t = UInt(Heap.alloc(64, Heap.NORMAL)); n1 = UInt(Heap.alloc(64, Heap.NORMAL)); unsafe_store!(Ptr{UInt}(n1), t, 2)
        xr = keep([n1])
        Heap.collect_now(0)
        @test Heap.sget(:live) == 2 * cell_bytes(64)  # n1 and t
        release(xr)
        # what is freed is used again, and what is large is returned to the system
        Heap.collect_now(0)
        @test Heap.sget(:live) == 0
        big_before = Heap.sget(:bytes)
        for _ in 1:20
            Heap.alloc(1_000_000, Heap.ATOMIC)
        end
        Heap.collect_now(0)
        @test Heap.sget(:bytes) < big_before + 1_000_000  # the 20 are freed
    end
end

# compile and run a program, and what it prints
function run_heap_program(main; kwargs...)
    exe = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main)); kwargs...)
    return readchomp(`$exe`)
end

# a global that is a container, which can be changed to refer to objects that are made later: it has to be looked at
const HEAP_KEEP = Any[]
const HEAP_REF = Ref{Any}(nothing)
const HEAP_SINK = Ref{Vector{Int}}(Int[]) # (where the vectors of `bounded` go: an object that is stored in a global can not be removed by the optimizer, as one that nothing reads can)
mutable struct HeapNode; v::Int; next::Union{HeapNode, Nothing}; end
@noinline heap_message(i) = string("e", i)

@testset "Heap: programs with the collector" begin
    # the same results as Julia with the collector that collects often (and one that overwrites what it frees)
    @testset "programs, gc = $gc" for gc in (true, 3)
        many() = (keep = Vector{Vector{Int}}(); for i in 1:3000; v = Vector{Int}(undef, 1 + i % 37); fill!(v, i); push!(keep, v); end;
                  s = 0; for i in 1:3000; s += keep[i][1] + keep[i][end] + length(keep[i]); end; s)
        @test static_result(many; gc) == many()
        large() = (a = zeros(Int, 300_000); a[1] = 3; a[end] = 4; sum(a) + length(a))
        @test static_result(large; gc) == large()
        grow() = (v = Int[]; for i in 1:2000; push!(v, i); end; d = Dict{Int, String}(); for i in 1:200; d[i] = string(i); end;
                  sum(v) + sum(length, values(d)))
        @test static_result(grow; gc) == grow()
        strings() = (s = ""; for i in 1:60; s = string(s, i); end; length(s) + sum(length(string(i, "x")) for i in 1:200))
        @test static_result(strings; gc) == strings()
        # objects that are only reached through other objects, and through a global that is changed
        chain() = (head = nothing; for i in 1:500; head = HeapNode(i, head); end; c = 0; x = head; while x !== nothing; c += x.v; x = x.next; end; c)
        @test static_result(chain; gc) == chain()
        globals() = (empty!(HEAP_KEEP); for i in 1:300; push!(HEAP_KEEP, string("g", i)); [i, i]; end;
                     HEAP_REF[] = [1.5, 2.5]; GC.gc(); s = 0; for x in HEAP_KEEP; s += length(x::String); end; s + Int(sum(HEAP_REF[]::Vector{Float64})))
        @test static_result(globals; gc) == globals()
        # exceptions: the object that is thrown is reached through the runtime's state, and not through anything else
        thrown() = (c = 0; for i in 1:200; msg = heap_message(i); c += try; throw(ErrorException(msg)); catch e; e isa ErrorException ? length(e.msg) : 0; end; end; c)
        @test static_result(thrown; gc) == thrown()
    end

    @testset "memory does not grow" begin
        # a program that makes a great deal of garbage keeps the heap small (and Julia's `GC.gc` is the collector's)
        function bounded(argc::Int, argv::Ptr{Ptr{UInt8}})
            s = 0
            for i in 1:3_000_000
                v = Vector{Int}(undef, 4 + (i & 3))
                v[1] = i
                HEAP_SINK[] = v # (it escapes: the allocation can not be removed, which LLVM did on x86_64 for a vector that is only read in the loop)
                s += HEAP_SINK[][1]
            end
            HEAP_SINK[] = Int[] # (so that the last one is garbage too)
            GC.gc()
            # (`s` is printed, so that the loop is not dead code: the allocations are what this is about, and the compiler may remove a loop that has no result)
            printf(c"%d %d %d %lld\n", gc_collections() > 0, gc_heap_bytes() < 64 << 20, gc_live_bytes() < 1 << 20, s)
            return 0
        end
        total = 3_000_000 * 3_000_001 ÷ 2
        @test run_heap_program(bounded; gc = true) == "1 1 1 $total"
        # and without it, it grows (which is what `gc = false` is: nothing is freed)
        @test run_heap_program(bounded; gc = false) == "0 0 1 $total"
        function disabled(argc::Int, argv::Ptr{Ptr{UInt8}})
            was = GC.enable(false)
            before = gc_collections()
            for i in 1:2_000_000
                Base.inferencebarrier(Vector{Int}(undef, 8))
            end
            during = gc_collections() - before
            now_on = GC.enable(true)
            printf(c"%d %d %d\n", was, during, now_on)
            return 0
        end
        @test run_heap_program(disabled; gc = true) == "1 0 0"
    end
end

# A library (`compile_shlib`) is called from the stack that the caller has: a task that runs on another thread of Julia has one of
# its own, where the references of the library are not found by looking at the stack of the thread that made the first allocation,
# and what the collector would free would be in use. So it frees nothing there (and the program goes on). That needs a Julia
# with threads, so it is done by one that is started with two.
@testset "Heap: a library called from a task on another thread" begin
    script = joinpath(mktempdir(), "shlib_thread.jl")
    write(script, raw"""
        using Libdl: dlopen, dlsym, dlext
        using StaticRuntime
        function churn_vectors(n::Int)
            v = Vector{Vector{Int}}()
            s = 0
            for i in 1:n
                push!(v, [i, i + 1, i + 2])
                length(v) > 50 && (s += v[1][2]; popfirst!(v))
            end
            return s + length(v)
        end
        dir = mktempdir()
        compile_shlib(churn_vectors, (Int,), dir, "libchurn"; gc = 3) # (the collector runs as often as it can)
        f = dlsym(dlopen(joinpath(dir, "libchurn.$dlext")), "churn_vectors")
        expected = churn_vectors(5_000)
        results = Bool[ccall(f, Int, (Int,), 5_000) == expected] # (on the stack of the thread)
        for _ in 1:3
            push!(results, fetch(Threads.@spawn ccall(f, Int, (Int,), 5_000)) == expected) # (on that of a task, on another thread)
        end
        print(all(results) ? "ok" : "wrong")
        """)
    cmd = `$(Base.julia_cmd()) -t 2 --project=$(Base.active_project()) $script`
    errors = tempname()
    out = read(ignorestatus(pipeline(cmd; stderr = errors)), String)
    isempty(out) && print(stderr, read(errors, String))
    @test endswith(out, "ok")
end

# ---- the allocation of programs: the runtime's allocation functions, the header of the objects, and what is refused

@testset "Allocation by the runtime" begin
    # (the sizes depend on the arguments of the program, so that they are not known when compiling)
    @eval alloc_vector(argc::Int, argv::Ptr{Ptr{UInt8}}) = (printf(c"%d\n", sum(collect(1:argc+3))); 0)
    @eval alloc_push(argc::Int, argv::Ptr{Ptr{UInt8}}) = (v = Int[]; for i in 1:20; push!(v, i); end; printf(c"%d\n", sum(v)); 0)
    @eval alloc_dict(argc::Int, argv::Ptr{Ptr{UInt8}}) = (d = Dict(1 => 2, 3 => 4); printf(c"%d\n", d[1] + d[3]); 0)
    @eval alloc_string(argc::Int, argv::Ptr{Ptr{UInt8}}) = (printf(c"%d\n", length(string(12345))); 0)
    @test run_main(alloc_vector) == "10"
    @test run_main(alloc_push) == "210"
    @test run_main(alloc_dict) == "6"
    @test run_main(alloc_string) == "5"
end

# The runtime allocates objects with a header before them, where compiled code writes the type tag.
# If it didn't, that would overwrite the metadata of the allocator, which makes the program fail now
# and then (depending on the layout of memory), so run a program that allocates, with the checks
# of the allocator of the system on (macOS, glibc)
@testset "Heap integrity" begin
    @eval function heap_work()
        total = 0
        for i in 1:300
            v = collect(1:i)
            push!(v, i)
            total += sum(v)
            total += length(string(i, "x", 1.5, :sym, 'c'))
            d = Dict{Int, String}()
            d[i] = string(i)
            d[-i] = "negative"
            total += length(d[i]) + length(d[-i])
            r = Ref(i)
            r[] += 1
            total += r[]
        end
        return total
    end
    @eval function heap_main(args::Vector{String})
        println(heap_work())
        return 0
    end
    exe = compile_executable(heap_main, (Vector{String},), mktempdir())
    checks = ("MallocCheckHeapStart" => "1", "MallocCheckHeapEach" => "1", "MallocCheckHeapAbort" => "1",
              "MallocScribble" => "1", "MALLOC_CHECK_" => "3", "MALLOC_PERTURB_" => "165")
    expected = "$(Base.invokelatest(heap_work))\n"
    for _ in 1:5
        # (the allocator writes what it was asked to check to the error output of the program: it is kept, and is shown if the output is not what it should be)
        err = IOBuffer()
        out = read(pipeline(setenv(`$exe`, checks...); stderr = err), String)
        @test out == expected || (@info "heap_main wrote" stderr = String(take!(err)); false)
    end
end

# Memory safety. The size of a string or of the memory of an array has the header added to it, which wraps around for a size that is negative
# (as a number of bytes, one that is far too large): the object was then a few bytes, and what was written in it was not.
function exit_status_and_output(f)
    main = StaticRuntime.make_main(f)
    exe = compile_executable(main, (Int, Ptr{Ptr{UInt8}}), mktempdir(), string(nameof(main)))
    out = IOBuffer()
    proc = run(pipeline(ignorestatus(`$exe`); stdout = out, stderr = out))
    return proc.exitcode, String(take!(out))
end
huge_string() = (s = Base._string_n(Base.inferencebarrier(-1)::Int); ncodeunits(s))
huge_memory() = (m = Memory{UInt8}(undef, Base.inferencebarrier(typemax(Int) >> 1)::Int); m[1] = 0x01; Int(m[1]))
@testset "Allocation sizes that are too large are refused" begin
    for f in (huge_string, huge_memory)
        @testset "$(nameof(f))" begin
            code, out = exit_status_and_output(f)
            @test code != 0 # (the program stops: with a message of its own, or an uncaught exception)
            @test !isempty(out)
        end
    end
end

# On Linux the collector decides whether it is on the stack of the main thread by how far the stack pointer is from the base of the stack: the
# limit of the size of the stack is the far end (`getrlimit`), which it reads
rlimit_stack() = Int(StaticRuntime.Runtime.Heap.rlimit_stack_size())
@testset "The collector reads the size limit of the stack" begin
    @test 1 << 16 <= rlimit_stack() <= 1 << 40
    # (compiling it says nothing: an address that is made by adding to that of the state of the heap was reported as a pointer to a Julia object, in the log)
    @test_logs (@test static_status(rlimit_stack)[1] == :ok)
end

# A program has the collector only if it needs it (`gc = :auto`). One that allocates only where it is about to stop (the message and the exception of an error, which nothing catches) never frees anything,
# and has the allocator that does not collect. A `try` that does not go on (what `finally` is) does not catch, and one that does is a program that goes on. A program also has none if everything that it
# allocates is allocated a finite number of times (nothing in a loop, in a function that calls itself, or in a function that is called from one): that is for an executable, and not a library.
function has_collector(f, types = ENTRY_TYPES; gc = :auto)
    StaticRuntime.StaticCompiler.GPUCompiler.JuliaContext() do ctx
        mod = static_llvm_module(f, types; gc) # (`:auto`, not the default: with `STATIC_RUNTIME_GC=3` the collector is run in stress mode, and is always there)
        try
            any(fn -> startswith(LLVM.name(fn), "julia_collect") && !LLVM.isdeclaration(fn), LLVM.functions(mod))
        finally
            LLVM.dispose(mod)
        end
    end
end
# (what `compile_executable(f, (Vector{String},))` compiles: the entry point that makes the vector of the arguments)
has_collector_args(f; gc = :auto) = has_collector(StaticRuntime.entry_point(f, "entry"); gc)
raw_nothing(argc::Int, argv::Ptr{Ptr{UInt8}}) = (println("hello"); 0)
raw_error_only(argc::Int, argv::Ptr{Ptr{UInt8}}) = (argc > 100 && throw(ArgumentError("too many")); println(argc); 0)
raw_print_int(argc::Int, argv::Ptr{Ptr{UInt8}}) = (println(argc + 41); 0) # (`print` has a `try` that goes on to throw what it caught)
raw_allocates(argc::Int, argv::Ptr{Ptr{UInt8}}) = (n = argc; s = 0; while n < 30_000; v = zeros(Int, 100 + n % 7); n += length(v) % 3 + 1; s += length(v); end; println(s); 0)
raw_catches(argc::Int, argv::Ptr{Ptr{UInt8}}) = (s = 0; for i in 1:argc * 2000; try; i % 2 == 0 && error("e$i"); s += 1; catch; s += 2; end; end; println(s); 0)
raw_finalizer(argc::Int, argv::Ptr{Ptr{UInt8}}) = (x = Ref(argc); finalizer(r -> nothing, x); println(x[]); 0)
raw_once(argc::Int, argv::Ptr{Ptr{UInt8}}) = (v = collect(1:argc + 5); w = sort(v); println(sum(w), " ", length(string(w))); 0) # (allocates, once)
raw_catch_once(argc::Int, argv::Ptr{Ptr{UInt8}}) = (r = try; parse(Int, argc > 5 ? "x" : "7"); catch; -1; end; println(r, " ", string(r)); 0) # (a catch that goes on, once)
# (a loop that builds the message of an error, which is run once, for the error; and a loop that is the program, which goes on until it throws)
raw_message_loop(argc::Int, argv::Ptr{Ptr{UInt8}}) = (if argc > 100; s = ""; for i in 1:argc; s *= "x$i"; end; throw(ArgumentError(s)); end; println(argc); 0)
raw_loop_until_error(argc::Int, argv::Ptr{Ptr{UInt8}}) = (n = argc; while true; v = zeros(Int, 100 + n % 7); n += length(v) % 3 + 1; n > 30_000 && error("done: $n"); end; 0)
rec_allocates(n::Int) = n == 0 ? Int[] : (v = push!(rec_allocates(n - 1), n); v)
raw_recursion(argc::Int, argv::Ptr{Ptr{UInt8}}) = (println(length(rec_allocates(argc + 100))); 0)
even_allocates(n::Int) = n == 0 ? [0] : push!(odd_allocates(n - 1), n)
odd_allocates(n::Int) = n == 0 ? [1] : push!(even_allocates(n - 1), n)
raw_mutual_recursion(argc::Int, argv::Ptr{Ptr{UInt8}}) = (println(length(even_allocates(argc + 100))); 0)
loop_helper(n::Int) = length(collect(1:n))
raw_loop_calls_function(argc::Int, argv::Ptr{Ptr{UInt8}}) = (s = 0; for i in 1:argc * 1000; s += loop_helper(10 + i % 3); end; println(s); 0)
heap_args_nothing(args::Vector{String}) = println("hello")
args_sum(args::Vector{String}) = (println(sum(length, args)); 0)
args_loop(args::Vector{String}) = (s = 0; for i in 1:1000 + length(args); s += length(zeros(Int, 10 + i % 5)); end; println(s); 0)
@testset "The collector is in the programs that need it" begin
    @test !has_collector(raw_nothing)
    @test !has_collector(raw_error_only)
    @test !has_collector(raw_print_int)
    @test has_collector(raw_allocates)
    @test has_collector(raw_catches)
    @test !has_collector(raw_message_loop) # (the loop is in the error)
    @test has_collector(raw_loop_until_error) # (the loop is the program)
    @test has_collector(raw_finalizer)
    # (a finite amount: what is allocated once, and a `try` that catches and goes on, if it is not in a loop either)
    @test !has_collector(raw_once)
    @test !has_collector(raw_catch_once)
    @test !has_collector_args(heap_args_nothing) # (what makes `args` is not counted)
    @test !has_collector_args(args_sum)
    # (these allocate again and again: in a loop, in a function that is called in one, in a function that calls itself)
    @test has_collector(raw_recursion)
    @test has_collector(raw_mutual_recursion)
    @test has_collector(raw_loop_calls_function)
    @test has_collector_args(args_loop)
    @testset "gc = true, false and a number do not look at the program" begin
        @test has_collector(raw_nothing; gc = true)
        @test has_collector(raw_error_only; gc = true)
        @test has_collector_args(heap_args_nothing; gc = true)
        @test has_collector(raw_nothing; gc = 7)
        @test !has_collector(raw_allocates; gc = false)
        @test !has_collector(raw_finalizer; gc = false)
        @test_throws ArgumentError has_collector(raw_nothing; gc = :sometimes)
        # (a string is the name that it says: `"auto"` is `:auto`, and one that is not a name is refused as the symbol is)
        @test has_collector(raw_nothing; gc = "auto") == has_collector(raw_nothing; gc = :auto)
        @test_throws ArgumentError has_collector(raw_nothing; gc = "sometimes")
    end
    @testset "a library can be called any number of times" begin
        # (what it allocates once is allocated at each call; what is only for an error is not counted)
        StaticRuntime.StaticCompiler.GPUCompiler.JuliaContext() do ctx
            for (f, expected) in ((raw_nothing, false), (raw_error_only, false), (raw_once, true))
                mod = StaticRuntime.static_llvm_module(f, ENTRY_TYPES; gc = :auto, llvm_postprocess = m -> StaticRuntime.Runtime.link_runtime!(m; gc = :auto, bounded = false))
                try
                    @test any(fn -> startswith(LLVM.name(fn), "julia_collect") && !LLVM.isdeclaration(fn), LLVM.functions(mod)) == expected
                finally
                    LLVM.dispose(mod)
                end
            end
        end
    end
    # (and they do what they do, with the default and with a collector that is always there)
    cases = [raw_nothing, raw_error_only, raw_message_loop, raw_print_int, raw_allocates, raw_catches, raw_once, raw_catch_once, raw_recursion, raw_mutual_recursion, raw_loop_calls_function]
    for gc in (:auto, true)
        check_cases(["$(nameof(f)), gc = $gc" => (() -> f(opaque(1), Ptr{Ptr{UInt8}}(C_NULL))) for f in cases]; gc)
    end
end

# The frame of the roots that the collector reads is a stack array (src/runtime/heap_link.jl). The vectorizer stores and loads two roots at a time, as a vector that it says is aligned to 16
# bytes, and on x86 that is an instruction that faults if the address is not (`vmovapd`): an access to a stack slot may not say more alignment than the slot has. (`lu` of a small matrix has
# such an access, with the collector there; on ARM a misaligned access does not fault, so this looks at the module.)
function misaligned_stack_accesses(mod)
    n = 0
    for f in LLVM.functions(mod), bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
        (inst isa LLVM.StoreInst || inst isa LLVM.LoadInst) || continue
        a = Int(LLVM.alignment(inst))
        p = inst isa LLVM.StoreInst ? LLVM.operands(inst)[2] : LLVM.operands(inst)[1]
        offset = 0 # (the constant offset into the slot, from byte GEPs)
        while p isa LLVM.GetElementPtrInst
            ops = LLVM.operands(p)
            (length(ops) == 2 && ops[2] isa LLVM.ConstantInt && LLVM.API.LLVMGetGEPSourceElementType(p) == LLVM.Int8Type().ref) || break
            offset += convert(Int, ops[2])
            p = ops[1]
        end
        p isa LLVM.AllocaInst || continue
        (a > LLVM.alignment(p) || offset % a != 0) && (n += 1)
    end
    return n
end
heap_lu_value(n) = (A = [4.0 1 0; 1 4 1; 0 1 4] .+ n; F = lu(A); round(Int, 1000 * sum(F \ [1.0, 2, 3])))
heap_solve_value(n) = (A = [1.0 2; 3 4] .+ n; round(Int, 1000 * sum(A \ [1.0, 2])))
heap_lu(argc::Int, argv::Ptr{Ptr{UInt8}}) = (println(heap_lu_value(argc)); 0)
heap_solve(argc::Int, argv::Ptr{Ptr{UInt8}}) = (println(heap_solve_value(argc)); 0)
@testset "Accesses to the frame of roots are aligned" begin
    StaticRuntime.StaticCompiler.GPUCompiler.JuliaContext() do ctx
        for f in (heap_lu, heap_solve)
            mod = static_llvm_module(f, ENTRY_TYPES; gc = true)
            try
                @test misaligned_stack_accesses(mod) == 0
            finally
                LLVM.dispose(mod)
            end
        end
    end
    # (and they run: on x86, a misaligned access is a crash)
    @test run_heap_program(heap_lu; gc = true) == string(heap_lu_value(1)) # (with no arguments, `argc` is 1)
    @test run_heap_program(heap_solve; gc = true) == string(heap_solve_value(1))
end

# The base of the stack of a host that is neither macOS nor Linux (a Windows host) is a call that the compiler can not see the value of: if it were a constant (`UInt(0)`), inference would put it in the callers, and what replaces the
# function where the heap is linked would never be used (the collector would find none of the roots on the stack, and free what is in use). The function is the same on every host, so this is looked at here.
@testset "The base of the stack, where the host has no function for it, is not a constant" begin
    H = StaticRuntime.Runtime.Heap
    code = only(code_typed(() -> H.unknown_stack_base(), Tuple{}; optimize = true))[1]
    @test any(x -> x isa Expr && x.head in (:invoke, :call), code.code)
end

# The heap is compiled once, on the host, and linked into the programs for any system (`link_heap!`), so what it calls has to be what every system has: `write` (as the standard error is
# written to by `out_of_memory`), not `_write`, which is the name that StaticTools' `fwrite` of a descriptor gives on a Windows host, and which a program for Linux or WebAssembly does not have (its link failed:
# `undefined symbol: _write`, from a Windows host)
@testset "The code of the heap does not call what only the host has" begin
    StaticRuntime.StaticCompiler.GPUCompiler.JuliaContext() do _
        for gc in (false, true)
            ir = StaticRuntime.Runtime.heap_ir(gc)
            called = Set(m.captures[1] for m in eachmatch(r"call [^@\n]*@(\w+)", ir))
            @test "write" in called
            @test isdisjoint(called, ("_write", "_read", "_close", "_dup", "_dup2", "_pipe", "_isatty", "_fileno", "_chsize_s", "_getpid"))
        end
    end
end
