# ## Compiling it
#
# `compile_executable(main, (Vector{String},), dir, name)` compiles `main`, and what it calls, to an executable: a file that runs
# on its own, with no Julia installed, and that has the part of the runtime that it needs (the memory it allocates from, and the
# collector if it needs one) and nothing else. The second argument is the types of the arguments of `main`.
#
# ```sh
# julia --project=. -e 'using Pkg; Pkg.instantiate()'   # once
# julia --project=. build.jl
# ```

using StaticRuntime

include("words.jl")

dir = mkpath(joinpath(@__DIR__, "build"))
exe = compile_executable(main, (Vector{String},), dir, "words")
println(round(filesize(exe) / 1024; digits = 0), " kB")

# ## Running it
#
# It is a program like any other: it reads the standard input, takes arguments, and gives a status. Here it is given the
# first lines of the README of this folder, and asked for the three most common words.

text = read(joinpath(@__DIR__, "README.md"), String)
run(pipeline(IOBuffer(text), `$exe 3`))

# Julia gives the same answer, which is a way to check a program that we compile: its output has to be what Julia's is.

run(pipeline(IOBuffer(text), `$(Base.julia_cmd()) --startup-file=no --color=no -e 'include("words.jl"); main(ARGS)' 3`))

# ## The same, in one step
#
# If the program is a script that runs from top to bottom, `compile_script("words.jl", dir)` compiles it without the
# function `main`, as if it were `julia words.jl`. See [Compiling scripts](../scripts.md).
