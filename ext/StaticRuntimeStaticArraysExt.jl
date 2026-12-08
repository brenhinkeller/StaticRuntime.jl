# The size of a `StaticArray` made without it: `SVector(a, b)`, `SMatrix{2,2}(...)`, an array of a size that the arguments give.
#
# StaticArrays has the size as a type parameter, and checks it when it makes the `Length{L}()` of it. The check is the methods of
# `check_length`, one for an `Int`, one for `Dynamic`, and one for everything else, which throws. It is not known to inference
# where the size is made of a value that it does not have as a constant (the first call of `Length(n)`, which it makes before the
# constants are given to it), and the value is then an `Any`, which this package makes the types that the program is known to have (see
# "Dynamic dispatch on abstract types and on `Any`"): the ones that a program registers, and its own. None of them is an `Int`, unless the
# program has registered it, so every one of them reaches the method that throws, the call is `Union{}`, and Julia does not follow
# a call that is `Union{}` with the constants that it has later. So `SVector(1.0, 2.0)` was `Union{}` in a program that has not registered `Int`.
#
# The same check, written as the test of the value, is the same for every program, and is not a call on an `Any`.

module StaticRuntimeStaticArraysExt

using StaticRuntime: @override
using StaticArrays: StaticArrays, Dynamic

@override StaticArrays.check_length(L) =
    L isa Int || L isa Dynamic ? nothing : error("Length was expected to be an `Int` or `Dynamic`")

end
