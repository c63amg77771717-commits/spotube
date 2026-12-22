import XCTest
@testable import LovelyMusic

/// Build 55: a direct adaptive URL that still refuses the current range after
/// it is re-signed must continue on VisionOS HLS from the same position, and
/// an authenticated IOS HTTP 400 must not be requested again on the next resolve.
final class Build55PlaybackTests: XCTestCase {
    func testCappedDirectRangeEscalatesToVisionOSHLSAndLaterSongsStayOnHLS() async throws {
        let api = Build55CappedRangeAPI()
        let repository = PlayerRepository(api: api)

        let initial = try await repository.resolveStreamDescriptor(
            videoId: "3f36OWdUaeU", quality: .medium, requestHeaders: [:]
        )
        XCTAssertEqual(initial.mimeType, "audio/mp4")
        XCTAssertTrue(initial.remoteURL.absoluteString.contains("/adaptive/"))

        repository.noteDirectAdaptiveRangeCap()

        let resumed = try await repository.resolveStreamDescriptor(
            videoId: "3f36OWdUaeU", quality: .medium, requestHeaders: [:]
        )
        XCTAssertEqual(resumed.mimeType, "application/x-mpegURL")
        XCTAssertTrue(resumed.remoteURL.absoluteString.contains("/manifest/hls/"))

        let nextSong = try await repository.resolveStreamDescriptor(
            videoId: "hQdPvJt0pUQ", quality: .medium, requestHeaders: [:]
        )
        XCTAssertEqual(nextSong.mimeType, "application/x-mpegURL")
        XCTAssertTrue(nextSong.remoteURL.absoluteString.contains("/manifest/hls/"))
    }

    func testRefreshedDirectURLThatStillRefusesTheRangeReportsTheCap() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SegmentedCDNStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let refused = URL(string: "https://cdn.segmented.test/refused")!
        let fetcher = SegmentedCDNFetcher(
            request: URLRequest(url: refused), totalBytes: 80, session: session,
            refresh: { _ in refused }
        )

        do {
            _ = try await fetcher.fetch(40..<48)
            XCTFail("A refreshed URL that still refuses the range must report the cap")
        } catch let error as AudioTransferIntegrityError {
            XCTAssertEqual(error, .rangeCapped)
        }
    }

    @MainActor
    func testCappedRangeResumeKeepsThePositionAlreadyReached() async throws {
        let playable = try XCTUnwrap(
            Bundle.main.url(forResource: "demo_song_morning_light", withExtension: "m4a")
        )
        let engine = AudioEngine()
        defer { engine.stop() }
        let hls = "https://media.example.test/manifest/hls/3f36OWdUaeU/index.m3u8"
        let resolves = Build55ResolveLog()
        engine.streamURLResolver = { _ in
            let count = await resolves.record()
            if count == 1 {
                return (url: playable.absoluteString, contentLength: nil)
            }
            return (url: hls, contentLength: nil)
        }
        var capped = false
        engine.onDirectAdaptiveRangeCap = { capped = true }

        let track = Song(
            id: "3f36OWdUaeU", title: "Capped", artistName: "Fixture",
            artistId: nil, albumName: nil, albumId: nil, duration: 180,
            thumbnailURL: nil
        )
        engine.play(song: track, fromQueue: [track], seekTo: 59.881922855)
        for _ in 0..<80 where engine.currentTrack?.streamURL == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(engine.currentTrack?.streamURL, playable.absoluteString)

        let generation = engine.playbackSelectionGeneration
        var playing = track
        playing.streamURL = playable.absoluteString
        await engine.escalateCappedDirectStream(song: playing, generation: generation)

        XCTAssertTrue(capped)
        let resume = try XCTUnwrap(engine.pendingSeekTime)
        XCTAssertEqual(resume, 59.881922855, accuracy: 0.001)
        XCTAssertEqual(engine.currentTrack?.streamURL, hls)
        XCTAssertNil(engine.lastError)
        let resolveCount = await resolves.count
        XCTAssertGreaterThanOrEqual(resolveCount, 1)
    }

    func testAuthenticatedSessionHTTP400IsNotRequestedAgain() async throws {
        let fixture = Build55SessionFixture()
        fixture.install()
        defer { fixture.uninstall() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Build55SessionFixtureProtocol.self]
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let suite = "Build55PlaybackTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let api = InnerTubeAPI(
            session: session, userDefaults: defaults,
            cookie: "SAPISID=fixture-sapisid; SID=fixture-sid"
        )
        let repository = PlayerRepository(api: api)

        let first = try await repository.resolveStreamDescriptor(
            videoId: "3f36OWdUaeU", quality: .medium, requestHeaders: [:]
        )
        XCTAssertEqual(first.mimeType, "audio/mp4")
        let postsAfterFirst = fixture.playerPostCount
        XCTAssertGreaterThan(postsAfterFirst, 0)

        let second = try await repository.resolveStreamDescriptor(
            videoId: "hQdPvJt0pUQ", quality: .medium, requestHeaders: [:]
        )
        XCTAssertEqual(second.mimeType, "audio/mp4")
        XCTAssertEqual(
            fixture.playerPostCount, postsAfterFirst,
            "A repeated authenticated IOS HTTP 400 must not spend another player round trip"
        )
    }
}

private actor Build55ResolveLog {
    private(set) var count = 0
    func record() -> Int {
        count += 1
        return count
    }
}

private actor Build55CappedRangeAPI: PlayerAPIClient {
    func playerSessionContext() async -> PlayerSessionContext {
        PlayerSessionContext(isAuthenticated: true, generation: 0)
    }

    func playerWithSession(videoId: String, playlistId: String?) async throws -> Data {
        throw InnerTubeError.httpError(statusCode: 400)
    }

    func player(client: YouTubeClient, videoId: String, playlistId: String?) async throws -> Data {
        throw InnerTubeError.noStreamAvailable
    }

    func playerWithVisionOS(videoId: String) async throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "playabilityStatus": ["status": "OK"],
            "streamingData": [
                "hlsManifestUrl": "https://media.example.test/manifest/hls/\(videoId)/index.m3u8",
                "adaptiveFormats": [[
                    "itag": 140,
                    "url": "https://media.example.test/adaptive/\(videoId).m4a",
                    "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                    "bitrate": 128_000,
                    "contentLength": "4025466",
                    "approxDurationMs": "200000",
                ]],
            ],
        ] as [String: Any])
    }

    func resetSession() async {}
}

/// Counts authenticated IOS player posts. Watch bootstrap succeeds; every
/// player post returns HTTP 400 so the retry also fails.
private final class Build55SessionFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var posts = 0

    var playerPostCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return posts
    }

    func install() {
        Build55SessionFixtureProtocol.owner = self
    }

    func uninstall() {
        Build55SessionFixtureProtocol.owner = nil
    }

    func notePlayerPost() {
        lock.lock()
        posts += 1
        lock.unlock()
    }
}

private final class Build55SessionFixtureProtocol: URLProtocol {
    static var owner: Build55SessionFixture?

    override class func canInit(with request: URLRequest) -> Bool {
        let host = request.url?.host ?? ""
        return host == "www.youtube.com" || host == "youtube.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/watch" {
            let body = Data("<script>{\"visitorData\":\"CgtV0FUQ0hfVklTSVRPUl9UT0tFTg==\"}</script>".utf8)
            respond(url: url, status: 200, body: body)
            return
        }
        if url.path == "/youtubei/v1/player" {
            let client = request.value(forHTTPHeaderField: "X-Youtube-Client-Name")
            if client == "5" {
                Self.owner?.notePlayerPost()
                respond(url: url, status: 400, body: Data(#"{"error":{"code":400}}"#.utf8))
                return
            }
            if client == "101" {
                let video = "3f36OWdUaeU"
                let payload = """
                {"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[{"itag":140,"url":"https://media.example.test/adaptive/\(video).m4a","mimeType":"audio/mp4; codecs=\\"mp4a.40.2\\"","bitrate":128000,"contentLength":"4025466","approxDurationMs":"200000"}]}}
                """
                respond(url: url, status: 200, body: Data(payload.utf8))
                return
            }
        }
        if url.path == "/tv" {
            let body = Data("<script>{\"visitorData\":\"CgtTVVZJU0lUT1JfVE9LRU5fMzc=\"}</script>".utf8)
            respond(url: url, status: 200, body: body)
            return
        }
        respond(url: url, status: 404, body: Data())
    }

    override func stopLoading() {}

    private func respond(url: URL, status: Int, body: Data) {
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
