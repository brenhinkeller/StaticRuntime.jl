# The loader of the libraries that a program calls functions of: `static_library_symbol(i)` is the address of the function number `i`, which
# is found the first time that it is needed (`dlopen` of the library, and `dlsym`).
#
# This is written in Julia, over raw pointers, and compiled like the heap (see `heap.jl`): it must not allocate with the collector, throw or
# dispatch. What it knows is a table that the linker writes for the program (`define_library_table!` in `libraries.jl`), as words:
#
#     nlibs, nsymbols,
#     for each library: the path that it had when compiling (a C string), its file name (a C string, or 0), a list of the libraries that it needs as
#                       { count, number of each... } (or 0), and one word that is not used,
#     for each function: the number of its library, and its name (a C string)
#
# A library is opened after those that it needs: they are opened by their paths, so that the names that it has for them (`@rpath/libgmp.10.dylib`,
# `libgmp.so.10`) are those of libraries that are loaded, which the system finds before it looks for files. A library that has a file name is
# looked for next to the program first, in the folder `lib` of it (where `libraries = :bundle` puts them), and then at its path.

module Loader

using StaticTools: StaticTools, calloc, free, fflush, fwrite, strlen, dlerror, dladdr, @symbolcall, @c_str, executable_path!, parent_directory!

const RTLD_NOW = Int32(2)
# the words of the state: the handles of the libraries, the functions that were found, the folder of the program (a C string; 1 if not known), whether libblastrampoline has been told what to forward to, and the lock of the loader (the fifth, which `try_lock` and `unlock_loader` name by its place)
const S_HANDLES, S_SYMBOLS, S_DIRECTORY, S_LBT = 1, 2, 3, 4

@inline table() = Base.llvmcall(("""
    @_static_libs = external hidden global i64
    define i64 @table() alwaysinline {
      ret i64 ptrtoint (ptr @_static_libs to i64)
    }""", "table"), UInt, Tuple{})

@inline state() = Base.llvmcall(("""
    @_static_library_state = linkonce_odr hidden global [8 x i64] zeroinitializer, align 16
    define i64 @state() alwaysinline {
      ret i64 ptrtoint (ptr @_static_library_state to i64)
    }""", "state"), UInt, Tuple{})

@inline sget(i::Int) = unsafe_load(Ptr{UInt}(state()), i)
@inline sset(i::Int, v::UInt) = unsafe_store!(Ptr{UInt}(state()), v, i)
@inline ld(p::UInt, i::Int) = unsafe_load(Ptr{UInt}(p), i + 1)
@inline st(p::UInt, i::Int, v::UInt) = unsafe_store!(Ptr{UInt}(p), v, i + 1)
@inline byte(p::UInt, i::Int) = unsafe_load(Ptr{UInt8}(p), i + 1)

# one thread at a time opens libraries and looks for functions (the tables are shared by the threads of the program)
@inline try_lock() = Base.llvmcall(("""
    define i64 @try_lock(i64 %base) alwaysinline {
      %p = inttoptr i64 %base to ptr
      %g = getelementptr i64, ptr %p, i64 4
      %r = cmpxchg ptr %g, i64 0, i64 1 acquire monotonic
      %ok = extractvalue { i64, i1 } %r, 1
      %z = zext i1 %ok to i64
      ret i64 %z
    }""", "try_lock"), UInt, Tuple{UInt}, state()) != 0
@inline unlock_loader() = Base.llvmcall(("""
    define void @unlock_loader(i64 %base) alwaysinline {
      %p = inttoptr i64 %base to ptr
      %g = getelementptr i64, ptr %p, i64 4
      store atomic i64 0, ptr %g release, align 8
      ret void
    }""", "unlock_loader"), Cvoid, Tuple{UInt}, state())
@inline function lock_loader()
    while !try_lock()
        @symbolcall sched_yield()::Int32
    end
    return
end

# a word of the tables, read and written so that what was written before it is seen with it (the functions that were found are read by a thread without the lock)
# (a word of the state: the global is named in the code, as an address that is a sum with it would be taken for a pointer to an object of Julia)
@inline load_state_acquire(i::Int) = Base.llvmcall(("""
    @_static_library_state = linkonce_odr hidden global [8 x i64] zeroinitializer, align 16
    define i64 @load_state(i64 %i) alwaysinline {
      %k = sub i64 %i, 1
      %p = getelementptr i64, ptr @_static_library_state, i64 %k
      %v = load atomic i64, ptr %p acquire, align 8
      ret i64 %v
    }""", "load_state"), UInt, Tuple{Int}, i)
@inline store_state_release(i::Int, v::UInt) = Base.llvmcall(("""
    @_static_library_state = linkonce_odr hidden global [8 x i64] zeroinitializer, align 16
    define void @store_state(i64 %i, i64 %v) alwaysinline {
      %k = sub i64 %i, 1
      %p = getelementptr i64, ptr @_static_library_state, i64 %k
      store atomic i64 %v, ptr %p release, align 8
      ret void
    }""", "store_state"), Cvoid, Tuple{Int, UInt}, i, v)
@inline load_acquire(addr::UInt) = Base.llvmcall(("""
    define i64 @load_acquire(i64 %a) alwaysinline {
      %p = inttoptr i64 %a to ptr
      %v = load atomic i64, ptr %p acquire, align 8
      ret i64 %v
    }""", "load_acquire"), UInt, Tuple{UInt}, addr)
@inline store_release(addr::UInt, v::UInt) = Base.llvmcall(("""
    define void @store_release(i64 %a, i64 %v) alwaysinline {
      %p = inttoptr i64 %a to ptr
      store atomic i64 %v, ptr %p release, align 8
      ret void
    }""", "store_release"), Cvoid, Tuple{UInt, UInt}, addr, v)

@inline cstring_length(p::UInt) = strlen(Ptr{UInt8}(p))

@inline write_text(p::UInt) = @symbolcall write(Int32(2)::Int32, Ptr{UInt8}(p)::Ptr{UInt8}, UInt(cstring_length(p))::UInt)::Int # (`write`, as in `out_of_memory.jl`: not `fwrite` of a descriptor, which is `_write` on a Windows host)

# say what is wrong, on the standard error, and stop
@noinline function fail(what::UInt, path::UInt)
    head = c"Cannot use a library that the program calls functions of: "
    sep = c" "
    nl = c"\n"
    GC.@preserve head sep nl begin
        write_text(UInt(pointer(head)))
        write_text(what)
        write_text(UInt(pointer(sep)))
        write_text(path)
        write_text(UInt(pointer(nl)))
        # (what the system's loader says of it: which library that it needs it did not find, a symbol that is missing)
        reason = UInt(dlerror())
        if reason != 0
            write_text(reason)
            write_text(UInt(pointer(nl)))
        end
    end
    StaticTools.exit(1) # (`Union{}`: the code that follows a call of this is not made)
end

include("out_of_memory.jl") # (the same as the heap has)

# The path of the file that has the table (the program, or the shared library that it is part of) in `buffer`, which has
# room for `cap` bytes: its length, or 0 if the system doesn't say, or says a path that is not absolute (the name that
# the program was started with)
@noinline function image_path(buffer::UInt, cap::Int)
    info = UInt(calloc(4, 8)) # (`Dl_info`: the file name, ...)
    info == 0 && out_of_memory()
    ok = dladdr(Ptr{Cvoid}(table()), Ptr{Cvoid}(info))
    fname = ld(info, 0)
    free(Ptr{UInt8}(info))
    (ok == 0 || fname == 0 || byte(fname, 0) != UInt8('/')) && return 0
    n = cstring_length(fname)
    n >= cap && return 0
    i = 0
    while i <= n
        unsafe_store!(Ptr{UInt8}(buffer), byte(fname, i), i + 1)
        i += 1
    end
    return n
end

# The folder of the program, as a C string that is never freed (or 1: not known): the path of the file up to its last
# separator (StaticTools has the path of the program, `executable_path!`, and the cut, `parent_directory!`). It is allocated once, for the
# whole run, and not again.
@noinline function program_directory()
    d = sget(S_DIRECTORY)
    d != 0 && return d
    cap = 4096
    buffer = UInt(calloc(1, cap + 1))
    buffer == 0 && out_of_memory()
    n = image_path(buffer, cap)
    n == 0 && (n = executable_path!(Ptr{UInt8}(buffer), cap))
    if n <= 0
        free(Ptr{UInt8}(buffer))
        sset(S_DIRECTORY, UInt(1))
        return UInt(1)
    end
    # (up to the last separator, which is replaced by the end of the string: "/" if it is the first character, and "." if there is none)
    parent_directory!(Ptr{UInt8}(buffer), n)
    sset(S_DIRECTORY, buffer)
    return buffer
end

# the path `directory/lib/name` as a new C string (to be freed)
@noinline function bundled_path(directory::UInt, name::UInt)
    nd, nn = cstring_length(directory), cstring_length(name)
    p = UInt(calloc(1, nd + nn + 6))
    p == 0 && out_of_memory()
    i = 0
    while i < nd
        unsafe_store!(Ptr{UInt8}(p), byte(directory, i), i + 1)
        i += 1
    end
    lib = c"/lib/"
    GC.@preserve lib begin
        j = 0
        while j < 5
            unsafe_store!(Ptr{UInt8}(p), unsafe_load(pointer(lib), j + 1), nd + j + 1)
            j += 1
        end
    end
    k = 0
    while k < nn
        unsafe_store!(Ptr{UInt8}(p), byte(name, k), nd + 5 + k + 1)
        k += 1
    end
    if Sys.iswindows() # (`LoadLibraryExA` with an altered search path does not take a slash that leans the other way)
        unsafe_store!(Ptr{UInt8}(p), UInt8('\\'), nd + 1)
        unsafe_store!(Ptr{UInt8}(p), UInt8('\\'), nd + 5)
    end
    return p
end

# the handle of the library number `j` (from 0), opened with those that it needs before it
@noinline function open_library(j::Int)
    handles = sget(S_HANDLES)
    h = ld(handles, j)
    h != 0 && return h
    tbl = table()
    entry = 2 + 4j
    path = ld(tbl, entry)
    name = ld(tbl, entry + 1)
    deps = ld(tbl, entry + 2)
    if deps != 0
        n = ld(deps, 0) % Int
        k = 0
        while k < n
            open_library(ld(deps, 1 + k) % Int)
            k += 1
        end
    end
    h = UInt(0)
    if name != 0
        directory = program_directory()
        if directory != 1
            p = bundled_path(directory, name)
            h = UInt(@symbolcall dlopen(Ptr{UInt8}(p)::Ptr{UInt8}, RTLD_NOW::Int32)::Ptr{Cvoid})
            free(Ptr{UInt8}(p))
        end
    end
    if h == 0
        h = UInt(@symbolcall dlopen(Ptr{UInt8}(path)::Ptr{UInt8}, RTLD_NOW::Int32)::Ptr{Cvoid})
    end
    if h == 0
        what = c"cannot open"
        GC.@preserve what fail(UInt(pointer(what)), path)
    end
    st(handles, j, h)
    lbt = ld(tbl, entry + 3)
    lbt != 0 && sget(S_LBT) == 0 && forward_blas(lbt)
    return h
end

@inline call_forward(f::UInt, lib::UInt, suffix::UInt) = Base.llvmcall(("""
    define i32 @fwd(i64 %f, i64 %lib, i64 %suffix) alwaysinline {
      %fp = inttoptr i64 %f to ptr
      %lp = inttoptr i64 %lib to ptr
      %sp = inttoptr i64 %suffix to ptr
      %r = call i32 %fp(ptr %lp, i32 0, i32 0, ptr %sp)
      ret i32 %r
    }""", "fwd"), Int32, Tuple{UInt, UInt, UInt}, f, lib, suffix)

# The path to open for a library that is in the folder `lib` next to the program, if it is there (`name`, not 0), and else the path that it had when compiling
@noinline function bundled_or(path::UInt, name::UInt)
    name == 0 && return path
    directory = program_directory()
    directory == 1 && return path
    p = bundled_path(directory, name)
    h = UInt(@symbolcall dlopen(Ptr{UInt8}(p)::Ptr{UInt8}, RTLD_NOW::Int32)::Ptr{Cvoid})
    h == 0 || return UInt(p)
    free(Ptr{UInt8}(p))
    return path
end

# Tell libblastrampoline, which a library that was loaded is linked to, where the BLAS and LAPACK of the program are:
# the libraries that it was forwarding to when compiling, in the order that they were loaded in, as Julia does when it
# starts. `block` is { path of libblastrampoline, its name in `lib` or 0, number of libraries, (path, name in `lib` or 0, suffix or 0)... }.
# (With `libraries = :bundle` it is the libblastrampoline that is in `lib` that the libraries are linked to, and so that one is told, and to forward to the OpenBLAS that is in `lib`.)
@noinline function forward_blas(block::UInt)
    sset(S_LBT, UInt(1))
    lbt = bundled_or(ld(block, 0), ld(block, 1))
    h = UInt(@symbolcall dlopen(Ptr{UInt8}(lbt)::Ptr{UInt8}, RTLD_NOW::Int32)::Ptr{Cvoid})
    if h == 0
        what = c"cannot open"
        GC.@preserve what fail(UInt(pointer(what)), lbt)
    end
    name = c"lbt_forward"
    f = GC.@preserve name UInt(@symbolcall dlsym(Ptr{UInt8}(h)::Ptr{UInt8}, pointer(name)::Ptr{UInt8})::Ptr{Cvoid})
    f == 0 && return
    n = ld(block, 2) % Int
    i = 0
    while i < n
        call_forward(f, bundled_or(ld(block, 3 + 3i), ld(block, 4 + 3i)), ld(block, 5 + 3i))
        i += 1
    end
    return
end

# the function number `i` (from 0) of the table, found when it is first needed
function symbol(i::Int)
    cache = load_state_acquire(S_SYMBOLS)
    if cache != 0
        f = load_acquire(UInt(cache) + UInt(8i))
        f != 0 && return Ptr{UInt8}(f)
    end
    lock_loader() # (a thread that is late finds what the first has found)
    cache = sget(S_SYMBOLS)
    if cache == 0
        tbl = table()
        nlibs, nsyms = ld(tbl, 0) % Int, ld(tbl, 1) % Int
        handles = UInt(calloc(max(nlibs, 1), 8))
        cache = UInt(calloc(max(nsyms, 1), 8))
        (handles == 0 || cache == 0) && out_of_memory()
        sset(S_HANDLES, handles)
        store_state_release(S_SYMBOLS, cache) # (after the tables are made)
    end
    f = ld(cache, i)
    if f == 0
        tbl = table()
        nlibs = ld(tbl, 0) % Int
        entry = 2 + 4nlibs + 2i
        h = open_library(ld(tbl, entry) % Int)
        name = ld(tbl, entry + 1)
        f = UInt(@symbolcall dlsym(Ptr{UInt8}(h)::Ptr{UInt8}, Ptr{UInt8}(name)::Ptr{UInt8})::Ptr{Cvoid})
        if f == 0
            what = c"has no function"
            GC.@preserve what fail(UInt(pointer(what)), name)
        end
        store_release(UInt(cache) + UInt(8i), f)
    end
    unlock_loader()
    return Ptr{UInt8}(f)
end

end # module Loader
