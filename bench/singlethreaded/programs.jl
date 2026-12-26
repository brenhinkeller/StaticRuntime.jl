# The single-threaded benchmark programs (`bench/singlethreaded/run.jl`; `bench/README.md` says what each does), as Julia programs to compile with StaticRuntime. Each has a C or C++ program
# that does the same (`programs.c`, `programs.cpp`, `trees.cpp`). The loops have `@inbounds`, as C has no checks, and the data are laid out as in C. A program that prints a `Float64` does it
# with `printf` of StaticTools, as C does, so that the code of `println` of a float is not in the comparison.
#
# The first seven (`fib` to `math`) are `main(argc, argv)`, and read the size with `atol` as C does; the others are `main(args)`, with the arguments as a `Vector{String}` and `parse`.

using StaticTools: printf, @c_str

atol(argv, i) = (p = unsafe_load(argv, i + 1); n = 0; while (c = unsafe_load(p)) != 0; n = n * 10 + (c - 0x30); p += 1; end; Int(n))
fib(n) = n < 2 ? n : fib(n-1) + fib(n-2)
b_fib(argc, argv) = (println(fib(atol(argv, 1))); 0)
function b_sieve(argc, argv)
    n = atol(argv, 1); s = fill(true, n); s[1] = false
    @inbounds for i in 2:isqrt(n)
        s[i] && for j in i*i:i:n; s[j] = false; end
    end
    c = 0; @inbounds for i in 1:n; c += s[i]; end; println(c); 0
end
function b_matmul(argc, argv)
    n = atol(argv, 1); a = Vector{Float64}(undef, n*n); b = similar(a); c = zeros(n*n)
    @inbounds for i in 1:n*n; a[i] = (i % 7) + 0.5; b[i] = (i % 5) - 1.5; end
    @inbounds for i in 0:n-1, k in 0:n-1
        aik = a[i*n+k+1]
        for j in 0:n-1; c[i*n+j+1] += aik * b[k*n+j+1]; end
    end
    s = 0.0; @inbounds for i in 1:n*n; s += c[i]; end; printf(c"%g\n", s); 0
end
function b_mandel(argc, argv)
    n = atol(argv, 1); cnt = 0
    for py in 0:n-1, px in 0:n-1
        cr = 2.0 * px / n - 1.5; ci = 2.0 * py / n - 1.0; zr = 0.0; zi = 0.0; k = 0
        while k < 50 && zr*zr + zi*zi <= 4.0
            t = zr*zr - zi*zi + cr; zi = 2.0*zr*zi + ci; zr = t; k += 1
        end
        cnt += k == 50
    end
    println(cnt); 0
end
struct Body; x::Float64; y::Float64; z::Float64; vx::Float64; vy::Float64; vz::Float64; m::Float64; end
function b_nbody(argc, argv)
    steps = atol(argv, 1)
    bs = [Body(0.0,0.0,0.0,0.0,0.0,0.0,39.47), Body(4.84,-1.16,-0.10,0.606,2.81,-0.02,0.037),
          Body(8.34,4.12,-0.4,-1.01,1.82,0.008,0.011), Body(12.89,-15.11,-0.22,1.08,0.868,-0.01,0.0017),
          Body(15.37,-25.9,0.179,0.979,0.594,-0.034,0.002)]
    dt = 0.01
    @inbounds for _ in 1:steps
        for i in 1:5, j in i+1:5
            bi = bs[i]; bj = bs[j]
            dx = bi.x-bj.x; dy = bi.y-bj.y; dz = bi.z-bj.z
            d2 = dx*dx+dy*dy+dz*dz; mag = dt / (d2 * sqrt(d2))
            bs[i] = Body(bi.x,bi.y,bi.z,bi.vx-dx*bj.m*mag,bi.vy-dy*bj.m*mag,bi.vz-dz*bj.m*mag,bi.m)
            bs[j] = Body(bj.x,bj.y,bj.z,bj.vx+dx*bi.m*mag,bj.vy+dy*bi.m*mag,bj.vz+dz*bi.m*mag,bj.m)
        end
        for i in 1:5
            b = bs[i]; bs[i] = Body(b.x+dt*b.vx,b.y+dt*b.vy,b.z+dt*b.vz,b.vx,b.vy,b.vz,b.m)
        end
    end
    printf(c"%g\n", bs[1].x + bs[2].y); 0
end
function b_collatz(argc, argv)
    n = atol(argv, 1); best = 0; bi = 0
    for i in 1:n
        x = i; s = 0
        while x != 1; x = iseven(x) ? x >> 1 : 3x + 1; s += 1; end
        if s > best; best = s; bi = i; end
    end
    println(bi, " ", best); 0
end
function b_math(argc, argv)
    n = atol(argv, 1); s = 0.0
    for i in 1:n
        x = i * 1e-7
        s += sin(x) + exp(-x) + log(x + 1) + atan(x) + sqrt(x)
    end
    printf(c"%g\n", s); 0
end
struct Node; l::Union{Nothing,Node}; r::Union{Nothing,Node}; end
mk(d) = d == 0 ? Node(nothing, nothing) : Node(mk(d-1), mk(d-1))
chk(t::Node) = 1 + (t.l === nothing ? 0 : chk(t.l)) + (t.r === nothing ? 0 : chk(t.r))
function b_trees(args::Vector{String})
    md = parse(Int, args[1]); tot = 0
    for d in 4:2:md, _ in 1:(1 << (md - d + 4)); tot += chk(mk(d)); end
    println(tot); 0
end
function b_strings(args::Vector{String})
    n = parse(Int, args[1]); s = 0
    for i in 1:n; s += parse(Int, string("x", i, "y")[2:end-1]); end
    println(s); 0
end
function b_sort(args::Vector{String})
    n = parse(Int, args[1]); v = Vector{Int}(undef, n); x = 12345
    for i in 1:n; x = (x * 1103515245 + 12345) & 0x7fffffff; v[i] = x; end
    sort!(v); println(v[n÷2]); 0
end
function b_hash(args::Vector{String})
    n = parse(Int, args[1]); d = Dict{Int,Int}(); x = 12345
    for i in 1:n; x = (x * 1103515245 + 12345) & 0x7fffffff; d[x] = i; end
    c = 0; for i in 1:n; c += get(d, i, 0) != 0; end
    println(length(d), " ", c); 0
end

# name, function, the type of the arguments of `main`, the size that the table uses, and what the C or C++ program is (file and the name that is defined to make it)
const C_ARGS = (Int, Ptr{Ptr{UInt8}})
const STRING_ARGS = (Vector{String},)
const PROGRAMS = [
    (name = "fib", description = "recursive fib(38)", main = b_fib, args = C_ARGS, size = 38, source = ("programs.c", "FIB")),
    (name = "sieve", description = "sieve of Eratosthenes (50M)", main = b_sieve, args = C_ARGS, size = 50_000_000, source = ("programs.c", "SIEVE")),
    (name = "matmul", description = "matrix product (500, loops)", main = b_matmul, args = C_ARGS, size = 500, source = ("programs.c", "MATMUL")),
    (name = "mandel", description = "Mandelbrot (1500)", main = b_mandel, args = C_ARGS, size = 1500, source = ("programs.c", "MANDEL")),
    (name = "nbody", description = "n-body (5M steps, array of structs)", main = b_nbody, args = C_ARGS, size = 5_000_000, source = ("programs.c", "NBODY")),
    (name = "collatz", description = "Collatz (3M)", main = b_collatz, args = C_ARGS, size = 3_000_000, source = ("programs.c", "COLLATZ")),
    (name = "math", description = "sin, exp, log, atan, sqrt (20M)", main = b_math, args = C_ARGS, size = 20_000_000, source = ("programs.c", "MATH")),
    (name = "trees", description = "binary trees (allocation, depth 18)", main = b_trees, args = STRING_ARGS, size = 18, source = ("trees.cpp", "")),
    (name = "strings", description = "string building and parsing (2M)", main = b_strings, args = STRING_ARGS, size = 2_000_000, source = ("programs.cpp", "STR")),
    (name = "sort", description = "sort of 3M integers", main = b_sort, args = STRING_ARGS, size = 3_000_000, source = ("programs.cpp", "SORT")),
    (name = "hash", description = "hash table of 2M keys", main = b_hash, args = STRING_ARGS, size = 2_000_000, source = ("programs.cpp", "HASH")),
]
