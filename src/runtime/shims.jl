# The runtime that compiled code links to, written in LLVM IR (`RUNTIME_SHIM_IR`): the functions of libjulia that the
# code that Julia generates calls (allocation of strings and boxes, `jl_f_*` builtins, exceptions, ...), and the lists
# of the functions that it may call without them (the C library and the math library) or that are replaced
# (`LIBJULIA_ALIASES`). A program is linked with the part of this that it uses (see `link_runtime!`).

# The dummy task of a thread, in words: the fields before `scope`'s place in the pointer that compiled code is given (`julia.get_pgcstack` points into the middle of it, 49 words in), the pointer to `nothing`, the
# rest of the task, `ptls`, what follows it, and the 48 words of the lanes of the wide generator (`wide_rng`, see overrides/wide_rng.jl), which only that has
const DUMMY_TASK_WORDS = (before = 49, nothing_pointer = 1, task = 16, ptls = 1, after = 61, lanes = 48)
const DUMMY_TASK_TYPE = "{ [$(DUMMY_TASK_WORDS.before) x i64], ptr, [$(DUMMY_TASK_WORDS.task) x i64], i64, [$(DUMMY_TASK_WORDS.after) x i64], [$(DUMMY_TASK_WORDS.lanes) x i64] }"

const RUNTIME_SHIM_IR = raw"""
declare ptr @malloc(i64)
declare ptr @calloc(i64, i64)
declare void @exit(i32)
declare i64 @strlen(ptr)
declare i64 @write(i32, ptr, i64)
declare i32 @fflush(ptr)
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1)
declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1)

@_static_oom_msg = private unnamed_addr constant [20 x i8] c"Out of memory error\00"
@_static_newline = private unnamed_addr constant [1 x i8] c"\0A"

; What a program says when it stops (the message and a line break, to the standard error: not to the standard output, which
; is the data of the program): what it has written to the standard output is flushed first, so that the two are in
; the order that they happened in when they go to the same place.
define linkonce_odr void @static_errputs(ptr %msg) {
  %f = call i32 @fflush(ptr null)
  %n = call i64 @strlen(ptr %msg)
  %w = call i64 @write(i32 2, ptr %msg, i64 %n)
  %w2 = call i64 @write(i32 2, ptr @_static_newline, i64 1)
  ret void
}
; a zeroed dummy task: `julia.get_pgcstack` points into the middle of it, since compiled code
; addresses the task and its fields relative to that pointer
; (the field of the task that has the current scope, 120 bytes before it (152 in Julia 1.14.0-alpha2), is `nothing`, the object that the program has (see `link_runtime!`): the
; values of a `ScopedValue` are not set, as it is in a task that none has set one in)
@static_jl_nothing = external hidden global i8
; (the field of the task that has its thread state, `ptls`, 16 bytes after the pointer that `julia.get_pgcstack` gives, is a zeroed dummy of its own: code that was not inlined with the shims, as that of a derivative
; that Enzyme makes is, polls with `julia.safepoint` by reading `ptls->safepoint`, and a null `ptls` would be a crash. The shim for the poll does nothing with what it reads)
@_static_ptls = internal {{THREAD_LOCAL}}global [64 x i64] zeroinitializer, align 16
; (the 48 words after the rest are the lanes of `wide_rng`, at a fixed place after the task: see overrides/wide_rng.jl)
@_static_task = internal {{THREAD_LOCAL}}global {{TASK_TYPE}} { [49 x i64] zeroinitializer, ptr getelementptr inbounds (i8, ptr @static_jl_nothing, i64 16), [16 x i64] zeroinitializer, {{PTLS_INITIAL}}, [61 x i64] zeroinitializer, [48 x i64] zeroinitializer }, align 16

define internal void @_static_oom() noreturn {
  call void @static_errputs(ptr @_static_oom_msg)
  call void @exit(i32 1)
  unreachable
}

; Objects have a header of 16 bytes before them, as in Julia: the type tag, in the 8 bytes before the
; object (which compiled code may write: see `julia.gc_alloc_bytes` below), and padding, so that the
; object is aligned to 16 bytes. The heap (`heap.jl`), written in Julia, is linked in (see `link_heap!`), and
; has the function that allocates, with the kind of the object: 0 if it may hold references to other objects,
; and 1 if it can't (a string, an array of numbers, a boxed number), which the collector doesn't look inside.
declare ptr @static_alloc(i64, i64)

define linkonce_odr ptr @gpu_gc_pool_alloc(i64 %sz) {
  %p = call ptr @static_alloc(i64 %sz, i64 0)
  ret ptr %p
}

define linkonce_odr ptr @gpu_gc_pool_alloc_atomic(i64 %sz) {
  %p = call ptr @static_alloc(i64 %sz, i64 1)
  ret ptr %p
}

; Julia 1.14: allocation of an object of a known size, with the type tag as the last argument. The tag is written here, at `obj - 8`: the code of 1.14.0-beta1 wrote it after the call (and still does,
; the same value), and the code of beta2 does not, as it leaves that to the lowering of this call (an object without a tag was `typeof` zero: the copy of a `Vector`, which reads the layout of the type of
; the memory, crashed)
define linkonce_odr ptr @"julia.gc_alloc_bytes"(ptr %ptls, i64 %sz, i64 %ty) {
  %p = call ptr @gpu_gc_pool_alloc(i64 %sz)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 %ty, ptr %tagslot, align 8
  ret ptr %p
}

; non-isbits allocations are permitted (and leaked) rather than flagged
define linkonce_odr void @gpu_unsupported_allocation(ptr %name) {
  ret void
}

; The sizes below are checked against what could be allocated at all (a length that is negative, as a number of bytes, is a very large one):
; without it, adding the header to it wraps around, and the object is small, and what is then written to it is not.
; Memory{T} (Julia 1.11+): { length, data pointer } header followed by inline data.
; The caller fills in the length. Zeroed, as Julia does for pointer-containing memory.
define linkonce_odr ptr @jl_alloc_genericmemory_unchecked(ptr %ptls, i64 %nbytes, ptr %ty) {
  %toobig = icmp ugt i64 %nbytes, 4611686018427387903
  br i1 %toobig, label %oom, label %ok
oom:
  call void @_static_oom()
  unreachable
ok:
  %total = add i64 %nbytes, 16
  %obj = call ptr @gpu_gc_pool_alloc(i64 %total)
  %tagslot = getelementptr inbounds i8, ptr %obj, i64 -8
  %tag = ptrtoint ptr %ty to i64
  store i64 %tag, ptr %tagslot, align 8
  %data = getelementptr inbounds i8, ptr %obj, i64 16
  %slot = getelementptr inbounds i8, ptr %obj, i64 8
  store ptr %data, ptr %slot, align 8
  ret ptr %obj
}

; The same for the memory of elements that are not references (`jl_alloc_genericmemory_atomic`, which calls to the above are
; made for by `classify_allocations!`), which the collector doesn't look inside
define linkonce_odr ptr @jl_alloc_genericmemory_atomic(ptr %ptls, i64 %nbytes, ptr %ty) {
  %toobig = icmp ugt i64 %nbytes, 4611686018427387903
  br i1 %toobig, label %oom, label %ok
oom:
  call void @_static_oom()
  unreachable
ok:
  %total = add i64 %nbytes, 16
  %obj = call ptr @gpu_gc_pool_alloc_atomic(i64 %total)
  %tagslot = getelementptr inbounds i8, ptr %obj, i64 -8
  %tag = ptrtoint ptr %ty to i64
  store i64 %tag, ptr %tagslot, align 8
  %data = getelementptr inbounds i8, ptr %obj, i64 16
  %slot = getelementptr inbounds i8, ptr %obj, i64 8
  store ptr %data, ptr %slot, align 8
  ret ptr %obj
}

; `===` of two objects that are not the same one and are not compared inline, of the same type (`dtag` is its type
; tag): a `String`, a boxed number, and an immutable struct or tuple (egal to another with the same contents). The
; type of a struct says how to compare it in the memory before its `layout` (see `egal_plan`): a number of operations
; (negative for a mutable type, which is egal only to itself), each of 16 bytes: a kind (0: the bytes at an offset
; are the same, 1: the objects that the field at the offset refers to are egal, 2: not supported), the offset, and
; the number of bytes. Two types that are not the same object are not egal if they are `DataType`s (a mutable type is egal only to itself, as `Symbol`s are); other objects (a `UnionAll`, a `Union`, `svec`s, ...) are not supported: it reports and exits, rather than being wrong.
declare i32 @memcmp(ptr, ptr, i64)
@_static_egal_msg = private unnamed_addr constant [75 x i8] c"=== of objects of this type is not supported in standalone binaries (egal)\00"
define linkonce_odr i32 @jl_egal__unboxed(ptr %a, ptr %b, i64 %dtag0) {
entry:
  %same = icmp eq ptr %a, %b
  br i1 %same, label %yes, label %check
check:
  %dtag = and i64 %dtag0, -16
  %issymbol = icmp eq i64 %dtag, {{TAG_SYMBOL}}
  %isbool = icmp eq i64 %dtag, {{TAG_BOOL}}
  %isnothing = icmp eq i64 %dtag, {{TAG_NOTHING}}
  %isdatatype = icmp eq i64 %dtag, {{TAG_DATATYPE}}
  %singleton0 = or i1 %issymbol, %isbool
  %singleton1 = or i1 %singleton0, %isnothing
  %singleton = or i1 %singleton1, %isdatatype
  br i1 %singleton, label %no, label %checkstring
checkstring:
  %isstring = icmp eq i64 %dtag, {{TAG_STRING}}
  br i1 %isstring, label %string, label %numbers
string:
  %la = load i64, ptr %a, align 8
  %lb = load i64, ptr %b, align 8
  %leq = icmp eq i64 %la, %lb
  br i1 %leq, label %compare, label %no
compare:
  %da = getelementptr inbounds i8, ptr %a, i64 8
  %db = getelementptr inbounds i8, ptr %b, i64 8
  %r = call i32 @memcmp(ptr %da, ptr %db, i64 %la)
  %zero = icmp eq i32 %r, 0
  %result = zext i1 %zero to i32
  ret i32 %result
numbers:
  %i8a = icmp eq i64 %dtag, {{TAG_INT8}}
  %i8b = icmp eq i64 %dtag, {{TAG_UINT8}}
  %i16a = icmp eq i64 %dtag, {{TAG_INT16}}
  %i16b = icmp eq i64 %dtag, {{TAG_UINT16}}
  %i32a = icmp eq i64 %dtag, {{TAG_INT32}}
  %i32b = icmp eq i64 %dtag, {{TAG_UINT32}}
  %i32c = icmp eq i64 %dtag, {{TAG_CHAR}}
  %i32d = icmp eq i64 %dtag, {{TAG_FLOAT32}}
  %i64a = icmp eq i64 %dtag, {{TAG_INT64}}
  %i64b = icmp eq i64 %dtag, {{TAG_UINT64}}
  %i64c = icmp eq i64 %dtag, {{TAG_FLOAT64}}
  %c1 = or i1 %i8a, %i8b
  %c2 = or i1 %i16a, %i16b
  %c4a = or i1 %i32a, %i32b
  %c4b = or i1 %c4a, %i32c
  %c4 = or i1 %c4b, %i32d
  %c8a = or i1 %i64a, %i64b
  %c8 = or i1 %c8a, %i64c
  %s8 = select i1 %c8, i64 8, i64 0
  %s4 = select i1 %c4, i64 4, i64 %s8
  %s2 = select i1 %c2, i64 2, i64 %s4
  %nbytes = select i1 %c1, i64 1, i64 %s2
  %isnumber = icmp ne i64 %nbytes, 0
  br i1 %isnumber, label %number, label %other
number:
  %nr = call i32 @memcmp(ptr %a, ptr %b, i64 %nbytes)
  %nz = icmp eq i32 %nr, 0
  %nresult = zext i1 %nz to i32
  ret i32 %nresult
other:
  %small = icmp ult i64 %dtag, 1024
  br i1 %small, label %unsupported, label %datatype
datatype:
  %dt = inttoptr i64 %dtag to ptr
  %lp = getelementptr inbounds i8, ptr %dt, i64 {{LAYOUT_OFFSET}}
  %layout = load ptr, ptr %lp, align 8
  %nolayout = icmp eq ptr %layout, null
  br i1 %nolayout, label %unsupported, label %plan
plan:
  %hp = getelementptr inbounds i8, ptr %layout, i64 -8
  %n = load i64, ptr %hp, align 8
  %mutable = icmp slt i64 %n, 0
  br i1 %mutable, label %no, label %plan_ops
plan_ops:
  %opbytes = shl i64 %n, 4
  %opoffset = sub i64 -8, %opbytes
  %ops = getelementptr inbounds i8, ptr %layout, i64 %opoffset
  br label %loop
loop:
  %i = phi i64 [ 0, %plan_ops ], [ %inext, %next ]
  %done = icmp eq i64 %i, %n
  br i1 %done, label %yes, label %op
op:
  %o = shl i64 %i, 4
  %opp = getelementptr inbounds i8, ptr %ops, i64 %o
  %kind = load i32, ptr %opp, align 4
  %offp = getelementptr inbounds i8, ptr %opp, i64 4
  %off32 = load i32, ptr %offp, align 4
  %off = zext i32 %off32 to i64
  %szp = getelementptr inbounds i8, ptr %opp, i64 8
  %sz32 = load i32, ptr %szp, align 4
  %sz = zext i32 %sz32 to i64
  %pa = getelementptr inbounds i8, ptr %a, i64 %off
  %pb = getelementptr inbounds i8, ptr %b, i64 %off
  %ismem = icmp eq i32 %kind, 0
  br i1 %ismem, label %memop, label %notmem
memop:
  %mr = call i32 @memcmp(ptr %pa, ptr %pb, i64 %sz)
  %meq = icmp eq i32 %mr, 0
  br i1 %meq, label %next, label %no
notmem:
  %isref = icmp eq i32 %kind, 1
  br i1 %isref, label %refop, label %unsupported
refop:
  %ra = load ptr, ptr %pa, align 8
  %rb = load ptr, ptr %pb, align 8
  %sameref = icmp eq ptr %ra, %rb
  br i1 %sameref, label %next, label %refs
refs:
  %anull = icmp eq ptr %ra, null
  %bnull = icmp eq ptr %rb, null
  %eithernull = or i1 %anull, %bnull
  br i1 %eithernull, label %no, label %reftags
reftags:
  %tpa = getelementptr inbounds i8, ptr %ra, i64 -8
  %tpb = getelementptr inbounds i8, ptr %rb, i64 -8
  %ta0 = load i64, ptr %tpa, align 8
  %tb0 = load i64, ptr %tpb, align 8
  %ta = and i64 %ta0, -16
  %tb = and i64 %tb0, -16
  %sametype = icmp eq i64 %ta, %tb
  br i1 %sametype, label %recurse, label %no
recurse:
  %rr = call i32 @jl_egal__unboxed(ptr %ra, ptr %rb, i64 %ta)
  %rok = icmp ne i32 %rr, 0
  br i1 %rok, label %next, label %no
next:
  %inext = add i64 %i, 1
  br label %loop
unsupported:
  call void @static_errputs(ptr @_static_egal_msg)
  call void @exit(i32 1)
  unreachable
yes:
  ret i32 1
no:
  ret i32 0
}

define linkonce_odr void @jl_argument_error(ptr %msg) noreturn {
  call void @static_errputs(ptr %msg)
  call void @exit(i32 1)
  unreachable
}

; boxed primitives
define linkonce_odr ptr @ijl_box_int64(i64 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_INT64}}, ptr %tagslot, align 8
  store i64 %v, ptr %p, align 8
  ret ptr %p
}
define linkonce_odr ptr @ijl_box_uint64(i64 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_UINT64}}, ptr %tagslot, align 8
  store i64 %v, ptr %p, align 8
  ret ptr %p
}
define linkonce_odr ptr @ijl_box_int32(i32 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_INT32}}, ptr %tagslot, align 8
  store i32 %v, ptr %p, align 4
  ret ptr %p
}
define linkonce_odr ptr @ijl_box_uint32(i32 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_UINT32}}, ptr %tagslot, align 8
  store i32 %v, ptr %p, align 4
  ret ptr %p
}

define linkonce_odr ptr @ijl_box_int8(i8 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_INT8}}, ptr %tagslot, align 8
  store i8 %v, ptr %p, align 1
  ret ptr %p
}
define linkonce_odr ptr @ijl_box_uint8(i8 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_UINT8}}, ptr %tagslot, align 8
  store i8 %v, ptr %p, align 1
  ret ptr %p
}
define linkonce_odr ptr @ijl_box_int16(i16 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_INT16}}, ptr %tagslot, align 8
  store i16 %v, ptr %p, align 2
  ret ptr %p
}
define linkonce_odr ptr @ijl_box_uint16(i16 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_UINT16}}, ptr %tagslot, align 8
  store i16 %v, ptr %p, align 2
  ret ptr %p
}
define linkonce_odr ptr @ijl_box_float32(float %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_FLOAT32}}, ptr %tagslot, align 8
  store float %v, ptr %p, align 4
  ret ptr %p
}
define linkonce_odr ptr @ijl_box_float64(double %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_FLOAT64}}, ptr %tagslot, align 8
  store double %v, ptr %p, align 8
  ret ptr %p
}

define linkonce_odr ptr @ijl_box_char(i32 %v) {
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 8)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_CHAR}}, ptr %tagslot, align 8
  store i32 %v, ptr %p, align 4
  ret ptr %p
}

; String (Julia 1.11+): { length, data..., NUL }
define linkonce_odr ptr @ijl_alloc_string(i64 %n) {
  %toobig = icmp ugt i64 %n, 4611686018427387903
  br i1 %toobig, label %oom, label %ok
oom:
  call void @_static_oom()
  unreachable
ok:
  %total = add i64 %n, 9
  %p = call ptr @gpu_gc_pool_alloc_atomic(i64 %total)
  %tagslot = getelementptr inbounds i8, ptr %p, i64 -8
  store i64 {{TAG_STRING}}, ptr %tagslot, align 8
  store i64 %n, ptr %p, align 8
  %data = getelementptr inbounds i8, ptr %p, i64 8
  %nul = getelementptr inbounds i8, ptr %data, i64 %n
  store i8 0, ptr %nul, align 1
  ret ptr %p
}

; a String with a copy of `n` bytes at `p`
define linkonce_odr ptr @ijl_pchar_to_string(ptr %p, i64 %n) {
  %s = call ptr @ijl_alloc_string(i64 %n)
  %d = getelementptr inbounds i8, ptr %s, i64 8
  call void @llvm.memcpy.p0.p0.i64(ptr %d, ptr %p, i64 %n, i1 false)
  ret ptr %s
}

define linkonce_odr ptr @jl_pchar_to_string(ptr %p, i64 %n) {
  %s = call ptr @ijl_pchar_to_string(ptr %p, i64 %n)
  ret ptr %s
}

; a String with a copy of the C string at `p`
define linkonce_odr ptr @ijl_cstr_to_string(ptr %p) {
  %n = call i64 @strlen(ptr %p)
  %s = call ptr @ijl_pchar_to_string(ptr %p, i64 %n)
  ret ptr %s
}

; A finalizer that is a C function (`BigInt` has one, to free what GMP allocated): the heap has it called with the object when
; a collection finds that nothing refers to the object (see `heap.jl`). (A finalizer that is a Julia function is not this: see `overrides/gc.jl`.)
define linkonce_odr void @ijl_gc_add_ptr_finalizer(ptr %ptls, ptr %obj, ptr %f) {
  %fi = ptrtoint ptr %f to i64
  %oi = ptrtoint ptr %obj to i64
  %r1 = call ptr @static_alloc(i64 -7, i64 %fi)
  %r2 = call ptr @static_alloc(i64 -8, i64 %oi)
  ret void
}

; (nothing is waiting to be run: finalizers are run by the collection)
define linkonce_odr i32 @jl_gc_have_pending_finalizers() {
  ret i32 0
}

define linkonce_odr void @jl_gc_run_pending_finalizers(ptr %ptls) {
  ret void
}

; A region in which the thread lets the collector run while C code runs (HiGHS calls its solver in one): a program has one thread, and its collector runs
; when it allocates, so there is nothing to do; the state that is given back is that of a thread that was not in such a region.
define linkonce_odr i8 @jl_gc_safe_enter() {
  ret i8 0
}

define linkonce_odr void @jl_gc_safe_leave(i8 %state) {
  ret void
}

; (what `OncePerProcess` and `OncePerThread` tell the precompiler about the fields that they set: a hint for a package image, and nothing when the program runs)
define linkonce_odr void @jl_set_precompile_field_replace(ptr %obj, ptr %field, ptr %value) {
  ret void
}

define linkonce_odr ptr @jl_cstr_to_string(ptr %p) {
  %s = call ptr @ijl_cstr_to_string(ptr %p)
  ret ptr %s
}

; a Memory of the type `%ty` over data that the program does not own (`unsafe_wrap`): the data is not freed with it, whatever `own` says
define linkonce_odr ptr @ijl_ptr_to_genericmemory(ptr %ty, ptr %data, i64 %n, i32 %own) {
  %m = call ptr @gpu_gc_pool_alloc(i64 16)
  %tagslot = getelementptr inbounds i8, ptr %m, i64 -8
  %tag = ptrtoint ptr %ty to i64
  store i64 %tag, ptr %tagslot, align 8
  store i64 %n, ptr %m, align 8
  %slot = getelementptr inbounds i8, ptr %m, i64 8
  store ptr %data, ptr %slot, align 8
  ret ptr %m
}

define linkonce_odr ptr @jl_ptr_to_genericmemory(ptr %ty, ptr %data, i64 %n, i32 %own) {
  %m = call ptr @ijl_ptr_to_genericmemory(ptr %ty, ptr %data, i64 %n, i32 %own)
  ret ptr %m
}

; a Memory{UInt8} aliasing the data of a String
define linkonce_odr ptr @jl_string_to_genericmemory(ptr %s) {
  %m = call ptr @gpu_gc_pool_alloc(i64 16)
  %tagslot = getelementptr inbounds i8, ptr %m, i64 -8
  store i64 {{TAG_MEMORY_UINT8}}, ptr %tagslot, align 8
  %len = load i64, ptr %s, align 8
  store i64 %len, ptr %m, align 8
  %d = getelementptr inbounds i8, ptr %s, i64 8
  %slot = getelementptr inbounds i8, ptr %m, i64 8
  store ptr %d, ptr %slot, align 8
  ret ptr %m
}

; a String with the first %n bytes of a Memory{UInt8}
define linkonce_odr ptr @jl_genericmemory_to_string(ptr %m, i64 %n) {
  %s = call ptr @ijl_alloc_string(i64 %n)
  %sd = getelementptr inbounds i8, ptr %s, i64 8
  %slot = getelementptr inbounds i8, ptr %m, i64 8
  %src = load ptr, ptr %slot, align 8
  call void @llvm.memcpy.p0.p0.i64(ptr %sd, ptr %src, i64 %n, i1 false)
  ret ptr %s
}

; only reached for elements that are not `isbits`: references (pointer-sized), structs that contain references, stored
; inline, and unions of types that are `isbits` (`Union{Int,Float64}`). The size of an element and the flags of the
; memory are in the layout of its type (its first field), which is there when the code has what it needs of the types for
; `===` (see `egal_layout!`: it is for this as well). A memory of such a union has, after the elements, a byte for each
; that says its type, and what is given for the places in it (`%dd`, `%sd`) are the numbers of the elements, not
; addresses (`jl_genericmemory_copyto` of Julia's `genericmemory.c`)
define linkonce_odr void @jl_genericmemory_copyto(ptr %dm, ptr %dd, ptr %sm, ptr %sd, i64 %n) {
  %tagp = getelementptr inbounds i8, ptr %dm, i64 -8
  %tag = load i64, ptr %tagp, align 8
  %dtag = and i64 %tag, -16
  %dt = inttoptr i64 %dtag to ptr
  %lp = getelementptr inbounds i8, ptr %dt, i64 {{LAYOUT_OFFSET}}
  %layout = load ptr, ptr %lp, align 8
  %elsz32 = load i32, ptr %layout, align 4
  %elsz = zext i32 %elsz32 to i64
  %bytes = mul i64 %n, %elsz
  %flagsp = getelementptr inbounds i8, ptr %layout, i64 18
  %flags = load i16, ptr %flagsp, align 2
  %unionbit = and i16 %flags, 16
  %isunion = icmp ne i16 %unionbit, 0
  br i1 %isunion, label %union, label %plain
plain:
  call void @llvm.memmove.p0.p0.i64(ptr %dd, ptr %sd, i64 %bytes, i1 false)
  ret void
union:
  %di = ptrtoint ptr %dd to i64
  %si = ptrtoint ptr %sd to i64
  %dlen = load i64, ptr %dm, align 8
  %slen = load i64, ptr %sm, align 8
  %dslot = getelementptr inbounds i8, ptr %dm, i64 8
  %sslot = getelementptr inbounds i8, ptr %sm, i64 8
  %ddata = load ptr, ptr %dslot, align 8
  %sdata = load ptr, ptr %sslot, align 8
  %doff = mul i64 %di, %elsz
  %soff = mul i64 %si, %elsz
  %dest = getelementptr inbounds i8, ptr %ddata, i64 %doff
  %src = getelementptr inbounds i8, ptr %sdata, i64 %soff
  call void @llvm.memmove.p0.p0.i64(ptr %dest, ptr %src, i64 %bytes, i1 false)
  %dall = mul i64 %dlen, %elsz
  %sall = mul i64 %slen, %elsz
  %dsel0 = getelementptr inbounds i8, ptr %ddata, i64 %dall
  %ssel0 = getelementptr inbounds i8, ptr %sdata, i64 %sall
  %dsel = getelementptr inbounds i8, ptr %dsel0, i64 %di
  %ssel = getelementptr inbounds i8, ptr %ssel0, i64 %si
  call void @llvm.memmove.p0.p0.i64(ptr %dsel, ptr %ssel, i64 %n, i1 false)
  ret void
}

; a `Task`, zero, of `%sz` bytes (the fields that Julia can see: `new` of `Task` is refused, as it has fields that only the runtime of Julia writes): the heap gives it zeroed, and it has the tag of the type (a small one, like
; those of the types that Julia has the tags of in a table, which is what `isa Task` compares)
define linkonce_odr ptr @static_new_task(i64 %sz) {
  %obj = call ptr @gpu_gc_pool_alloc(i64 %sz)
  %tagslot = getelementptr inbounds i8, ptr %obj, i64 -8
  store i64 {{TAG_TASK}}, ptr %tagslot, align 8
  ret ptr %obj
}

; an object of a type that Julia makes with libuv or other code of the runtime in its constructor (`Timer`): zero, of `%sz` bytes, with the type `%ty` (as the memory above has its type), for the code of this
; package that sets its fields
define linkonce_odr ptr @static_new_object(ptr %ty, i64 %sz) {
  %obj = call ptr @gpu_gc_pool_alloc(i64 %sz)
  %tagslot = getelementptr inbounds i8, ptr %obj, i64 -8
  %tag = ptrtoint ptr %ty to i64
  store i64 %tag, ptr %tagslot, align 8
  ret ptr %obj
}

; a task starts to run with no exception of its own: what is returned is given back to `static_excstack_leave` when it ends
define linkonce_odr i64 @static_excstack_enter() {
  %old = load i64, ptr @_static_excbase, align 8
  %n = load i64, ptr @_static_nexc, align 8
  store i64 %n, ptr @_static_excbase, align 8
  ret i64 %old
}

define linkonce_odr void @static_excstack_leave(i64 %old) {
  store i64 %old, ptr @_static_excbase, align 8
  ret void
}

; ---- tasks that have a stack of their own: what a switch keeps of the task that it leaves, and puts back for the one that it goes on with ----
; The state of a task that is not the runtime's is its handlers (`try` blocks that it is in, and the scope that it had at each), the exceptions that it is handling, how many of those are not its own,
; and the scope that it has now (the field of the dummy task: see above). `static_task_words` is how many words `static_task_save` writes, for the state as it is now.
define linkonce_odr i64 @static_task_words() {
  %nh = load i64, ptr @_static_nhandlers, align 8
  %ne = load i64, ptr @_static_nexc, align 8
  %h2 = shl i64 %nh, 1
  %t = add i64 %h2, %ne
  %r = add i64 %t, 4
  ret i64 %r
}

define linkonce_odr void @static_task_save(ptr %buf) {
  %nh = load i64, ptr @_static_nhandlers, align 8
  %ne = load i64, ptr @_static_nexc, align 8
  %base = load i64, ptr @_static_excbase, align 8
  %scope = load ptr, ptr getelementptr inbounds ({{TASK_TYPE}}, ptr @_static_task, i32 0, i32 1), align 8
  store i64 %nh, ptr %buf, align 8
  %p1 = getelementptr inbounds i64, ptr %buf, i64 1
  store i64 %ne, ptr %p1, align 8
  %p2 = getelementptr inbounds i64, ptr %buf, i64 2
  store i64 %base, ptr %p2, align 8
  %p3 = getelementptr inbounds i64, ptr %buf, i64 3
  store ptr %scope, ptr %p3, align 8
  %hbytes = shl i64 %nh, 3
  %ebytes = shl i64 %ne, 3
  %hdst = getelementptr inbounds i64, ptr %buf, i64 4
  call void @llvm.memcpy.p0.p0.i64(ptr %hdst, ptr @_static_handlers, i64 %hbytes, i1 false)
  %sdst = getelementptr inbounds i64, ptr %hdst, i64 %nh
  call void @llvm.memcpy.p0.p0.i64(ptr %sdst, ptr @_static_scopes, i64 %hbytes, i1 false)
  %edst = getelementptr inbounds i64, ptr %sdst, i64 %nh
  call void @llvm.memcpy.p0.p0.i64(ptr %edst, ptr @_static_excstack, i64 %ebytes, i1 false)
  ret void
}

define linkonce_odr void @static_task_load(ptr %buf) {
  %nh = load i64, ptr %buf, align 8
  %p1 = getelementptr inbounds i64, ptr %buf, i64 1
  %ne = load i64, ptr %p1, align 8
  %p2 = getelementptr inbounds i64, ptr %buf, i64 2
  %base = load i64, ptr %p2, align 8
  %p3 = getelementptr inbounds i64, ptr %buf, i64 3
  %scope = load ptr, ptr %p3, align 8
  store i64 %nh, ptr @_static_nhandlers, align 8
  store i64 %ne, ptr @_static_nexc, align 8
  store i64 %base, ptr @_static_excbase, align 8
  store ptr %scope, ptr getelementptr inbounds ({{TASK_TYPE}}, ptr @_static_task, i32 0, i32 1), align 8
  %hbytes = shl i64 %nh, 3
  %ebytes = shl i64 %ne, 3
  %hsrc = getelementptr inbounds i64, ptr %buf, i64 4
  call void @llvm.memcpy.p0.p0.i64(ptr @_static_handlers, ptr %hsrc, i64 %hbytes, i1 false)
  %ssrc = getelementptr inbounds i64, ptr %hsrc, i64 %nh
  call void @llvm.memcpy.p0.p0.i64(ptr @_static_scopes, ptr %ssrc, i64 %hbytes, i1 false)
  %esrc = getelementptr inbounds i64, ptr %ssrc, i64 %nh
  call void @llvm.memcpy.p0.p0.i64(ptr @_static_excstack, ptr %esrc, i64 %ebytes, i1 false)
  ret void
}

; the state of a task that starts: no handlers and no exceptions, in the scope that it was made in
define linkonce_odr void @static_task_clear(ptr %scope) {
  store i64 0, ptr @_static_nhandlers, align 8
  store i64 0, ptr @_static_nexc, align 8
  store i64 0, ptr @_static_excbase, align 8
  store ptr %scope, ptr getelementptr inbounds ({{TASK_TYPE}}, ptr @_static_task, i32 0, i32 1), align 8
  ret void
}

; the code is made for one task, which it addresses the fields of by this pointer: a zeroed dummy task/ptls, the same whichever task of the program runs
define linkonce_odr ptr @"julia.get_pgcstack"() {
{{PTLS_SET}}  ret ptr getelementptr inbounds (i8, ptr @_static_task, i64 512)
}

{{TLS_ROOTS}}

define linkonce_odr void @"julia.safepoint"(ptr %p) {
  ret void
}

define linkonce_odr void @"julia.cancellation_point"() {
  ret void
}

define linkonce_odr ptr @"julia.get_pgcstack_or_new"() {
  %p = call ptr @"julia.get_pgcstack"()
  ret ptr %p
}

; ---- exceptions ----
; `try` pushes a handler (a buffer for `sigsetjmp`, owned by the caller) and `throw` jumps to the
; innermost one. As in Julia, the catching code pops the handler itself. Exceptions are kept on
; a stack, which `catch` blocks restore on exit.
@_static_handlers = internal {{THREAD_LOCAL}}global [256 x ptr] zeroinitializer, align 16
@_static_nhandlers = internal {{THREAD_LOCAL}}global i64 0
@_static_excstack = internal {{THREAD_LOCAL}}global [256 x ptr] zeroinitializer, align 16
; the scope of the task (`ScopedValue`s), as it was when each handler was entered: a handler that is left puts it back, as Julia's does (`jl_handler_t` has it), which is what ends a `with`
@_static_scopes = internal {{THREAD_LOCAL}}global [256 x ptr] zeroinitializer, align 16
@_static_nexc = internal {{THREAD_LOCAL}}global i64 0
; how many of the exceptions that are being handled are not of the task that runs (they are those of the ones lower on the stack): to it there is nothing under them
@_static_excbase = internal {{THREAD_LOCAL}}global i64 0
@_static_overflow_msg = private unnamed_addr constant [40 x i8] c"fatal: exception handler stack overflow\00"
@_static_nocurrent_msg = private unnamed_addr constant [31 x i8] c"fatal: rethrow() outside catch\00"

declare void @siglongjmp(ptr, i32) noreturn

define internal void @_static_fatal(ptr %msg) noreturn {
  call void @static_errputs(ptr %msg)
  call void @exit(i32 1)
  unreachable
}

; What a program says when an exception has no `try` to go to: `ERROR: ` and the name of the type of the exception, and what
; the first field of it says if that is a string (`ArgumentError`, `ErrorException`, `AssertionError`: the message). The names
; are of the exception types that are in the program (`define_exception_names!` in `types.jl`: the types, their names, and
; whether the first field is one that can hold a string), and what is not among them is `uncaught exception`.
@static_exception_count = external hidden global i64
@static_exception_types = external hidden global i8
@static_exception_names = external hidden global i8
@static_exception_flags = external hidden global i8
@_static_error_prefix = private unnamed_addr constant [8 x i8] c"ERROR: \00"
@_static_error_unnamed = private unnamed_addr constant [19 x i8] c"uncaught exception\00"
@_static_error_colon = private unnamed_addr constant [3 x i8] c": \00"

define internal void @_static_errwrite(ptr %s) {
  %n = call i64 @strlen(ptr %s)
  %w = call i64 @write(i32 2, ptr %s, i64 %n)
  ret void
}

define internal void @_static_errwrite_string(ptr %s) {
  %n = load i64, ptr %s, align 8
  %data = getelementptr inbounds i8, ptr %s, i64 8
  %w = call i64 @write(i32 2, ptr %data, i64 %n)
  ret void
}

define internal void @_static_report_uncaught(ptr %exc) noreturn {
entry:
  %f = call i32 @fflush(ptr null)
  call void @_static_errwrite(ptr @_static_error_prefix)
  %tagp = getelementptr inbounds i8, ptr %exc, i64 -8
  %tag0 = load i64, ptr %tagp, align 8
  %tag = and i64 %tag0, -16
  %isstr = icmp eq i64 %tag, {{TAG_STRING}}
  br i1 %isstr, label %string_exception, label %search
string_exception:
  call void @_static_errwrite_string(ptr %exc)
  br label %done
search:
  %count = load i64, ptr @static_exception_count, align 8
  br label %loop
loop:
  %i = phi i64 [ 0, %search ], [ %i1, %next ]
  %more = icmp ult i64 %i, %count
  br i1 %more, label %body, label %unnamed
body:
  %tslot = getelementptr inbounds ptr, ptr @static_exception_types, i64 %i
  %t = load ptr, ptr %tslot, align 8
  %ti = ptrtoint ptr %t to i64
  %hit = icmp eq i64 %ti, %tag
  br i1 %hit, label %found, label %next
next:
  %i1 = add i64 %i, 1
  br label %loop
found:
  %nslot = getelementptr inbounds ptr, ptr @static_exception_names, i64 %i
  %name = load ptr, ptr %nslot, align 8
  call void @_static_errwrite(ptr %name)
  %fslot = getelementptr inbounds i8, ptr @static_exception_flags, i64 %i
  %flag = load i8, ptr %fslot, align 1
  %inspect = icmp ne i8 %flag, 0
  br i1 %inspect, label %field, label %done
field:
  %f0 = load ptr, ptr %exc, align 8
  %f0i = ptrtoint ptr %f0 to i64
  %nonnull = icmp uge i64 %f0i, 4096
  %low = and i64 %f0i, 15
  %aligned = icmp eq i64 %low, 0
  %plausible = and i1 %nonnull, %aligned
  br i1 %plausible, label %fieldcheck, label %done
fieldcheck:
  %ftagp = getelementptr inbounds i8, ptr %f0, i64 -8
  %ftag0 = load i64, ptr %ftagp, align 8
  %ftag = and i64 %ftag0, -16
  %fisstr = icmp eq i64 %ftag, {{TAG_STRING}}
  br i1 %fisstr, label %fstring, label %done
fstring:
  call void @_static_errwrite(ptr @_static_error_colon)
  call void @_static_errwrite_string(ptr %f0)
  br label %done
unnamed:
  call void @_static_errwrite(ptr @_static_error_unnamed)
  br label %done
done:
  %w = call i64 @write(i32 2, ptr @_static_newline, i64 1)
  call void @exit(i32 1)
  unreachable
}

define linkonce_odr void @ijl_enter_handler(ptr %task, ptr %h) {
  %n = load i64, ptr @_static_nhandlers, align 8
  %full = icmp uge i64 %n, 256
  br i1 %full, label %over, label %ok
over:
  call void @_static_fatal(ptr @_static_overflow_msg)
  unreachable
ok:
  %slot = getelementptr inbounds ptr, ptr @_static_handlers, i64 %n
  store ptr %h, ptr %slot, align 8
  %scope_now = load ptr, ptr getelementptr inbounds ({{TASK_TYPE}}, ptr @_static_task, i32 0, i32 1), align 8
  %scope_slot = getelementptr inbounds ptr, ptr @_static_scopes, i64 %n
  store ptr %scope_now, ptr %scope_slot, align 8
  %n1 = add i64 %n, 1
  store i64 %n1, ptr @_static_nhandlers, align 8
  ret void
}

define linkonce_odr void @ijl_pop_handler(ptr %task, i32 %k) {
  %n = load i64, ptr @_static_nhandlers, align 8
  %k64 = zext i32 %k to i64
  %m = sub i64 %n, %k64
  store i64 %m, ptr @_static_nhandlers, align 8
  %some = icmp ugt i64 %k64, 0
  br i1 %some, label %restore, label %done
restore:
  %old_slot = getelementptr inbounds ptr, ptr @_static_scopes, i64 %m
  %old_scope = load ptr, ptr %old_slot, align 8
  store ptr %old_scope, ptr getelementptr inbounds ({{TASK_TYPE}}, ptr @_static_task, i32 0, i32 1), align 8
  br label %done
done:
  ret void
}

define linkonce_odr void @ijl_pop_handler_noexcept(ptr %task, i32 %k) {
  call void @ijl_pop_handler(ptr %task, i32 %k)
  ret void
}

define linkonce_odr i64 @ijl_excstack_state(ptr %task) {
  %n = load i64, ptr @_static_nexc, align 8
  ret i64 %n
}

define linkonce_odr void @ijl_restore_excstack(ptr %task, i64 %state) {
  store i64 %state, ptr @_static_nexc, align 8
  ret void
}

define linkonce_odr void @ijl_throw(ptr %exc) noreturn {
  %ne = load i64, ptr @_static_nexc, align 8
  %efull = icmp uge i64 %ne, 256
  br i1 %efull, label %over, label %push
over:
  call void @_static_fatal(ptr @_static_overflow_msg)
  unreachable
push:
  %eslot = getelementptr inbounds ptr, ptr @_static_excstack, i64 %ne
  store ptr %exc, ptr %eslot, align 8
  %ne1 = add i64 %ne, 1
  store i64 %ne1, ptr @_static_nexc, align 8
  %n = load i64, ptr @_static_nhandlers, align 8
  %none = icmp eq i64 %n, 0
  br i1 %none, label %uncaught, label %jump
uncaught:
  call void @_static_report_uncaught(ptr %exc)
  unreachable
jump:
  %i = sub i64 %n, 1
  %hslot = getelementptr inbounds ptr, ptr @_static_handlers, i64 %i
  %h = load ptr, ptr %hslot, align 8
  call void @siglongjmp(ptr %h, i32 1)
  unreachable
}

define linkonce_odr void @ijl_rethrow_other(ptr %exc) noreturn {
  call void @ijl_throw(ptr %exc)
  unreachable
}

define linkonce_odr ptr @ijl_current_exception(ptr %task) {
  %n = load i64, ptr @_static_nexc, align 8
  %base = load i64, ptr @_static_excbase, align 8
  %none = icmp ule i64 %n, %base
  br i1 %none, label %null, label %get
null:
  ret ptr null
get:
  %i = sub i64 %n, 1
  %slot = getelementptr inbounds ptr, ptr @_static_excstack, i64 %i
  %e = load ptr, ptr %slot, align 8
  ret ptr %e
}

define linkonce_odr ptr @jl_current_exception(ptr %task) {
  %e = call ptr @ijl_current_exception(ptr %task)
  ret ptr %e
}

define linkonce_odr void @ijl_rethrow() noreturn {
  %n = load i64, ptr @_static_nexc, align 8
  %base = load i64, ptr @_static_excbase, align 8
  %none = icmp ule i64 %n, %base
  br i1 %none, label %bad, label %go
bad:
  call void @_static_fatal(ptr @_static_nocurrent_msg)
  unreachable
go:
  %i = sub i64 %n, 1
  %slot = getelementptr inbounds ptr, ptr @_static_excstack, i64 %i
  %e = load ptr, ptr %slot, align 8
  store i64 %i, ptr @_static_nexc, align 8
  call void @ijl_throw(ptr %e)
  unreachable
}

; ---- threads ----
; The thread that a program starts (`static_thread_spawn`: a function of C, and what it is given) is one of the OS, with a stack of 8 MiB (the default of one that is not the
; first is much less on macOS). A thread has a number, from 1 (the first thread is 1; the others are given theirs when they start, in order, and a number is not used again), which
; is not more than the threads that the program was made with (`nthreads`): there is no thread to start when they are all used. The state of a thread (the exception handlers, the dummy task, the heap that does not collect) is its own.
@_static_tid = internal {{THREAD_LOCAL}}global i64 1
@_static_thread_count = internal global i64 1

; the lanes of the wide generator (`wide_rng`, see overrides/wide_rng.jl): the address of the last words of the dummy task of the thread. A function of its own, which is not inlined and which has no memory
; effects, so that the optimizer makes one call of it for all the draws of a loop (and keeps the address in a register): where the thread-local variable is a part of each of the draws, each of them
; is a call of the system's function that gives the address of one (on macOS), around which the lanes are not kept. (`speculatable`: a loop that draws in one of its branches has the call before it)
define linkonce_odr ptr @static_lanes() noinline nounwind willreturn memory(none) speculatable {
  ret ptr getelementptr inbounds ({{TASK_TYPE}}, ptr @_static_task, i32 0, i32 5)
}

define linkonce_odr i64 @static_thread_id() nounwind {
  %v = load i64, ptr @_static_tid, align 8
  ret i64 %v
}

; what a new thread runs: it is given the block of the one that started it, { its number, the function, what the function is given, a flag }, which is on the stack of the starter,
; and takes what it needs from it, and says that it did (the starter waits for that: the block is not there when it goes on)
define internal ptr @_static_thread_main(ptr %block) {
  %id = load i64, ptr %block, align 8
  store i64 %id, ptr @_static_tid, align 8
  %fnp = getelementptr i64, ptr %block, i64 1
  %fn = load ptr, ptr %fnp, align 8
  %argp = getelementptr i64, ptr %block, i64 2
  %arg = load ptr, ptr %argp, align 8
  %flagp = getelementptr i64, ptr %block, i64 3
  ; (the thread is one of those that a collection stops: the top of its stack is where what it holds is looked for from, and it is known before the one that started it goes on)
  %topi = call i64 @_static_thread_top(ptr %block)
  %e = call ptr @static_alloc(i64 -13, i64 %topi)
  store atomic i64 1, ptr %flagp release, align 8
  %r = call ptr %fn(ptr %arg)
  %x = call ptr @static_alloc(i64 -14, i64 0)
  ret ptr %r
}

; the number of the next thread that is started without one of its own (the first is 1: this is 2 the first time)
define linkonce_odr i64 @static_thread_next() nounwind {
  %old = atomicrmw add ptr @_static_thread_count, i64 1 seq_cst
  %id = add i64 %old, 1
  ret i64 %id
}

{{THREAD_START}}

; `jl_set_task_tid(task, tid)`: the thread that a task is on (`tid` is from 0). Here it is the field `priority` of the task, which the scheduler of Julia uses for something else and this one does not (see `task_thread` in overrides/tasks.jl): from 1, and 0 while the task is on none
define linkonce_odr i32 @ijl_set_task_tid(ptr %task, i32 %tid) nounwind {
  %one = add i32 %tid, 1
  %v = trunc i32 %one to i16
  %p = getelementptr i8, ptr %task, i64 {{TASK_PRIORITY_OFFSET}}
  store i16 %v, ptr %p, align 2
  ret i32 1
}
"""

# (the top of the stack of a thread, which the collector looks for what the thread holds up to: the address of the frame of the function that it begins with, where the system makes the stack
# of the thread, and the one that the thread that started it made, where it is made by the program)
thread_start_ir(::System) = """
declare ptr @llvm.frameaddress.p0(i32)
define internal i64 @_static_thread_top(ptr %block) alwaysinline {
  %top = call ptr @llvm.frameaddress.p0(i32 0)
  %topi = ptrtoint ptr %top to i64
  ret i64 %topi
}
declare i32 @pthread_attr_init(ptr)
declare i32 @pthread_attr_setstacksize(ptr, i64)
declare i32 @pthread_attr_destroy(ptr)
declare i32 @pthread_create(ptr, ptr, ptr, ptr)
declare i32 @pthread_join(i64, ptr)

; the handle of a new thread, with the number `id`, that runs `fn(arg)`, or 0 if the system has no more
define linkonce_odr i64 @static_thread_spawn(ptr %fn, ptr %arg, i64 %id) nounwind {
  br label %go
go:
  %block = alloca [4 x i64], align 16
  store i64 %id, ptr %block, align 8
  %fnp = getelementptr i64, ptr %block, i64 1
  store ptr %fn, ptr %fnp, align 8
  %argp = getelementptr i64, ptr %block, i64 2
  store ptr %arg, ptr %argp, align 8
  %flagp = getelementptr i64, ptr %block, i64 3
  store i64 0, ptr %flagp, align 8
  %attr = alloca [8 x i64], align 16
  %handle = alloca i64, align 8
  store i64 0, ptr %handle, align 8
  %i = call i32 @pthread_attr_init(ptr %attr)
  %s = call i32 @pthread_attr_setstacksize(ptr %attr, i64 {{WORKER_STACK_SIZE}})
  %rc = call i32 @pthread_create(ptr %handle, ptr %attr, ptr @_static_thread_main, ptr %block)
  %d = call i32 @pthread_attr_destroy(ptr %attr)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %wait, label %failed
wait:
  %f = load atomic i64, ptr %flagp acquire, align 8
  %taken = icmp ne i64 %f, 0
  br i1 %taken, label %started, label %wait
started:
  %h = load i64, ptr %handle, align 8
  ret i64 %h
failed:
  ret i64 0
}

define linkonce_odr void @static_thread_join(i64 %handle) nounwind {
  %r = call i32 @pthread_join(i64 %handle, ptr null)
  ret void
}
"""

# WebAssembly: a thread is a worker of the host, which instantiates the module on the memory that is shared (the host function `static_host_thread_spawn(block)`: see `src/runtime/wasm`). The block that the
# starter makes is words, { the number of the thread, the function, what it is given, 1 when the thread has taken them, the end of the thread (a 32-bit word: 1 when it is over), the memory of its
# stack, the top of its stack, the memory of its thread-local variables, where they begin }. The host sets the stack pointer and the thread-local variables of the worker from it, and calls `static_thread_entry`.
# A thread is waited for on its end word, and when it is over its memory is freed.
thread_start_ir(::WebAssembly) = """
declare void @free(ptr)
declare i64 @static_host_thread_spawn(ptr)
declare void @static_host_check_exit()
declare i64 @llvm.wasm.tls.size.i64()
declare i64 @llvm.wasm.tls.align.i64()
declare i32 @llvm.wasm.memory.atomic.wait32(ptr, i32, i64)
declare i32 @llvm.wasm.memory.atomic.notify(ptr, i32)

define internal i64 @_static_thread_top(ptr %block) alwaysinline {
  %p = getelementptr i64, ptr %block, i64 6
  %v = load i64, ptr %p, align 8
  ret i64 %v
}

; what the worker calls when it has its stack and its thread-local variables: the thread runs, and says that it is over
define void @static_thread_entry(ptr %block) nounwind {
  %r = call ptr @_static_thread_main(ptr %block)
  %end = getelementptr i8, ptr %block, i64 32
  store atomic i32 1, ptr %end seq_cst, align 4
  %n = call i32 @llvm.wasm.memory.atomic.notify(ptr %end, i32 2147483647)
  ret void
}

define linkonce_odr i64 @static_thread_spawn(ptr %fn, ptr %arg, i64 %id) nounwind {
  %block = call ptr @calloc(i64 1, i64 80)
  %stack = call ptr @calloc(i64 1, i64 {{WORKER_STACK_SIZE}})
  %tsize = call i64 @llvm.wasm.tls.size.i64()
  %talign = call i64 @llvm.wasm.tls.align.i64()
  %tall = add i64 %tsize, %talign
  %tls = call ptr @calloc(i64 1, i64 %tall)
  %b0 = icmp eq ptr %block, null
  %b1 = icmp eq ptr %stack, null
  %b2 = icmp eq ptr %tls, null
  %b01 = or i1 %b0, %b1
  %bad = or i1 %b01, %b2
  br i1 %bad, label %failed, label %go
go:
  store i64 %id, ptr %block, align 8
  %fnp = getelementptr i64, ptr %block, i64 1
  store ptr %fn, ptr %fnp, align 8
  %argp = getelementptr i64, ptr %block, i64 2
  store ptr %arg, ptr %argp, align 8
  %flagp = getelementptr i64, ptr %block, i64 3
  store i64 0, ptr %flagp, align 8
  %sb = ptrtoint ptr %stack to i64
  %se = add i64 %sb, {{WORKER_STACK_SIZE}}
  %top = and i64 %se, -16
  %stackp = getelementptr i64, ptr %block, i64 5
  store ptr %stack, ptr %stackp, align 8
  %topp = getelementptr i64, ptr %block, i64 6
  store i64 %top, ptr %topp, align 8
  %tlsp = getelementptr i64, ptr %block, i64 7
  store ptr %tls, ptr %tlsp, align 8
  %tb = ptrtoint ptr %tls to i64
  %am1 = sub i64 %talign, 1
  %t1 = add i64 %tb, %am1
  %nm = xor i64 %am1, -1
  %tal = and i64 %t1, %nm
  %talp = getelementptr i64, ptr %block, i64 8
  store i64 %tal, ptr %talp, align 8
  %ok = call i64 @static_host_thread_spawn(ptr %block)
  %started = icmp ne i64 %ok, 0
  br i1 %started, label %wait, label %failed
wait:
  %f = load atomic i64, ptr %flagp acquire, align 8
  %taken = icmp ne i64 %f, 0
  br i1 %taken, label %done, label %wait
done:
  %h = ptrtoint ptr %block to i64
  ret i64 %h
failed:
  call void @free(ptr %block)
  call void @free(ptr %stack)
  call void @free(ptr %tls)
  ret i64 0
}

define linkonce_odr void @static_thread_join(i64 %handle) nounwind {
  %block = inttoptr i64 %handle to ptr
  %end = getelementptr i8, ptr %block, i64 32
  br label %check
check:
  %d = load atomic i32, ptr %end acquire, align 4
  %over = icmp ne i32 %d, 0
  br i1 %over, label %free, label %wait
wait:
  ; (50 milliseconds at most: a thread that ended the program with an error or `exit` has said so in a word that the host looks at, and the host stops this one too)
  %w = call i32 @llvm.wasm.memory.atomic.wait32(ptr %end, i32 0, i64 50000000)
  %timedout = icmp eq i32 %w, 2
  br i1 %timedout, label %ask, label %check
ask:
  call void @static_host_check_exit()
  br label %check
free:
  %stackp = getelementptr i64, ptr %block, i64 5
  %stack = load ptr, ptr %stackp, align 8
  %tlsp = getelementptr i64, ptr %block, i64 7
  %tls = load ptr, ptr %tlsp, align 8
  call void @free(ptr %stack)
  call void @free(ptr %tls)
  call void @free(ptr %block)
  ret void
}
"""

# (a program for WebAssembly that has no threads has no instructions of atomics: what starts a thread says that it can not, and there is nothing to wait for)
thread_start_ir(system::System, nthreads::Int) = thread_start_ir(system)
thread_start_ir(::WebAssembly, nthreads::Int) = nthreads >= 2 ? thread_start_ir(WebAssembly()) : """
define internal i64 @_static_thread_top(ptr %block) alwaysinline {
  ret i64 0
}
define linkonce_odr i64 @static_thread_spawn(ptr %fn, ptr %arg, i64 %id) nounwind {
  ret i64 0
}
define linkonce_odr void @static_thread_join(i64 %handle) nounwind {
  ret void
}
"""

# (Windows: `CreateThread` with the size of the stack reserved, and not committed: the system commits it as the thread uses it. A thread is waited for with the handle that it gave, which is closed after)
thread_start_ir(::Windows) = """
declare ptr @llvm.frameaddress.p0(i32)
define internal i64 @_static_thread_top(ptr %block) alwaysinline {
  %top = call ptr @llvm.frameaddress.p0(i32 0)
  %topi = ptrtoint ptr %top to i64
  ret i64 %topi
}
declare ptr @CreateThread(ptr, i64, ptr, ptr, i32, ptr)
declare i32 @WaitForSingleObject(ptr, i32)
declare i32 @CloseHandle(ptr)

define linkonce_odr i64 @static_thread_spawn(ptr %fn, ptr %arg, i64 %id) nounwind {
  br label %go
go:
  %block = alloca [4 x i64], align 16
  store i64 %id, ptr %block, align 8
  %fnp = getelementptr i64, ptr %block, i64 1
  store ptr %fn, ptr %fnp, align 8
  %argp = getelementptr i64, ptr %block, i64 2
  store ptr %arg, ptr %argp, align 8
  %flagp = getelementptr i64, ptr %block, i64 3
  store i64 0, ptr %flagp, align 8
  ; (STACK_SIZE_PARAM_IS_A_RESERVATION: 65536. The function is `ptr (ptr)` and the system's is `i32 (ptr)`: it is the exit code, which nothing looks at)
  %h = call ptr @CreateThread(ptr null, i64 {{WORKER_STACK_SIZE}}, ptr @_static_thread_main, ptr %block, i32 65536, ptr null)
  %ok = icmp ne ptr %h, null
  br i1 %ok, label %wait, label %failed
wait:
  %f = load atomic i64, ptr %flagp acquire, align 8
  %taken = icmp ne i64 %f, 0
  br i1 %taken, label %started, label %wait
started:
  %hi = ptrtoint ptr %h to i64
  ret i64 %hi
failed:
  ret i64 0
}

define linkonce_odr void @static_thread_join(i64 %handle) nounwind {
  %h = inttoptr i64 %handle to ptr
  %r = call i32 @WaitForSingleObject(ptr %h, i32 -1)
  %c = call i32 @CloseHandle(ptr %h)
  ret void
}
"""

# `RUNTIME_SHIM_IR`, with the type tags of the types of the objects that it makes. With more than one thread (`nthreads >= 2`), the state of a
# thread (the dummy task and its thread state, and the handlers and exceptions) is `thread_local`: a thread has its own. With fewer the text is
# what it was with no threads (the same IR: there is no cost to a program that has one)
function shim_ir(nthreads::Int = 0, system::System = host_system(); random_numbers::Bool = false)
    ir = replace(RUNTIME_SHIM_IR, "{{THREAD_START}}" => thread_start_ir(system, nthreads))
    ir = replace(ir, "{{TASK_PRIORITY_OFFSET}}" => string(fieldoffset(Task, findfirst(==(:priority), fieldnames(Task)))))
    ir = replace(ir, "{{WORKER_STACK_SIZE}}" => string(Heap.WORKER_STACK_SIZE)) # (the heap looks for the stack pointer of a thread within this size of its base)
    ir = replace(ir, "{{TASK_TYPE}}" => DUMMY_TASK_TYPE)
    ir = replace(ir, "{{THREAD_LOCAL}}" => nthreads >= 2 ? "thread_local " : "")
    # (the thread state of the dummy task is the address of a global that is `thread_local`, which a `thread_local` global can not be initialized with: the first use in a thread sets it)
    # (where the state of the thread is, for the collector, which the objects that the exceptions and the scopes refer to are kept alive by: see `tls_root` of the heap. Only a program that has threads: the others have it in the table of roots)
    roots = "define hidden ptr @static_tls_roots(i64 %w) {\n  %c = icmp eq i64 %w, 0\n  %s = icmp eq i64 %w, 1\n  %a = select i1 %s, ptr @_static_scopes, ptr @_static_task\n  %r = select i1 %c, ptr @_static_excstack, ptr %a\n  ret ptr %r\n}\n"
    ir = replace(ir, "{{TLS_ROOTS}}" => nthreads >= 2 ? roots : "")
    ptls = "ptrtoint (ptr @_static_ptls to i64)"
    ir = replace(ir, "{{PTLS_INITIAL}}" => nthreads >= 2 ? "i64 0" : "i64 $ptls")
    ir = replace(ir, "{{PTLS_SET}}" => nthreads >= 2 ? "  %ptls.slot = getelementptr inbounds i8, ptr @_static_task, i64 528\n  store i64 $ptls, ptr %ptls.slot, align 8\n" : "")
    ir = replace(ir, "{{LAYOUT_OFFSET}}" => string(fieldoffset(DataType, findfirst(==(:layout), fieldnames(DataType)))))
    for (token, example) in ("TAG_STRING" => "", "TAG_INT64" => 1, "TAG_UINT64" => UInt64(1),
                             "TAG_INT32" => Int32(1), "TAG_UINT32" => UInt32(1),
                             "TAG_INT8" => Int8(1), "TAG_UINT8" => UInt8(1), "TAG_INT16" => Int16(1),
                             "TAG_UINT16" => UInt16(1), "TAG_CHAR" => 'a', "TAG_FLOAT32" => 1f0, "TAG_FLOAT64" => 1.0,
                             "TAG_SYMBOL" => :a, "TAG_BOOL" => true, "TAG_NOTHING" => nothing, "TAG_DATATYPE" => Int,
                             "TAG_MEMORY_UINT8" => Memory{UInt8}(undef, 1), "TAG_TASK" => current_task())
        ir = replace(ir, "{{$token}}" => string(object_tag(example)))
    end
    ir *= "\n" * (random_numbers ? rng_seed_ir(system) : NO_RNG_SEED_IR)
    return ir
end

# Where a program that has random numbers (`Random` is loaded: see `ext/StaticRuntimeRandomExt.jl`) seeds the generator of the main thread, before `main` and so before any `rand()`: the state is in the dummy task (the fields `rngState0`
# to `rngState4`, as Julia's `TaskLocalRNG` has it), from four words of the entropy of the system (a program is seeded by the system as a Julia process is), and a task made later has its state from that of the task that makes it.
# So that `rand()` does not look at whether it is seeded: that is a call in the loop, which keeps the state in memory.
function rng_seed_ir(system::System)
    # (the task in the dummy begins at the field `scope`, which is the second member of the global, at 49 words, less its offset in a task)
    base = 49 * 8 - fieldoffset(Task, findfirst(==(:scope), fieldnames(Task)))
    offsets = [base + fieldoffset(Task, findfirst(==(f), fieldnames(Task))) for f in (:rngState0, :rngState1, :rngState2, :rngState3, :rngState4)]
    return """
    declare i32 @getentropy(ptr, i64)
    declare void @llvm.trap()

    define linkonce_odr hidden void @static_seed_rng() {
      %buf = alloca [4 x i64], align 8
      %r = call i32 @getentropy(ptr %buf, i64 32)
      %failed = icmp ne i32 %r, 0
      br i1 %failed, label %fail, label %ok
    fail:
      call void @llvm.trap()
      unreachable
    ok:
      %p1 = getelementptr inbounds i64, ptr %buf, i64 1
      %p2 = getelementptr inbounds i64, ptr %buf, i64 2
      %p3 = getelementptr inbounds i64, ptr %buf, i64 3
      %s0 = load i64, ptr %buf, align 8
      %s1 = load i64, ptr %p1, align 8
      %s2 = load i64, ptr %p2, align 8
      %s3 = load i64, ptr %p3, align 8
      %m1 = mul i64 %s1, 3
      %m2 = mul i64 %s2, 5
      %m3 = mul i64 %s3, 7
      %a1 = add i64 %s0, %m1
      %a2 = add i64 %a1, %m2
      %s4 = add i64 %a2, %m3
      %q0 = getelementptr inbounds i8, ptr @_static_task, i64 $(offsets[1])
      %q1 = getelementptr inbounds i8, ptr @_static_task, i64 $(offsets[2])
      %q2 = getelementptr inbounds i8, ptr @_static_task, i64 $(offsets[3])
      %q3 = getelementptr inbounds i8, ptr @_static_task, i64 $(offsets[4])
      %q4 = getelementptr inbounds i8, ptr @_static_task, i64 $(offsets[5])
      store i64 %s0, ptr %q0, align 8
      store i64 %s1, ptr %q1, align 8
      store i64 %s2, ptr %q2, align 8
      store i64 %s3, ptr %q3, align 8
      store i64 %s4, ptr %q4, align 8
      ret void
    }

    $(constructor_ir(system))
    """
end

# How the function `@static_seed_rng` is made to run before `main`: the constructors of the module (`llvm.global_ctors`), which the code generator puts where the system looks for them (macOS, Windows,
# WebAssembly). For ELF it puts them in the section `.ctors`, which the C library of today does not run (the code generator is asked for `.init_array` by an option that the target machine of StaticCompiler
# does not set), so the function is put in `.init_array` here: the C library runs those before `main`. (`llvm.used` keeps the entry from being dropped; a program is linked with the C library's own start.)
constructor_ir(::System) = "@llvm.global_ctors = appending global [1 x { i32, ptr, ptr }] [{ i32, ptr, ptr } { i32 65535, ptr @static_seed_rng, ptr null }]"
constructor_ir(::Linux) = """
    @static_seed_rng_init = internal constant ptr @static_seed_rng, section ".init_array", align 8
    @llvm.used = appending global [1 x ptr] [ptr @static_seed_rng_init], section "llvm.metadata"
"""

# (a thread that starts has the same: `seed_thread_rng!`). Only in a program that reaches the generator (`random_numbers` of `shim_ir`: the methods of the extension that read or write the state): the seeding and the constructor that
# calls it are kept by what the module lists as its constructors, which nothing drops, so a program that has no random numbers would otherwise have them
# what a program has of it that does not have random numbers, but is asked to seed a thread (a program that has threads, with the extension loaded): nothing to seed
const NO_RNG_SEED_IR = "define linkonce_odr hidden void @static_seed_rng() {\n  ret void\n}\n"

# the runtime functions defined by `RUNTIME_SHIM_IR`, which override declarations in `mod`
const RUNTIME_SHIM_FUNCTIONS = (
    "gpu_gc_pool_alloc", "gpu_gc_pool_alloc_atomic", "gpu_unsupported_allocation",
    "jl_alloc_genericmemory_unchecked", "jl_alloc_genericmemory_atomic",
    "static_errputs", "jl_argument_error", "jl_egal__unboxed", "julia.get_pgcstack", "julia.gc_alloc_bytes", "julia.safepoint", "julia.cancellation_point", "julia.get_pgcstack_or_new",
    "ijl_enter_handler", "ijl_pop_handler", "ijl_pop_handler_noexcept", "ijl_excstack_state",
    "ijl_restore_excstack", "ijl_throw", "ijl_rethrow", "ijl_rethrow_other",
    "ijl_current_exception", "jl_current_exception",
    "ijl_box_int64", "ijl_box_uint64", "ijl_box_int32", "ijl_box_uint32", "ijl_box_char",
    "ijl_box_int8", "ijl_box_uint8", "ijl_box_int16", "ijl_box_uint16", "ijl_box_float32", "ijl_box_float64",
    "ijl_alloc_string", "ijl_pchar_to_string", "jl_pchar_to_string", "ijl_cstr_to_string", "jl_cstr_to_string", "jl_string_to_genericmemory", "jl_genericmemory_to_string",
    "jl_genericmemory_copyto",
    "ijl_gc_add_ptr_finalizer", "jl_gc_have_pending_finalizers", "jl_gc_run_pending_finalizers", "jl_gc_safe_enter", "jl_gc_safe_leave", "jl_set_precompile_field_replace",
    "ijl_ptr_to_genericmemory", "jl_ptr_to_genericmemory", "static_new_task", "static_new_object", "static_excstack_enter", "static_excstack_leave",
    "static_task_words", "static_task_save", "static_task_load", "static_task_clear", "static_swap_context", "static_thread_register",
    "ijl_set_task_tid", "static_seed_rng", "static_lanes", "static_thread_id", "static_thread_next", "static_thread_spawn", "static_thread_join", "static_park", "static_wake",
)

# Functions of the C library and of the math library, which every executable links to: a `ccall` to
# these is a call to the function.
const LIBC_FUNCTIONS = (
    "strlen", "strnlen", "memcpy", "memmove", "memset", "memcmp", "bcmp", "memchr", "strcmp", "strncmp",
    "strchr", "strrchr", "strstr", "malloc", "calloc", "realloc", "free", "abort", "exit", "getenv",
    "atoi", "atol", "atoll", "atof", "strtol", "strtoul", "strtoll", "strtoull", "strtod", "strtof", "qsort", "bsearch",
    "write", "read", "puts", "putchar", "getchar", "fflush", "fputc", "fputs", "fwrite", "fread",
    "usleep", "nanosleep", "atexit", "clock_gettime", "time", "getentropy", "gettimeofday", "localtime_r", "gmtime_r",
    "utimes", "stat", "lstat", "stat\$INODE64", "lstat\$INODE64", "opendir\$INODE64", "readdir\$INODE64", "access", "mkdir", "rmdir", "unlink", "rename", "opendir", "readdir", "closedir", "getcwd", "chdir", "realpath",
    "mkstemp", "mkdtemp", "fdopen", "getpid", "setenv", "unsetenv", "strerror", "close", "__error", "__errno_location",
    "open", "lseek", "ftruncate", "mmap", "munmap", "mprotect", "getpagesize", "msync",
    "gethostname", "wcsftime", "strftime", "chmod", "symlink", "readlink", "sysconf", "sysctlbyname", "mach_host_self", "host_statistics",
    "abs", "labs", "llabs", "toupper", "tolower", "isalpha", "isdigit", "isalnum", "isspace", "isupper", "islower", "isprint", "ispunct", "isxdigit", "iscntrl", "isgraph",
    "strcpy", "strncpy", "strcat", "strncat", "strdup", "strcasecmp", "strncasecmp", "strspn", "strcspn", "strpbrk",
    "rand", "srand", "sleep", "getppid", "getuid", "geteuid", "getgid", "raise",
    "dlopen", "dlsym", "dlclose", "dlerror",
    # strings and numbers (the C standard, and what the BSDs and glibc have of it)
    "strtok", "strtok_r", "strcoll", "strxfrm", "strndup", "strlcpy", "strlcat", "stpcpy", "stpncpy", "memccpy", "strsep", "strtoimax", "strtoumax",
    "div", "ldiv", "lldiv", "system", "putenv", "rand_r", "random", "srandom", "drand48", "erand48", "srand48", "lrand48", "arc4random", "arc4random_uniform",
    "_exit", "quick_exit", "posix_memalign", "aligned_alloc", "mblen", "mbstowcs", "wcstombs", "mbtowc", "wctomb",
    "isblank", "isascii", "toascii", "iswalpha", "iswdigit", "iswspace", "towupper", "towlower", "wcslen", "wcscmp", "wcscpy", "setlocale", "localeconv",
    # streams
    "printf", "fprintf", "sprintf", "snprintf", "vprintf", "vfprintf", "vsprintf", "vsnprintf", "scanf", "fscanf", "sscanf",
    "fopen", "fclose", "fgets", "fgetc", "getc", "putc", "ungetc", "fseek", "ftell", "rewind", "fgetpos", "fsetpos", "feof", "ferror", "clearerr", "perror", "remove",
    "tmpfile", "tmpnam", "setvbuf", "setbuf", "freopen", "getline", "getdelim", "fileno",
    # time
    "clock", "difftime", "mktime", "timegm", "localtime", "gmtime", "asctime", "ctime", "asctime_r", "ctime_r", "strptime", "tzset", "clock_getres", "clock_settime", "timespec_get",
    # files and the process
    "dup", "dup2", "isatty", "fsync", "fdatasync", "truncate", "link", "pread", "pwrite", "fcntl", "ioctl", "pipe2", "umask", "rewinddir", "chown", "fchmod", "fstat", "fchdir",
    "getlogin", "getpgrp", "setsid", "alarm", "pause", "getrusage", "setrlimit", "uname", "nice", "sched_yield", "nl_langinfo",
    "signal", "sigaction", "sigemptyset", "sigfillset", "sigaddset", "sigprocmask",
    "posix_spawnp", "posix_spawn_file_actions_init", "posix_spawn_file_actions_destroy", "posix_spawn_file_actions_addopen", "posix_spawn_file_actions_adddup2",
    "posix_spawn_file_actions_addclose", "posix_spawn_file_actions_addchdir_np", "waitpid", "pipe", "_NSGetEnviron",
    # libm
    "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "sinh", "cosh", "tanh", "asinh", "acosh",
    "atanh", "exp", "exp2", "expm1", "log", "log2", "log10", "log1p", "pow", "sqrt", "cbrt", "hypot",
    "fabs", "floor", "ceil", "trunc", "round", "rint", "nearbyint", "fmod", "remainder", "ldexp",
    "frexp", "modf", "erf", "erfc", "tgamma", "lgamma", "copysign", "fma", "fmin", "fmax",
    "fdim", "ilogb", "logb", "lrint", "llrint", "lround", "llround", "nextafter", "remquo", "scalbn", "scalbln", "nan",
    ("$(f)f" for f in ("sin", "cos", "tan", "asin", "acos", "atan", "atan2", "sinh", "cosh", "tanh", "asinh", "acosh", "atanh", "exp",
                       "exp2", "expm1", "log", "log2", "log10", "log1p", "pow", "sqrt", "cbrt", "hypot",
                       "fabs", "floor", "ceil", "trunc", "round", "rint", "nearbyint", "fmod", "remainder", "ldexp", "frexp", "modf", "copysign",
                       "erf", "erfc", "tgamma", "lgamma", "fma", "fmin", "fmax", "fdim", "ilogb", "logb", "lrint", "llrint", "lround", "llround",
                       "nextafter", "remquo", "scalbn", "scalbln", "nan"))...,
)

# Variables of the C library (`cglobal(:environ)`): the lookup is the address of the variable
const LIBC_DATA = ("environ",)

# Functions of libjulia that are the C library's (SuiteSparse is given them as its allocators): they are those, here
const LIBJULIA_ALIASES = Base.ImmutableDict("jl_malloc" => "malloc", "ijl_malloc" => "malloc", "jl_calloc" => "calloc", "ijl_calloc" => "calloc",
                                            "jl_realloc" => "realloc", "ijl_realloc" => "realloc", "jl_free" => "free", "ijl_free" => "free",
                                            # (libjulia's `strtod` and `strtof` that do not depend on the locale: a program does not set one, so it is the C locale, which these are the same in)
                                            "jl_strtod_c" => "strtod", "ijl_strtod_c" => "strtod", "jl_strtof_c" => "strtof", "ijl_strtof_c" => "strtof")

# whether the lookup `call` of the function `name` is of a bare name (no library), that the linker is to resolve
function link_by_name(call::LLVM.CallInst, name, system::System)
    name === nothing && return false
    system isa WebAssembly && return false
    (isempty(name) || startswith(name, r"i?jl_|julia\.")) && return false
    all(c -> isascii(c) && (isletter(c) || isdigit(c) || c in "_\$"), name) || return false
    lib = LLVM.operands(call)[1]
    return lib isa LLVM.PointerNull
end

# Julia binds `ccall`s lazily, through `ijl_load_and_lookup(lib, name, handle)`. For the symbols the
# runtime shim implements, and those of the C library, resolve the lookup statically instead.
function resolve_lazy_lookups!(mod::LLVM.Module, system::System)
    fns = LLVM.functions(mod)
    haskey(fns, "ijl_load_and_lookup") || return false
    changed = false
    for use in collect(LLVM.uses(fns["ijl_load_and_lookup"]))
        call = LLVM.user(use)::LLVM.CallInst
        name = constant_cstring(LLVM.operands(call)[2])
        name = get(LIBJULIA_ALIASES, name, name)
        if name in LIBC_DATA
            # (a variable, which `cglobal` gives the address of: the global is declared, and the address is its own)
            gvs = LLVM.globals(mod)
            target = haskey(gvs, name) ? gvs[name] : LLVM.GlobalVariable(mod, LLVM.PointerType(), name)
            LLVM.linkage!(target, LLVM.API.LLVMExternalLinkage)
            LLVM.replace_uses!(call, target)
            LLVM.erase!(call)
            changed = true
            continue
        end
        # A name that no list has, with no library, is what C does with one: a symbol that the linker resolves (against the C library of the
        # target, or a library that the program is linked with), and an error that it gives where there is none. Not for WebAssembly, whose
        # host has the functions that it has by name, and not for the functions of libjulia (the check for what needs the runtime says which)
        listed = name in RUNTIME_SHIM_FUNCTIONS || name in LIBC_FUNCTIONS
        listed || link_by_name(call, name, system) || continue
        target = haskey(fns, name) ? fns[name] :
                 LLVM.Function(mod, name, LLVM.FunctionType(LLVM.VoidType()))
        LLVM.replace_uses!(call, target)
        LLVM.erase!(call)
        changed = true
    end
    return changed
end


## The switch between tasks
#
# `static_swap_context(save, load)`: the registers that a function has to keep are pushed on the stack that is running, its pointer is written to `*save`, and the stack pointer `load` is the one that runs (the registers
# that were pushed on it are taken off, and the function that pushed them returns, there). A task that starts has a stack that looks as if a switch had left it: with the address of the function that it begins with where the
# return address is. A function of no prologue, so that the stack is as the assembly leaves it.
# (a method for each architecture, and not a table: what is global and can be changed is a state of the process)
task_switch_ir(::System, ::Val{:aarch64}) = raw"""
define linkonce_odr hidden void @static_swap_context(ptr %save, i64 %load) naked noinline nounwind {
  call void asm sideeffect "sub sp, sp, #176\0A\09stp x19, x20, [sp, #0]\0A\09stp x21, x22, [sp, #16]\0A\09stp x23, x24, [sp, #32]\0A\09stp x25, x26, [sp, #48]\0A\09stp x27, x28, [sp, #64]\0A\09stp x29, x30, [sp, #80]\0A\09stp d8, d9, [sp, #96]\0A\09stp d10, d11, [sp, #112]\0A\09stp d12, d13, [sp, #128]\0A\09stp d14, d15, [sp, #144]\0A\09mov x2, sp\0A\09str x2, [x0]\0A\09mov sp, x1\0A\09ldp x19, x20, [sp, #0]\0A\09ldp x21, x22, [sp, #16]\0A\09ldp x23, x24, [sp, #32]\0A\09ldp x25, x26, [sp, #48]\0A\09ldp x27, x28, [sp, #64]\0A\09ldp x29, x30, [sp, #80]\0A\09ldp d8, d9, [sp, #96]\0A\09ldp d10, d11, [sp, #112]\0A\09ldp d12, d13, [sp, #128]\0A\09ldp d14, d15, [sp, #144]\0A\09add sp, sp, #176\0A\09ret", ""()
  unreachable
}
; the register that holds the state of the thread for the C library of cosmopolitan (`x28`: its `__get_tls()`): a task that begins on a stack of its own takes the value that the running one has, as the frame that it begins with is zeros and
; the functions of the library that touch that state (the counter of a cancellation point, `errno`) would read the memory around the address 0
define linkonce_odr hidden i64 @static_thread_register() nounwind {
  %v = call i64 asm sideeffect "mov $0, x28", "=r"()
  ret i64 %v
}
"""
task_switch_ir(::System, ::Val{:x86_64}) = raw"""
define linkonce_odr hidden void @static_swap_context(ptr %save, i64 %load) naked noinline nounwind {
  call void asm sideeffect "pushq %rbp\0A\09pushq %rbx\0A\09pushq %r12\0A\09pushq %r13\0A\09pushq %r14\0A\09pushq %r15\0A\09movq %rsp, (%rdi)\0A\09movq %rsi, %rsp\0A\09popq %r15\0A\09popq %r14\0A\09popq %r13\0A\09popq %r12\0A\09popq %rbx\0A\09popq %rbp\0A\09retq", ""()
  unreachable
}
; (the state of the thread is in `%fs`, which a switch does not change)
define linkonce_odr hidden i64 @static_thread_register() nounwind {
  ret i64 0
}
"""
task_switch_ir(::System, ::Val{A}) where {A} = error("tasks that have a stack of their own are not made for $A yet")

# Windows (x86-64): the registers that a function keeps are `rbx`, `rbp`, `rdi`, `rsi`, `r12` to `r15` and `xmm6` to `xmm15`, and the system looks at three words of the thread's block (`%gs`: the base of the stack that runs,
# the limit of what is committed of it, and where it was allocated), which are those of the stack that runs. The frame is, from the stack pointer: the ten `xmm` (160 bytes), those three words, `r12` to `r15`, `rdi`,
# `rsi`, `rbx`, `rbp`, and the address to return to (so 256 bytes: `task_frame`, `task_frame_init!` in overrides/tasks.jl). The control words of the floating point unit are not kept (those of the thread are the tasks')
task_switch_ir(::Windows, ::Val{:x86_64}) = raw"""
define linkonce_odr hidden void @static_swap_context(ptr %save, i64 %load) naked noinline nounwind {
  call void asm sideeffect "pushq %rbp\0A\09pushq %rbx\0A\09pushq %rsi\0A\09pushq %rdi\0A\09pushq %r15\0A\09pushq %r14\0A\09pushq %r13\0A\09pushq %r12\0A\09pushq %gs:0x08\0A\09pushq %gs:0x10\0A\09pushq %gs:0x1478\0A\09subq $$160, %rsp\0A\09movups %xmm6, 0(%rsp)\0A\09movups %xmm7, 16(%rsp)\0A\09movups %xmm8, 32(%rsp)\0A\09movups %xmm9, 48(%rsp)\0A\09movups %xmm10, 64(%rsp)\0A\09movups %xmm11, 80(%rsp)\0A\09movups %xmm12, 96(%rsp)\0A\09movups %xmm13, 112(%rsp)\0A\09movups %xmm14, 128(%rsp)\0A\09movups %xmm15, 144(%rsp)\0A\09movq %rsp, (%rcx)\0A\09movq %rdx, %rsp\0A\09movups 0(%rsp), %xmm6\0A\09movups 16(%rsp), %xmm7\0A\09movups 32(%rsp), %xmm8\0A\09movups 48(%rsp), %xmm9\0A\09movups 64(%rsp), %xmm10\0A\09movups 80(%rsp), %xmm11\0A\09movups 96(%rsp), %xmm12\0A\09movups 112(%rsp), %xmm13\0A\09movups 128(%rsp), %xmm14\0A\09movups 144(%rsp), %xmm15\0A\09addq $$160, %rsp\0A\09popq %gs:0x1478\0A\09popq %gs:0x10\0A\09popq %gs:0x08\0A\09popq %r12\0A\09popq %r13\0A\09popq %r14\0A\09popq %r15\0A\09popq %rdi\0A\09popq %rsi\0A\09popq %rbx\0A\09popq %rbp\0A\09retq", ""()
  unreachable
}
define linkonce_odr hidden i64 @static_thread_register() nounwind {
  ret i64 0
}
"""

# what a task has on its stack when it begins (the words that `static_swap_context` takes off, and the address that it returns to), for the architecture; the number of bytes that it takes of the top of the stack
function task_initial_frame(arch::AbstractString)
    arch == "aarch64" && return (frame = 176, return_at = 88, align = 16)
    arch == "x86_64" && return (frame = 64, return_at = 48, align = 16)
    error("tasks that have a stack of their own are not made for $arch yet")
end

# Waiting for a word of memory to change, and waking those that wait (for the threads of a program: `nthreads >= 2`): `static_park(addr, expected, ns)` returns at once if the 32-bit word at `addr` is
# not `expected`, and otherwise waits until it is woken, or `ns` nanoseconds have gone by (0: for as long as it takes); it can also return early, so a caller looks at the word again. `static_wake(addr)` wakes all that wait on `addr`.
# They are the futex of Linux, and the `__ulock` of macOS (what the C++ library of Apple's systems waits with): no object of the library of threads has to be made first, and the memory is all zero when it is new.
thread_sync_ir(::Linux, arch::Symbol) = """
declare i64 @syscall(i64, ...)
define linkonce_odr i32 @static_park(ptr %addr, i32 %expected, i64 %ns) nounwind {
  %ts = alloca [2 x i64], align 8
  %sec = udiv i64 %ns, 1000000000
  %nsec = urem i64 %ns, 1000000000
  store i64 %sec, ptr %ts, align 8
  %nsp = getelementptr i64, ptr %ts, i64 1
  store i64 %nsec, ptr %nsp, align 8
  %has = icmp ne i64 %ns, 0
  %tsp = select i1 %has, ptr %ts, ptr null
  %r = call i64 (i64, ...) @syscall(i64 $(arch === :aarch64 ? 98 : 202), ptr %addr, i32 128, i32 %expected, ptr %tsp, ptr null, i32 0)
  %t = trunc i64 %r to i32
  ret i32 %t
}
define linkonce_odr void @static_wake(ptr %addr) nounwind {
  %r = call i64 (i64, ...) @syscall(i64 $(arch === :aarch64 ? 98 : 202), ptr %addr, i32 129, i32 2147483647, ptr null, ptr null, i32 0)
  ret void
}
"""
thread_sync_ir(::MacOS, arch::Symbol) = """
declare i32 @__ulock_wait(i32, ptr, i64, i32)
declare i32 @__ulock_wake(i32, ptr, i64)
define linkonce_odr i32 @static_park(ptr %addr, i32 %expected, i64 %ns) nounwind {
  %us0 = udiv i64 %ns, 1000
  %hasns = icmp ne i64 %ns, 0
  %zero = icmp eq i64 %us0, 0
  %short = and i1 %hasns, %zero
  %us1 = select i1 %short, i64 1, i64 %us0
  %big = icmp ugt i64 %us1, 4294967295
  %us2 = select i1 %big, i64 4294967295, i64 %us1
  %us = trunc i64 %us2 to i32
  %e = zext i32 %expected to i64
  %r = call i32 @__ulock_wait(i32 1, ptr %addr, i64 %e, i32 %us)
  ret i32 %r
}
define linkonce_odr void @static_wake(ptr %addr) nounwind {
  %r = call i32 @__ulock_wake(i32 257, ptr %addr, i64 0)
  ret void
}
"""
# Windows: `WaitOnAddress` and `WakeByAddressAll`, which are not in a library that the program is linked with (they are in `kernelbase.dll`, which `kernel32.dll` forwards to, and which every process has: the functions are
# looked for by name when they are first needed, and the address kept in a word of the program: what two threads that look at the same time both write is the same)
thread_sync_ir(::Windows, arch::Symbol) = """
declare ptr @GetModuleHandleA(ptr)
declare ptr @GetProcAddress(ptr, ptr)
declare void @Sleep(i32)
@_static_synch_module = private unnamed_addr constant [15 x i8] c"kernelbase.dll\\00"
@_static_synch_wait = private unnamed_addr constant [14 x i8] c"WaitOnAddress\\00"
@_static_synch_wake = private unnamed_addr constant [17 x i8] c"WakeByAddressAll\\00"
@_static_synch_wait_fn = internal global ptr null
@_static_synch_wake_fn = internal global ptr null
define internal ptr @_static_synch_function(ptr %slot, ptr %name) nounwind {
  %f = load atomic ptr, ptr %slot monotonic, align 8
  %have = icmp ne ptr %f, null
  br i1 %have, label %done, label %look
look:
  %m = call ptr @GetModuleHandleA(ptr @_static_synch_module)
  %p = call ptr @GetProcAddress(ptr %m, ptr %name)
  store atomic ptr %p, ptr %slot monotonic, align 8
  ret ptr %p
done:
  ret ptr %f
}
define linkonce_odr i32 @static_park(ptr %addr, i32 %expected, i64 %ns) nounwind {
  %wait = call ptr @_static_synch_function(ptr @_static_synch_wait_fn, ptr @_static_synch_wait)
  %have = icmp ne ptr %wait, null
  br i1 %have, label %go, label %nofn
go:
  %cell = alloca i32, align 4
  store i32 %expected, ptr %cell, align 4
  ; (milliseconds, rounded up, and the longest that the call takes is 4294967294: 0 nanoseconds is for as long as it takes, which is -1)
  %up = add i64 %ns, 999999
  %ms0 = udiv i64 %up, 1000000
  %big = icmp ugt i64 %ms0, 4294967294
  %ms1 = select i1 %big, i64 4294967294, i64 %ms0
  %forever = icmp eq i64 %ns, 0
  %ms2 = select i1 %forever, i64 4294967295, i64 %ms1
  %ms = trunc i64 %ms2 to i32
  %r = call i32 %wait(ptr %addr, ptr %cell, i64 4, i32 %ms)
  ret i32 %r
nofn:
  ; (a system that has not the function: the caller looks at the word again, so the wait that ends at once is right, if a poor one)
  call void @Sleep(i32 1)
  ret i32 0
}
define linkonce_odr void @static_wake(ptr %addr) nounwind {
  %wake = call ptr @_static_synch_function(ptr @_static_synch_wake_fn, ptr @_static_synch_wake)
  %have = icmp ne ptr %wake, null
  br i1 %have, label %go, label %done
go:
  call void %wake(ptr %addr)
  br label %done
done:
  ret void
}
"""
# WebAssembly: the instructions that wait on a word of a memory that is shared and wake those that wait (they return the same as `static_park` does: 0 when woken, 1 when the word was not `expected`, 2 when the time was out)
thread_sync_ir(::WebAssembly, arch::Symbol) = """
declare i32 @llvm.wasm.memory.atomic.wait32(ptr, i32, i64)
declare i32 @llvm.wasm.memory.atomic.notify(ptr, i32)
declare void @static_host_check_exit()
; (a wait that has no end is made of waits of 50 milliseconds, between which the host looks whether another thread ended the program: the caller looks at the word again when this returns)
; (the host is asked before the wait, as well: what a thread has printed is written when it waits, as it would be by a process that waits, and a thread that is told that the program ended does not begin one)
define linkonce_odr i32 @static_park(ptr %addr, i32 %expected, i64 %ns) nounwind {
  call void @static_host_check_exit()
  %forever = icmp eq i64 %ns, 0
  %t = select i1 %forever, i64 50000000, i64 %ns
  %r = call i32 @llvm.wasm.memory.atomic.wait32(ptr %addr, i32 %expected, i64 %t)
  %timedout = icmp eq i32 %r, 2
  %ask = and i1 %timedout, %forever
  br i1 %ask, label %check, label %done
check:
  call void @static_host_check_exit()
  br label %done
done:
  ret i32 %r
}
define linkonce_odr void @static_wake(ptr %addr) nounwind {
  %r = call i32 @llvm.wasm.memory.atomic.notify(ptr %addr, i32 2147483647)
  ret void
}
"""
thread_sync_ir(system::System, arch::Symbol) = error("threads are not made for $(system_symbol(system))")

# the waits and wakes, in `mod`, if they are used (declared)
function link_thread_sync!(mod::LLVM.Module, system::System, arch::Symbol)
    fns = LLVM.functions(mod)
    any(name -> haskey(fns, name) && LLVM.isdeclaration(fns[name]), ("static_park", "static_wake")) || return false
    link_ir!(mod, thread_sync_ir(system, arch))
    return true
end

# the switch, in `mod`, if it is used (declared), for the architecture that the program is made for (which is not that of the module, until the program is retargeted: the target says)
function link_task_switch!(mod::LLVM.Module, system::System, arch::Symbol)
    fns = LLVM.functions(mod)
    haskey(fns, "static_swap_context") && LLVM.isdeclaration(fns["static_swap_context"]) || return false
    link_ir!(mod, task_switch_ir(system, Val(arch)))
    return true
end

## calls that wait

# The calls of libc (and of MPI) that wait for something outside of the program: a thread that is in one is where a collection can go on without it (its registers and its stack are looked at, as with
# `safe_enter` of a lock or a sleep), and does not hold it up for as long as the call waits. These are calls that do not call back into the program, and that do not allocate in the heap: what they are
# given is held by the thread that calls them, whose stack the collector looks at, and objects do not move. (The reductions of MPI are not here: a reduction with an operation of the program calls it.)
const BLOCKING_CALLS = (
    "read", "pread", "readv", "recv", "recvfrom", "recvmsg", "accept", "accept4", "connect", "poll", "ppoll", "select", "pselect", "epoll_wait", "kevent",
    "waitpid", "wait", "wait4", "sleep", "usleep", "pause", "sigwait", "system", "flock", "lockf",
    "getc", "fgetc", "getchar", "fgets", "fread", "getline", "getdelim", "scanf", "fscanf",
    "write", "pwrite", "writev", "send", "sendto", "sendmsg", "fwrite", "fputs", "fflush", "fsync",
    "MPI_Recv", "MPI_Send", "MPI_Ssend", "MPI_Sendrecv", "MPI_Wait", "MPI_Waitall", "MPI_Waitany", "MPI_Waitsome", "MPI_Probe", "MPI_Barrier", "MPI_Bcast",
    "MPI_Gather", "MPI_Gatherv", "MPI_Scatter", "MPI_Scatterv", "MPI_Allgather", "MPI_Allgatherv", "MPI_Alltoall", "MPI_Alltoallv",
)

# Wrap each call of the functions that wait in the commands that enter and leave the state of a thread that waits (`SAFE_ENTER` and `SAFE_EXIT` of the heap, which `static_alloc` is given). For a program
# that has threads and a collector (it is before the heap is linked, so what the heap calls is not wrapped); whether it wrapped any
function wrap_blocking_calls!(mod::LLVM.Module)
    fns = LLVM.functions(mod)
    targets = LLVM.Function[fns[name] for name in BLOCKING_CALLS if haskey(fns, name) && LLVM.isdeclaration(fns[name])]
    isempty(targets) && return false
    i64, ptr = LLVM.Int64Type(), LLVM.PointerType()
    ftype = LLVM.FunctionType(ptr, [i64, i64])
    alloc = haskey(fns, "static_alloc") ? fns["static_alloc"] : LLVM.Function(mod, "static_alloc", ftype)
    enter, leave = LLVM.ConstantInt(i64, Heap.SAFE_ENTER), LLVM.ConstantInt(i64, Heap.SAFE_EXIT)
    zero = LLVM.ConstantInt(i64, 0)
    calls = LLVM.CallInst[]
    for fn in targets, use in LLVM.uses(fn)
        call = LLVM.user(use)
        # (not where the program says why it stops: a thread that is about to abort does not wait for a collection)
        call isa LLVM.CallInst && LLVM.called_operand(call) == fn && LLVM.name(LLVM.parent(LLVM.parent(call))) != "static_errputs" && push!(calls, call)
    end
    LLVM.@dispose builder = LLVM.IRBuilder() begin
        for call in calls
            LLVM.position!(builder, LLVM.before(call))
            LLVM.call!(builder, ftype, alloc, [enter, zero])
            LLVM.position!(builder, LLVM.before(LLVM.Value(LLVM.API.LLVMGetNextInstruction(call))))
            LLVM.call!(builder, ftype, alloc, [leave, zero])
        end
    end
    return !isempty(calls)
end
