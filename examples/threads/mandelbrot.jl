# # Threads: a Mandelbrot set
#
# A compiled program can run on several threads. This one draws the Mandelbrot set in the terminal, with one
# task for each row of the picture, and compiles the same code for one thread and for four, so that the
# time it takes can be compared.
#
# The code is ordinary Julia: `Threads.@spawn`, `fetch`, and a comprehension. Nothing in it says that it is
# going to be compiled; the number of threads is chosen when compiling (see below), not in the program.

# ## The work of one point
#
# A point `c = cr + ci·i` is in the set if the sequence `z ↦ z² + c`, from `z = 0`, stays inside the circle of radius 2.
# `escape` counts how many steps that takes, up to `maxit`. It is a loop with no allocation, and the part of the
# program that takes the time. Points near the edge of the set take the longest, so the rows are not equal work.

function escape(cr::Float64, ci::Float64, maxit::Int)
    zr = 0.0
    zi = 0.0
    k = 0
    while k < maxit && zr * zr + zi * zi <= 4.0
        zr, zi = zr * zr - zi * zi + cr, 2.0 * zr * zi + ci
        k += 1
    end
    return k
end

# ## One row
#
# A row is a vector of the counts of its points. The function gives a `Vector{Int}`, and the type is known to the
# compiler: that is what lets the rest of the program be compiled to the exact machine code that it needs.

function row(y::Int, width::Int, height::Int, maxit::Int)
    ci = -1.2 + 2.4 * (y - 1) / (height - 1)
    return [escape(-2.2 + 3.4 * (x - 1) / (width - 1), ci, maxit) for x in 1:width]
end

# ## The program
#
# `main` starts one task for each row with `Threads.@spawn`. The scheduler of the program puts them on its threads (on one
# thread they run in turn), and a thread that is free takes the next one, so the uneven rows are shared out as they are
# needed. `fetch` waits for a task and gives its result.
#
# A `fetch` is not typed in Julia (the task could give anything), so the result is asserted with `::Vector{Int}`. Without it
# the rows would be a `Vector{Any}`, and the program could not be compiled without the types, which the compiler says when it is tried.
# (In Julia the program would run, a little slower.)
#
# The rest of `main` prints the picture, and it needs no characters to stand for the counts: the counts themselves are printed, each three places wide. Far from the
# set there is one digit in the three places, near it two or three, and so the edge of the set is where the page gets dark. (A count above 999, which is that of the points in the set, is printed as 999.)
# After it come the number of threads that the program had (`Threads.nthreads()`, which is the one that was compiled in) and the time.

function main(args::Vector{String})
    width, height, maxit = 40, 30, 60_000
    t0 = time_ns()
    tasks = [Threads.@spawn(row(y, width, height, maxit)) for y in 1:height]
    rows = [fetch(t)::Vector{Int} for t in tasks]
    seconds = (time_ns() - t0) / 1.0e9
    for r in rows
        println(join(lpad(min(k, 999), 3) for k in r))
    end
    println("threads: ", Threads.nthreads(), ", rendered in ", round(seconds; digits = 3), " s")
    return 0
end
