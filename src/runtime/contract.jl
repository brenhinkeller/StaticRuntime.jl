# `ffp_contract = true`: the multiplications and additions of the code of the program may be fused (`a * b + c` is one `fma` where the CPU has it, which is faster and
# rounds once, and so is not the result that Julia gives, where each operation is rounded: that is why it is a choice). It is LLVM's flag `contract` on the instructions.
#
# Only the code that the program's author wrote has it, and not that of `Base` and the standard libraries, or of this package. The code of `Base` that is exact
# by its construction (the splitting of a number in two for `x^y`, which has an error of 0.5 ulp as it is and of 54 ulp when it is fused) is made for the operations to be rounded as they are written.
# Where an instruction is from is in the debug information that it has: its location, and where it was inlined at. The operators (`*` of `Float64` is a method of `float.jl`) are
# skipped over: it is the code that called them that says whose the instruction is. (An instruction that has no location is left as it is.)

# the files of `Base` that have the methods of the operators and what they call: the code that has them inlined is the code of whoever called
const OPERATOR_FILES = ("float.jl", "promotion.jl", "operators.jl", "intfuncs.jl", "number.jl", "int.jl")

# a file of `Base` has a path that is not absolute (`float.jl`)
operator_file(file::AbstractString) = !isabspath(file) && basename(file) in OPERATOR_FILES

# where the source of Julia is (`base` and `stdlib`: the files of `Base` that are in folders have a path that is absolute)
julia_source_dir() = dirname(dirname(Sys.STDLIB))

# whether the code in `file` is the author's: not that of `Base`, of a standard library or of this package (`runtime_dir`: where its source is)
authors_file(file::AbstractString, runtime_dir::AbstractString) = isabspath(file) && !startswith(file, julia_source_dir()) && !startswith(file, runtime_dir)

# whose an instruction is: the first location up the chain of inlining that is not an operator's (`nothing`: not the author's)
function authors_instruction(loc, runtime_dir::AbstractString)
    while loc !== nothing
        file = LLVM.filename(LLVM.file(LLVM.scope(loc)))
        operator_file(file) || return authors_file(file, runtime_dir)
        loc = LLVM.inlined_at(loc)
    end
    return false
end

const CONTRACTED = (LLVM.API.LLVMFMul, LLVM.API.LLVMFAdd, LLVM.API.LLVMFSub)

# Allow the fusing of the operations of the author's code. Returns the number of instructions that were marked.
function allow_contraction!(mod::LLVM.Module)
    runtime_dir = dirname(@__DIR__)
    marked = 0
    for f in LLVM.functions(mod), bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
        LLVM.opcode(inst) in CONTRACTED || continue
        metadata = LLVM.metadata(inst)
        haskey(metadata, LLVM.MD_dbg) && authors_instruction(metadata[LLVM.MD_dbg], runtime_dir) || continue
        LLVM.API.LLVMSetFastMathFlags(inst, LLVM.API.LLVMGetFastMathFlags(inst) | LLVM.API.LLVMFastMathAllowContract)
        marked += 1
    end
    return marked
end
