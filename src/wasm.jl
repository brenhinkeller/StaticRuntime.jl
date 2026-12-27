# What is particular to a target of WebAssembly (wasm64): how the module is prepared and linked, what its host has, and the roots of the collector. The methods of a system, as `cross.jl` has them for the others.
# The host that runs a program is in `runtime/wasm/`, and the libraries and the hosts that load them in `library.jl`.

# (`fma` is the fused multiply-add of the relaxed SIMD of WebAssembly, and not Julia's software one: see `lower_fma!`. `STATIC_RUNTIME_WASM_RELAXED_FMA=0` is for an engine that has no relaxed SIMD or does not fuse it: the host checks that)
relaxed_fma_requested() = get(ENV, "STATIC_RUNTIME_WASM_RELAXED_FMA", "1") != "0"
default_features(::WebAssembly) = string("+simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+exception-handling", relaxed_fma_requested() ? ",+relaxed-simd" : "")

# the code generator for WebAssembly lowers `setjmp` and `longjmp` to its exceptions with these options: they are only for programs of that, so they do not change the others
wasm_code_generator_options() = LLVM.clopts("-wasm-enable-sjlj", "-wasm-use-legacy-eh=false")

# The functions of the C library that the code generator for WebAssembly calls for `setjmp` and `longjmp` (they have to be in an object of their own: the code generator makes the declarations
# of them in the module that has the `setjmp`, and the same names in that module are other functions)
function emit_wasm_runtime_object(cross::Target, path::AbstractString)
    text = "target triple = \"$(cross.triple)\"\n" * sjlj_ir(WebAssembly()) * libc_ir(WebAssembly())
    wasm_code_generator_options()
    write(path, StaticCompiler.emit_object(text, with_llc(cross).static))
    return path
end

cross_toolchain(::WebAssembly, triple, cc, cflags, sysroot) = StaticCompiler.LLDToolchain(:wasm; flags = `--stack-first -z stack-size=4194304 $cflags`)

small_flags(::Target{WebAssembly}) = `--strip-all`

# Threads on WebAssembly are workers that instantiate the module on a memory that they share (a `SharedArrayBuffer`): the instructions that wait and wake are the ones of atomics, and the memory is made by the host and given to the module,
# which says how large it may be (a shared memory has a limit). The module exports what a worker needs to begin (the pointer to the stack of the thread, and the memory of its thread-local variables: see `static_thread_entry` in
# `thread_start_ir`). A program that has no threads has none of this: it is made as it was.
const WASM_MAX_MEMORY = 4 << 30 # (the most that a program with threads can have: the engine sets that much of the address space aside for it)
function wasm_thread_flags(nthreads::Int)
    # (`--export-if-defined` of a name that is not defined does nothing: the number of threads is in the flags of the link, which is what `after_link` has of the target, and the host has to know how many workers it keeps for the program)
    exports = ["--export=static_thread_entry", "--export=__wasm_init_tls", "--export=__tls_size", "--export=__tls_align", "--export=__stack_pointer", "--export-if-defined=static_nthreads_$nthreads"]
    return `--shared-memory --import-memory --max-memory=$WASM_MAX_MEMORY $exports`
end

# the target of a program that has threads: the features that the code generator needs (`atomics`), and the flags of the link
with_threads(target::Target, nthreads::Int) = target
function with_threads(target::Target{WebAssembly}, nthreads::Int)
    nthreads >= 2 || return target
    s = target.static
    tc = s.toolchain
    tc = StaticCompiler.LLDToolchain(tc.flavor, tc.sysroot, tc.dynamic_linker, tc.libs, `$(tc.flags) $(wasm_thread_flags(nthreads))`, tc.builtins)
    features = occursin("+atomics", s.machine.features) ? s.machine.features : string(s.machine.features, ",+atomics")
    made = cross_target(target.triple; cpu = s.machine.cpu, features)
    return with_static(made, StaticCompiler.StaticTarget(made.static; toolchain = tc))
end

function after_renaming!(mod, target::Target{WebAssembly}; prepare)
    wasm_sjlj!(mod)
    define_wasm_streams!(mod)
    define_wasm_stack_top!(mod)
    prepare && prepare_wasm_module!(mod, target.static.machine.features)
end

startup_prologue(::Target{WebAssembly}) = wasm_stack_top_prologue

# The functions of the C library that the host of a program for wasm64 has (src/runtime/wasm/core.js): a program that uses another is refused when it is made
host_functions(::WebAssembly) = ["calloc", "malloc", "realloc", "free", "exit", "strlen", "memchr", "memcmp", "bcmp", "memcpy", "memmove", "memset", "write", "fwrite", "fputc", "puts", "printf", "fflush",
                                 # files, directories and the environment (Node's `fs`)
                                 "__errno_location", "strerror", "open", "close", "fopen", "fdopen", "fclose", "fgetc", "ungetc", "fread", "fseek", "ftell", "stat", "lstat", "access", "mkdir", "rmdir", "unlink",
                                 "rename", "chmod", "utimes", "fileno", "ftruncate", "getcwd", "chdir", "realpath", "mkstemp", "mkdtemp", "opendir", "readdir", "closedir",
                                 "getenv", "environ_at", "static_host_thread_spawn", "static_host_check_exit", "sched_yield", "clock_gettime", "getentropy", "nanosleep", "_setjmp",
                                 # (the system, the time, strings and sorting)
                                 "getpid", "gettimeofday", "time", "gmtime_r", "localtime_r", "setenv", "unsetenv", "gethostname", "sysconf", "symlink", "readlink", "strcmp", "strncmp", "qsort", "bsearch",
                                 # (the math library: the functions that Math has, and the error and gamma functions)
                                 "asinh", "acosh", "atanh", "exp10", "erf", "erfc", "tgamma", "lgamma", "lgamma_r", "erff", "erfcf", "tgammaf", "lgammaf",
                                 # (what the code generator makes of `setjmp` and `longjmp`, with the functions below: these are not imports)
                                 "setjmp", "longjmp"]

# `try` of Julia is `sigsetjmp` and `throw` is `siglongjmp` (in the runtime of this package). The code generator for WebAssembly makes `setjmp` and `longjmp` (those names) into exceptions of WebAssembly,
# with these three functions of the C library: `__wasm_setjmp` and `__wasm_setjmp_test` keep which `setjmp` of which call of a function a `jmp_buf` is, and `__wasm_longjmp` throws, with the tag
# that the linker makes (`__c_longjmp`), a pointer to what the `setjmp` that catches it needs: the `jmp_buf` and the value. The `jmp_buf` is `{ ptr id; i32 label; { ptr env; i32 value } }`.
sjlj_ir(::WebAssembly) = """
module asm ".globl __c_longjmp"
module asm ".tagtype __c_longjmp i64"
module asm "__c_longjmp:"
declare void @llvm.wasm.throw(i32, ptr)
define void @__wasm_setjmp(ptr %env, i32 %label, ptr %id) nounwind {
  store ptr %id, ptr %env, align 8
  %lp = getelementptr inbounds i8, ptr %env, i64 8
  store i32 %label, ptr %lp, align 4
  ret void
}
define i32 @__wasm_setjmp_test(ptr %env, ptr %id) nounwind {
  %cur = load ptr, ptr %env, align 8
  %same = icmp eq ptr %cur, %id
  %lp = getelementptr inbounds i8, ptr %env, i64 8
  %label = load i32, ptr %lp, align 4
  %r = select i1 %same, i32 %label, i32 0
  ret i32 %r
}
define void @__wasm_longjmp(ptr %env, i32 %val) noreturn {
  %argp = getelementptr inbounds i8, ptr %env, i64 16
  store ptr %env, ptr %argp, align 8
  %vp = getelementptr inbounds i8, ptr %argp, i64 8
  %zero = icmp eq i32 %val, 0
  %v = select i1 %zero, i32 1, i32 %val
  store i32 %v, ptr %vp, align 4
  call void @llvm.wasm.throw(i32 1, ptr %argp)
  unreachable
}
"""

# the code generator for WebAssembly finds `setjmp` and `longjmp` by these names (and `setjmp` takes the buffer only, and returns twice). macOS has `sigsetjmp`, glibc `__sigsetjmp`, which is what a program made on Linux calls.
function wasm_sjlj!(mod::LLVM.Module)
    ptr, i32 = LLVM.PointerType(), LLVM.IntType(32)
    for name in ("sigsetjmp", "__sigsetjmp")
        haskey(LLVM.functions(mod), name) || continue
        old = LLVM.functions(mod)[name]
        setjmp = haskey(LLVM.functions(mod), "setjmp") ? LLVM.functions(mod)["setjmp"] : LLVM.Function(mod, "setjmp", LLVM.FunctionType(i32, [ptr]))
        push!(LLVM.function_attributes(setjmp), LLVM.EnumAttribute("returns_twice"))
        for use in collect(LLVM.uses(old))
            call = LLVM.user(use)
            call isa LLVM.CallBase || continue
            LLVM.@dispose builder = LLVM.IRBuilder() begin
                LLVM.position!(builder, LLVM.before(call))
                replacement = LLVM.call!(builder, LLVM.function_type(setjmp), setjmp, LLVM.Value[first(LLVM.operands(call))]) # (the buffer; the flag for the signal mask is dropped)
                for attr in LLVM.function_attributes(call)
                    push!(LLVM.function_attributes(replacement), attr)
                end
                LLVM.replace_uses!(call, replacement)
                LLVM.erase!(call)
            end
        end
        isempty(collect(LLVM.uses(old))) && LLVM.erase!(old)
    end
    rename_symbol!(mod, "siglongjmp", "longjmp")
    return mod
end

# the standard streams of a program for wasm64 are the numbers of the descriptors (`fwrite` of the host writes to the one that it is given); `__stdoutp` is the name on macOS, `stdout` on Linux
function define_wasm_streams!(mod::LLVM.Module)
    for (name, fd) in ("__stdoutp" => 1, "__stderrp" => 2, "__stdinp" => 0, "stdout" => 1, "stderr" => 2, "stdin" => 0)
        haskey(LLVM.globals(mod), name) || continue
        g = LLVM.globals(mod)[name]
        LLVM.isdeclaration(g) && LLVM.initializer!(g, LLVM.const_inttoptr(LLVM.ConstantInt(LLVM.IntType(64), fd), LLVM.PointerType()))
    end
    return mod
end

# the top of the stack, which the collector reads and `main` stores (`wasm_stack_top_prologue`), is a variable of the module
function define_wasm_stack_top!(mod::LLVM.Module)
    haskey(LLVM.globals(mod), "_static_wasm_stack_top") || return mod
    g = LLVM.globals(mod)["_static_wasm_stack_top"]
    if LLVM.isdeclaration(g)
        LLVM.initializer!(g, LLVM.null(LLVM.PointerType()))
        LLVM.alignment!(g, 8)
    end
    return mod
end

# Calls of C functions that were bound when the program runs (`@ccall_name` is a global that is null until the first call looks the function up, and `@jlplt_name_got` the address of a function that does that) are calls of
# the function that they find: it is the same one every time, and a call through a pointer of WebAssembly has to have the type of the function exactly (the call here is of a function with a varargs type)
function devirtualize_ccall_slots!(mod::LLVM.Module)
    slots = Dict{String, LLVM.Function}()
    for g in LLVM.globals(mod)
        name = LLVM.name(g)
        (startswith(name, "ccall_") || startswith(name, "dynccall_")) || continue
        stored = nothing
        for use in LLVM.uses(g)
            user = LLVM.user(use)
            user isa LLVM.StoreInst || continue
            v = LLVM.operands(user)[1]
            v isa LLVM.Function && (stored = v)
        end
        stored === nothing || (slots[name] = stored)
    end
    isempty(slots) && return 0
    count = 0
    for g in collect(LLVM.globals(mod))
        name = LLVM.name(g)
        function_of = (startswith(name, "ccall_") || startswith(name, "dynccall_")) ? get(slots, name, nothing) :
                      startswith(name, "jlplt_") && endswith(name, "_got") ? get(slots, "ccall_" * name[length("jlplt_")+1:end-length("_got")], nothing) : nothing
        function_of === nothing && continue
        for use in collect(LLVM.uses(g))
            load = LLVM.user(use)
            load isa LLVM.LoadInst || continue
            LLVM.replace_uses!(load, function_of)
            LLVM.erase!(load)
            count += 1
        end
    end
    # (the thunks that look the function up, called directly)
    for f in collect(LLVM.functions(mod))
        name = LLVM.name(f)
        startswith(name, "jlplt_") || continue
        target = get(slots, "ccall_" * name[length("jlplt_")+1:end], nothing)
        target === nothing || LLVM.replace_uses!(f, target)
    end
    # (a call that has the type that was guessed for the pointer, now of the function itself: the type of the function. The pointer is the function, or a phi of it that
    # only the two places that it was found at make. A C function that was declared with no arguments and no result, as a placeholder (what the lookup of a library function does),
    # has the type that its calls have: the same for all of them, or it is left alone)
    site_types = Dict{LLVM.Function, Set{LLVM.FunctionType}}()
    function placeholder(F)
        ft = LLVM.function_type(F)
        !LLVM.isvararg(ft) && isempty(LLVM.parameters(ft)) && LLVM.return_type(ft) == LLVM.VoidType()
    end
    LLVM.@dispose builder = LLVM.IRBuilder() begin
        for f in LLVM.functions(mod), bb in LLVM.blocks(f), inst in collect(LLVM.instructions(bb))
            inst isa LLVM.CallInst || continue
            callee = LLVM.called_operand(inst)
            F = nothing
            if callee isa LLVM.Function
                F = callee
            elseif callee isa LLVM.PHIInst
                incoming = [v for (v, _) in LLVM.incoming(callee)]
                !isempty(incoming) && all(==(first(incoming)), incoming) && first(incoming) isa LLVM.Function && (F = first(incoming))
            end
            F === nothing && continue
            args = LLVM.operands(inst)[1:end-1]
            if placeholder(F)
                push!(get!(Set{LLVM.FunctionType}, site_types, F), LLVM.called_type(inst))
                if callee !== F # (the phi: the call as it was, of the function)
                    LLVM.position!(builder, LLVM.before(inst))
                    replacement = LLVM.call!(builder, LLVM.called_type(inst), F, collect(args))
                    LLVM.replace_uses!(inst, replacement)
                    LLVM.erase!(inst)
                end
                continue
            end
            ft = LLVM.function_type(F)
            callee === F && LLVM.called_type(inst) == ft && continue
            (LLVM.isvararg(ft) || length(args) == length(LLVM.parameters(ft))) || continue
            LLVM.position!(builder, LLVM.before(inst))
            replacement = LLVM.call!(builder, ft, F, collect(args))
            LLVM.replace_uses!(inst, replacement)
            LLVM.erase!(inst)
            count += 1
        end
    end
    # (the calls that differ only in `ptr` and `i64` (the same on wasm64: one is the pointer that Julia has as a number, the other that C code has) are of one type)
    flat(t) = t isa LLVM.PointerType ? LLVM.IntType(64) : t
    same_lowering(a, b) = length(LLVM.parameters(a)) == length(LLVM.parameters(b)) && flat(LLVM.return_type(a)) == flat(LLVM.return_type(b)) &&
                          all(flat(x) == flat(y) for (x, y) in zip(LLVM.parameters(a), LLVM.parameters(b)))
    for (F, types) in site_types
        chosen = first(types)
        all(t -> same_lowering(t, chosen), types) || continue
        chosen == LLVM.function_type(F) && continue
        name = LLVM.name(F)
        replacement = LLVM.Function(mod, name * ".typed", chosen)
        LLVM.replace_uses!(F, replacement)
        LLVM.erase!(F)
        LLVM.name!(replacement, name)
        count += 1
    end
    return count
end

# The functions of the string library that are called a lot, in the module, and not imports of the host: a call of the host is a few hundred times as slow as the function (`Dict` of
# strings, `split`, `==` of strings are made of them). `memcpy`, `memmove` and `memset` are the instructions of bulk memory.
libc_ir(::WebAssembly) = """
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1)
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1)
; 128-bit multiplication (what hashes are made of): the low half of the product, and the high half from the partial products of 32-bit halves (a multiplication of `i128` would be a call of this)
define void @__multi3(ptr %ret, i64 %al, i64 %ah, i64 %bl, i64 %bh) nounwind {
  %a0 = and i64 %al, 4294967295
  %a1 = lshr i64 %al, 32
  %b0 = and i64 %bl, 4294967295
  %b1 = lshr i64 %bl, 32
  %p00 = mul i64 %a0, %b0
  %p01 = mul i64 %a0, %b1
  %p10 = mul i64 %a1, %b0
  %p11 = mul i64 %a1, %b1
  %m1 = lshr i64 %p00, 32
  %m2 = and i64 %p01, 4294967295
  %m3 = and i64 %p10, 4294967295
  %m12 = add i64 %m1, %m2
  %mid = add i64 %m12, %m3
  %h1 = lshr i64 %p01, 32
  %h2 = lshr i64 %p10, 32
  %h3 = lshr i64 %mid, 32
  %h12 = add i64 %p11, %h1
  %h23 = add i64 %h2, %h3
  %hi = add i64 %h12, %h23
  %lo = mul i64 %al, %bl
  %c1 = mul i64 %al, %bh
  %c2 = mul i64 %ah, %bl
  %cc = add i64 %c1, %c2
  %hi2 = add i64 %hi, %cc
  store i64 %lo, ptr %ret, align 8
  %hp = getelementptr inbounds i8, ptr %ret, i64 8
  store i64 %hi2, ptr %hp, align 8
  ret void
}
define i64 @strlen(ptr %s) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %loop ]
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %c = load i8, ptr %p, align 1
  %next = add i64 %i, 1
  %end = icmp eq i8 %c, 0
  br i1 %end, label %done, label %loop
done:
  ret i64 %i
}
define i32 @memcmp(ptr %a, ptr %b, i64 %n) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %more = icmp ult i64 %i, %n
  br i1 %more, label %body, label %equal
body:
  %pa = getelementptr inbounds i8, ptr %a, i64 %i
  %pb = getelementptr inbounds i8, ptr %b, i64 %i
  %ca = load i8, ptr %pa, align 1
  %cb = load i8, ptr %pb, align 1
  %same = icmp eq i8 %ca, %cb
  br i1 %same, label %cont, label %differ
cont:
  %next = add i64 %i, 1
  br label %loop
differ:
  %za = zext i8 %ca to i32
  %zb = zext i8 %cb to i32
  %d = sub i32 %za, %zb
  ret i32 %d
equal:
  ret i32 0
}
define ptr @memchr(ptr %s, i32 %c, i64 %n) nounwind {
entry:
  %want = trunc i32 %c to i8
  br label %loop
loop:
  %i = phi i64 [ 0, %entry ], [ %next, %cont ]
  %more = icmp ult i64 %i, %n
  br i1 %more, label %body, label %none
body:
  %p = getelementptr inbounds i8, ptr %s, i64 %i
  %b = load i8, ptr %p, align 1
  %hit = icmp eq i8 %b, %want
  br i1 %hit, label %found, label %cont
cont:
  %next = add i64 %i, 1
  br label %loop
found:
  ret ptr %p
none:
  ret ptr null
}
define ptr @memcpy(ptr %d, ptr %s, i64 %n) nounwind {
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %s, i64 %n, i1 false)
  ret ptr %d
}
define ptr @memmove(ptr %d, ptr %s, i64 %n) nounwind {
  call void @llvm.memmove.p0.p0.i64(ptr %d, ptr %s, i64 %n, i1 false)
  ret ptr %d
}
define ptr @memset(ptr %d, i32 %c, i64 %n) nounwind {
  %b = trunc i32 %c to i8
  call void @llvm.memset.p0.i64(ptr %d, i8 %b, i64 %n, i1 false)
  ret ptr %d
}
; string comparison, sorting and searching (`qsort` is a shell sort: it is not stable, and calls the comparison through the pointer that it is given)
define i32 @strcmp(ptr %a, ptr %b) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %cont]
  %pa = getelementptr i8, ptr %a, i64 %i
  %pb = getelementptr i8, ptr %b, i64 %i
  %ca = load i8, ptr %pa
  %cb = load i8, ptr %pb
  %differ = icmp ne i8 %ca, %cb
  %end = icmp eq i8 %ca, 0
  %stop = or i1 %differ, %end
  br i1 %stop, label %done, label %cont
cont:
  %next = add i64 %i, 1
  br label %loop
done:
  %za = zext i8 %ca to i32
  %zb = zext i8 %cb to i32
  %d = sub i32 %za, %zb
  ret i32 %d
}
define i32 @strncmp(ptr %a, ptr %b, i64 %n) nounwind {
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %cont]
  %out = icmp uge i64 %i, %n
  br i1 %out, label %equal, label %body
body:
  %pa = getelementptr i8, ptr %a, i64 %i
  %pb = getelementptr i8, ptr %b, i64 %i
  %ca = load i8, ptr %pa
  %cb = load i8, ptr %pb
  %differ = icmp ne i8 %ca, %cb
  %end = icmp eq i8 %ca, 0
  %stop = or i1 %differ, %end
  br i1 %stop, label %done, label %cont
cont:
  %next = add i64 %i, 1
  br label %loop
equal:
  ret i32 0
done:
  %za = zext i8 %ca to i32
  %zb = zext i8 %cb to i32
  %d = sub i32 %za, %zb
  ret i32 %d
}
define void @qsort(ptr %base, i64 %n, i64 %size, ptr %cmp) nounwind {
entry:
  %small = icmp ult i64 %n, 2
  %empty = icmp eq i64 %size, 0
  %skip = or i1 %small, %empty
  br i1 %skip, label %done, label %start
start:
  %gap0 = lshr i64 %n, 1
  br label %gapcheck
gapcheck:
  %gap = phi i64 [%gap0, %start], [%gapnext, %gapend]
  %gz = icmp eq i64 %gap, 0
  br i1 %gz, label %done, label %iloop
iloop:
  %i = phi i64 [%gap, %gapcheck], [%inext, %iend]
  %idone = icmp uge i64 %i, %n
  br i1 %idone, label %gapend, label %jloop
jloop:
  %j = phi i64 [%i, %iloop], [%jprev, %swapped]
  %jok = icmp uge i64 %j, %gap
  br i1 %jok, label %cmpblk, label %iend
cmpblk:
  %jprev = sub i64 %j, %gap
  %offa = mul i64 %jprev, %size
  %offb = mul i64 %j, %size
  %pa = getelementptr i8, ptr %base, i64 %offa
  %pb = getelementptr i8, ptr %base, i64 %offb
  %c = call i32 %cmp(ptr %pa, ptr %pb)
  %gt = icmp sgt i32 %c, 0
  br i1 %gt, label %sw, label %iend
sw:
  %k = phi i64 [0, %cmpblk], [%knext, %sw]
  %qa = getelementptr i8, ptr %pa, i64 %k
  %qb = getelementptr i8, ptr %pb, i64 %k
  %va = load i8, ptr %qa
  %vb = load i8, ptr %qb
  store i8 %vb, ptr %qa
  store i8 %va, ptr %qb
  %knext = add i64 %k, 1
  %kd = icmp eq i64 %knext, %size
  br i1 %kd, label %swapped, label %sw
swapped:
  br label %jloop
iend:
  %inext = add i64 %i, 1
  br label %iloop
gapend:
  %gapnext = lshr i64 %gap, 1
  br label %gapcheck
done:
  ret void
}
define ptr @bsearch(ptr %key, ptr %base, i64 %n, i64 %size, ptr %cmp) nounwind {
entry:
  br label %loop
loop:
  %lo = phi i64 [0, %entry], [%lo2, %step]
  %hi = phi i64 [%n, %entry], [%hi2, %step]
  %more = icmp ult i64 %lo, %hi
  br i1 %more, label %probe, label %missing
probe:
  %span = sub i64 %hi, %lo
  %half = lshr i64 %span, 1
  %mid = add i64 %lo, %half
  %off = mul i64 %mid, %size
  %p = getelementptr i8, ptr %base, i64 %off
  %c = call i32 %cmp(ptr %key, ptr %p)
  %found = icmp eq i32 %c, 0
  br i1 %found, label %hit, label %step
step:
  %less = icmp slt i32 %c, 0
  %midnext = add i64 %mid, 1
  %hi2 = select i1 %less, i64 %mid, i64 %hi
  %lo2 = select i1 %less, i64 %lo, i64 %midnext
  br label %loop
hit:
  ret ptr %p
missing:
  ret ptr null
}
"""

# the functions that the module imports that the host of wasm64 does not have
function wasm_missing_imports(mod::LLVM.Module)
    names = String[LLVM.name(f) for f in LLVM.functions(mod) if LLVM.isdeclaration(f) && !startswith(LLVM.name(f), "llvm.") && !isempty(collect(LLVM.uses(f)))]
    return sort!((host = host_functions(WebAssembly()); filter(n -> !(n in host) && !startswith(n, JS_IMPORT_PREFIX), names))) # (the page gives those of `@jsimport`)
end
### The collector on WebAssembly: roots


# The collector looks for what is in use on the stack of the machine, between the stack pointer and the base. A program for WebAssembly keeps values in locals, which are not in memory, so a
# pointer that a function holds only in a local, while a call that collects runs, would not be seen, and what it points to would be freed. So before each call that can reach a collection every
# pointer that is in use after the call is stored to a slot of the frame (a `volatile` store, which nothing removes: the slots are allocas, which stay in memory, and are on the stack that is looked at).
# The calls that can not reach a collection are not given any: a call graph says which can (the callers of the collector, and the calls of a function that is not known). Only pointers are
# stored (not integers), and not those of the stack or of the data of the program (it is looked at, as the roots).
function spill_gc_roots!(mod::LLVM.Module)
    collectors = [f for f in LLVM.functions(mod) if !LLVM.isdeclaration(f) && startswith(LLVM.name(f), "julia_collect_")]
    isempty(collectors) && return (calls = 0, stores = 0)
    defined = [f for f in LLVM.functions(mod) if !LLVM.isdeclaration(f)]
    skip(f) = startswith(LLVM.name(f), "__wasm_") || f in collectors
    # the functions that can reach a collection
    calls_in = Dict{Ptr{Cvoid}, Vector{LLVM.Function}}()   # callee => callers
    allocating = Set{Ptr{Cvoid}}(Ptr{Cvoid}(f.ref) for f in collectors)
    queue = LLVM.Function[]
    for f in defined, bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
        inst isa LLVM.CallInst || continue
        callee = LLVM.called_operand(inst)
        if callee isa LLVM.Function
            startswith(LLVM.name(callee), "llvm.") && continue
            push!(get!(Vector{LLVM.Function}, calls_in, Ptr{Cvoid}(callee.ref)), f)
        elseif !(callee isa LLVM.InlineAsm)
            Ptr{Cvoid}(f.ref) in allocating || (push!(allocating, Ptr{Cvoid}(f.ref)); push!(queue, f)) # (a call of a function that is not known)
        end
    end
    append!(queue, collectors)
    while !isempty(queue)
        callee = pop!(queue)
        for caller in get(calls_in, Ptr{Cvoid}(callee.ref), LLVM.Function[])
            Ptr{Cvoid}(caller.ref) in allocating && continue
            push!(allocating, Ptr{Cvoid}(caller.ref)); push!(queue, caller)
        end
    end
    total_calls = total_stores = 0
    for f in defined
        skip(f) && continue
        c, s = spill_function_roots!(f, allocating)
        total_calls += c; total_stores += s
    end
    return (calls = total_calls, stores = total_stores)
end

# whether a value is a pointer that can be one into the heap: not the address of something of the stack or of a global
function heap_pointer_candidate(v::LLVM.Value)
    LLVM.value_type(v) isa LLVM.PointerType || return false
    v isa LLVM.Constant && return false
    while true
        v isa LLVM.AllocaInst && return false
        v isa LLVM.Constant && return false
        if v isa LLVM.GetElementPtrInst || v isa LLVM.BitCastInst || v isa LLVM.AddrSpaceCastInst
            v = LLVM.operands(v)[1]
            continue
        end
        return true
    end
end

function spill_function_roots!(f::LLVM.Function, allocating::Set{Ptr{Cvoid}})
    blocks = collect(LLVM.blocks(f))
    index = Dict{Ptr{Cvoid}, Int}(Ptr{Cvoid}(bb.ref) => i for (i, bb) in enumerate(blocks))
    key(v) = Ptr{Cvoid}(v.ref)
    # the calls to spill at
    sites = Tuple{Int, Int, LLVM.CallInst}[]       # (block, position in it, the call)
    insts = [collect(LLVM.instructions(bb)) for bb in blocks]
    for (b, list) in enumerate(insts), (k, inst) in enumerate(list)
        inst isa LLVM.CallInst || continue
        callee = LLVM.called_operand(inst)
        if callee isa LLVM.Function
            startswith(LLVM.name(callee), "llvm.") && continue
            key(callee) in allocating || continue
        elseif callee isa LLVM.InlineAsm
            continue
        end
        push!(sites, (b, k, inst))
    end
    isempty(sites) && return (0, 0)
    # liveness of the pointers: what each block defines and uses, and what is alive at its end
    n = length(blocks)
    candidate = Dict{Ptr{Cvoid}, Bool}()
    is_candidate(v) = get!(() -> heap_pointer_candidate(v), candidate, key(v))
    defs = [Set{Ptr{Cvoid}}() for _ in 1:n]
    gen = [Set{Ptr{Cvoid}}() for _ in 1:n]
    edge = [Set{Ptr{Cvoid}}() for _ in 1:n]      # what the phis of the successors take from the block
    values = Dict{Ptr{Cvoid}, LLVM.Value}()
    for p in LLVM.parameters(f)
        values[key(p)] = p
    end
    for (b, list) in enumerate(insts), inst in list
        push!(defs[b], key(inst))
        values[key(inst)] = inst
    end
    for (b, list) in enumerate(insts), inst in list
        if inst isa LLVM.PHIInst
            for (v, from) in LLVM.incoming(inst)
                if (v isa LLVM.Argument || v isa LLVM.Instruction) && is_candidate(v)
                    push!(edge[index[key(from)]], key(v))
                    values[key(v)] = v
                end
            end
        else
            for v in LLVM.operands(inst)
                (v isa LLVM.Argument || v isa LLVM.Instruction) || continue
                is_candidate(v) || continue
                values[key(v)] = v
                key(v) in defs[b] || push!(gen[b], key(v))
            end
        end
    end
    succ = [Int[index[key(s)] for s in LLVM.successors(bb)] for bb in blocks]
    live_in = [Set{Ptr{Cvoid}}() for _ in 1:n]
    live_out = [Set{Ptr{Cvoid}}() for _ in 1:n]
    changed = true
    while changed
        changed = false
        for b in n:-1:1
            out = copy(edge[b])
            for s in succ[b]
                union!(out, live_in[s])
            end
            inn = union(gen[b], setdiff(out, defs[b]))
            if length(out) != length(live_out[b]) || length(inn) != length(live_in[b])
                changed = true
            end
            live_out[b] = out
            live_in[b] = inn
        end
    end
    # the slots, and the stores
    entry = first(blocks)
    slots = Dict{Ptr{Cvoid}, LLVM.AllocaInst}()
    stores = 0
    LLVM.@dispose builder = LLVM.IRBuilder() begin
        for (b, k, call) in sites
            list = insts[b]
            live = copy(live_out[b])
            defined_from = Set{Ptr{Cvoid}}(key(i) for i in list[k:end])
            for inst in list[k+1:end]
                inst isa LLVM.PHIInst && continue
                for v in LLVM.operands(inst)
                    (v isa LLVM.Argument || v isa LLVM.Instruction) && is_candidate(v) && push!(live, key(v))
                end
            end
            for id in live
                id in defined_from && continue
                v = values[id]
                slot = get!(slots, id) do
                    LLVM.position!(builder, LLVM.before(first(LLVM.instructions(entry))))
                    LLVM.alloca!(builder, LLVM.PointerType(), "root")
                end
                LLVM.position!(builder, LLVM.before(call))
                st = LLVM.store!(builder, v, slot)
                LLVM.volatile!(st, true)
                stores += 1
            end
        end
    end
    return (length(sites), stores)
end

# `fma` of `Float64` and `Float32` for a module that is made with the relaxed SIMD of WebAssembly: there is no instruction for one value, so the call is the one of `relaxed_madd` on a vector of the one value
# repeated, and its first element. (Where an engine fuses it, which the engines of all the machines of today do, it is `fma`: where it does not, it is `x * y + z`, which is not what `fma` is.)
# `fma` of the vectors that the vectorizer makes of those (`llvm.fma.v2f64` and `llvm.fma.v4f32`) is `relaxed_madd` itself: the code generator would otherwise make a call of `fma` for each element, which is in JavaScript.
function lower_fma!(mod::LLVM.Module)
    LLVM.context!(LLVM.context(mod)) do
        for (name, T, lanes, scalar) in (("llvm.fma.f64", LLVM.DoubleType(), 2, true), ("llvm.fma.f32", LLVM.FloatType(), 4, true),
                                         ("llvm.fma.v2f64", LLVM.DoubleType(), 2, false), ("llvm.fma.v4f32", LLVM.FloatType(), 4, false))
            haskey(LLVM.functions(mod), name) || continue
            fma = LLVM.functions(mod)[name]
            calls = [LLVM.user(u) for u in LLVM.uses(fma) if LLVM.user(u) isa LLVM.CallInst]
            isempty(calls) && continue
            vector = LLVM.VectorType(T, lanes)
            madd = LLVM.Function(mod, LLVM.Intrinsic("llvm.wasm.relaxed.madd"), [vector])
            LLVM.@dispose builder = LLVM.IRBuilder() begin
                for call in calls
                    LLVM.position!(builder, LLVM.before(call))
                    a, b, c = LLVM.operands(call)[1:3]
                    function splat(v)
                        r = LLVM.UndefValue(vector)
                        for i in 0:lanes-1
                            r = LLVM.insert_element!(builder, r, v, LLVM.ConstantInt(Int32(i)))
                        end
                        return r
                    end
                    if scalar
                        r = LLVM.call!(builder, LLVM.function_type(madd), madd, [splat(a), splat(b), splat(c)])
                        LLVM.replace_uses!(call, LLVM.extract_element!(builder, r, LLVM.ConstantInt(Int32(0))))
                    else
                        LLVM.replace_uses!(call, LLVM.call!(builder, LLVM.function_type(madd), madd, [a, b, c]))
                    end
                    LLVM.erase!(call)
                end
            end
        end
    end
    return mod
end

# The stubs of `ccall` (`jlplt_name`) of some versions of Julia end in a `musttail` call, which the code generator for WebAssembly only makes with the feature `tail-call`, which the module does not ask of the engine
# (a `tail` call is a hint that it can leave out, and a `musttail` one is a promise that the caller's frame is gone, which only matters to a program that makes calls so deep that it needs it). A plain call has the same result.
function clear_musttail!(mod::LLVM.Module)
    for f in LLVM.functions(mod), bb in LLVM.blocks(f), inst in LLVM.instructions(bb)
        inst isa LLVM.CallInst || continue
        LLVM.API.LLVMGetTailCallKind(inst) == LLVM.API.LLVMTailCallKindMustTail && LLVM.API.LLVMSetTailCallKind(inst, LLVM.API.LLVMTailCallKindNone)
    end
    return mod
end

# what is done to the module of a program for wasm64 before its code is made
function prepare_wasm_module!(mod::LLVM.Module, features::AbstractString = default_features(WebAssembly()))
    clear_musttail!(mod)
    devirtualize_ccall_slots!(mod)
    relaxed_fma_requested() && lower_fma!(mod)
    spilled = haskey(ENV, "STATIC_RUNTIME_WASM_NO_SPILL") ? (calls = 0, stores = 0) : spill_gc_roots!(mod) # (the switch is for measuring what the stores cost: a program that has the collector and no stores is not safe)
    haskey(ENV, "STATIC_RUNTIME_TRACE") && spilled.calls > 0 && println(stderr, "[static-runtime] roots of the collector: ", spilled.stores, " stores before ", spilled.calls, " calls")
    # (the code generator for WebAssembly looks at the features of each function, and not only at those of the target machine: `setjmp` needs exception handling)
    for f in LLVM.functions(mod)
        LLVM.isdeclaration(f) && continue
        push!(LLVM.function_attributes(f), LLVM.StringAttribute("target-features", String(features)))
    end
    missing_imports = wasm_missing_imports(mod)
    if !isempty(missing_imports) && haskey(ENV, "STATIC_RUNTIME_CROSS_WHY") # (`STATIC_RUNTIME_CROSS_WHY=1`: what in the program uses what the host does not have)
        function callers(f, depth)
            names = String[]
            for u in LLVM.uses(f)
                inst = LLVM.user(u)
                inst isa LLVM.Instruction || continue
                parent = LLVM.parent(LLVM.parent(inst))
                push!(names, LLVM.name(parent))
                depth > 1 && append!(names, callers(parent, depth - 1))
            end
            return unique!(names)
        end
        for n in missing_imports
            println("[static] ", n, " is called from ", join(first(callers(LLVM.functions(mod)[n], 3), 12), ", "))
        end
    end
    isempty(missing_imports) || throw(ArgumentError(string("the program uses ", join(("`$n`" for n in missing_imports), ", "), ", which the host of a program for WebAssembly does not have (`STATIC_RUNTIME_CROSS_WHY=1` says where they are called from; the host is src/runtime/wasm/core.js)")))
    return mod
end

# what the program does first in `main` on WebAssembly, if it has a collector: the collector looks at the stack from where it is to where it was when the program started, which is the top of the stack of the module
function wasm_stack_top_prologue(builder, mod::LLVM.Module)
    haskey(LLVM.globals(mod), "_static_wasm_stack_top") || return
    stacksave = haskey(LLVM.functions(mod), "llvm.stacksave.p0") ? LLVM.functions(mod)["llvm.stacksave.p0"] :
                LLVM.Function(mod, "llvm.stacksave.p0", LLVM.FunctionType(LLVM.PointerType(), LLVM.LLVMType[]))
    sp = LLVM.call!(builder, LLVM.function_type(stacksave), stacksave)
    LLVM.alignment!(LLVM.store!(builder, sp, LLVM.globals(mod)["_static_wasm_stack_top"]), 8)
    return
end

extra_objects(target::Target{WebAssembly}, path, filename) = [emit_wasm_runtime_object(target, joinpath(path, "$filename.runtime.$(target.triple).o"))]

before_link(::Target{WebAssembly}) = wasm_code_generator_options()

# the number of threads that the flags of the link of a target say (see `wasm_thread_flags`), 0 for a program that has none
wasm_nthreads(target::Target{WebAssembly}) = (m = match(r"static_nthreads_(\d+)", string(target.static.toolchain.flags)); m === nothing ? 0 : parse(Int, m[1]))

function after_link(target::Target{WebAssembly}, exe; optimize::Bool = false)
    optimize && wasm_opt!(exe)
    write_wasm_hosts(exe; nthreads = wasm_nthreads(target))
end

# `wasm-opt` of Binaryen (`Binaryen_jll`), which optimizes the module once more (`optimize = true`). `STATIC_RUNTIME_WASM_OPT` is another one (a program, or its path), such as a newer one.
# It runs `-O1` and not `-O2`: the module is a fifth smaller with either, but `-O2` propagates the constants of vectors into the loops (`precompute-propagate`, and inlining, which makes more of them), where the engine
# makes each of them again in every iteration (about 1.7 times as long for a loop of `exp`), and `-O1` made the program of binary trees 13% faster where `-O2` did not.
# It is given the features that the code generator uses, and the module that it writes replaces the one that was linked only if it ran, so that a failure leaves the program that works.
function wasm_opt_command()
    cmd = get(ENV, "STATIC_RUNTIME_WASM_OPT", "")
    isempty(cmd) && return Binaryen_jll.wasmopt()
    path = Sys.which(cmd)
    return path === nothing ? nothing : `$path`
end

function wasm_opt!(wasm::AbstractString; command = wasm_opt_command())
    if command === nothing
        @warn "`optimize = true` has `wasm-opt` of Binaryen optimize the module, and `STATIC_RUNTIME_WASM_OPT` is not a program that there is. The module is as it was linked."
        return wasm
    end
    optimized = wasm * ".opt"
    try
        run(`$command -O1 --enable-memory64 --enable-simd --enable-relaxed-simd --enable-bulk-memory --enable-sign-ext --enable-nontrapping-float-to-int --enable-mutable-globals --enable-exception-handling --enable-multivalue --enable-reference-types -o $optimized $wasm`)
        mv(optimized, wasm; force = true)
    catch err
        @warn "`wasm-opt` failed, and the module is as it was linked" exception = err
    finally
        rm(optimized; force = true)
    end
    return wasm
end
