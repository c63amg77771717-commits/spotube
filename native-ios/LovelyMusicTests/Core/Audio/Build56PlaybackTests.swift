import AVFoundation
import XCTest
@testable import LovelyMusic

/// Build 56: mid-song gaps. A slow URL refresh must not block the next range,
/// a signed-in session must not return another direct URL after the range cap,
/// handovers keep the old item until the replacement is ready, and a short
/// underrun keeps the installed item.
final class Build56PlaybackTests: XCTestCase {
    func testCappedRangeSkipsAWorkingSignedInSessionAndLaterSongsStayOnHLS() async throws {
        let api = Build56WorkingSessionAPI()
        let repository = PlayerRepository(api: api)

        let initial = try await repository.resolveStreamDescriptor(
            videoId: "3f36OWdUaeU", quality: .medium, requestHeaders: [:]
        )
        XCTAssertEqual(initial.mimeType, "audio/mp4")
        XCTAssertTrue(initial.remoteURL.absoluteString.contains("/session/"))
        let sessionCalls = await api.sessionCalls
        XCTAssertGreaterThan(sessionCalls, 0)

        repository.noteDirectAdaptiveRangeCap()

        let resumed = try await repository.resolveStreamDescriptor(
            videoId: "3f36OWdUaeU", quality: .medium, requestHeaders: [:]
        )
        XCTAssertEqual(resumed.mimeType, "application/x-mpegURL")
        XCTAssertTrue(resumed.remoteURL.absoluteString.contains("/manifest/hls/"))
        let sessionCallsAfterCap = await api.sessionCalls
        XCTAssertEqual(sessionCallsAfterCap, sessionCalls, "a capped process must not ask the signed-in session for another direct URL")

        let nextSong = try await repository.resolveStreamDescriptor(
            videoId: "hQdPvJt0pUQ", quality: .medium, requestHeaders: [:]
        )
        XCTAssertEqual(nextSong.mimeType, "application/x-mpegURL")
        XCTAssertTrue(nextSong.remoteURL.absoluteString.contains("/manifest/hls/"))
    }

    @MainActor
    func testHLSEscalationKeepsTheOldItemUntilTheReplacementIsReady() async throws {
        let playable = try bundledSong()
        let engine = AudioEngine()
        defer { engine.stop() }
        let resolves = Build56ResolveLog()
        engine.streamURLResolver = { _ in
            let count = await resolves.record()
            if count == 1 {
                return (url: playable.absoluteString, contentLength: nil)
            }
            return (url: playable.absoluteString, contentLength: nil)
        }
        let track = fixtureSong(id: "3f36OWdUaeU")
        engine.play(song: track, fromQueue: [track])
        try await waitUntilPlaying(engine)
        let original = try XCTUnwrap(engine.installedItemIdentity())

        var playing = track
        playing.streamURL = playable.absoluteString
        let generation = engine.playbackSelectionGeneration
        await engine.escalateCappedDirectStream(song: playing, generation: generation)

        var sawMissingItem = false
        var switched = false
        for _ in 0..<200 {
            if engine.installedItemIdentity() == nil { sawMissingItem = true }
            if let current = engine.installedItemIdentity(), current != original {
                switched = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(sawMissingItem, "the playing item must stay installed while HLS is prepared")
        XCTAssertTrue(switched || engine.installedItemIdentity() == original)
        XCTAssertNotNil(engine.installedItemIdentity())
        XCTAssertNil(engine.lastError)
    }

    @MainActor
    func testOpusHandoverKeepsAACInstalledUntilTheLocalItemIsReady() async throws {
        let playable = try bundledSong()
        let engine = AudioEngine()
        defer { engine.stop() }
        engine.streamURLResolver = { _ in (url: playable.absoluteString, contentLength: nil) }
        let hold = Build56Hold()
        engine.highQualityUpgrade = { _ in
            await hold.wait()
            return PreparedAudioUpgrade(fileURL: playable, timelineOffset: 0, codec: "opus")
        }
        let track = fixtureSong(id: "hQdPvJt0pUQ")
        engine.play(song: track, fromQueue: [track])
        try await waitUntilPlaying(engine)
        let original = try XCTUnwrap(engine.installedItemIdentity())
        XCTAssertEqual(engine.activeAudioCodec, "aac")

        hold.release()
        var sawMissingItem = false
        for _ in 0..<200 {
            if engine.installedItemIdentity() == nil { sawMissingItem = true }
            if engine.activeAudioCodec == "opus" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(sawMissingItem, "AAC must stay installed until the Opus item is ready")
        XCTAssertEqual(engine.activeAudioCodec, "opus")
        XCTAssertNotEqual(engine.installedItemIdentity(), original)
        XCTAssertNil(engine.lastError)
    }

    @MainActor
    func testFailedOpusLeavesTheAACItemPlaying() async throws {
        let playable = try bundledSong()
        let engine = AudioEngine()
        defer { engine.stop() }
        engine.streamURLResolver = { _ in (url: playable.absoluteString, contentLength: nil) }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("build56-missing-opus.caf")
        engine.highQualityUpgrade = { _ in
            PreparedAudioUpgrade(fileURL: missing, timelineOffset: 0, codec: "opus")
        }
        let track = fixtureSong(id: "kXYiU_JCYtU")
        engine.play(song: track, fromQueue: [track])
        try await waitUntilPlaying(engine)
        let original = try XCTUnwrap(engine.installedItemIdentity())
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(engine.activeAudioCodec, "aac")
        XCTAssertEqual(engine.installedItemIdentity(), original)
        XCTAssertGreaterThan(engine.currentTime, 0)
        XCTAssertNil(engine.lastError)
    }

    @MainActor
    func testShortUnderrunDoesNotRebuildThePlayer() async throws {
        let playable = try bundledSong()
        let engine = AudioEngine()
        defer { engine.stop() }
        let resolves = Build56ResolveLog()
        engine.streamURLResolver = { _ in
            _ = await resolves.record()
            return (url: playable.absoluteString, contentLength: nil)
        }
        let track = fixtureSong(id: "9bZkp7q19f0")
        engine.play(song: track, fromQueue: [track])
        try await waitUntilPlaying(engine)
        for _ in 0..<100 where engine.currentTime < 0.8 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let original = try XCTUnwrap(engine.installedItemIdentity())
        let resolvesBefore = await resolves.count

        engine.beginStallRecovery(reason: "short-underrun")
        try await Task.sleep(for: .milliseconds(1600))

        XCTAssertEqual(engine.installedItemIdentity(), original)
        let resolvesAfter = await resolves.count
        XCTAssertEqual(resolvesAfter, resolvesBefore, "a recovered item must not be resolved again")
        XCTAssertNil(engine.lastError)
        XCTAssertGreaterThan(engine.currentTime, 0.8)
    }

    func testExportedDiagnosticsKeepContinuityFieldsWithoutSecrets() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let diagnostics = PlaybackDiagnostics(fileURL: directory.appendingPathComponent("events.json"))

        diagnostics.recordContinuity(.init(
            phase: .itemReplaced, videoID: "3f36OWdUaeU",
            codec: "aac", sourceType: .loopback, itemReplacementReason: .hlsEscalation))
        diagnostics.recordContinuity(.init(
            phase: .urlRefreshStarted, videoID: "3f36OWdUaeU", rangeIndex: 3))
        diagnostics.recordContinuity(.init(
            phase: .urlRefreshEnded, videoID: "3f36OWdUaeU",
            rangeIndex: 3, refreshDurationSeconds: 0.42))
        diagnostics.recordContinuity(.init(
            phase: .engineBuffering, videoID: "3f36OWdUaeU",
            codec: "opus", sourceType: .visionOSHLS, bufferedSeconds: 6.5))
        diagnostics.recordContinuity(.init(
            phase: .playbackGap, videoID: "3f36OWdUaeU",
            sourceType: .localOpus, silenceSeconds: 0.18))
        diagnostics.recordContinuity(.init(
            phase: .audioRouteChanged, videoID: "3f36OWdUaeU",
            routeChangeReason: "oldDeviceUnavailable"))
        diagnostics.recordContinuity(.init(
            phase: .audioRouteChanged, videoID: "3f36OWdUaeU",
            routeChangeReason: "https://media.example.test/signed?token=secret"))
        diagnostics.recordContinuity(.init(
            phase: .enginePlaying, videoID: "3f36OWdUaeU",
            codec: "https://media.example.test/direct", sourceType: .direct))

        for index in 0..<120 {
            diagnostics.record(.init(phase: .enginePlaying, videoID: "3f36OWdUaeU", positionSeconds: Double(index)))
        }

        let data = try diagnostics.reportData()
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("token=secret"))
        XCTAssertFalse(json.contains("https://media.example.test"))
        let report = try JSONDecoder.iso8601.decode(PlaybackDiagnostics.Report.self, from: data)
        let continuity = try XCTUnwrap(report.continuityEvents)
        XCTAssertTrue(continuity.contains { $0.phase == .itemReplaced && $0.itemReplacementReason == .hlsEscalation && $0.sourceType == .loopback && $0.codec == "aac" })
        XCTAssertTrue(continuity.contains { $0.phase == .urlRefreshStarted && $0.rangeIndex == 3 })
        XCTAssertTrue(continuity.contains { $0.phase == .urlRefreshEnded && abs(($0.refreshDurationSeconds ?? -1) - 0.42) < 0.001 })
        XCTAssertTrue(continuity.contains { $0.phase == .engineBuffering && abs(($0.bufferedSeconds ?? -1) - 6.5) < 0.001 && $0.sourceType == .visionOSHLS })
        XCTAssertTrue(continuity.contains { $0.phase == .playbackGap && abs(($0.silenceSeconds ?? -1) - 0.18) < 0.001 && $0.sourceType == .localOpus })
        XCTAssertTrue(continuity.contains { $0.routeChangeReason == "oldDeviceUnavailable" })
        XCTAssertFalse(continuity.contains { $0.routeChangeReason?.contains("http") == true })
        XCTAssertFalse(continuity.contains { $0.codec?.contains("http") == true })
        XCTAssertEqual(report.events.count, PlaybackDiagnostics.capacity)
        XCTAssertGreaterThan(continuity.count, 0, "continuity events must survive the 100-event ring")
    }

    private func bundledSong() throws -> URL {
        try XCTUnwrap(Bundle.main.url(forResource: "demo_song_morning_light", withExtension: "m4a"))
    }

    private func fixtureSong(id: String) -> Song {
        Song(id: id, title: "Build 56", artistName: "Fixture",
             artistId: nil, albumName: nil, albumId: nil, duration: 180,
             thumbnailURL: nil)
    }

    @MainActor
    private func waitUntilPlaying(_ engine: AudioEngine) async throws {
        for _ in 0..<150 {
            if engine.currentTime > 0.15, engine.installedItemIdentity() != nil { return }
            if engine.lastError != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(engine.lastError ?? "playback did not start")
    }
}

private extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private actor Build56ResolveLog {
    private(set) var count = 0
    func record() -> Int {
        count += 1
        return count
    }
}

@MainActor
private final class Build56Hold {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor Build56WorkingSessionAPI: PlayerAPIClient {
    private(set) var sessionCalls = 0

    func playerSessionContext() async -> PlayerSessionContext {
        PlayerSessionContext(isAuthenticated: true, generation: 1)
    }

    func playerWithSession(videoId: String, playlistId: String?) async throws -> Data {
        sessionCalls += 1
        return try JSONSerialization.data(withJSONObject: [
            "playabilityStatus": ["status": "OK"],
            "streamingData": [
                "adaptiveFormats": [[
                    "itag": 140,
                    "url": "https://media.example.test/session/\(videoId).m4a",
                    "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                    "bitrate": 128_000,
                    "contentLength": "4025466",
                    "approxDurationMs": "200000",
                ]],
            ],
        ] as [String: Any])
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
