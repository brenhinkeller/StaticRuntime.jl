# The kernels of `bench/threads.jl`, as plain Julia: they are run by Julia as they are, and compiled by StaticRuntime. Each gives the seconds that the best of a few runs takes, and a checksum.

# a sum over many numbers, in as many tasks as there are threads (compute bound, the tasks are long and few)
function partial_sum(lo::Int, hi::Int)
    s = 0.0
    @inbounds for i in lo:hi
        x = i * 1.0e-6
        s += sin(x) * cos(x)
    end
    return s
end

function compute(n::Int, nt::Int)
    chunk = cld(n, nt)
    tasks = [Threads.@spawn(partial_sum((i - 1) * chunk + 1, min(i * chunk, n))) for i in 1:nt]
    s = 0.0
    for t in tasks
        s += fetch(t)::Float64
    end
    return s
end

# many small tasks (what it costs to start a task, and to wait for it)
@noinline small_work(i::Int) = sqrt(Float64(i)) + 1.0

function many_tasks(n::Int)
    tasks = [Threads.@spawn(small_work(i)) for i in 1:n]
    s = 0.0
    for t in tasks
        s += fetch(t)::Float64
    end
    return s
end

# an array that is made, and summed, by each task (allocation by many threads, and the collector with them)
function alloc_work(i::Int)
    v = Vector{Float64}(undef, 4096)
    @inbounds for j in 1:4096
        v[j] = sqrt(Float64(i + j))
    end
    return sum(v)
end

function allocating(n::Int, nt::Int)
    tasks = [Threads.@spawn(sum(alloc_work(i) for i in t:nt:n)) for t in 1:nt]
    s = 0.0
    for t in tasks
        s += fetch(t)::Float64
    end
    return s
end

# a triad over arrays that are shared (memory bound: what the threads can get from the memory is the limit)
function stream!(a::Vector{Float64}, b::Vector{Float64}, c::Vector{Float64})
    Threads.@threads for i in eachindex(a)
        @inbounds a[i] = b[i] + 3.0 * c[i]
    end
    return a[end] + a[1]
end

# a product of matrices, a row of the result for each iteration of the loop of threads (compute and cache)
function matmul!(C::Matrix{Float64}, A::Matrix{Float64}, B::Matrix{Float64})
    n = size(A, 1)
    Threads.@threads for i in 1:n
        @inbounds for j in 1:n
            s = 0.0
            for k in 1:n
                s += A[i, k] * B[k, j]
            end
            C[i, j] = s
        end
    end
    return C[n, n] + C[1, 1]
end

# a recursion that starts a task for each of its calls above a size (divide and conquer: tasks that wait for others)
fib(n::Int) = n < 2 ? n : fib(n - 1) + fib(n - 2)
function pfib(n::Int, cutoff::Int)
    n <= cutoff && return fib(n)
    t = Threads.@spawn pfib(n - 1, cutoff)
    b = pfib(n - 2, cutoff)
    return fetch(t)::Int + b
end

# one counter that all the tasks add to, atomic, and under a lock (what it costs when they meet)
function atomic_count(n::Int, nt::Int)
    c = Threads.Atomic{Int}(0)
    tasks = [Threads.@spawn(for _ in 1:(n ÷ nt); Threads.atomic_add!(c, 1); end) for _ in 1:nt]
    foreach(wait, tasks)
    return Float64(c[])
end

function locked_count(n::Int, nt::Int)
    l = ReentrantLock()
    c = Ref(0)
    tasks = [Threads.@spawn(for _ in 1:(n ÷ nt); lock(l); c[] += 1; unlock(l); end) for _ in 1:nt]
    foreach(wait, tasks)
    return Float64(c[])
end

# random numbers, one stream for each task
function monte_carlo(n::Int, nt::Int)
    tasks = [Threads.@spawn(begin
                hits = 0
                for _ in 1:(n ÷ nt)
                    x = rand(); y = rand()
                    hits += x * x + y * y <= 1.0
                end
                hits
            end) for _ in 1:nt]
    h = 0
    for t in tasks
        h += fetch(t)::Int
    end
    return 4.0 * h / (n ÷ nt * nt)
end

function best_of(f, reps::Int)
    best = typemax(Int)
    r = 0.0
    for _ in 1:reps
        t0 = time_ns()
        r = f()
        best = min(best, Int(time_ns() - t0))
    end
    return best, r
end

function report(name, t, r)
    println(name, " ", t / 1.0e9, " ", r)
end

function run_all(nt::Int)
    t, r = best_of(() -> compute(100_000_000, nt), 5);  report("compute", t, r)
    t, r = best_of(() -> many_tasks(100_000), 5);       report("many_tasks", t, r)
    t, r = best_of(() -> allocating(20_000, nt), 5);    report("allocating", t, r)
    n = 40_000_000
    a = zeros(n); b = fill(1.0, n); c = fill(2.0, n)
    t, r = best_of(() -> stream!(a, b, c), 5);          report("stream", t, r)
    m = 640
    A = fill(1.0, m, m); B = fill(2.0, m, m); C = zeros(m, m)
    t, r = best_of(() -> matmul!(C, A, B), 5);          report("matmul", t, r)
    t, r = best_of(() -> Float64(pfib(38, 24)), 5);     report("pfib", t, r)
    t, r = best_of(() -> atomic_count(8_000_000, nt), 5); report("atomic", t, r)
    t, r = best_of(() -> locked_count(2_000_000, nt), 5); report("locked", t, r)
    t, r = best_of(() -> monte_carlo(80_000_000, nt), 5); report("monte_carlo", t, r)
    return nothing
end
