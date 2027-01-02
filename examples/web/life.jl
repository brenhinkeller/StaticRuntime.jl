# # Compiled Julia in a plain web page: the Game of Life
#
# This is where to start with Julia in a browser. Julia code is compiled to a WebAssembly module, and StaticRuntime writes what a page needs to
# use it: ES modules, which any page (or bundler, or Node) can import, with no Julia behind the page and no framework. This example is a page of plain
# HTML and JavaScript that draws the Game of Life, and a TypeScript script that uses the same library with types. The next examples build on it:
# a page made with Bonito, and one that runs a differential equation solver.
#
# This file is the Julia part: the rules of the game, as a script that [`WasmLibrary`](@ref) reads. The page is made by `build.jl`, below.

# ## The rules
#
# The world is a grid of `width` by `height` cells, one byte each (1 is alive), in one array with the rows one after another. A cell is alive in the next
# generation if it has three live neighbours, or if it is alive and has two. The world wraps around: the left edge is next to the right one, and the top to the bottom.
#
# The function takes two pointers, `next` to write the new generation to and `cells` to read the old one from. In the page they are two `Uint8Array`s, and the library
# gets copies of them. The copy of what is written comes back, and is written into the array that the page gave (for this, see the page below).

function step!(next::Ptr{UInt8}, cells::Ptr{UInt8}, width::Int, height::Int)
    for y in 0:height-1, x in 0:width-1
        neighbours = 0
        for dy in -1:1, dx in -1:1
            (dx == 0 && dy == 0) && continue
            neighbours += unsafe_load(cells, mod(y + dy, height) * width + mod(x + dx, width) + 1)
        end
        alive = unsafe_load(cells, y * width + x + 1) == 0x01
        unsafe_store!(next, (neighbours == 3 || (alive && neighbours == 2)) ? 0x01 : 0x00, y * width + x + 1)
    end
    return nothing
end

# A function can give a number back, too. `population` counts the live cells, and the page shows it.

function population(cells::Ptr{UInt8}, n::Int)
    total = 0
    for i in 1:n
        total += unsafe_load(cells, i)
    end
    return Int(total)
end

# The functions of the library, and the types of their arguments, in the order of the call. (`step!` is called `step_` in JavaScript, where `!` is not allowed in a name.)

const SIGNATURES = [(step!, (Ptr{UInt8}, Ptr{UInt8}, Int, Int)), (population, (Ptr{UInt8}, Int))]
