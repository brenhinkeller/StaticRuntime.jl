# # A first executable: counting words
#
# This is the smallest example, and where to start. It is a program that reads text from its standard input and prints how
# often each word occurs, most common first. There is nothing in the code that says it will be compiled: it is the
# Julia that we would write to run with `julia words.jl`, with a `Dict`, strings, sorting and `println`. The only thing that a
# program needs to be compiled is a function `main(args::Vector{String})` that returns an `Int` (the exit status).

# ## Counting
#
# `count_words` gives a `Dict{String,Int}`. The type is known to the compiler from the code, and that is what lets it make
# the exact machine code that the program needs: this is Julia that is type-stable, and it is all that is asked of it.

function count_words(text::AbstractString)
    counts = Dict{String, Int}()
    for word in split(lowercase(text), r"[^a-z']+"; keepempty = false)
        counts[word] = get(counts, word, 0) + 1
    end
    return counts
end

# ## The program
#
# `main` reads all of the input, counts, sorts the pairs by count (and by word among those that occur equally often, so that the
# output is the same every time), and prints the first `n`, where `n` is the first argument of the program (10 if there is none).

function main(args::Vector{String})
    n = isempty(args) ? 10 : parse(Int, args[1])
    counts = count_words(read(stdin, String))
    ranked = sort!(collect(counts); by = p -> (-p.second, p.first))
    for (word, count) in first(ranked, n)
        println(rpad(word, 12), count)
    end
    return 0
end
