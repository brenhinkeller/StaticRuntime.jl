# A first executable

A word count: a program that reads text on its standard input and prints the words that occur most often (`words.jl`), and the
`build.jl` that compiles it to an executable that runs without Julia. It is ordinary Julia (a `Dict`, strings, sorting), and it is the place to start.

    julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once
    julia --project=. build.jl
    build/words 5 < README.md
