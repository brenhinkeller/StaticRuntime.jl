# The program that uses the library: `collatz` is a symbol of it, declared here with `@ccall`. (It is not compiled from `stats.jl`.)
function main(args::Vector{String})
    n = isempty(args) ? 27 : parse(Int, args[1])
    steps = @ccall collatz(n::Int)::Int
    println("collatz($n) = ", steps)
    return 0
end
