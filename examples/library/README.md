# A shared library

Functions of Julia (`stats.jl`), compiled by `build.jl` to a shared library that C, Python, or anything that can call a C function can load, without Julia. `build.jl` calls it with `ccall`, from Python on NumPy arrays (`use_stats.py`, where Python and NumPy are there), and from a compiled program that is linked with it (`user.jl`).

    julia --project=. -e 'using Pkg; Pkg.instantiate()'    # once
    julia --project=. build.jl
