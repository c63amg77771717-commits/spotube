import XCTest
@testable import LovelyMusic

/// Build 54: a mid-song CDN refusal must mint a fresh URL, a signed-in
/// IOS HTTP 400 plus WEB_REMIX UNPLAYABLE must still reach VisionOS, and
/// toggling shuffle must not re-resolve the track that is already playing.
final class Build54PlaybackTests: XCTestCase {
    func testMidstreamRefusalRetriesRefreshAndKeepsServingBytes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SegmentedCDNStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let refused = URL(string: "https://cdn.segmented.test/refused")!
        let working = URL(string: "https://cdn.segmented.test/working")!
        let attempts = RefreshAttemptLog()
        let fetcher = SegmentedCDNFetcher(
            request: URLRequest(url: refused), totalBytes: 80, session: session,
            refresh: { rejecting in
                let attempt = await attempts.record(rejecting)
                if attempt == 1 {
                    throw URLError(.networkConnectionLost)
                }
                return working
            }
        )

        let data = try await fetcher.fetch(0..<8)
        XCTAssertEqual(data, SegmentedCDNStub.resource.subdata(in: 0..<8))
        let recorded = await attempts.rejections
        XCTAssertEqual(recorded, [refused, refused],
                       "A failed mint is retried with the same refused URL")
    }

    func testSession400AndWebRemixUnplayableStillReachVisionOSAfterLockout() async throws {
        let api = Build54FallbackAPI()
        let repository = PlayerRepository(api: api)

        let initial = try await repository.resolveStreamDescriptor(
            videoId: "3f36OWdUaeU", quality: .medium, requestHeaders: [:]
        )
        XCTAssertTrue(initial.remoteURL.absoluteString.contains("visionOS"))

        repository.reportPlaybackCandidateFailure(
            videoId: "3f36OWdUaeU", streamURL: initial.remoteURL.absoluteString
        )
        let recovered = try await repository.resolveStreamDescriptor(
            videoId: "3f36OWdUaeU", quality: .medium, requestHeaders: [:]
        )

        XCTAssertTrue(recovered.remoteURL.absoluteString.contains("visionOS"))
        XCTAssertEqual(recovered.mimeType, "audio/mp4")
        let calls = await api.calls
        XCTAssertEqual(calls.filter { $0 == "session" }.count, 1)
        XCTAssertGreaterThanOrEqual(calls.filter { $0 == "visionOS" }.count, 2)
        XCTAssertTrue(calls.contains("WEB_REMIX"))

        repository.reportPlaybackCandidateFailure(
            videoId: "3f36OWdUaeU", streamURL: recovered.remoteURL.absoluteString
        )
        do {
            _ = try await repository.resolveStreamDescriptor(
                videoId: "3f36OWdUaeU", quality: .medium, requestHeaders: [:]
            )
            XCTFail("A second VisionOS rejection must not mint the same client again")
        } catch let error as InnerTubeError {
            guard case .videoUnavailable = error else {
                return XCTFail("Expected the later clients' unplayable result, got \(error)")
            }
        }
        let afterSecondRejection = await api.calls
        XCTAssertEqual(afterSecondRejection.filter { $0 == "visionOS" }.count, 2)
    }

    @MainActor
    func testShuffleToggleDoesNotReresolveThePlayingTrack() async throws {
        let playable = try XCTUnwrap(
            Bundle.main.url(forResource: "demo_song_morning_light", withExtension: "m4a")
        )
        let engine = AudioEngine()
        defer { engine.stop() }
        let resolves = ResolveCounter()
        engine.streamURLResolver = { _ in
            resolves.increment()
            return (url: playable.absoluteString, contentLength: nil)
        }
        let track = Song(
            id: "04cHqPMD4So", title: "Playing", artistName: "Fixture",
            artistId: nil, albumName: nil, albumId: nil, duration: 180,
            thumbnailURL: nil
        )
        engine.shuffleEnabled = false
        engine.play(song: track, fromQueue: [track])
        for _ in 0..<80 where resolves.value == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let before = resolves.value
        XCTAssertGreaterThan(before, 0)
        engine.shuffleEnabled = true
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(resolves.value, before)
        XCTAssertEqual(engine.currentTrack?.id, track.id)
        XCTAssertNil(engine.lastError)
        engine.shuffleEnabled = false
    }
}

private actor RefreshAttemptLog {
    private(set) var rejections: [URL?] = []
    func record(_ url: URL?) -> Int {
        rejections.append(url)
        return rejections.count
    }
}

private final class ResolveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private actor Build54FallbackAPI: PlayerAPIClient {
    private(set) var calls: [String] = []
    private var visionRevision = 0

    func playerSessionContext() async -> PlayerSessionContext {
        PlayerSessionContext(isAuthenticated: true, generation: 0)
    }

    func playerWithSession(videoId: String, playlistId: String?) async throws -> Data {
        calls.append("session")
        throw InnerTubeError.httpError(statusCode: 400)
    }

    func player(client: YouTubeClient, videoId: String, playlistId: String?) async throws -> Data {
        calls.append(client.clientName)
        return try Self.unplayable()
    }

    func playerWithVisionOS(videoId: String) async throws -> Data {
        calls.append("visionOS")
        visionRevision += 1
        return try Self.aac(videoID: videoId, revision: visionRevision)
    }

    func resetSession() async {}

    private static func unplayable() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "playabilityStatus": ["status": "UNPLAYABLE", "reason": "other"]
        ])
    }

    private static func aac(videoID: String, revision: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "playabilityStatus": ["status": "OK"],
            "streamingData": [
                "adaptiveFormats": [[
                    "itag": 140,
                    "url": "https://media.example.test/\(videoID)/visionOS-\(revision).m4a",
                    "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                    "bitrate": 128_000,
                    "contentLength": "4025466",
                    "approxDurationMs": "200000",
                ]]
            ]
        ] as [String: Any])
    }
}
