# `specialized_deepcopy` is `deepcopy` made faster for the types that a package says it copies, with tables of its own that
# are kept in the package's globals, which a program does not have. A program has `deepcopy` (see `src/overrides/deepcopy.jl`).

module StaticRuntimeSpecializedDeepcopyExt

using StaticRuntime: @override
using SpecializedDeepcopy: SpecializedDeepcopy

@override SpecializedDeepcopy.specialized_deepcopy(x) = deepcopy(x)

end
