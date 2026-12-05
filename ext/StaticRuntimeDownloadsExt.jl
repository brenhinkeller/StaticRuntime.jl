# `Downloads.download` in a program. Julia's drives libcurl's "multi" interface from the event loop of libuv, with
# callbacks into Julia; a program has neither, and one thread that can wait. So this is libcurl's "easy" interface,
# which does the whole transfer in one call and writes to a C stream.

module StaticRuntimeDownloadsExt

using StaticRuntime: @device_override
using Downloads: Downloads, RequestError, Response
using Downloads.Curl.LibCURL: LibCURL, libcurl
using Downloads.Curl: Curl

const NetworkOptions = Curl.NetworkOptions

setopt(curl::Ptr{Cvoid}, option, value::Integer) = @ccall libcurl.curl_easy_setopt(curl::Ptr{Cvoid}, option::Cint; value::Clong)::Cint
setopt(curl::Ptr{Cvoid}, option, value::Ptr) = @ccall libcurl.curl_easy_setopt(curl::Ptr{Cvoid}, option::Cint; value::Ptr{Cvoid})::Cint
function setopt(curl::Ptr{Cvoid}, option, value::String) # (libcurl copies strings)
    GC.@preserve value setopt(curl, option, pointer(value))
end

function response_status(curl::Ptr{Cvoid})
    status = Ref{Clong}(0)
    @ccall libcurl.curl_easy_getinfo(curl::Ptr{Cvoid}, LibCURL.CURLINFO_RESPONSE_CODE::Cint; status::Ptr{Clong})::Cint
    return Int(status[])
end

# Download `url` into the file at `path`, or throw a `RequestError`
function fetch_to_file(url::String, path::String, headers, timeout::Float64)
    file = @ccall fopen(path::Cstring, "wb"::Cstring)::Ptr{Cvoid}
    file == C_NULL && throw(SystemError("opening file $(repr(path))"))
    curl = @ccall libcurl.curl_easy_init()::Ptr{Cvoid}
    list = Ptr{Cvoid}(C_NULL)
    try
        for (name, value) in headers
            line = isempty(value) ? string(name, ";") : string(name, ": ", value)
            list = @ccall libcurl.curl_slist_append(list::Ptr{Cvoid}, line::Cstring)::Ptr{Cvoid}
        end
        setopt(curl, LibCURL.CURLOPT_URL, url)
        setopt(curl, LibCURL.CURLOPT_WRITEDATA, file)
        setopt(curl, LibCURL.CURLOPT_HTTPHEADER, list)
        setopt(curl, LibCURL.CURLOPT_FOLLOWLOCATION, 1)
        setopt(curl, LibCURL.CURLOPT_MAXREDIRS, 50)
        setopt(curl, LibCURL.CURLOPT_USERAGENT, string("curl/", unsafe_string(@ccall(libcurl.curl_version()::Cstring)), " julia/", string(VERSION)))
        isfinite(timeout) && setopt(curl, LibCURL.CURLOPT_TIMEOUT_MS, round(Int, 1000 * timeout))
        roots = NetworkOptions.ca_roots()
        roots === nothing || setopt(curl, LibCURL.CURLOPT_CAINFO, roots)
        code = Int(@ccall libcurl.curl_easy_perform(curl::Ptr{Cvoid})::Cint)
        status = response_status(curl)
        if code != 0 || (startswith(url, "http") && !(200 <= status < 300))
            message = code == 0 ? "" : unsafe_string(@ccall(libcurl.curl_easy_strerror(code::Cint)::Cstring))
            throw(RequestError(url, code, message, Response(nothing, url, status, "", Pair{String,String}[])))
        end
    finally
        @ccall libcurl.curl_slist_free_all(list::Ptr{Cvoid})::Cvoid
        @ccall libcurl.curl_easy_cleanup(curl::Ptr{Cvoid})::Cvoid
        @ccall fclose(file::Ptr{Cvoid})::Cint
    end
    return path
end

@device_override function Downloads.download(url::AbstractString, output::Union{AbstractString,Nothing} = nothing;
                                             headers = Pair{String,String}[], timeout::Real = Inf)
    path = output === nothing ? tempname() : String(output)
    existed = ispath(path)
    try
        fetch_to_file(String(url), path, headers, Float64(timeout))
    catch
        existed || rm(path; force = true)
        rethrow()
    end
    return path
end

end
