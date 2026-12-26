# The kernels of the multithreaded benchmarks (`bench/multithreaded/run.jl`; `bench/README.md` says what each does), as plain Julia:
# Julia runs them as they are, and StaticRuntime compiles them. The same kernels are written in C with OpenMP in `kernels.c`.
#
# `run_kernel(Val(:name), nt)` runs one kernel with `nt` threads, and prints a line `name seconds checksum` (the seconds are the mean of 16 runs, after one that is not timed).
# The kernels are in two groups: `RUNTIME_KERNELS` are made to measure the parts that threads are made of (tasks, locks, allocation, atomics, random numbers)
# and simple loops; `SCIENCE_KERNELS` are shaped like the parts of simulations and models.

const RUNTIME_KERNELS = (:compute, :allocating, :many_tasks, :stream, :matmul, :pfib, :atomic, :locked, :channel)
const SCIENCE_KERNELS = (:nbody, :heat, :ising, :cg, :mandelbrot, :lorenz, :md, :psort, :monte_carlo)

# The number of runs that are timed (after one that is not, which has the compilation of Julia, and the first touch of the memory, in it)
const REPS = 16

# Run `f` once to warm up, and then `REPS` times, and return the mean of the times (in nanoseconds) and the result of the last run.
function mean_of(f::F) where {F}
    r = f()
    total = 0
    for _ in 1:REPS
        t0 = time_ns()
        r = f()
        total += Int(time_ns() - t0)
    end
    return total / REPS, r
end

# Print the line of the mean time of `f` (see `mean_of`) and its result.
function measure(name::String, f::F) where {F}
    t, r = mean_of(f)
    println(name, " ", t / 1.0e9, " ", r)
    return nothing
end

# Run the kernels of a tuple of `Val`s (one method of `run_kernel` for each, so that what each needs is made only when it is run).
run_all(nt::Int, kernels::Tuple) = (foreach(k -> run_kernel(k, nt), kernels); nothing)

## Runtime kernels: the parts threads are made of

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

# a pipeline: one task puts items in a `Channel`, and the workers take them, do a little work on each (a few hundred nanoseconds) and add the result to a total under a lock
@noinline function item_work(x::Int)
    h = UInt64(x)
    for _ in 1:100
        h = h * 0x9e3779b97f4a7c15 + 0x7f4a7c15
        h ⊻= h >> 29
    end
    return Int(h & 0xffff)
end

function channel_pipeline(n::Int, nt::Int)
    ch = Channel{Int}(256)
    l = ReentrantLock()
    total = Ref(0)
    workers = [Threads.@spawn(for x in ch
                                  v = item_work(x)
                                  lock(l)
                                  total[] += v
                                  unlock(l)
                              end) for _ in 1:nt]
    producer = Threads.@spawn(begin
        for i in 1:n
            put!(ch, i)
        end
        close(ch)
    end)
    wait(producer)
    foreach(wait, workers)
    return Float64(total[])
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

## Runtime kernels, run

run_kernel(::Val{:compute}, nt::Int) = measure("compute", () -> compute(100_000_000, nt))
run_kernel(::Val{:many_tasks}, nt::Int) = measure("many_tasks", () -> many_tasks(100_000))
run_kernel(::Val{:allocating}, nt::Int) = measure("allocating", () -> allocating(20_000, nt))
function run_kernel(::Val{:stream}, nt::Int)
    n = 40_000_000
    x = zeros(n); y = fill(1.0, n); z = fill(2.0, n)
    measure("stream", () -> stream!(x, y, z))
end
function run_kernel(::Val{:matmul}, nt::Int)
    m = 640
    p = fill(1.0, m, m); q = fill(2.0, m, m); out = zeros(m, m)
    measure("matmul", () -> matmul!(out, p, q))
end
run_kernel(::Val{:pfib}, nt::Int) = measure("pfib", () -> Float64(pfib(38, 24)))
run_kernel(::Val{:atomic}, nt::Int) = measure("atomic", () -> atomic_count(8_000_000, nt))
run_kernel(::Val{:locked}, nt::Int) = measure("locked", () -> locked_count(2_000_000, nt))
run_kernel(::Val{:channel}, nt::Int) = measure("channel", () -> channel_pipeline(200_000, nt))
run_kernel(::Val{:monte_carlo}, nt::Int) = measure("monte_carlo", () -> monte_carlo(80_000_000, nt))

## Science kernels: shaped like simulations and models. The parts that threads divide are what such programs divide, with the fork and the join of each step of the time.

# N-body: the pull of each body of the others, from the positions of all (the force on each is its own sum, so the result is the same for any number of threads)
function accelerations!(ax, ay, az, x, y, z, m)
    n = length(x)
    Threads.@threads for i in 1:n
        xi = x[i]; yi = y[i]; zi = z[i]
        axi = 0.0; ayi = 0.0; azi = 0.0
        @inbounds for j in 1:n
            dx = x[j] - xi; dy = y[j] - yi; dz = z[j] - zi
            r2 = dx * dx + dy * dy + dz * dz + 1.0e-3
            w = m[j] / (r2 * sqrt(r2))
            axi += dx * w; ayi += dy * w; azi += dz * w
        end
        @inbounds begin
            ax[i] = axi; ay[i] = ayi; az[i] = azi
        end
    end
    return nothing
end

function nbody(n::Int, steps::Int)
    x = [sin(0.37 * i) for i in 1:n]; y = [cos(0.73 * i) for i in 1:n]; z = [sin(1.1 * i) * cos(0.2 * i) for i in 1:n]
    m = fill(1.0 / n, n)
    vx = zeros(n); vy = zeros(n); vz = zeros(n)
    ax = zeros(n); ay = zeros(n); az = zeros(n)
    dt = 1.0e-3
    for _ in 1:steps
        accelerations!(ax, ay, az, x, y, z, m)
        for i in 1:n
            vx[i] += dt * ax[i]; vy[i] += dt * ay[i]; vz[i] += dt * az[i]
            x[i] += dt * vx[i]; y[i] += dt * vy[i]; z[i] += dt * vz[i]
        end
    end
    return sum(x) + sum(y) + sum(z)
end

# heat: a step of the diffusion on a grid, by the mean of the four neighbors (memory bound, a fork and a join for each step)
function jacobi!(b::Matrix{Float64}, a::Matrix{Float64})
    n = size(a, 1)
    Threads.@threads for j in 2:n-1
        @inbounds for i in 2:n-1
            b[i, j] = 0.25 * (a[i - 1, j] + a[i + 1, j] + a[i, j - 1] + a[i, j + 1])
        end
    end
    return nothing
end

function heat(n::Int, steps::Int)
    a = zeros(n, n); b = zeros(n, n)
    a[n ÷ 2, n ÷ 2] = 1000.0
    for _ in 1:steps
        jacobi!(b, a)
        a, b = b, a
    end
    return sum(a)
end

# the Ising model: sweeps of the Metropolis rule over a lattice, the sites of one color and then of the other (a random number for each site)
function ising_color!(s::Matrix{Int8}, color::Int, p4::Float64, p8::Float64)
    n = size(s, 1)
    Threads.@threads for j in 1:n
        jm = j == 1 ? n : j - 1
        jp = j == n ? 1 : j + 1
        @inbounds for i in 1:n
            (i + j) & 1 == color || continue
            im = i == 1 ? n : i - 1
            ip = i == n ? 1 : i + 1
            nb = Int(s[im, j]) + Int(s[ip, j]) + Int(s[i, jm]) + Int(s[i, jp])
            de = 2 * Int(s[i, j]) * nb
            if de <= 0 || rand() < (de == 4 ? p4 : p8)
                s[i, j] = -s[i, j]
            end
        end
    end
    return nothing
end

function ising(n::Int, sweeps::Int)
    s = ones(Int8, n, n)
    t = 2.3
    p4 = exp(-4 / t); p8 = exp(-8 / t)
    for _ in 1:sweeps
        ising_color!(s, 0, p4, p8)
        ising_color!(s, 1, p4, p8)
    end
    total = 0
    for v in s
        total += Int(v)
    end
    return abs(total) / (n * n)
end

# conjugate gradient on the Poisson problem of a grid (a sparse matrix of rows, products, sums, and updates of vectors: many forks and joins)
struct CSR
    rowptr::Vector{Int}
    colval::Vector{Int}
    nzval::Vector{Float64}
end

function poisson(n::Int)
    rowptr = Int[1]; colval = Int[]; nzval = Float64[]
    for j in 1:n, i in 1:n
        row = (j - 1) * n + i
        j > 1 && (push!(colval, row - n); push!(nzval, -1.0))
        i > 1 && (push!(colval, row - 1); push!(nzval, -1.0))
        push!(colval, row); push!(nzval, 4.0)
        i < n && (push!(colval, row + 1); push!(nzval, -1.0))
        j < n && (push!(colval, row + n); push!(nzval, -1.0))
        push!(rowptr, length(colval) + 1)
    end
    return CSR(rowptr, colval, nzval)
end

function spmv!(y::Vector{Float64}, a::CSR, x::Vector{Float64})
    Threads.@threads for i in 1:length(y)
        s = 0.0
        @inbounds for k in a.rowptr[i]:a.rowptr[i + 1] - 1
            s += a.nzval[k] * x[a.colval[k]]
        end
        @inbounds y[i] = s
    end
    return nothing
end

function pdot(x::Vector{Float64}, y::Vector{Float64}, part::Vector{Float64})
    nt = length(part)
    n = length(x)
    chunk = cld(n, nt)
    Threads.@threads for c in 1:nt
        s = 0.0
        @inbounds for i in (c - 1) * chunk + 1:min(c * chunk, n)
            s += x[i] * y[i]
        end
        @inbounds part[c] = s
    end
    total = 0.0
    for c in 1:nt
        total += part[c]
    end
    return total
end

function cg(a::CSR, n::Int, iterations::Int, nt::Int)
    x = zeros(n); r = fill(1.0, n); p = copy(r); ap = zeros(n)
    part = zeros(nt)
    rs = pdot(r, r, part)
    for _ in 1:iterations
        spmv!(ap, a, p)
        alpha = rs / pdot(p, ap, part)
        Threads.@threads for i in 1:n
            @inbounds begin
                x[i] += alpha * p[i]
                r[i] -= alpha * ap[i]
            end
        end
        rsnew = pdot(r, r, part)
        beta = rsnew / rs
        Threads.@threads for i in 1:n
            @inbounds p[i] = r[i] + beta * p[i]
        end
        rs = rsnew
    end
    return sqrt(rs)
end

# Mandelbrot: a task for each row (the rows are not the same work: the scheduler divides them)
function mandelbrot_row(y::Int, w::Int, h::Int, maxit::Int)
    ci = -1.0 + 2.0 * (y - 1) / (h - 1)
    total = 0
    for px in 1:w
        cr = -2.0 + 3.0 * (px - 1) / (w - 1)
        zr = 0.0; zi = 0.0
        k = 0
        while k < maxit && zr * zr + zi * zi <= 4.0
            zr, zi = zr * zr - zi * zi + cr, 2.0 * zr * zi + ci
            k += 1
        end
        total += k
    end
    return total
end

function mandelbrot(w::Int, h::Int, maxit::Int)
    tasks = [Threads.@spawn(mandelbrot_row(y, w, h, maxit)) for y in 1:h]
    total = 0
    for t in tasks
        total += fetch(t)::Int
    end
    return Float64(total)
end

# an ensemble: the same ODE (Lorenz) from many starts, each by the Runge-Kutta method of fourth order
@inline lorenz(x, y, z) = (10.0 * (y - x), x * (28.0 - z) - y, x * y - (8.0 / 3.0) * z)

function trajectory(i::Int, steps::Int, dt::Float64)
    x = 1.0 + 1.0e-3 * i; y = 1.0; z = 1.0
    for _ in 1:steps
        k1x, k1y, k1z = lorenz(x, y, z)
        k2x, k2y, k2z = lorenz(x + 0.5 * dt * k1x, y + 0.5 * dt * k1y, z + 0.5 * dt * k1z)
        k3x, k3y, k3z = lorenz(x + 0.5 * dt * k2x, y + 0.5 * dt * k2y, z + 0.5 * dt * k2z)
        k4x, k4y, k4z = lorenz(x + dt * k3x, y + dt * k3y, z + dt * k3z)
        x += dt / 6.0 * (k1x + 2.0 * k2x + 2.0 * k3x + k4x)
        y += dt / 6.0 * (k1y + 2.0 * k2y + 2.0 * k3y + k4y)
        z += dt / 6.0 * (k1z + 2.0 * k2z + 2.0 * k3z + k4z)
    end
    return x
end

function lorenz_ensemble(ntraj::Int, steps::Int)
    out = Vector{Float64}(undef, ntraj)
    Threads.@threads for i in 1:ntraj
        @inbounds out[i] = trajectory(i, steps, 0.002)
    end
    return sum(out)
end

# molecular dynamics: particles of the Lennard-Jones potential in a box that repeats, with lists of cells so that a particle looks only at those near it. A step is made of the move of the particles, the sort of them into cells
# (one thread), and the forces (the threads: each particle has its own sum). Nothing is allocated in the steps
function bin_particles!(cellstart::Vector{Int}, fillpos::Vector{Int}, order::Vector{Int}, cellof::Vector{Int}, x::Vector{Float64}, y::Vector{Float64}, z::Vector{Float64}, len::Float64, nc::Int)
    n = length(x)
    inv = nc / len
    fill!(cellstart, 0)
    @inbounds for i in 1:n
        cx = min(floor(Int, x[i] * inv), nc - 1); cy = min(floor(Int, y[i] * inv), nc - 1); cz = min(floor(Int, z[i] * inv), nc - 1)
        c = cx + nc * (cy + nc * cz) + 1
        cellof[i] = c
        cellstart[c + 1] += 1
    end
    cellstart[1] = 1
    @inbounds for c in 1:nc^3
        cellstart[c + 1] += cellstart[c]
        fillpos[c] = cellstart[c]
    end
    @inbounds for i in 1:n
        c = cellof[i]
        order[fillpos[c]] = i
        fillpos[c] += 1
    end
    return nothing
end

function lj_forces!(fx, fy, fz, x, y, z, cellstart, order, cellof, len::Float64, nc::Int, rc2::Float64)
    n = length(x)
    Threads.@threads for i in 1:n
        xi = x[i]; yi = y[i]; zi = z[i]
        c = cellof[i] - 1
        cx = c % nc; cy = (c ÷ nc) % nc; cz = c ÷ (nc * nc)
        sx = 0.0; sy = 0.0; sz = 0.0
        @inbounds for dz in -1:1, dy in -1:1, dx in -1:1
            cc = (cx + dx + nc) % nc + nc * ((cy + dy + nc) % nc + nc * ((cz + dz + nc) % nc)) + 1
            for k in cellstart[cc]:cellstart[cc + 1] - 1
                j = order[k]
                j == i && continue
                ddx = xi - x[j]; ddy = yi - y[j]; ddz = zi - z[j]
                ddx -= len * round(ddx / len); ddy -= len * round(ddy / len); ddz -= len * round(ddz / len)
                r2 = ddx * ddx + ddy * ddy + ddz * ddz
                if r2 < rc2
                    inv2 = 1.0 / r2
                    s6 = inv2 * inv2 * inv2
                    f = 24.0 * inv2 * s6 * (2.0 * s6 - 1.0)
                    sx += f * ddx; sy += f * ddy; sz += f * ddz
                end
            end
        end
        @inbounds begin
            fx[i] = sx; fy[i] = sy; fz[i] = sz
        end
    end
    return nothing
end

function md(side::Int, steps::Int)
    n = side^3
    a = cbrt(1.0 / 0.8)
    len = side * a
    nc = floor(Int, len / 2.5)
    x = zeros(n); y = zeros(n); z = zeros(n); vx = zeros(n); vy = zeros(n); vz = zeros(n)
    fx = zeros(n); fy = zeros(n); fz = zeros(n)
    for k in 0:side-1, j in 0:side-1, i in 0:side-1
        p = i + side * (j + side * k) + 1
        x[p] = (i + 0.5) * a + 0.05 * sin(1.7 * p); y[p] = (j + 0.5) * a + 0.05 * sin(2.9 * p); z[p] = (k + 0.5) * a + 0.05 * sin(4.1 * p)
        vx[p] = 0.5 * sin(12.9898 * p); vy[p] = 0.5 * sin(78.233 * p); vz[p] = 0.5 * sin(37.719 * p)
    end
    cellstart = zeros(Int, nc^3 + 1); fillpos = zeros(Int, nc^3); order = zeros(Int, n); cellof = zeros(Int, n)
    dt = 0.004
    bin_particles!(cellstart, fillpos, order, cellof, x, y, z, len, nc)
    lj_forces!(fx, fy, fz, x, y, z, cellstart, order, cellof, len, nc, 6.25)
    for _ in 1:steps
        for i in 1:n
            vx[i] += 0.5 * dt * fx[i]; vy[i] += 0.5 * dt * fy[i]; vz[i] += 0.5 * dt * fz[i]
            x[i] += dt * vx[i]; y[i] += dt * vy[i]; z[i] += dt * vz[i]
            x[i] -= len * floor(x[i] / len); y[i] -= len * floor(y[i] / len); z[i] -= len * floor(z[i] / len)
        end
        bin_particles!(cellstart, fillpos, order, cellof, x, y, z, len, nc)
        lj_forces!(fx, fy, fz, x, y, z, cellstart, order, cellof, len, nc, 6.25)
        for i in 1:n
            vx[i] += 0.5 * dt * fx[i]; vy[i] += 0.5 * dt * fy[i]; vz[i] += 0.5 * dt * fz[i]
        end
    end
    ke = 0.0
    for i in 1:n
        ke += 0.5 * (vx[i] * vx[i] + vy[i] * vy[i] + vz[i] * vz[i])
    end
    return ke
end

# a sort of many numbers, by the halves in tasks, and the merges of them (the last is one thread's), with a quicksort of our own, the same in the three languages
function quicksort!(a::Vector{Float64}, lo::Int, hi::Int)
    @inbounds while hi - lo > 16
        mid = (lo + hi) >> 1
        a[mid] < a[lo] && ((a[mid], a[lo]) = (a[lo], a[mid]))
        a[hi] < a[lo] && ((a[hi], a[lo]) = (a[lo], a[hi]))
        a[hi] < a[mid] && ((a[hi], a[mid]) = (a[mid], a[hi]))
        p = a[mid]
        i = lo; j = hi
        while i <= j
            while a[i] < p
                i += 1
            end
            while a[j] > p
                j -= 1
            end
            if i <= j
                a[i], a[j] = a[j], a[i]
                i += 1; j -= 1
            end
        end
        if j - lo < hi - i
            quicksort!(a, lo, j); lo = i
        else
            quicksort!(a, i, hi); hi = j
        end
    end
    @inbounds for k in lo + 1:hi
        v = a[k]
        m = k - 1
        while m >= lo && a[m] > v
            a[m + 1] = a[m]
            m -= 1
        end
        a[m + 1] = v
    end
    return nothing
end

function merge_halves!(a::Vector{Float64}, tmp::Vector{Float64}, lo::Int, mid::Int, hi::Int)
    i = lo; j = mid + 1; k = lo
    @inbounds begin
        while i <= mid && j <= hi
            if a[j] < a[i]
                tmp[k] = a[j]; j += 1
            else
                tmp[k] = a[i]; i += 1
            end
            k += 1
        end
        while i <= mid
            tmp[k] = a[i]; i += 1; k += 1
        end
        while j <= hi
            tmp[k] = a[j]; j += 1; k += 1
        end
        for m in lo:hi
            a[m] = tmp[m]
        end
    end
    return nothing
end

function parallel_sort!(a::Vector{Float64}, tmp::Vector{Float64}, lo::Int, hi::Int, depth::Int)
    if depth == 0 || hi - lo < 50_000
        quicksort!(a, lo, hi)
        return nothing
    end
    mid = (lo + hi) >> 1
    t = Threads.@spawn parallel_sort!(a, tmp, lo, mid, depth - 1)
    parallel_sort!(a, tmp, mid + 1, hi, depth - 1)
    wait(t)
    merge_halves!(a, tmp, lo, mid, hi)
    return nothing
end

function sort_input(n::Int)
    s = 0x2545f4914f6cdd1d
    v = Vector{Float64}(undef, n)
    for i in 1:n
        s ⊻= s << 13; s ⊻= s >> 7; s ⊻= s << 17
        v[i] = (s >> 11) * (1.0 / 9007199254740992.0)
    end
    return v
end

function psort(orig::Vector{Float64}, a::Vector{Float64}, tmp::Vector{Float64}, nt::Int)
    copyto!(a, orig)
    depth = nt <= 1 ? 0 : ceil(Int, log2(nt)) + 1
    parallel_sort!(a, tmp, 1, length(a), depth)
    n = length(a)
    return a[1] + a[n >> 1] + a[n]
end

## Science kernels, run

run_kernel(::Val{:nbody}, nt::Int) = measure("nbody", () -> nbody(3000, 10))
run_kernel(::Val{:heat}, nt::Int) = measure("heat", () -> heat(1500, 100))
run_kernel(::Val{:ising}, nt::Int) = measure("ising", () -> ising(512, 30))
function run_kernel(::Val{:cg}, nt::Int)
    grid = poisson(600)
    measure("cg", () -> cg(grid, 600 * 600, 200, nt))
end
run_kernel(::Val{:mandelbrot}, nt::Int) = measure("mandelbrot", () -> mandelbrot(1000, 800, 500))
run_kernel(::Val{:lorenz}, nt::Int) = measure("lorenz", () -> lorenz_ensemble(8000, 1000))
run_kernel(::Val{:md}, nt::Int) = measure("md", () -> md(28, 20))
function run_kernel(::Val{:psort}, nt::Int)
    orig = sort_input(4_000_000); work = similar(orig); tmp = similar(orig)
    measure("psort", () -> psort(orig, work, tmp, nt))
end
