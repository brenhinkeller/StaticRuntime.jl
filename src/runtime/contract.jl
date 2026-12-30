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
        scope = LLVM.scope(loc)
        file = LLVM.filename(LLVM.file(scope))
        operator_file(file) || return authors_file(file, runtime_dir)
        conversion(scope) && return false
        loc = LLVM.inlined_at(loc)
    end
    return false
end

# whether the code is of a conversion of `Base` (`Float64(x::Int128)`, named by its type), which is not an operator: it has a number made with an addition and a subtraction that are exact where they are made in
# the order that is written, and are not what they should be when they are reordered (`reassoc` made the `Float64` of an `Int128` zero)
function conversion(scope)
    name = attempt(() -> String(first(split(LLVM.name(scope), ';'))), "")
    return !isempty(name) && isuppercase(first(name))
end

const CONTRACTED = (LLVM.API.LLVMFMul, LLVM.API.LLVMFAdd, LLVM.API.LLVMFSub)
const SUMS = (LLVM.API.LLVMFAdd, LLVM.API.LLVMFSub)

# whether the value `product` is computed with no use of `acc`: the instructions that make it are looked at (a load is a leaf: what it reads is not looked at). When there are more than `limit` of them the answer is
# `false`, as if `acc` were in it, which is the safe one: the product is fused as it was without the rule.
function independent_of(product::LLVM.Value, acc::LLVM.Value; limit::Int = 64)
    seen = Set{LLVM.API.LLVMValueRef}()
    work = LLVM.Value[product]
    while !isempty(work)
        v = pop!(work)
        v.ref in seen && continue
        push!(seen, v.ref)
        length(seen) > limit && return false
        v.ref == acc.ref && return false
        v isa LLVM.Instruction || continue
        LLVM.opcode(v) == LLVM.API.LLVMLoad && continue
        append!(work, LLVM.operands(v))
    end
    return true
end

# The most operations on floats that an iteration has for fusing to be left out of a sum (see `chain_product`): a loop with more of them takes longer than the sum does, and the sum is not what the time goes to
const SHORT_LOOP_FLOPS = 16

# Whether the block is a loop of its own, of which an iteration is short: it branches back to itself, has few operations on floats, and no division or square root (which each take longer than the recurrence of a sum).
# A loop of many blocks (a sum that is made when a condition is true) or a long one has the sum ready by the time that it is needed again.
function short_loop(bb::LLVM.BasicBlock)
    any(==(bb), LLVM.successors(LLVM.terminator(bb))) || return false
    flops = 0
    for inst in LLVM.instructions(bb)
        op = LLVM.opcode(inst)
        op == LLVM.API.LLVMFDiv && return false
        if op == LLVM.API.LLVMCall
            callee = LLVM.called_operand(inst)
            callee isa LLVM.Function && startswith(LLVM.name(callee), "llvm.sqrt") && return false
        end
        flops += op in (LLVM.API.LLVMFAdd, LLVM.API.LLVMFSub, LLVM.API.LLVMFMul)
    end
    return flops <= SHORT_LOOP_FLOPS
end

# The product of a sum that goes round a loop: `s += a * b`, which is `phi`, `fmul` and `fadd` in a loop of which the sum is the value that comes round. The order that the additions are made in is the order of the
# program (a sum that may be reordered, with `reassoc = true`, is a chain too where the loop is not vectorized: a column of a matrix is read with a stride), in a loop that is short (`short_loop`). If the product is made with no use of the sum it is
# not in the chain, and fusing it makes the chain longer by the difference of the latency of an `fma` and of an `fadd` (4 and 3 cycles on an M1: the loop of a dot product is a third slower). It is the product that is
# returned, or `nothing`. (A product that depends on the sum, `x += h * f(x)`, is in the chain, where fusing makes it shorter.)
function chain_product(inst::LLVM.Instruction)
    LLVM.opcode(inst) in SUMS || return nothing
    short_loop(LLVM.parent(inst)) || return nothing
    ops = LLVM.operands(inst)
    length(ops) == 2 || return nothing
    for (acc, product) in ((ops[1], ops[2]), (ops[2], ops[1]))
        acc isa LLVM.Instruction && LLVM.opcode(acc) == LLVM.API.LLVMPHI || continue
        product isa LLVM.Instruction && LLVM.opcode(product) == LLVM.API.LLVMFMul || continue
        independent_of(product, acc) && return product
    end
    return nothing
end

# the instructions of the author's code that are of the kinds `ops`
function authors_instructions(mod::LLVM.Module, ops)
    runtime_dir = dirname(@__DIR__)
    found = LLVM.Instruction[]
    for f in LLVM.functions(mod), bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
        LLVM.opcode(inst) in ops || continue
        metadata = LLVM.metadata(inst)
        haskey(metadata, LLVM.MD_dbg) && authors_instruction(metadata[LLVM.MD_dbg], runtime_dir) && push!(found, inst)
    end
    return found
end

add_flags!(inst::LLVM.Instruction, flags) = LLVM.API.LLVMSetFastMathFlags(inst, LLVM.API.LLVMGetFastMathFlags(inst) | flags)

# `reassoc = true`: the additions, subtractions, multiplications and divisions of the author's code may be reordered (`reassoc`: a sum of a loop is made in several, which are not a chain and are done together, and
# vectorized) and a division be a multiplication by the reciprocal (`arcp`). The result is not the last digit that Julia gives, but there is no `nnan` or `ninf`: the numbers that are not finite are as they are, and
# there is no `nsz`: the sign of a zero is kept (with it, a bouncing ball whose height is a zero at the bounce fell through the floor in `ContinuousCallback`, and nothing that is vectorized needed it).
# Returns the number of instructions that were marked.
const REASSOCIATED = (LLVM.API.LLVMFAdd, LLVM.API.LLVMFSub, LLVM.API.LLVMFMul, LLVM.API.LLVMFDiv)
function allow_reassociation!(mod::LLVM.Module)
    flags = LLVM.API.LLVMFastMathAllowReassoc | LLVM.API.LLVMFastMathAllowReciprocal
    insts = authors_instructions(mod, REASSOCIATED)
    foreach(inst -> add_flags!(inst, flags), insts)
    foreach(allow_signed_zero_change!, filter(accumulates_recursion, insts))
    return length(insts)
end

# Whether a sum or a product has the result of the function's own call as an operand: `x + f(n - 1)`, the accumulator of a recursion that is not a tail call.
function accumulates_recursion(inst::LLVM.Instruction)
    LLVM.opcode(inst) in (LLVM.API.LLVMFAdd, LLVM.API.LLVMFMul) || return false
    self = LLVM.parent(LLVM.parent(inst))
    return any(LLVM.operands(inst)) do op
        op isa LLVM.CallInst && LLVM.called_operand(op) == self
    end
end

# LLVM turns such a recursion into a loop only if the operation is associative, which for floating point is `reassoc` and `nsz` both. `nsz` is only for these instructions (not for the sums of loops, where it
# is not needed and where a zero that has lost its sign has been seen to matter): a recursion that adds up has no use for the sign of a zero that is the sum of its terms.
allow_signed_zero_change!(inst::LLVM.Instruction) = add_flags!(inst, LLVM.API.LLVMFastMathNoSignedZeros)

# Allow the fusing of the operations of the author's code, except in the chain of a sum (see `chain_product`). Returns the number of instructions that were marked.
function allow_contraction!(mod::LLVM.Module)
    candidates = authors_instructions(mod, CONTRACTED)
    skipped = Set{LLVM.API.LLVMValueRef}()
    for inst in candidates
        product = chain_product(inst)
        if product !== nothing
            push!(skipped, inst.ref)
            push!(skipped, product.ref)
        end
    end
    marked = 0
    for inst in candidates
        inst.ref in skipped && continue
        add_flags!(inst, LLVM.API.LLVMFastMathAllowContract)
        marked += 1
    end
    return marked
end
