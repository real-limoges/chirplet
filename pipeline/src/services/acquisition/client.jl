"""Seconds allowed to open a connection and to receive a whole response; both must be positive."""
struct HttpDeadlines
    connect_seconds::Int
    read_seconds::Int
    function HttpDeadlines(connect_seconds::Integer, read_seconds::Integer)
        # HTTP.jl reads 0 as "wait forever", so a zero deadline is no deadline.
        (connect_seconds > 0 && read_seconds > 0) ||
            throw(ArgumentError("HTTP deadlines must be positive, got connect=$connect_seconds read=$read_seconds"))
        new(connect_seconds, read_seconds)
    end
end

"""Deadlines from a config table with `connect_timeout` and `read_timeout` keys."""
HttpDeadlines(table::AbstractDict) = HttpDeadlines(table["connect_timeout"], table["read_timeout"])

Base.@kwdef struct XenoCantoConfig
    base_url::String = "https://xeno-canto.org/api/3/recordings"
    api_key::String = ""
    request_delay::Float64 = 3.6
    deadlines::HttpDeadlines
end

struct RequestTimedOut <: Exception
    url::String
    phase::Symbol
    seconds::Int
end

Base.showerror(io::IO, e::RequestTimedOut) =
    print(io, "RequestTimedOut: no $(e.phase == :connect ? "connection" : "full response") from $(e.url) within $(e.seconds) seconds")

timed_out_phase(e::HTTP.Exceptions.TimeoutError) = :read
timed_out_phase(e::HTTP.Exceptions.ConnectError) =
    e.error isa HTTP.Connections.ConnectTimeout ? :connect : :other
timed_out_phase(e::HTTP.Exceptions.RequestError) = timed_out_phase(e.error)
timed_out_phase(e) = :other

"""GET `url` under `deadlines`; a missed deadline throws `RequestTimedOut`."""
function http_get(url::String, deadlines::HttpDeadlines; headers=Pair{String,String}[])
    try
        HTTP.get(url; headers=headers,
                 connect_timeout=deadlines.connect_seconds, readtimeout=deadlines.read_seconds)
    catch e
        phase = timed_out_phase(e)
        phase === :connect && throw(RequestTimedOut(url, :connect, deadlines.connect_seconds))
        phase === :read && throw(RequestTimedOut(url, :read, deadlines.read_seconds))
        rethrow()
    end
end

mutable struct RateLimiter
    min_delay_sec::Float64
    last_request::Float64
end
RateLimiter(delay::Float64) = RateLimiter(delay, 0.0)

"""Seconds a request at time `now` must wait to keep `limiter`'s spacing; zero once enough time has passed."""
throttle_wait(limiter::RateLimiter, now::Float64) =
    max(0.0, limiter.min_delay_sec - (now - limiter.last_request))

function throttle!(limiter::RateLimiter)
    pause = throttle_wait(limiter, time())
    pause > 0 && sleep(pause)
    limiter.last_request = time()
end

function build_query(species::Species, cfg::XenoCantoConfig)
    query = "gen:\"$(species.genus)\" sp:\"$(species.species)\""
    if !isempty(species.subspecies)
        query *= " ssp:\"$(species.subspecies)\""
    end
    query
end

function fetch_page(cfg::XenoCantoConfig, limiter::RateLimiter, query::String, page::Int)
    throttle!(limiter)
    params = "query=$(HTTP.URIs.escapeuri(query))&page=$page"
    if !isempty(cfg.api_key)
        params *= "&key=$(HTTP.URIs.escapeuri(cfg.api_key))"
    end
    url = "$(cfg.base_url)?$params"
    resp = http_get(url, cfg.deadlines; headers=["Accept" => "application/json"])
    body = JSON3.read(String(resp.body))

    total_pages = body[:numPages]
    raw_recordings = body[:recordings]

    recordings = Tuple{RecordingMeta,Dict{String,String}}[]
    skipped = 0
    for rec in raw_recordings
        try
            push!(recordings, parse_recording(rec))
        catch e
            skipped += 1
            @warn "Skipping recording: $e"
        end
    end

    (; recordings, skipped, total_pages)
end

function download_audio_file(url::String, dest_path::String, deadlines::HttpDeadlines)
    mkpath(dirname(dest_path))
    tmp_path = dest_path * ".tmp"
    try
        resp = http_get(url, deadlines)
        open(tmp_path, "w") do io
            write(io, resp.body)
        end
        mv(tmp_path, dest_path; force=true)
    catch
        isfile(tmp_path) && rm(tmp_path; force=true)
        rethrow()
    end
    dest_path
end

struct UnsafeAudioFilename <: Exception
    name::String
end

Base.showerror(io::IO, e::UnsafeAudioFilename) =
    print(io, "UnsafeAudioFilename: refusing audio file name $(repr(e.name)); it must be a single non-empty path component")

"""Return `name` unchanged, or throw `UnsafeAudioFilename` if it could leave the directory it is joined to."""
function checked_audio_filename(name::AbstractString)::String
    unsafe = isempty(name) || name in (".", "..") ||
             any(c -> c in ('/', '\\', '\0'), name) || isabspath(name)
    unsafe && throw(UnsafeAudioFilename(String(name)))
    String(name)
end

struct MissingSourceId <: Exception
    raw::Any
end

Base.showerror(io::IO, e::MissingSourceId) =
    print(io, "MissingSourceId: refusing recording with id $(repr(e.raw)); it must be a non-blank value")

"""Return the record's `id` as a string, or throw `MissingSourceId` if it is absent, null or blank."""
function checked_source_id(data)::String
    raw = get(data, :id, nothing)
    id = raw === nothing ? "" : string(raw)
    isempty(strip(id)) && throw(MissingSourceId(raw))
    id
end

"""Path under `raw_dir` for a recording's audio; an empty `audio_filename` falls back to `XC<source_id>.mp3`."""
function audio_dest_path(raw_dir::AbstractString, source_id::AbstractString, audio_filename::AbstractString)
    fname = isempty(audio_filename) ? "XC$(source_id).mp3" : audio_filename
    joinpath(raw_dir, checked_audio_filename(fname))
end

function _parse_duration(s::AbstractString)::Union{Float64,Nothing}
    isempty(s) && return nothing
    parts = split(s, ":")
    length(parts) == 2 || return nothing
    mins = tryparse(Float64, parts[1])
    secs = tryparse(Float64, parts[2])
    (mins === nothing || secs === nothing) && return nothing
    mins * 60.0 + secs
end

function parse_recording(data)::Tuple{RecordingMeta,Dict{String,String}}
    source_id = checked_source_id(data)
    lat_str = string(get(data, :lat, ""))
    lng_str = string(get(data, :lon, get(data, :lng, "")))
    lat = tryparse(Float64, lat_str)
    lng = tryparse(Float64, lng_str)
    coord = (lat !== nothing && lng !== nothing) ? GeoCoord(lng, lat) : nothing

    subspecies = string(get(data, :ssp, ""))

    species = Species(
        genus = string(get(data, :gen, "")),
        species = string(get(data, :sp, "")),
        subspecies = subspecies,
        common_name = string(get(data, :en, "")),
    )

    date_str = string(get(data, :date, ""))
    date = isempty(date_str) ? nothing : tryparse(Date, date_str)

    time_str = string(get(data, :time, ""))
    rec_time = isempty(time_str) ? nothing : tryparse(Time, time_str)

    smp_str = string(get(data, :smp, ""))
    sample_rate = tryparse(Int, smp_str)

    meta = RecordingMeta(
        source = XenoCanto,
        source_id = source_id,
        species = species,
        coord = coord,
        quality = parse_quality(string(get(data, :q, ""))),
        sound_type = parse_soundtype(string(get(data, :type, ""))),
        date = date,
        time = rec_time,
        country = string(get(data, :cnt, "")),
        location = string(get(data, :loc, "")),
        recordist = string(get(data, :rec, "")),
        license = string(get(data, :lic, "")),
        duration_s = _parse_duration(string(get(data, :length, ""))),
        sample_rate = sample_rate,
        remarks = string(get(data, :rmk, "")),
    )

    provenance = Dict{String,String}()
    for (api_key, prov_key) in (
        (:url, "url"),
        (:file, "audio_url"),
        (Symbol("file-name"), "audio_filename"),
    )
        v = string(get(data, api_key, ""))
        isempty(v) || (provenance[prov_key] = v)
    end
    haskey(provenance, "audio_filename") && checked_audio_filename(provenance["audio_filename"])

    (meta, provenance)
end
