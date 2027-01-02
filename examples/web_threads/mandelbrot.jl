# # Threads in a web page: a Mandelbrot set to zoom into
#
# The [Mandelbrot set of the terminal](threads.md) again, in a page: a heat map that is zoomed with the wheel of the mouse and dragged, with each picture
# computed by Julia on four threads. In a browser a thread is a Web Worker, and the workers run the same WebAssembly module on a memory that they share. Nothing of
# that is in the Julia code, which uses `Threads.@spawn` as any Julia code does.
#
# This file is the Julia part, a script that [`WasmLibrary`](@ref) reads. The page is made by `build.jl`, below; the [Game of Life](web.md) explains how a page calls
# a library, and is the place to start.

# ## The work of one point
#
# `escape` counts the steps of `z ↦ z² + c` until `z` is far from zero. A whole number of steps would give the heat map bands, so the count is made continuous with how far out
# `z` is when the loop ends: `log2(log2(abs(z)))` grows by one in each step out there. (For that the loop goes on to a radius of 256, not 2.) A point that has not escaped after `maxit` steps is
# taken to be in the set, and gives -1.

function escape(cr::Float64, ci::Float64, maxit::Int)
    zr = 0.0
    zi = 0.0
    for k in 1:maxit
        zr, zi = zr * zr - zi * zi + cr, 2.0 * zr * zi + ci
        square = zr * zr + zi * zi
        square > 65536.0 && return Float32(max(k + 3.0 - log2(log2(square) / 2), 0.0))
    end
    return -1.0f0
end

# ## One row, and the picture
#
# The page gives an array for the counts, which is a pointer here, and says what to draw: the point at the middle of the picture, and `step`, the distance
# between two pixels. Each row is written to a place of its own, so the tasks need no lock.

function row!(counts::Ptr{Float32}, y::Int, width::Int, height::Int, cr::Float64, ci::Float64, step::Float64, maxit::Int)
    for x in 0:width-1
        count = escape(cr + (x - width / 2) * step, ci - (y - height / 2) * step, maxit)
        unsafe_store!(counts, count, y * width + x + 1)
    end
    return nothing
end

# `render!` makes the rows one after another, and `render_threads!` starts a task for each. Some rows take much longer than others (the ones through the set), and a thread
# that is done takes the next row that waits. The page can call either, to compare them.

function render!(counts::Ptr{Float32}, width::Int, height::Int, cr::Float64, ci::Float64, step::Float64, maxit::Int)
    for y in 0:height-1
        row!(counts, y, width, height, cr, ci, step, maxit)
    end
    return nothing
end

function render_threads!(counts::Ptr{Float32}, width::Int, height::Int, cr::Float64, ci::Float64, step::Float64, maxit::Int)
    tasks = [Threads.@spawn(row!(counts, y, width, height, cr, ci, step, maxit)) for y in 0:height-1]
    foreach(wait, tasks)
    return nothing
end

# The functions of the library, and the types of their arguments. (In JavaScript they are `render_` and `render_threads_`.)

const ARGUMENTS = (Ptr{Float32}, Int, Int, Float64, Float64, Float64, Int)
const SIGNATURES = [(render!, ARGUMENTS), (render_threads!, ARGUMENTS)]
