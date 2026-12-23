module Services

using ..Domain
using SQLite, DBInterface, DataFrames, HTTP, JSON3, Dates, UUIDs

include("store/schema.jl")
include("store/store.jl")
include("acquisition/client.jl")

export StoreConfig, Store, open_store, close_store, save_recording, count_recordings, query_recordings
export pending_downloads, mark_downloaded!, NoSuchRecording
export HttpDeadlines, RequestTimedOut
export XenoCantoConfig, RateLimiter, throttle_wait, throttle!, build_query, fetch_page, parse_recording, download_audio_file
export UnsafeAudioFilename, checked_audio_filename, audio_dest_path
export MissingSourceId, checked_source_id

end
