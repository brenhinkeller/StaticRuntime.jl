# Writing code to be compiled

StaticRuntime compiles ordinary Julia: a `Dict`, strings, closures, `println` and allocation are all fine, and a function need not be
written in a special style (which the older StaticCompiler.jl and StaticTools.jl asked for, to avoid the allocations of the runtime
that a compiled program did not have). What matters is the same as what makes Julia fast, and a few things that come from having no Julia
around the program. This page is advice for the author of a package or a function that is meant to be compiled.

## Keep it type-stable

The compiler needs to know the type of each value, and a function whose result type depends on the *values* of its arguments is what
makes a compilation slow, a binary big, or a program fail. (Some dynamism is supported: see [Dynamic dispatch on abstract types and on `Any`](@ref),
but a call that is resolved when compiling is smaller and faster than one that is not.) To look for what is not:

- `@code_warntype f(args...)` in Julia marks what is not concrete, and [Cthulhu.jl](https://github.com/JuliaDebug/Cthulhu.jl)'s `@descend f(args...)` goes into the
  calls to find where it starts: a container that is created empty (`[]` is a `Vector{Any}`; `Int[]` is not), a variable that is an `Int` in one branch and a `Float64` in another, a
  field of a struct with an abstract type, or a value read from a global.
- [`static_code_typed`](@ref) gives the typed code as this package infers it (it can know more than Julia does: see [Stating a type instead of copying code](@ref)), without compiling anything.
- [`static_status`](@ref) and [`@static_test`](@ref) compile the call, run it, and compare it with Julia, and say how far it gets.

## Give it an entry point that a program or a C caller can use

A program is a function `main(args::Vector{String})::Int`. A library is a set of functions whose arguments and results are what C has: numbers and pointers.
Arrays, strings and structs of Julia do not cross the boundary, so take a `Ptr` and a length, and make the array inside:

```julia
function total(x::Ptr{Float64}, n::Int)
    return sum(unsafe_wrap(Array, x, n))
end
```

`unsafe_wrap` does not copy, and what the function allocates is its own. A function that takes a pointer to write to (`out`) needs the caller to have made the
memory, of the size that the function writes: the function cannot know it. [A shared library](examples/library.md) is a worked example, and
[A library for a page](@ref) says what a browser gives in place of a pointer.

## Pass what varies, and let what is fixed be constant

Constants (`const`, and the fields of a value that the compiled code reads as it is) are put in the binary, and the code that uses them is compiled for them. What
varies from one run to the next is an argument of `main`, or a number that is read in it, and not a non-constant global, whose type the compiler
cannot know. (A script is a program with globals: [Compiling scripts](@ref) says how they are promoted.)

## Check it against Julia

Something that compiles has to do what Julia does. [`@static_test`](@ref) does it for a call; for a library, [`compare_library`](@ref) calls each function
with random arguments, in Julia and in the library, and lists the calls that differ. (With `optimize = true` the results can differ in the last digits, as any
reordering of a sum does, so give a tolerance; without it they should be the same.) A program that prints is compared by its output, as the [worked examples](examples.md) are in the tests of
this package.

## If it does not compile

The message of an error says which method was being compiled and why it could not be. The usual causes, in the order to look:

1. something that is not type-stable (above), where inference gives `Any` and the call that follows cannot be resolved;
2. a call of C that is not in the C library of the system (a package that needs its own C library, which `libraries = :replace` may have a replacement for: see [Supported libraries and packages](support.md));
3. a construct that needs the Julia runtime itself (`eval`, or `include` at run time): [Code that needs the Julia runtime is rejected](@ref).

And if it is slow, or does not finish: [Finding out why a compilation is slow, or does not finish](@ref).
