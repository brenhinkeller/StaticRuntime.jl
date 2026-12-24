# The file system, with the functions of libc: `stat` and what is made of it (`isfile`, `isdir`, `ispath`, `filesize`,
# `mtime`), `mkdir`, `rm`, `readdir`, `rename` (so `mv`), `cp`, `pwd`, `cd`, `homedir`, `tempdir`, `mktemp`,
# `mktempdir`, `tempname`, `realpath`, the process id, `errno`, and `ENV[name] = value`.
#
# Base does these with libuv (`uv_fs_*`), which needs the event loop. What is different: an error is a `SystemError`
# (with the message of `strerror`), where Base's is an `IOError` that has the code of libuv; a program that catches
# `IOError` for a missing file catches `SystemError` here (and `isfile` and `ispath` don't throw for one that is
# missing, as in Base). (`Mmap` is in `ext/StaticRuntimeMmapExt.jl`.) Not here: `symlink`, `chmod`, `touch`, and the
# others that Base has.

# `errno`, as libc has it (a function that gives where it is: its name is not the same on the systems)
@inline errno_pointer() = errno_pointer(program_system())
@inline errno_pointer(::MacOS) = ccall(:__error, Ptr{Cint}, ())
@inline errno_pointer(::Union{Linux, WebAssembly}) = ccall(:__errno_location, Ptr{Cint}, ())
@inline errno_pointer(::Windows) = windows_errno_pointer()

# the numbers of `errno` that the code looks at: the same on the three systems for the first ones, and not for the others
const E_NOENT, E_ACCES, E_EXIST, E_XDEV, E_NOTDIR, E_ISDIR, E_INVAL = 2, 13, 17, 18, 20, 21, 22
@inline errno_enotempty() = errno_enotempty(program_system())
@inline errno_enotempty(::MacOS) = 66
@inline errno_enotempty(::Union{Linux, WebAssembly}) = 39
@inline errno_enotempty(::Windows) = 41
@inline errno_eloop() = errno_eloop(program_system())
@inline errno_eloop(::MacOS) = 62
@inline errno_eloop(::Union{Linux, WebAssembly}) = 40
@inline errno_eloop(::Windows) = 114
@override Base.Libc.errno() = unsafe_load(errno_pointer())
@override Base.Libc.errno(e::Integer) = (unsafe_store!(errno_pointer(), Cint(e)); nothing)
@override Base.Libc.getpid() = StaticTools.getpid()
@override Base.Libc.strerror(e::Integer) = unsafe_string(ccall(:strerror, Cstring, (Cint,), e))
@override Base.Libc.strerror() = unsafe_string(ccall(:strerror, Cstring, (Cint,), unsafe_load(errno_pointer())))

## the calls of the system, one for each: what the C library has on macOS and Linux, and on Windows the wide function of it or of Windows (`windows.jl`). Where a function is different on a system than on the others, the difference
## is here, so that the code that uses them is the same. (`program_system() isa Windows` is a constant while a program is compiled: the call for the other systems is not in a program for Windows, and the call for Windows is not in the others.)

sys_access(path::String, mode::Integer) = sys_access(program_system(), path, mode) # (`R_OK` 4, `W_OK` 2, `X_OK` 1: Windows has no mode for executing, and a file that is there is one, as libuv has it)
sys_access(::Posix, path::String, mode::Integer) = ccall(:access, Cint, (Cstring, Cint), path, mode)
sys_access(::Windows, path::String, mode::Integer) = win_access(path, mode == 1 ? 0 : mode)
sys_mkdir(path::String, mode::Integer) = sys_mkdir(program_system(), path, mode)
sys_mkdir(::Posix, path::String, mode::Integer) = ccall(:mkdir, Cint, (Cstring, UInt16), path, UInt16(mode))
sys_mkdir(::Windows, path::String, mode::Integer) = win_mkdir(path)
sys_unlink(path::String) = sys_unlink(program_system(), path)
sys_unlink(::Posix, path::String) = ccall(:unlink, Cint, (Cstring,), path)
sys_unlink(::Windows, path::String) = win_unlink(path)
sys_rmdir(path::String) = sys_rmdir(program_system(), path)
sys_rmdir(::Posix, path::String) = ccall(:rmdir, Cint, (Cstring,), path)
sys_rmdir(::Windows, path::String) = win_rmdir(path)
sys_rename(old::String, new::String) = sys_rename(program_system(), old, new)
sys_rename(::Posix, old::String, new::String) = ccall(:rename, Cint, (Cstring, Cstring), old, new)
sys_rename(::Windows, old::String, new::String) = win_rename(old, new)
sys_chmod(path::String, mode::Integer) = sys_chmod(program_system(), path, mode)
sys_chmod(::Posix, path::String, mode::Integer) = ccall(:chmod, Cint, (Cstring, UInt32), path, UInt32(mode))
sys_chmod(::Windows, path::String, mode::Integer) = win_chmod(path, mode)
sys_chdir(path::String) = sys_chdir(program_system(), path)
sys_chdir(::Posix, path::String) = ccall(:chdir, Cint, (Cstring,), path)
sys_chdir(::Windows, path::String) = win_chdir(path)
sys_touch(path::String) = sys_touch(program_system(), path) # (the times of the file are now)
sys_touch(::Posix, path::String) = GC.@preserve path ccall(:utimes, Cint, (Cstring, Ptr{Cvoid}), path, C_NULL)
sys_touch(::Windows, path::String) = win_touch(path)
sys_setenv(name::String, value::String) = sys_setenv(program_system(), name, value)
sys_setenv(::Posix, name::String, value::String) = ccall(:setenv, Cint, (Cstring, Cstring, Cint), name, value, 1)
sys_setenv(::Windows, name::String, value::String) = windows_setenv(name, value)
sys_unsetenv(name::String) = sys_unsetenv(program_system(), name) # (on Windows a variable that is set to nothing is removed)
sys_unsetenv(::Posix, name::String) = ccall(:unsetenv, Cint, (Cstring,), name)
sys_unsetenv(::Windows, name::String) = windows_setenv(name, "")

fs_error(what::AbstractString, path::AbstractString, code::Integer = unsafe_load(errno_pointer())) = throw(SystemError(string(what, "(", repr(path), ")"), Int(code)))

## stat

# `struct stat` of the C library of each system: where the fields are (macOS has the layout with 64-bit inodes, and its
# `stat` of x86 is `stat$INODE64`)
@eval stat_inode64(path, buf) = ccall($(QuoteNode(Symbol("stat\$INODE64"))), Cint, (Cstring, Ptr{UInt8}), path, buf)
@eval lstat_inode64(path, buf) = ccall($(QuoteNode(Symbol("lstat\$INODE64"))), Cint, (Cstring, Ptr{UInt8}), path, buf)
stat_plain(path, buf) = ccall(:stat, Cint, (Cstring, Ptr{UInt8}), path, buf)
lstat_plain(path, buf) = ccall(:lstat, Cint, (Cstring, Ptr{UInt8}), path, buf)
@inline stat_call(path, buf) = program_system() isa MacOS && program_arch() === :x86_64 ? stat_inode64(path, buf) : stat_plain(path, buf)
@inline lstat_call(path, buf) = program_system() isa MacOS && program_arch() === :x86_64 ? lstat_inode64(path, buf) : lstat_plain(path, buf)

@inline load_at(::Type{T}, buf::Vector{UInt8}, offset::Int) where {T} = GC.@preserve buf unsafe_load(Ptr{T}(pointer(buf) + offset))
@inline time_at(buf::Vector{UInt8}, offset::Int) = Float64(load_at(Int64, buf, offset)) + 1e-9 * Float64(load_at(Int64, buf, offset + 8))

function stat_struct(path::AbstractString, call)
    path = String(path)
    program_system() isa Windows && return windows_stat_struct(path)
    buf = zeros(UInt8, 256)
    r = GC.@preserve buf call(path, pointer(buf))
    if r != 0
        # (the code is the one of libuv, which is the negative of the number of the system)
        return Base.Filesystem.StatStruct(path, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0.0, 0.0, Int32(-unsafe_load(errno_pointer())))
    end
    if program_system() isa MacOS
        return Base.Filesystem.StatStruct(path, UInt(load_at(Int32, buf, 0) % UInt32), UInt(load_at(UInt64, buf, 8)), UInt(load_at(UInt16, buf, 4)), Int(load_at(UInt16, buf, 6)),
            UInt(load_at(UInt32, buf, 16)), UInt(load_at(UInt32, buf, 20)), UInt(load_at(Int32, buf, 24) % UInt32), load_at(Int64, buf, 96), Int64(load_at(Int32, buf, 112)),
            load_at(Int64, buf, 104), time_at(buf, 48), time_at(buf, 64), Int32(0))
    elseif layout_arch() === :aarch64
        return Base.Filesystem.StatStruct(path, UInt(load_at(UInt64, buf, 0)), UInt(load_at(UInt64, buf, 8)), UInt(load_at(UInt32, buf, 16)), Int(load_at(UInt32, buf, 20)),
            UInt(load_at(UInt32, buf, 24)), UInt(load_at(UInt32, buf, 28)), UInt(load_at(UInt64, buf, 32)), load_at(Int64, buf, 48), Int64(load_at(Int32, buf, 56)),
            load_at(Int64, buf, 64), time_at(buf, 88), time_at(buf, 104), Int32(0))
    else # (x86_64 Linux)
        return Base.Filesystem.StatStruct(path, UInt(load_at(UInt64, buf, 0)), UInt(load_at(UInt64, buf, 8)), UInt(load_at(UInt32, buf, 24)), Int(load_at(UInt64, buf, 16)),
            UInt(load_at(UInt32, buf, 28)), UInt(load_at(UInt32, buf, 32)), UInt(load_at(UInt64, buf, 40)), load_at(Int64, buf, 48), load_at(Int64, buf, 56),
            load_at(Int64, buf, 64), time_at(buf, 88), time_at(buf, 104), Int32(0))
    end
end

# (an error other than that the file is not there, or not a directory, or not allowed, is an error, as in Base's
# `checkstat`)
function stat_checked(st)
    code = -Int(st.ioerrno)
    (code == 0 || code == E_NOENT || code == E_NOTDIR || code == E_ACCES || code == E_INVAL || code == errno_eloop()) && return st
    fs_error("stat", st.desc, code)
end
@override Base.Filesystem.stat(path::AbstractString) = stat_checked(stat_struct(path, stat_call))
@override Base.Filesystem.lstat(path::AbstractString) = stat_checked(stat_struct(path, lstat_call))
@override Base.ispath(path::String) = sys_access(path, 0) == 0

## directories and files

# whether a file can be read, written or run, as `access` says it
file_access(path::String, mode::Integer) = sys_access(path, mode) == 0
@override Base.Filesystem.isreadable(path::String) = file_access(path, 4)
@override Base.Filesystem.iswritable(path::String) = file_access(path, 2)
@override Base.Filesystem.isexecutable(path::AbstractString) = file_access(String(path), 1)

# `touch`: the file is made if it is not there, and its times are set to now
@override function Base.touch(path::AbstractString)
    path = String(path)
    close(open(path, "a"))
    status = sys_touch(path)
    status == 0 || fs_error("touch", path)
    return path
end

@override function Base.mkdir(path::AbstractString; mode::Integer = 0o777)
    path = String(path)
    sys_mkdir(path, mode) == 0 || fs_error("mkdir", path)
    return path
end

# the names in a directory, sorted (not "." and ".."): `d_name` is at 21 on macOS, and at 19 on Linux
@inline dirent_name_offset() = dirent_name_offset(program_system())
@inline dirent_name_offset(::MacOS) = 21
@inline dirent_name_offset(::Union{Linux, WebAssembly}) = 19
# (macOS on x86-64 has the functions that make the entries with 64-bit inode numbers, which the offset above is of, under other names, as it has `stat`)
@eval opendir_inode64(dir) = ccall($(QuoteNode(Symbol("opendir\$INODE64"))), Ptr{Cvoid}, (Cstring,), dir)
@eval readdir_inode64(handle) = ccall($(QuoteNode(Symbol("readdir\$INODE64"))), Ptr{UInt8}, (Ptr{Cvoid},), handle)
opendir_plain(dir) = ccall(:opendir, Ptr{Cvoid}, (Cstring,), dir)
readdir_plain(handle) = ccall(:readdir, Ptr{UInt8}, (Ptr{Cvoid},), handle)
@inline opendir_call(dir) = program_system() isa MacOS && program_arch() === :x86_64 ? opendir_inode64(dir) : opendir_plain(dir)
@inline readdir_call(handle) = program_system() isa MacOS && program_arch() === :x86_64 ? readdir_inode64(handle) : readdir_plain(handle)
@override function Base.readdir(dir::AbstractString; join::Bool = false, sort::Bool = true)
    dir = String(dir)
    if program_system() isa Windows
        names = windows_readdir_names(dir)
        entries = join ? String[joinpath(dir, name) for name in names] : names
        sort && sort!(entries)
        return entries
    end
    handle = opendir_call(dir)
    handle == C_NULL && fs_error("readdir", dir)
    entries = String[]
    while true
        entry = readdir_call(handle)
        entry == C_NULL && break
        name = unsafe_string(entry + dirent_name_offset())
        (name == "." || name == "..") && continue
        push!(entries, join ? joinpath(dir, name) : name)
    end
    ccall(:closedir, Cint, (Ptr{Cvoid},), handle)
    sort && sort!(entries)
    return entries
end
@override Base.readdir(; join::Bool = false, sort::Bool = true) = readdir(pwd(); join, sort)

@override function Base.rm(path::AbstractString; force::Bool = false, recursive::Bool = false, allow_delayed_delete::Bool = true)
    path = String(path)
    st = lstat(path)
    if !ispath(st)
        force && return nothing
        fs_error("unlink", path, 2)
    end
    if islink(st) || !isdir(st)
        sys_unlink(path) == 0 || (force && unsafe_load(errno_pointer()) == E_NOENT) || fs_error("unlink", path)
    else
        if recursive
            for name in readdir(path)
                rm(joinpath(path, name); force, recursive = true)
            end
        end
        sys_rmdir(path) == 0 || (force && unsafe_load(errno_pointer()) == E_NOENT) || fs_error("rmdir", path)
    end
    return nothing
end

@override function Base.rename(oldpath::AbstractString, newpath::AbstractString)
    oldpath, newpath = String(oldpath), String(newpath)
    sys_rename(oldpath, newpath) == 0 || fs_error("rename", oldpath)
    return newpath
end

# `chmod`, `symlink` and `readlink` (Base calls libjulia's and libuv's functions of the same name)
@override function Base.chmod(path::AbstractString, mode::Integer; recursive::Bool = false)
    path = String(path)
    sys_chmod(path, mode) == 0 || fs_error("chmod", path)
    if recursive && isdir(path)
        for p in readdir(path)
            islink(joinpath(path, p)) || chmod(joinpath(path, p), mode; recursive = true)
        end
    end
    return path
end
@override function Base.symlink(target::AbstractString, link::AbstractString; dir_target::Bool = false)
    ccall(:symlink, Cint, (Cstring, Cstring), String(target), String(link)) == 0 || fs_error("symlink", link)
    return nothing
end
@override function Base.readlink(path::AbstractString)
    path = String(path)
    size = 256
    while true
        buf = Vector{UInt8}(undef, size)
        n = GC.@preserve buf ccall(:readlink, Int, (Cstring, Ptr{UInt8}, Csize_t), path, pointer(buf), size)
        n < 0 && fs_error("readlink", path)
        n < size && return String(resize!(buf, n))
        size *= 2
    end
end

# The entries of a directory as `DirEntry`s (what `walkdir` reads): of a kind that is not known (`UV_DIRENT_UNKNOWN`), so
# that `isdir` and `islink` of one ask `stat`, as Base does for a file system that does not say
@override function Base.Filesystem.readdir(dir::AbstractString, ::Type{Base.Filesystem.DirEntry}; sort::Bool = true)
    dir = String(dir)
    return [Base.Filesystem.DirEntry(dir, name, Cint(0)) for name in readdir(dir; sort)]
end

# a copy of a file (what it has, and the mode), or of a directory with what is in it
function copy_tree(src::String, dst::String, force::Bool)
    if isdir(src)
        ispath(dst) ? (force ? rm(dst; recursive = true) : throw(ArgumentError(string("'", dst, "' exists. `force=true` is required to remove '", dst, "' before copying.")))) : nothing
        mkdir(dst)
        for name in readdir(src)
            copy_tree(joinpath(src, name), joinpath(dst, name), force)
        end
    else
        if ispath(dst)
            force || throw(ArgumentError(string("'", dst, "' exists. `force=true` is required to remove '", dst, "' before copying.")))
            rm(dst; recursive = true)
        end
        input = open(src)
        bytes = read(input)
        close(input)
        output = open(dst, "w")
        write(output, bytes)
        close(output)
    end
    return dst
end
@override Base.cp(src::AbstractString, dst::AbstractString; force::Bool = false, follow_symlinks::Bool = false) = copy_tree(String(src), String(dst), force)

# `mv`: a `rename`, and a copy and removal where that can't be done (another device)
@override function Base.mv(src::AbstractString, dst::AbstractString; force::Bool = false)
    src, dst = String(src), String(dst)
    if ispath(dst) && !force
        throw(ArgumentError(string("'", dst, "' exists. `force=true` is required to remove '", dst, "' before moving.")))
    end
    if sys_rename(src, dst) != 0
        code = unsafe_load(errno_pointer())
        if code == E_XDEV # not the same device
            copy_tree(src, dst, true)
            rm(src; recursive = true)
        elseif force && ispath(dst) && code != E_NOENT
            rm(dst; recursive = true)
            sys_rename(src, dst) == 0 || fs_error("rename", src)
        else
            fs_error("rename", src, code)
        end
    end
    return dst
end

@override function Base.pwd()
    program_system() isa Windows && return windows_pwd()
    buffer = zeros(UInt8, 4096)
    p = GC.@preserve buffer ccall(:getcwd, Ptr{UInt8}, (Ptr{UInt8}, Csize_t), pointer(buffer), 4096)
    p == C_NULL && fs_error("pwd", "")
    return GC.@preserve buffer unsafe_string(pointer(buffer))
end
@override function Base.cd(dir::AbstractString)
    dir = String(dir)
    sys_chdir(dir) == 0 || fs_error("cd", dir)
    return nothing
end
@override Base.cd() = cd(homedir())
@override function Base.cd(f::Function, dir::AbstractString)
    old = pwd()
    cd(dir)
    try
        return f()
    finally
        cd(old)
    end
end

# the name of the computer
@override function Base.gethostname()
    program_system() isa Windows && return windows_hostname()
    buffer = zeros(UInt8, 256)
    status = GC.@preserve buffer ccall(:gethostname, Cint, (Ptr{UInt8}, Csize_t), pointer(buffer), 255)
    status == 0 || fs_error("gethostname", "")
    return unsafe_string(pointer(buffer))
end

@override function Base.realpath(path::AbstractString)
    path = String(path)
    program_system() isa Windows && return windows_realpath(path)
    p = ccall(:realpath, Ptr{UInt8}, (Cstring, Ptr{UInt8}), path, C_NULL)
    p == C_NULL && fs_error("realpath", path)
    s = unsafe_string(p)
    ccall(:free, Cvoid, (Ptr{UInt8},), p)
    return s
end

## where things are, and temporary files

@override Base.homedir() = program_system() isa Windows ? (h = get(ENV, "USERPROFILE", ""); isempty(h) ? "C:\\" : h) : (h = get(ENV, "HOME", ""); isempty(h) ? "/" : h)
@override Base.tempdir() = program_system() isa Windows ? windows_tempdir() : unix_tempdir()
# (`TMPDIR`, else `/tmp`; a cosmopolitan program may be on Windows, which has no `/tmp` but has `TEMP`, and where the other systems have none)
function unix_tempdir()
    t = get(ENV, "TMPDIR", "")
    program_system() === Linux{:cosmo}() && isempty(t) && (t = get(ENV, "TEMP", ""))
    return isempty(t) ? "/tmp" : (endswith(t, "/") && length(t) > 1 ? t[1:end-1] : t)
end

# (a name that does not exist, made as `mkstemp` makes one)
@override function Base.tempname(parent::AbstractString = tempdir(); max_tries::Int = 100, cleanup::Bool = true)
    program_system() isa Windows && return windows_tempname(String(parent))
    template = string(joinpath(String(parent), "jl_"), "XXXXXX")
    fd = GC.@preserve template ccall(:mkstemp, Cint, (Ptr{UInt8},), pointer(template))
    fd < 0 && fs_error("tempname", template)
    ccall(:close, Cint, (Cint,), fd)
    ccall(:unlink, Cint, (Cstring,), template)
    return template
end
@override function Base.mktemp(parent::AbstractString = tempdir(); cleanup::Bool = true)
    program_system() isa Windows && return windows_mktemp(String(parent))
    template = Vector{UInt8}(string(joinpath(String(parent), "jl_"), "XXXXXX\0"))
    fd = GC.@preserve template ccall(:mkstemp, Cint, (Ptr{UInt8},), pointer(template))
    fd < 0 && fs_error("mktemp", String(copy(template)))
    path = String(template[1:end-1])
    fp = ccall(:fdopen, Ptr{Cvoid}, (Cint, Cstring), fd, "r+")
    return path, StaticFile(fp)
end
@override function Base.mktemp(f::Function, parent::AbstractString = tempdir(); cleanup::Bool = true)
    path, io = mktemp(parent)
    try
        return f(path, io)
    finally
        close(io)
        rm(path; force = true)
    end
end
@override function Base.mktempdir(parent::AbstractString = tempdir(); prefix::AbstractString = "jl_", cleanup::Bool = true)
    program_system() isa Windows && return windows_mktempdir(String(parent), String(prefix))
    template = Vector{UInt8}(string(joinpath(String(parent), String(prefix)), "XXXXXX\0"))
    p = GC.@preserve template ccall(:mkdtemp, Ptr{UInt8}, (Ptr{UInt8},), pointer(template))
    p == C_NULL && fs_error("mktempdir", String(copy(template)))
    return String(template[1:end-1])
end
@override function Base.mktempdir(f::Function, parent::AbstractString = tempdir(); prefix::AbstractString = "jl_", cleanup::Bool = true)
    path = mktempdir(parent; prefix)
    try
        return f(path)
    finally
        rm(path; force = true, recursive = true)
    end
end

## the environment

@override function Base.setindex!(::Base.EnvDict, value, name::AbstractString)
    name, value = String(name), String(value)
    sys_setenv(name, value) == 0 || fs_error("setenv", name)
    return value
end
@override function Base.delete!(::Base.EnvDict, name::AbstractString)
    sys_unsetenv(String(name))
    return nothing
end

# Reading: Base has these (`getindex`, `get`, `haskey` of `ENV` are made of them) for the host's system when it is compiled, and on a Windows host they call functions of Windows by the names that the program does not have
@override function Base.access_env(onError::Function, var::AbstractString)
    if program_system() isa Windows
        value = windows_getenv(var)
        return value === nothing ? onError(var) : value
    end
    val = ccall(:getenv, Cstring, (Cstring,), var)
    return val == C_NULL ? onError(var) : unsafe_string(val)
end
@override Base._hasenv(s::AbstractString) = program_system() isa Windows ? windows_getenv(s) !== nothing : ccall(:getenv, Cstring, (Cstring,), s) != C_NULL

# Going through the environment: the entries are `NAME=value`, in the array that the C library keeps (on Windows a block that Windows keeps, and the names are in upper case, as Julia has them there). Base has this for the host's system
# when it is compiled, and what it calls is not what the target has.
function environ_entries()
    program_system() isa MacOS && return unsafe_load(ccall(:_NSGetEnviron, Ptr{Ptr{Ptr{UInt8}}}, ()))
    program_system() isa WebAssembly && return Ptr{Ptr{UInt8}}(1)
    return unsafe_load(cglobal(:environ, Ptr{Ptr{UInt8}}))
end
@override function Base.iterate(::Base.EnvDict, i = 0)
    if program_system() isa Windows
        # (`i` is where the next entry is in the block; the name of a hidden variable, `=C:=...`, starts with `=`)
        while true
            found = windows_environ_entry(i)
            found === nothing && return nothing
            text, i = found
            m = findnext('=', text, nextind(text, firstindex(text)))
            m === nothing && continue
            return (Pair{String, String}(uppercase(text[1:prevind(text, m)]), text[nextind(text, m):end]), i)
        end
    end
    # (a module for WebAssembly asks the host for the entries, one at a time)
    entries = program_system() isa WebAssembly ? Ptr{Ptr{UInt8}}(1) : environ_entries()
    entries == C_NULL && error("Failed to resolve `environ`.")
    while true
        entry = program_system() isa WebAssembly ? (@symbolcall environ_at(i::Int64)::Ptr{UInt8}) : unsafe_load(entries, i + 1)
        entry == C_NULL && return nothing
        text = unsafe_string(Ptr{UInt8}(entry))
        i += 1
        m = findfirst('=', text)
        m === nothing && continue
        return (Pair{String, String}(text[1:prevind(text, m)], text[nextind(text, m):end]), i)
    end
end

## `memrchr` is not in the C library of macOS (Julia's own is in libjulia)

function memrchr_loop(a, b, i::Int)
    fst = firstindex(a)
    j = i
    while j >= fst
        @inbounds a[j] == b && return j
        j -= 1
    end
    return nothing
end
@override Base.memrchr(a::Base.DenseUInt8, b::UInt8, i::Int) = memrchr_loop(a, b, i)
@override Base.memrchr(a::Base.DenseInt8, b::Int8, i::Int) = memrchr_loop(a, b, i)

## `Threads.@threads`: the program has one thread, so the loop runs on it, in order (a loop that has no race gives what it gives with more)

# With `nthreads = 1` the loop runs in a task, as in Julia (so it has the random numbers that a task made there has: see `split_rng!`); with `nthreads = 0` there are no stacks for a task, and it runs on the caller's
@override function Base.Threads.threading_run(fun, static)
    if have_threads()
        # (with threads: a task for each, `fun(i)` being the share of the thread `i`. With `:static` the task is on the thread `i`, and with the others it is put on the threads in turn)
        n = Threads.threadpoolsize()
        tasks = Vector{Task}(undef, n)
        for i in 1:n
            t = Task(() -> fun(i))
            setfield!(t, :sticky, static)
            static && setfield!(t, :priority, UInt16(i))
            tasks[i] = t
            schedule(t)
        end
        for i in 1:n
            Base._wait(tasks[i])
        end
        failed = filter!(istaskfailed, tasks)
        isempty(failed) || throw(CompositeException(Any[TaskFailedException(t) for t in failed]))
        return nothing
    end
    if program_nthreads() >= 1
        t = Task(() -> fun(1))
        schedule(t)
        Base._wait(t)
        istaskfailed(t) && throw(CompositeException(Any[TaskFailedException(t)]))
        return nothing
    end
    fun(1)
    return nothing
end

@override Base.Threads.threadpoolsize(pool::Symbol = :default) = max(program_nthreads(), 1)
