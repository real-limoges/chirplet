using Test
using Chirplet
using Dates
using HTTP

const TESTSET_DEADLINE_SECONDS = 300

# The watchdog runs on the event loop, so it fires while a testset waits on I/O
# (the hang that matters here) but not during a tight loop that never yields.
function arm_deadline(name::String, seconds::Int)
    Timer(seconds) do _
        println(stderr, "Testset \"$name\" missed its deadline of $seconds seconds")
        exit(1)
    end
end

"""`@testset` that ends the test run, naming the testset, if it runs past `TESTSET_DEADLINE_SECONDS`."""
macro deadline_testset(name::String, body)
    quote
        @testset $name begin
            watchdog = arm_deadline($name, TESTSET_DEADLINE_SECONDS)
            try
                $(esc(body))
            finally
                close(watchdog)
            end
        end
    end
end

production_deadlines = HttpDeadlines(load_toml(joinpath(pkgdir(Chirplet), "config", "default.toml"))["http"])

@testset "Chirplet" begin

    @deadline_testset "QualityRating" begin
        @test parse_quality("A") == QA
        @test parse_quality("b") == QB
        @test parse_quality(" C ") == QC
        @test parse_quality("xyz") == QUnknown

        # Ordering is declaration order, best first.
        # "Better than" is meets_quality, not <.
        @test sort([QC, QA, QB]) == [QA, QB, QC]
        @test minimum([QC, QA, QB]) == QA

        @test meets_quality(QA, QC) == true
        @test meets_quality(QC, QC) == true
        @test meets_quality(QD, QC) == false
    end

    @deadline_testset "SoundType" begin
        @test parse_soundtype("song") == Song
        @test parse_soundtype("Song") == Song
        @test parse_soundtype("call notes") == Call
        @test parse_soundtype("alarm") == Alarm
        @test parse_soundtype("flight") == Flight
        @test parse_soundtype("drumming") == Drumming
        @test parse_soundtype("dawn") == Dawn
        @test parse_soundtype("unknown") == Other

        # "dawn song" must not be swallowed by "song",
        # and an empty field is unknown rather than Other.
        @test parse_soundtype("dawn song") == Dawn
        @test parse_soundtype("Dawn Song") == Dawn
        @test parse_soundtype("") == UnknownType
        @test parse_soundtype("  ") == UnknownType
    end

    @deadline_testset "GeoCoord" begin
        g = GeoCoord(-122.0, 37.0)
        @test g.lng == -122.0
        @test g.lat == 37.0
        @test g.elevation === nothing
        @test isvalid(g)

        g2 = GeoCoord(0.0, 91.0, nothing)
        @test !isvalid(g2)

        g3 = GeoCoord(181.0, 0.0, nothing)
        @test !isvalid(g3)
    end

    @deadline_testset "Species" begin
        sp = Species(genus="Zonotrichia", species="leucophrys",
                     subspecies="nuttalli", common_name="White-crowned Sparrow")
        @test sp.genus == "Zonotrichia"
        @test sp.subspecies == "nuttalli"

        sp2 = Species(genus="Zonotrichia", species="leucophrys")
        @test sp2.subspecies == ""
        @test sp2.common_name == ""
    end

    @deadline_testset "RecordingMeta & Recording" begin
        sp = Species(genus="Zonotrichia", species="leucophrys")
        meta = RecordingMeta(
            source=XenoCanto,
            source_id="12345",
            species=sp,
            coord=GeoCoord(-122.0, 37.0),
            quality=QA,
            sound_type=Song,
        )
        @test meta.source == XenoCanto
        @test meta.country == ""

        rec = Recording(meta; provenance=Dict("url" => "https://example.com"))
        @test rec.meta === meta
        @test rec.provenance["url"] == "https://example.com"
        @test rec.downloaded == false
    end

    @deadline_testset "RecordingFilter / matches" begin
        sp = Species(genus="Zonotrichia", species="leucophrys", subspecies="nuttalli")

        good_meta = RecordingMeta(
            source=XenoCanto, source_id="1", species=sp,
            coord=GeoCoord(-122.0, 37.0), quality=QA, sound_type=Song,
            country="United States",
        )

        filter = RecordingFilter(
            min_quality=QC,
            require_coords=true,
            sound_types=[Song],
            country="United States",
            subspecies="nuttalli",
        )

        @test matches(filter, good_meta) == true

        # Fails quality
        bad_quality = RecordingMeta(
            source=XenoCanto, source_id="2", species=sp,
            coord=GeoCoord(0.0, 0.0), quality=QD, sound_type=Song,
            country="United States",
        )
        @test matches(filter, bad_quality) == false

        # Fails coords
        no_coords = RecordingMeta(
            source=XenoCanto, source_id="3", species=sp,
            quality=QA, sound_type=Song, country="United States",
        )
        @test matches(filter, no_coords) == false

        # Fails sound type
        wrong_type = RecordingMeta(
            source=XenoCanto, source_id="4", species=sp,
            coord=GeoCoord(0.0, 0.0), quality=QA, sound_type=Call,
            country="United States",
        )
        @test matches(filter, wrong_type) == false

        # Fails country
        wrong_country = RecordingMeta(
            source=XenoCanto, source_id="5", species=sp,
            coord=GeoCoord(0.0, 0.0), quality=QA, sound_type=Song,
            country="Mexico",
        )
        @test matches(filter, wrong_country) == false

        # Fails subspecies
        sp2 = Species(genus="Zonotrichia", species="leucophrys", subspecies="gambelii")
        wrong_sub = RecordingMeta(
            source=XenoCanto, source_id="6", species=sp2,
            coord=GeoCoord(0.0, 0.0), quality=QA, sound_type=Song,
            country="United States",
        )
        @test matches(filter, wrong_sub) == false

        # Date range filtering
        filter_dates = RecordingFilter(
            min_quality=QE,
            require_coords=false,
            sound_types=[Song, Call],
            date_range=(Date(2020, 1, 1), Date(2020, 12, 31)),
        )
        in_range = RecordingMeta(
            source=XenoCanto, source_id="7", species=sp,
            quality=QA, sound_type=Song, date=Date(2020, 6, 15),
        )
        @test matches(filter_dates, in_range) == true

        out_range = RecordingMeta(
            source=XenoCanto, source_id="8", species=sp,
            quality=QA, sound_type=Song, date=Date(2019, 6, 15),
        )
        @test matches(filter_dates, out_range) == false
    end

    @deadline_testset "acquire_recordings workflow" begin
        sp = Species(genus="Zonotrichia", species="leucophrys", subspecies="nuttalli")

        # Mock data: 2 pages, 3 recordings each
        mk(id, q, st) = (
            RecordingMeta(source=XenoCanto, source_id=id, species=sp,
                coord=GeoCoord(0.0, 0.0), quality=q, sound_type=st),
            Dict("url" => "https://xc/$id"),
        )
        page1 = [mk("1", QA, Song), mk("2", QD, Song), mk("3", QB, Call)]
        page2 = [mk("4", QB, Song)]

        pages = Dict(1 => page1, 2 => page2)
        saved = Recording[]

        skipped_per_page = Dict(1 => 1, 2 => 2)
        mock_fetch = (species, page) -> (
            recordings = get(pages, page, Tuple{RecordingMeta,Dict{String,String}}[]),
            skipped = get(skipped_per_page, page, 0),
            total_pages = 2,
        )
        mock_save = (rec) -> push!(saved, rec)

        filter = RecordingFilter(min_quality=QC, sound_types=[Song])

        result = acquire_recordings(
            fetch_page=mock_fetch,
            save_recording=mock_save,
            filter=filter,
            species=sp,
        )

        @test result.total_fetched == 4
        @test result.total_skipped == 3
        @test occursin("3 skipped", sprint(show, result))
        @test result.total_matched == 2
        @test result.total_saved == 2
        @test result.pages_fetched == 2
        @test length(saved) == 2

        # Test max_pages limit
        saved2 = Recording[]
        result2 = acquire_recordings(
            fetch_page=mock_fetch,
            save_recording=(rec) -> push!(saved2, rec),
            filter=filter,
            species=sp,
            max_pages=1,
        )
        @test result2.pages_fetched == 1
        @test result2.total_fetched == 3
        @test result2.total_skipped == 1
        @test length(saved2) == 1
    end

    @deadline_testset "parse_recording refuses a missing or blank id" begin
        record(fields...) = Dict{Symbol,Any}(:gen => "Zonotrichia", :sp => "leucophrys", fields...)
        @test parse_recording(record(:id => "9"))[1].source_id == "9"
        @test parse_recording(record(:id => 9))[1].source_id == "9"
        @test_throws MissingSourceId parse_recording(record())
        for id in ("", "   ", nothing)
            @test_throws MissingSourceId parse_recording(record(:id => id))
        end
    end

    @deadline_testset "fetch_page counts the records it skips" begin
        body = """{"numPages": 1, "recordings": [
            {"id": "1", "gen": "Zonotrichia", "sp": "leucophrys"},
            {"gen": "Zonotrichia", "sp": "leucophrys"},
            {"id": "", "gen": "Zonotrichia", "sp": "leucophrys"},
            {"id": "4", "gen": "Zonotrichia", "sp": "leucophrys", "file-name": "../../x"}
        ]}"""
        port, listener = HTTP.Sockets.listenany(HTTP.Sockets.localhost, 0)
        server = HTTP.serve!(req -> HTTP.Response(200, body); server=listener)
        try
            cfg = XenoCantoConfig(base_url="http://127.0.0.1:$(Int(port))/recordings", deadlines=production_deadlines)
            page = @test_logs (:warn, r"MissingSourceId") (:warn, r"MissingSourceId") (:warn, r"UnsafeAudioFilename") begin
                fetch_page(cfg, RateLimiter(0.0), "gen:Zonotrichia", 1)
            end
            @test [meta.source_id for (meta, _) in page.recordings] == ["1"]
            @test page.skipped == 3
            @test page.total_pages == 1
        finally
            close(server)
        end
    end

    @deadline_testset "Store round-trip" begin
        db_path = tempname() * ".sqlite"
        try
            store = open_store(StoreConfig(db_path=db_path))
            @test count_recordings(store) == 0

            sp = Species(genus="Zonotrichia", species="leucophrys")
            meta = RecordingMeta(
                source=XenoCanto, source_id="XC123", species=sp,
                coord=GeoCoord(-122.0, 37.0), quality=QA, sound_type=Song,
                country="United States", recordist="Test",
            )
            rec = Recording(meta; provenance=Dict("url" => "https://example.com/XC123"))
            save_recording(store, rec)

            @test count_recordings(store) == 1

            df = query_recordings(store)
            @test size(df, 1) == 1
            @test df.source_id[1] == "XC123"

            # Filtered query
            filter = RecordingFilter(min_quality=QC, sound_types=[Song], country="United States")
            df2 = query_recordings(store; filter=filter)
            @test size(df2, 1) == 1

            # Filter that excludes
            filter_none = RecordingFilter(min_quality=QC, sound_types=[Call])
            df3 = query_recordings(store; filter=filter_none)
            @test size(df3, 1) == 0

            close_store(store)
        finally
            rm(db_path; force=true)
        end
    end

    @deadline_testset "pending_downloads warns on missing audio_url" begin
        db_path = tempname() * ".sqlite"
        try
            store = open_store(StoreConfig(db_path=db_path))
            sp = Species(genus="Zonotrichia", species="leucophrys")
            mkrec(id, prov) = Recording(
                RecordingMeta(source=XenoCanto, source_id=id, species=sp,
                              quality=QA, sound_type=Song);
                provenance=prov,
            )
            save_recording(store, mkrec("XC1", Dict(
                "audio_url" => "https://xeno-canto.org/1/download",
                "audio_filename" => "XC1.mp3",
            )))
            save_recording(store, mkrec("XC2", Dict("url" => "https://xeno-canto.org/2")))

            pending = @test_logs (:warn, r"XC2") pending_downloads(store)
            @test [p.source_id for p in pending] == ["XC1"]

            close_store(store)
        finally
            rm(db_path; force=true)
        end
    end

    @deadline_testset "audio file names cannot leave raw_dir" begin
        unsafe = ["../../x", "..", ".", "/etc/passwd", "a/b.mp3", "a\\b.mp3", ""]
        for name in unsafe
            @test_throws UnsafeAudioFilename checked_audio_filename(name)
        end
        @test checked_audio_filename("XC123-Zonotrichia leucophrys.mp3") == "XC123-Zonotrichia leucophrys.mp3"

        raw_dir = "/data/raw"
        @test audio_dest_path(raw_dir, "123", "XC123.mp3") == joinpath(raw_dir, "XC123.mp3")
        @test audio_dest_path(raw_dir, "123", "") == joinpath(raw_dir, "XC123.mp3")
        @test_throws UnsafeAudioFilename audio_dest_path(raw_dir, "123", "../../x")
        @test_throws UnsafeAudioFilename audio_dest_path(raw_dir, "123", "/tmp/x.mp3")
        @test_throws UnsafeAudioFilename audio_dest_path(raw_dir, "../1", "")

        api_record(fname) = Dict(:id => "9", :gen => "Zonotrichia", :sp => "leucophrys",
                                 :file => "https://xeno-canto.org/9/download", Symbol("file-name") => fname)
        @test parse_recording(api_record("XC9.mp3"))[2]["audio_filename"] == "XC9.mp3"
        @test_throws UnsafeAudioFilename parse_recording(api_record("../../x"))
        @test_throws UnsafeAudioFilename parse_recording(api_record("/etc/passwd"))

        fetched = String[]
        pending = [
            (source="xeno-canto", source_id="1", audio_url="u1", audio_filename="../../x"),
            (source="xeno-canto", source_id="2", audio_url="u2", audio_filename="/abs.mp3"),
            (source="xeno-canto", source_id="3", audio_url="u3", audio_filename="XC3.mp3"),
        ]
        result = @test_logs (:warn, r"UnsafeAudioFilename") (:warn, r"UnsafeAudioFilename") (:info,) begin
            download_recordings(
                pending = pending,
                fetch_audio = (url, path) -> (push!(fetched, path); path),
                mark_downloaded = (src, sid, path) -> :marked,
                dest_path_for = (src, sid, fname) -> audio_dest_path(joinpath(tempdir(), "chirplet-raw-absent"), sid, fname),
            )
        end
        @test result.failed == 2
        @test result.downloaded == 1
        @test fetched == [joinpath(tempdir(), "chirplet-raw-absent", "XC3.mp3")]
    end

    audio_bytes = UInt8.(mod.(0:4095, 251))

    function serve_audio(f)
        port, listener = HTTP.Sockets.listenany(HTTP.Sockets.localhost, 0)
        handler = req -> startswith(req.target, "/ok/") ?
            HTTP.Response(200, audio_bytes) : HTTP.Response(404, "not found")
        server = HTTP.serve!(handler; server=listener)
        try
            f("http://127.0.0.1:$(Int(port))")
        finally
            close(server)
        end
    end

    # Declares the full length, sends part of the body, then hangs up.
    function serve_truncated(f)
        port, listener = HTTP.Sockets.listenany(HTTP.Sockets.localhost, 0)
        handler = function (http)
            HTTP.setstatus(http, 200)
            HTTP.setheader(http, "Content-Length" => string(length(audio_bytes)))
            HTTP.startwrite(http)
            write(http, audio_bytes[1:100])
            close(http.stream)
        end
        server = HTTP.serve!(handler; server=listener, stream=true)
        try
            f("http://127.0.0.1:$(Int(port))")
        finally
            close(server)
        end
    end

    download_under_production_deadlines(url, path) = download_audio_file(url, path, production_deadlines)

    # Accepts every connection and never writes a byte back.
    function serve_silence(f)
        port, listener = HTTP.Sockets.listenany(HTTP.Sockets.localhost, 0)
        held = HTTP.Sockets.TCPSocket[]
        acceptor = @async try
            while true
                push!(held, HTTP.Sockets.accept(listener))
            end
        catch e
            e isa Base.IOError || rethrow()
        end
        try
            f("http://127.0.0.1:$(Int(port))")
        finally
            close(listener)
            foreach(close, held)
            wait(acceptor)
        end
    end

    @deadline_testset "download_audio_file" begin
        dir = mktempdir()
        serve_audio() do base
            dest = joinpath(dir, "raw", "XC1.mp3")
            @test download_under_production_deadlines("$base/ok/XC1", dest) == dest
            @test read(dest) == audio_bytes
            @test readdir(joinpath(dir, "raw")) == ["XC1.mp3"]

            missing_dest = joinpath(dir, "raw", "XC2.mp3")
            @test_throws HTTP.Exceptions.StatusError download_under_production_deadlines("$base/gone/XC2", missing_dest)
            @test readdir(joinpath(dir, "raw")) == ["XC1.mp3"]

            locked = joinpath(dir, "locked")
            mkpath(locked)
            chmod(locked, 0o555)
            try
                @test_throws SystemError download_under_production_deadlines("$base/ok/XC3", joinpath(locked, "XC3.mp3"))
                @test isempty(readdir(locked))
            finally
                chmod(locked, 0o755)
            end
        end

        serve_truncated() do base
            dest = joinpath(dir, "raw", "XC4.mp3")
            @test_throws HTTP.Exceptions.RequestError download_under_production_deadlines("$base/ok/XC4", dest)
            @test readdir(joinpath(dir, "raw")) == ["XC1.mp3"]
        end
        rm(dir; recursive=true)
    end

    @deadline_testset "a server that never answers times out" begin
        @test_throws ArgumentError HttpDeadlines(10, 0)
        @test_throws ArgumentError HttpDeadlines(0, 10)

        # A one-second read deadline keeps the run short; the outcome does not depend on it.
        short = HttpDeadlines(production_deadlines.connect_seconds, 1)
        dir = mktempdir()
        serve_silence() do base
            dest = joinpath(dir, "XC1.mp3")
            err = try
                download_audio_file("$base/XC1", dest, short)
            catch e
                e
            end
            @test err == RequestTimedOut("$base/XC1", :read, 1)
            @test isempty(readdir(dir))

            cfg = XenoCantoConfig(base_url="$base/recordings", deadlines=short)
            @test_throws RequestTimedOut fetch_page(cfg, RateLimiter(0.0), "gen:Zonotrichia", 1)

            pending = [(source="xeno-canto", source_id="XC2", audio_url="$base/XC2", audio_filename="XC2.mp3")]
            result = @test_logs (:warn, r"XC2 failed: .*RequestTimedOut") download_recordings(
                pending = pending,
                fetch_audio = (url, path) -> download_audio_file(url, path, short),
                mark_downloaded = (src, sid, path) -> :marked,
                dest_path_for = (src, sid, fname) -> joinpath(dir, fname),
            )
            @test result.failed == 1
            @test result.downloaded == 0
            @test isempty(readdir(dir))
        end
        rm(dir; recursive=true)
    end

    sp_store = Species(genus="Zonotrichia", species="leucophrys")
    store_rec(id; country="") = Recording(
        RecordingMeta(source=XenoCanto, source_id=id, species=sp_store,
                      quality=QA, sound_type=Song, country=country);
        provenance=Dict("audio_url" => "https://xeno-canto.org/$id/download",
                        "audio_filename" => "$id.mp3"),
    )
    row_for(store, id) = only(filter(r -> r.source_id == id, eachrow(query_recordings(store))))

    @deadline_testset "mark_downloaded! sets one row's path and flag" begin
        db_path = tempname() * ".sqlite"
        try
            store = open_store(StoreConfig(db_path=db_path))
            save_recording(store, store_rec("XC1"))
            save_recording(store, store_rec("XC2"))

            @test mark_downloaded!(store, string(XenoCanto), "XC1", "/data/raw/XC1.mp3") == :marked
            @test_throws NoSuchRecording mark_downloaded!(store, string(XenoCanto), "XC9", "/data/raw/XC9.mp3")
            @test_throws NoSuchRecording mark_downloaded!(store, string(MacaulayLibrary), "XC2", "/data/raw/XC2.mp3")

            @test row_for(store, "XC1").downloaded == 1
            @test row_for(store, "XC1").audio_path == "/data/raw/XC1.mp3"
            @test row_for(store, "XC2").downloaded == 0
            @test ismissing(row_for(store, "XC2").audio_path)
            @test [p.source_id for p in pending_downloads(store)] == ["XC2"]

            close_store(store)
        finally
            rm(db_path; force=true)
        end
    end

    @deadline_testset "re-saving a recording keeps its download state" begin
        db_path = tempname() * ".sqlite"
        try
            store = open_store(StoreConfig(db_path=db_path))
            save_recording(store, store_rec("XC1"; country="Mexico"))
            mark_downloaded!(store, string(XenoCanto), "XC1", "/data/raw/XC1.mp3")

            save_recording(store, store_rec("XC1"; country="United States"))

            @test count_recordings(store) == 1
            row = row_for(store, "XC1")
            @test row.country == "United States"
            @test row.downloaded == 1
            @test row.audio_path == "/data/raw/XC1.mp3"
            @test isempty(pending_downloads(store))

            close_store(store)
        finally
            rm(db_path; force=true)
        end
    end

    @deadline_testset "download_recordings resumes and counts failures" begin
        db_path = tempname() * ".sqlite"
        raw_dir = mktempdir()
        try
            store = open_store(StoreConfig(db_path=db_path))
            serve_audio() do base
                for (id, route) in (("XC1", "ok"), ("XC2", "ok"), ("XC3", "gone"))
                    rec = store_rec(id)
                    rec.provenance["audio_url"] = "$base/$route/$id"
                    save_recording(store, rec)
                end
                write(joinpath(raw_dir, "XC1.mp3"), "already here")

                run_downloads() = download_recordings(
                    pending = pending_downloads(store),
                    fetch_audio = download_under_production_deadlines,
                    mark_downloaded = (src, sid, path) -> mark_downloaded!(store, src, sid, path),
                    dest_path_for = (src, sid, fname) -> audio_dest_path(raw_dir, sid, fname),
                )

                first_run = @test_logs (:info, r"XC2") (:warn, r"XC3") run_downloads()
                @test first_run.total == 3
                @test first_run.skipped == 1
                @test first_run.downloaded == 1
                @test first_run.failed == 1

                @test read(joinpath(raw_dir, "XC1.mp3"), String) == "already here"
                @test read(joinpath(raw_dir, "XC2.mp3")) == audio_bytes
                @test sort(readdir(raw_dir)) == ["XC1.mp3", "XC2.mp3"]
                @test row_for(store, "XC1").audio_path == joinpath(raw_dir, "XC1.mp3")
                @test row_for(store, "XC2").audio_path == joinpath(raw_dir, "XC2.mp3")
                @test row_for(store, "XC3").downloaded == 0

                second_run = @test_logs (:warn, r"XC3") run_downloads()
                @test second_run.total == 1
                @test second_run.failed == 1
                @test second_run.downloaded == 0
                @test second_run.skipped == 0
            end

            close_store(store)
        finally
            rm(db_path; force=true)
            rm(raw_dir; recursive=true)
        end
    end

    @deadline_testset "download_recordings does not treat a cut-off download as done" begin
        db_path = tempname() * ".sqlite"
        raw_dir = mktempdir()
        try
            store = open_store(StoreConfig(db_path=db_path))
            serve_truncated() do base
                rec = store_rec("XC1")
                rec.provenance["audio_url"] = "$base/ok/XC1"
                save_recording(store, rec)

                run_downloads() = download_recordings(
                    pending = pending_downloads(store),
                    fetch_audio = download_under_production_deadlines,
                    mark_downloaded = (src, sid, path) -> mark_downloaded!(store, src, sid, path),
                    dest_path_for = (src, sid, fname) -> audio_dest_path(raw_dir, sid, fname),
                )

                for _ in 1:2
                    result = @test_logs (:warn, r"XC1") run_downloads()
                    @test result.failed == 1
                    @test result.skipped == 0
                    @test isempty(readdir(raw_dir))
                    @test row_for(store, "XC1").downloaded == 0
                end
            end

            close_store(store)
        finally
            rm(db_path; force=true)
            rm(raw_dir; recursive=true)
        end
    end

    @deadline_testset "throttle_wait spaces requests" begin
        @test throttle_wait(RateLimiter(3.6), 1000.0) == 0.0

        limiter = RateLimiter(3.6, 1000.0)
        @test throttle_wait(limiter, 1000.0) == 3.6
        @test isapprox(throttle_wait(limiter, 1001.0), 2.6)
        @test throttle_wait(limiter, 1004.0) == 0.0
        @test throttle_wait(limiter, 1010.0) == 0.0

        unthrottled = RateLimiter(0.0)
        throttle!(unthrottled)
        @test unthrottled.last_request > 0.0
    end

    @deadline_testset "build_query" begin
        cfg = XenoCantoConfig(deadlines=production_deadlines)
        sp = Species(genus="Zonotrichia", species="leucophrys")
        q = build_query(sp, cfg)
        @test q == "gen:\"Zonotrichia\" sp:\"leucophrys\""

        sp2 = Species(genus="Melospiza", species="melodia", subspecies="melodia")
        q2 = build_query(sp2, cfg)
        @test q2 == "gen:\"Melospiza\" sp:\"melodia\" ssp:\"melodia\""

        # No subspecies → no ssp tag
        sp3 = Species(genus="Melospiza", species="melodia")
        q3 = build_query(sp3, cfg)
        @test !contains(q3, "ssp:")
    end

    @deadline_testset "load_toml" begin
        path = tempname() * ".toml"
        try
            write(path, """
            [species]
            genus = "Zonotrichia"
            species = "leucophrys"
            """)
            cfg = load_toml(path)
            @test cfg["species"]["genus"] == "Zonotrichia"
        finally
            rm(path; force=true)
        end
    end

end
