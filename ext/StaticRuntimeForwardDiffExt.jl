# ForwardDiff takes derivatives several at a time (a "chunk"), and for an array it picks how many from its length when the program
# runs (`Chunk(x)`): the size of the chunk is a parameter of the types of the dual numbers and of the configuration (`Chunk{N}`),
# so a type that the program can not make when the length is not known when compiling. (Whether it is known depends on what inference
# has of the length, so the same solve compiled in one program and not in another: DifferentiationInterface's `AutoForwardDiff()` of
# a Jacobian for NonlinearSolve, and ForwardDiff's own `gradient` and `jacobian` of a `Vector`.) Here an array is given a chunk of one:
# the same derivatives, in a sweep for each. A chunk that is given (`Chunk{4}()`, `AutoForwardDiff(chunksize = 4)`) is used as it is, and
# so is that of an array whose size is in its type (`SVector`).
module StaticRuntimeForwardDiffExt

using StaticRuntime: @override
using ForwardDiff: ForwardDiff

@override ForwardDiff.Chunk(::Array, threshold::Integer = ForwardDiff.DEFAULT_CHUNK_THRESHOLD) = ForwardDiff.Chunk{1}()

end
