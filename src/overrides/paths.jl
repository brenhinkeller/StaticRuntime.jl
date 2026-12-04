# Paths on a Windows host. Base chooses the separator and the meaning of a drive when it is compiled, for the host's system, so a program made on a Windows host would join its paths with `\` and take `C:` for a drive, whatever
# it is made for. A program for Linux, macOS or WebAssembly has paths with `/` (`joinpath("/tmp", "a")` is `/tmp/a`), and Windows takes `/` too, so on a Windows host the paths of Base are the POSIX ones: what is here is
# what Base has for the other systems (`path.jl`), with the check for a drive letter at the start of an absolute path, which Windows has as well.
#
# The functions have names of their own so that they run, and are tested, on any host; they are what Base's are only where the host is Windows (the other hosts' Base is the same code).

# (`\` is one too for a program for Windows, as in Base there)
posix_isseparator(c::Char) = c === '/' || (program_system() isa Windows && c === '\\')
posix_isseparator(c::UInt8) = c === UInt8('/') || (program_system() isa Windows && c === UInt8('\\'))

# (a letter, and `:`, and a separator: `C:/` and `C:\` start an absolute path of Windows)
function posix_isabspath(path::String)
    isempty(path) && return false
    posix_isseparator(codeunit(path, 1)) && return true
    n = ncodeunits(path)
    if n >= 3 && codeunit(path, 2) == UInt8(':') && (codeunit(path, 3) == UInt8('/') || codeunit(path, 3) == UInt8('\\'))
        c = codeunit(path, 1)
        return (UInt8('a') <= c <= UInt8('z')) || (UInt8('A') <= c <= UInt8('Z'))
    end
    return false
end

function posix_splitdir(path::String)::Tuple{String, String}
    lastsepind = findlast(posix_isseparator, path)
    lastsepind === nothing && return "", path
    dir = path[1:something(findprev(!posix_isseparator, path, lastsepind), 1)]
    tail = path[nextind(path, lastsepind):end]
    return dir, tail
end

function posix_isdirpath(path::String)::Bool
    _, after_last_separator = posix_splitdir(path)
    return after_last_separator in ("", ".", "..")
end

function posix_joinpath(paths::Union{Tuple, AbstractVector})::String
    isempty(paths) && throw(ArgumentError("collection of path components must be non-empty"))
    path = String(paths[1])
    for i in firstindex(paths)+1:lastindex(paths)
        p = String(paths[i])
        if posix_isabspath(p)
            path = p
        elseif isempty(path) || posix_isseparator(path[end])
            path *= p
        else
            path *= "/" * p
        end
    end
    return path
end

function posix_normpath(path::String)
    # (the drive of an absolute path of Windows is left as it is, and the rest is normalized after it)
    if posix_isabspath(path) && !posix_isseparator(codeunit(path, 1))
        return string(path[1:2], posix_normpath(path[3:end]))
    end
    isabs = posix_isabspath(path)
    isdir = posix_isdirpath(path)
    parts = String[]
    for part in split(path, posix_isseparator; keepempty = false)
        push!(parts, String(part))
    end
    filter!(!=("."), parts)
    while true
        clean = true
        for j = 1:length(parts)-1
            if parts[j] != ".." && parts[j+1] == ".."
                deleteat!(parts, j:j+1)
                clean = false
                break
            end
        end
        clean && break
    end
    if isabs
        while !isempty(parts) && parts[1] == ".."
            popfirst!(parts)
        end
    elseif isempty(parts)
        push!(parts, ".")
    end
    path = join(parts, "/")
    isabs && (path = "/" * path)
    isdir && !posix_isdirpath(path) && (path *= "/")
    return path
end

posix_abspath(a::String)::String = posix_normpath(posix_isabspath(a) ? a : posix_joinpath((pwd(), a)))

@static if Sys.iswindows()
    @device_override Base.Filesystem.isseparator(c::Char) = posix_isseparator(c)
    @device_override Base.Filesystem.isseparator(c::UInt8) = posix_isseparator(c)
    @device_override Base.Filesystem.splitdrive(path::String) = ("", path)
    @device_override Base.Filesystem.isabspath(path::String) = posix_isabspath(path)
    @device_override Base.Filesystem.isdirpath(path::String) = posix_isdirpath(path)
    @device_override Base.Filesystem.joinpath(paths::Union{Tuple, AbstractVector}) = posix_joinpath(paths)
    @device_override Base.Filesystem.normpath(path::String) = posix_normpath(path)
    @device_override Base.Filesystem.abspath(path::String) = posix_abspath(path)
    @device_override Base.Filesystem._splitdir_nodrive(drive::String, path::String) = (let (d, t) = posix_splitdir(path); (drive * d, t) end)
end
