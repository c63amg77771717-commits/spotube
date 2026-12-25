import Foundation

/// Only typed metadata crosses this boundary; never pass headers, URLs or raw errors.
final class PlaybackDiagnostics: @unchecked Sendable {
    enum Phase: String, Codable, Sendable {
        case watchSession, visitor, playerResponse, streamResolved, engineReady, enginePlaying, engineError, authChanged
        case playbackSelection, playbackMode
        case webSessionUpdated
        case remotePlay, remotePause, interruptionBegan, interruptionEnded
        case audioSessionConfigured, audioSessionActivated, audioRouteChanged, audioMediaServicesReset
        case nowPlayingSession
        case engineBuffering, engineStall, engineRecovery, engineLoadingTimeout
        case audioTransferProbe, audioTransferFailure
        case remoteNext, remotePrevious
        case retryScheduled, retryBackoff, codecFallback, recoverySkip
        case memoryWarning, terminationHint
        case itemReplaced, urlRefreshStarted, urlRefreshEnded, playbackGap
    }

    enum SourceType: String, Codable, Sendable {
        case direct, loopback, visionOSHLS, localOpus, localFile
    }

    enum ItemReplacementReason: String, Codable, Sendable {
        case opusHandover, hlsEscalation, stallReload, aacFallback, remuxHandoff, trackChange
    }
    enum TransferStage: String, Codable, Sendable {
        case probe, fullDownload, initializationPrefix, segment, fileComplete, durationCheck
    }
    enum TransferFailure: String, Codable, Sendable {
        case invalidResponse, incompleteResource, resourceChanged, invalidIndex
        case durationMismatch, network, other

        static func classify(_ error: Error) -> Self {
            if let integrity = error as? AudioTransferIntegrityError {
                switch integrity {
                case .invalidResponse: return .invalidResponse
                case .incompleteResource: return .incompleteResource
                case .resourceChanged: return .resourceChanged
                case .invalidIndex: return .invalidIndex
                case .durationMismatch: return .durationMismatch
                case .rangeCapped: return .incompleteResource
                }
            }
            return error is URLError ? .network : .other
        }
    }
    enum Client: String, Codable, Sendable { case visionOS, iosSession, ios, webRemix, other }
    enum VisitorSource: String, Codable, Sendable { case tvPage, watchPage, musicRefresh, persisted, generated, appFallback }
    enum QueueSource: String, Codable, Sendable { case userQueue, autoplay }
    enum Reason: String, Codable, Sendable {
        case verificationRequired, signInRequired, regionRestricted, unavailable, sourceNotConfigured, badRequest, cancelled, network, other

        static func classify(_ message: String) -> Self {
            let text = message.lowercased()
            if text.contains("http") && text.contains("400") { return .badRequest }
            if ["verificationrequired", "verification required", "not a bot", "不是機器人", "不是机器人"].contains(where: text.contains) { return .verificationRequired }
            if ["login_required", "sign in", "login", "登入", "登录"].contains(where: text.contains) { return .signInRequired }
            if ["sourcenotconfigured", "source not configured", "尚未設定線上音源"].contains(where: text.contains) { return .sourceNotConfigured }
            if ["region", "country", "地區", "地区"].contains(where: text.contains) { return .regionRestricted }
            if ["unavailable", "private", "removed", "無法播放"].contains(where: text.contains) { return .unavailable }
            if ["network", "timed out", "timeout", "網路", "逾時"].contains(where: text.contains) { return .network }
            return .other
        }
    }
    struct Event: Codable, Sendable {
        let timestamp: Date
        let phase: Phase
        let client: Client?
        let videoID: String?
        let httpStatus: Int?
        let playabilityStatus: String?
        let reason: Reason?
        let hasAuth: Bool?
        let sessionAgeSeconds: Int?
        let visitorSource: VisitorSource?
        let hlsAvailable: Bool?
        let formatCount: Int?
        let transportErrorCode: Int?
        let shuffleEnabled: Bool?
        let repeatMode: String?
        let queueSource: QueueSource?
        let queueCount: Int?
        let currentIndex: Int?
        let autoplayCount: Int?
        let positionSeconds: TimeInterval?
        let isPlaying: Bool?
        let isBuffering: Bool?
        let audioMixingEnabled: Bool?
        let audioActivationSucceeded: Bool?
        let nowPlayingActive: Bool?
        let playbackRate: Double?
        let manualPause: Bool?
        let routeOutputCount: Int?
        let interruptionShouldResume: Bool?
        let transferStage: TransferStage?
        let transferFailure: TransferFailure?
        let transferReceivedBytes: Int64?
        let transferExpectedBytes: Int64?
        let recoveryAttempt: Int?
        let retryDelaySeconds: TimeInterval?
        let codec: String?
        let sourceType: SourceType?
        let itemReplacementReason: ItemReplacementReason?
        let rangeIndex: Int?
        let refreshDurationSeconds: TimeInterval?
        let bufferedSeconds: TimeInterval?
        let silenceSeconds: TimeInterval?
        let routeChangeReason: String?

        init(phase: Phase, client: Client? = nil, videoID: String? = nil,
             httpStatus: Int? = nil, playabilityStatus: String? = nil, reason: Reason? = nil,
             hasAuth: Bool? = nil, sessionAgeSeconds: Int? = nil, visitorSource: VisitorSource? = nil,
             hlsAvailable: Bool? = nil, formatCount: Int? = nil, transportErrorCode: Int? = nil,
             shuffleEnabled: Bool? = nil, repeatMode: String? = nil, queueSource: QueueSource? = nil,
             queueCount: Int? = nil, currentIndex: Int? = nil, autoplayCount: Int? = nil,
              positionSeconds: TimeInterval? = nil, isPlaying: Bool? = nil, isBuffering: Bool? = nil,
              audioMixingEnabled: Bool? = nil, audioActivationSucceeded: Bool? = nil,
              nowPlayingActive: Bool? = nil, playbackRate: Double? = nil, manualPause: Bool? = nil, routeOutputCount: Int? = nil,
              interruptionShouldResume: Bool? = nil,
              transferStage: TransferStage? = nil, transferFailure: TransferFailure? = nil,
              transferReceivedBytes: Int64? = nil, transferExpectedBytes: Int64? = nil,
              recoveryAttempt: Int? = nil, retryDelaySeconds: TimeInterval? = nil,
              codec: String? = nil, sourceType: SourceType? = nil,
              itemReplacementReason: ItemReplacementReason? = nil,
              rangeIndex: Int? = nil, refreshDurationSeconds: TimeInterval? = nil,
              bufferedSeconds: TimeInterval? = nil, silenceSeconds: TimeInterval? = nil,
              routeChangeReason: String? = nil,
              timestamp: Date = Date()) {
            self.timestamp = timestamp
            self.phase = phase
            self.client = client
            self.videoID = videoID.flatMap {
                $0.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil ? $0 : nil
            }
            let allowedStatuses = ["OK", "LOGIN_REQUIRED", "UNPLAYABLE", "ERROR", "LIVE_STREAM_OFFLINE", "AGE_CHECK_REQUIRED", "CONTENT_CHECK_REQUIRED"]
            self.playabilityStatus = playabilityStatus.map { allowedStatuses.contains($0) ? $0 : "OTHER" }
            self.httpStatus = httpStatus
            self.reason = reason
            self.hasAuth = hasAuth
            self.sessionAgeSeconds = sessionAgeSeconds
            self.visitorSource = visitorSource
            self.hlsAvailable = hlsAvailable
            self.formatCount = formatCount
            self.transportErrorCode = transportErrorCode
            self.shuffleEnabled = shuffleEnabled
            self.repeatMode = repeatMode.flatMap { ["off", "all", "one"].contains($0) ? $0 : nil }
            self.queueSource = queueSource
            self.queueCount = queueCount
            self.currentIndex = currentIndex
            self.autoplayCount = autoplayCount
            self.positionSeconds = positionSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            self.isPlaying = isPlaying
            self.isBuffering = isBuffering
            self.audioMixingEnabled = audioMixingEnabled
            self.audioActivationSucceeded = audioActivationSucceeded
            self.nowPlayingActive = nowPlayingActive
            self.playbackRate = playbackRate.flatMap { $0.isFinite && (0...4).contains($0) ? $0 : nil }
            self.manualPause = manualPause
            self.routeOutputCount = routeOutputCount.flatMap { (0...16).contains($0) ? $0 : nil }
            self.interruptionShouldResume = interruptionShouldResume
            self.transferStage = transferStage
            self.transferFailure = transferFailure
            self.transferReceivedBytes = transferReceivedBytes.flatMap {
                (0...1_000_000_000).contains($0) ? $0 : nil
            }
            self.transferExpectedBytes = transferExpectedBytes.flatMap {
                (0...1_000_000_000).contains($0) ? $0 : nil
            }
            self.recoveryAttempt = recoveryAttempt.flatMap { (0...20).contains($0) ? $0 : nil }
            self.retryDelaySeconds = retryDelaySeconds.flatMap { $0.isFinite && (0...120).contains($0) ? $0 : nil }
            self.codec = codec.flatMap { ["aac", "opus"].contains($0) ? $0 : nil }
            self.sourceType = sourceType
            self.itemReplacementReason = itemReplacementReason
            self.rangeIndex = rangeIndex.flatMap { (0...100_000).contains($0) ? $0 : nil }
            self.refreshDurationSeconds = refreshDurationSeconds.flatMap { $0.isFinite && (0...120).contains($0) ? $0 : nil }
            self.bufferedSeconds = bufferedSeconds.flatMap { $0.isFinite && (0...600).contains($0) ? $0 : nil }
            self.silenceSeconds = silenceSeconds.flatMap { $0.isFinite && (0...600).contains($0) ? $0 : nil }
            self.routeChangeReason = routeChangeReason.flatMap { reason in
                let allowed = ["unknown", "newDeviceAvailable", "oldDeviceUnavailable", "categoryChange", "override", "wakeFromSleep", "noSuitableRouteForCategory", "routeConfigurationChange"]
                return allowed.contains(reason) ? reason : nil
            }
        }

        var sanitized: Self {
            Self(phase: phase, client: client, videoID: videoID, httpStatus: httpStatus,
                playabilityStatus: playabilityStatus, reason: reason, hasAuth: hasAuth,
                sessionAgeSeconds: sessionAgeSeconds, visitorSource: visitorSource,
                hlsAvailable: hlsAvailable, formatCount: formatCount,
                transportErrorCode: transportErrorCode, shuffleEnabled: shuffleEnabled,
                repeatMode: repeatMode, queueSource: queueSource, queueCount: queueCount,
                currentIndex: currentIndex, autoplayCount: autoplayCount,
                positionSeconds: positionSeconds, isPlaying: isPlaying, isBuffering: isBuffering,
                audioMixingEnabled: audioMixingEnabled, audioActivationSucceeded: audioActivationSucceeded,
                nowPlayingActive: nowPlayingActive, playbackRate: playbackRate, manualPause: manualPause, routeOutputCount: routeOutputCount,
                interruptionShouldResume: interruptionShouldResume,
                transferStage: transferStage, transferFailure: transferFailure,
                transferReceivedBytes: transferReceivedBytes,
                transferExpectedBytes: transferExpectedBytes,
              recoveryAttempt: recoveryAttempt, retryDelaySeconds: retryDelaySeconds,
              codec: codec, sourceType: sourceType, itemReplacementReason: itemReplacementReason,
              rangeIndex: rangeIndex, refreshDurationSeconds: refreshDurationSeconds,
              bufferedSeconds: bufferedSeconds, silenceSeconds: silenceSeconds,
              routeChangeReason: routeChangeReason,
              timestamp: timestamp)
        }
    }
    struct Report: Codable {
        let schemaVersion: Int
        let appVersion: String
        let appBuild: String
        let bundleID: String
        let systemVersion: String
        let storageError: Bool
        let playerSourceConfigured: Bool
        let events: [Event]
        let lyricsLookupEvents: [LyricsLookupDiagnostics.Event]?
        let runtimeDiagnostics: [String]
        let continuityEvents: [Event]?
    }

    static let capacity = 100
    static let continuityCapacity = 240
    static let shared = PlaybackDiagnostics(fileURL:
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("EvanTube/PlaybackDiagnostics.json"))
    private let fileURL: URL
    private var exportURL: URL { fileURL.deletingLastPathComponent().appendingPathComponent("EvanTube-播放診斷.json") }
    private let lock = NSLock()
    private var entries: [Event] = []
    private var continuityEntries: [Event] = []
    private var storageError = false

    init(fileURL: URL) {
        self.fileURL = fileURL
        do { try discardExport() }
        catch { storageError = true }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let saved = try decoder.decode([Event].self, from: Data(contentsOf: fileURL))
                entries = saved.suffix(Self.capacity).map(\.sanitized)
            } catch { storageError = true }
        }
    }
    var events: [Event] { lock.withLock { entries } }
    /// Gap, refresh, and handover events live in their own ring so resolve
    /// traffic cannot push them out of the 100-event playback ring.
    func recordContinuity(_ event: Event) {
        lock.withLock {
            continuityEntries.append(event.sanitized)
            if continuityEntries.count > Self.continuityCapacity {
                continuityEntries.removeFirst(continuityEntries.count - Self.continuityCapacity)
            }
        }
        record(event)
    }

    func record(_ event: Event) {
        lock.withLock {
            entries.append(event.sanitized)
            if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                // ponytail: bounded to 100 small events; batch writes if profiling shows stalls.
                try Self.writeProtected(encoder.encode(entries), to: fileURL)
                storageError = false
            } catch { storageError = true }
        }
    }
    func clear() throws {
        LyricsLookupDiagnostics.shared.clear()
        try lock.withLock {
            for url in [fileURL, exportURL] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            entries.removeAll()
            continuityEntries.removeAll()
            storageError = false
        }
    }

    func recordPlayerResponse(_ data: Data, httpStatus: Int?, client: Client, videoID: String,
                              hasAuth: Bool, sessionAgeSeconds: Int?, visitorSource: VisitorSource?) {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let status = json?["playabilityStatus"] as? [String: Any]
        let streams = json?["streamingData"] as? [String: Any]
        let formats = streams?["formats"] as? [Any] ?? []
        let adaptive = streams?["adaptiveFormats"] as? [Any] ?? []
        record(.init(phase: .playerResponse, client: client, videoID: videoID,
            httpStatus: httpStatus, playabilityStatus: status?["status"] as? String,
            reason: (status?["reason"] as? String).map(Reason.classify), hasAuth: hasAuth,
            sessionAgeSeconds: sessionAgeSeconds, visitorSource: visitorSource,
            hlsAvailable: streams?["hlsManifestUrl"] is String, formatCount: formats.count + adaptive.count))
    }

    func recordMediaFailure(videoID: String?, statusCode: Int?, errorCode: Int? = nil) {
        let httpStatus = statusCode.flatMap { value -> Int? in
            guard (-599...599).contains(value) else { return nil }
            let code = abs(value)
            return (100...599).contains(code) ? code : nil
        }
        record(.init(phase: .engineError, videoID: videoID, httpStatus: httpStatus,
            transportErrorCode: errorCode))
    }

    func reportData() throws -> Data {
        let snapshot = lock.withLock { (entries, continuityEntries, storageError) }
        let report = Report(schemaVersion: 1,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            bundleID: Bundle.main.bundleIdentifier ?? "unknown",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            storageError: snapshot.2, playerSourceConfigured: SecretsProvider.hasPlayerSourceConfiguration,
            events: snapshot.0, lyricsLookupEvents: LyricsLookupDiagnostics.shared.events,
            runtimeDiagnostics: RuntimeDiagnosticLog.shared.snapshot(),
            continuityEvents: snapshot.1)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(report)
    }

    func exportReport() throws -> URL {
        try Self.writeProtected(reportData(), to: exportURL)
        return exportURL
    }

    func discardExport() throws {
        try lock.withLock {
            if FileManager.default.fileExists(atPath: exportURL.path) {
                try FileManager.default.removeItem(at: exportURL)
            }
        }
    }

    private static func writeProtected(_ data: Data, to destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var url = destination
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
