import AVFoundation
import Foundation
import MediaPlayer
import os

@MainActor
private final class GuardedCoordinatorBox: @unchecked Sendable {
    weak var coordinator: PlaybackCoordinator?
}

@MainActor
private final class AudioEngineGuardedArtifactHost: GuardedLegacyArtifactHosting,
    @unchecked Sendable
{
    weak var engine: AudioEngine?

    init(engine: AudioEngine) {
        self.engine = engine
    }

    var currentPosition: TimeInterval {
        engine?.guardedObservedPosition ?? 0
    }

    func installArtifact(_ url: URL, song: Song, isRaw: Bool) {
        engine?.installGuardedHostArtifact(url, song: song, isRaw: isRaw)
    }

    func seek(to targetSeconds: TimeInterval) async -> TimeInterval? {
        await engine?.physicallySeekGuardedHostArtifact(to: targetSeconds)
    }

    func play() {
        engine?.playGuardedHostArtifact()
    }

    func pause() {
        engine?.pauseGuardedHostArtifact()
    }
}

@MainActor
@Observable
final class AudioEngine {
    // MARK: - State
    private(set) var currentTrack: Song? {
        didSet {
            guard oldValue?.id != currentTrack?.id else { return }
            hasReportedPlaybackStart = false
            // An error belongs to its selected recording, including the prefetch path.
            lastError = nil
            lastErrorKind = .transient
            lastFailedSongId = nil
            PersonalMusicTaste.shared.begin(currentTrack)
            invalidateCrossfadePreparation(clearReservation: true)
        }
    }
    private(set) var queue: [Song] = [] {
        didSet {
            guard oldValue.map(\.id) != queue.map(\.id) else { return }
            queueRevision &+= 1
            invalidateCrossfadePreparation(clearReservation: true)
        }
    }
    private(set) var autoplayQueue: [Song] = [] {
        didSet {
            guard oldValue.map(\.id) != autoplayQueue.map(\.id) else { return }
            autoplayRevision &+= 1
            invalidateCrossfadePreparation(clearReservation: true)
        }
    }
    private(set) var currentIndex: Int = 0 {
        didSet {
            guard oldValue != currentIndex else { return }
            invalidateCrossfadePreparation(clearReservation: true)
        }
    }
    private(set) var isPlaying: Bool = false {
        didSet {
            // Keep the muted video layer mirrored automatically — covers
            // every code path (interruption resume, stall recovery, end of
            // track, autoplay) without scattering manual sync calls.
            guard oldValue != isPlaying else { return }
            if !isPlaying {
                PersonalMusicTaste.shared.suspend()
                // Playback failures and interruptions also update the system
                // controls; never leave a stale "playing" state behind.
                nowPlayingManager.updatePlaybackState(
                    isPlaying: false, currentTime: currentTime, rate: 0)
            }
            videoManager.setIsPlaying(isPlaying)
        }
    }
    private(set) var duration: TimeInterval = 0
    /// Added to AVPlayer time before choosing a lyric line. Zero for a file
    /// whose timeline already matches the video; the sidx presentation time
    /// for progressive AAC; Opus pre-skip when the CAF still contains it.
    private(set) var lyricTimelineOffset: TimeInterval = 0
    /// "aac" until a prepared Opus file has taken over playback.
    private(set) var activeAudioCodec: String = "aac"
    private(set) var currentTime: TimeInterval = 0 {
        didSet {
            PersonalMusicTaste.shared.sample(position: currentTime, playing: isPlaying && !isBuffering)
        }
    }
    private(set) var isBuffering: Bool = false {
        didSet {
            if isBuffering { PersonalMusicTaste.shared.suspend() }
            if oldValue != isBuffering {
                recordPlaybackDiagnostic(.engineBuffering)
                noteBufferingChange()
            }
        }
    }
    private(set) var lastError: String? {
        didSet {
            guard let lastError, lastError != oldValue else { return }
            PlaybackDiagnostics.shared.record(.init(phase: .engineError,
                videoID: lastFailedSongId ?? currentTrack?.id, reason: .classify(lastError)))
        }
    }
    /// Classifies the most recent `lastError`. Permanent errors (e.g., the
    /// video is region-blocked or removed) should not be auto-retried by the
    /// presentation layer because the result will not change.
    private(set) var lastErrorKind: PlaybackErrorKind = .transient
    /// The song ID that caused `lastError`. Pinned at error time so that
    /// consumers don't need to race against `currentTrack` updates.
    private(set) var lastFailedSongId: String?
    private(set) var isReconnecting: Bool = false
    private(set) var transferConsentViewState: TransferConsentViewState?
    private(set) var guardedPlaybackError: GuardedPlaybackError?
    private(set) var isPlayingFromAutoplay: Bool = false {
        didSet {
            guard oldValue != isPlayingFromAutoplay else { return }
            invalidateCrossfadePreparation(clearReservation: true)
        }
    }

    enum PlaybackErrorKind {
        case transient
        case permanent
    }

    enum CrossfadePreparationError: Error, Equatable, LocalizedError {
        case notLocallyAvailable

        var errorDescription: String? {
            switch self {
            case .notLocallyAvailable:
                "Crossfade source is not locally available"
            }
        }
    }

    var shuffleEnabled: Bool = UserDefaults.standard.bool(forKey: "playbackShuffleEnabled") {
        didSet {
            guard oldValue != shuffleEnabled else { return }
            UserDefaults.standard.set(shuffleEnabled, forKey: "playbackShuffleEnabled")
            playbackPolicyRevision &+= 1
            invalidateCrossfadePreparation(clearReservation: true)
            if shuffleEnabled {
                generateShuffledOrder()
                autoplayQueue = ArtistSeparatedShuffle.spread(autoplayQueue)
            } else {
                shuffledIndices = []
                shufflePosition = 0
                recentlyPlayedIndices = []
            }
            savePlaybackState()
            recordPlaybackDiagnostic(.playbackMode)
        }
    }
    var repeatMode: RepeatMode = RepeatMode(rawValue:
        UserDefaults.standard.string(forKey: "playbackRepeatMode") ?? "off") ?? .off {
        didSet {
            guard oldValue != repeatMode else { return }
            UserDefaults.standard.set(repeatMode.rawValue, forKey: "playbackRepeatMode")
            playbackPolicyRevision &+= 1
            invalidateCrossfadePreparation(clearReservation: true)
            savePlaybackState()
            recordPlaybackDiagnostic(.playbackMode)
        }
    }

    var playbackSpeed: Float = 1.0 {
        didSet {
            if isPlaying {
                player?.rate = playbackSpeed
            }
            applyAudioProcessing()
            UserDefaults.standard.set(playbackSpeed, forKey: "playbackSpeed")
        }
    }

    /// Injectable activation result keeps failure/recovery state testable without changing the session policy.
    var audioSessionActivator: () -> Bool = { AudioSessionManager.activate() }

    var streamURLResolver: ((String) async throws -> (url: String, contentLength: Int64?))?
    var playbackSourceIDResolver: (String) -> String = { $0 }
    var playlistSourceIDResolver: ((Song) -> String)?
    var contextualStreamURLResolver: ((Song) async throws -> (url: String, contentLength: Int64?))?
    /// Plays YouTube Music's official audio instead of a video in audio mode (nil: never).
    var officialAudio: OfficialAudioCatalog?
    /// Test double for the background upgrade. Production leaves this nil and
    /// uses `opusUpgradeLocator` plus the WebM remuxer. Either way AAC has
    /// already started; a nil result keeps that AAC playing.
    var highQualityUpgrade: (@MainActor (String) async -> PreparedAudioUpgrade?)?
    /// Opus URL cached from the same player response that chose the AAC startup.
    var opusUpgradeLocator: ((String) -> (url: String, contentLength: Int64?)?)?
    private var upgradeTask: Task<Void, Never>?
    /// The current song waits for the official-audio lookup before loading.
    private var awaitingOfficialAudio = false
    var contextualVideoStreamURLResolver: ((Song) async throws -> (url: String, contentLength: Int64?)?)? {
        didSet { videoManager.contextualVideoStreamURLResolver = contextualVideoStreamURLResolver }
    }
    private(set) var sourceInteractionRevision: UInt64 = 0
    var sourcePreviewCancellation: (() -> Void)?

    func playbackSourceID(for song: Song) -> String {
        playlistSourceIDResolver?(song) ?? playbackSourceIDResolver(song.id)
    }
    private func streamResolver(for song: Song) -> ((String) async throws -> (url: String, contentLength: Int64?))? {
        if let contextualStreamURLResolver {
            return { _ in try await contextualStreamURLResolver(song) }
        }
        return streamURLResolver
    }
    private func noteSourceInteraction() {
        sourceInteractionRevision &+= 1
        let cancel = sourcePreviewCancellation
        sourcePreviewCancellation = nil
        cancel?()
    }

    var playbackSelectionGeneration: UInt64 { loadGeneration }

    /// Change media source while retaining playlist/lyrics/Now Playing identity.
    func sourcePreparedSong(_ song: Song) -> Song {
        var prepared = song
        let sourceID = playbackSourceID(for: song)
        if prepared.resolvedSourceID != sourceID,
           prepared.resolvedSourceID != nil || sourceID != song.id {
            prepared.streamURL = nil
            prepared.streamContentLength = nil
        }
        prepared.resolvedSourceID = sourceID
        return prepared
    }
    var videoStreamURLResolver: ((String) async throws -> (url: String, contentLength: Int64?)?)? {
        didSet { videoManager.videoStreamURLResolver = videoStreamURLResolver }
    }
    var streamHeaders: [String: String] = [:] {
        didSet { videoManager.streamHeaders = streamHeaders }
    }

    /// Returns the YouTube auth cookie string (SAPISID, SID, __Secure-1PSID, etc.)
    /// needed for CDN authentication of session-signed URLs. Set from DIContainer.
    var authCookieProvider: (() -> String?)? = nil
    /// Closure providing current premium status. Injected by DIContainer.

    /// Optional reference to the download manager for offline playback.
    var downloadManager: DownloadManager?

    /// Optional LRU cache manager for remuxed audio files.
    var audioCacheManager: AudioCacheManager? {
        didSet {
            oldValue?.setPlaybackProtectedFiles([])
            updateAudioCachePlaybackProtection()
        }
    }

    /// A file URL that has already passed the production local-source checks.
    /// Its initializer is intentionally unavailable outside AudioEngine so a
    /// test seam cannot manufacture or substitute a remote player item.
    struct CrossfadeLocalFile: Equatable, Sendable {
        let url: URL

        fileprivate init(url: URL) {
            self.url = url
        }
    }

    /// Internal observation/suspension seam used only after a cache/download
    /// provider has returned an existing file URL. It cannot replace the item
    /// that production constructs from the validated local file.
    var crossfadeLocalPreparationBarrier: ((CrossfadeLocalFile) async -> Void)?

    /// Called when the queue is exhausted and autoplay should fetch more songs.
    var onQueueExhausted: (() -> Void)?

    /// Optional persistence manager for saving/restoring playback state across app launches.
    var playbackStatePersistence: PlaybackStatePersistence?

    enum RepeatMode: String, Codable {
        case off, all, one
    }

    // MARK: - Private
    private var player: AVPlayer? {
        didSet { updateAudioCachePlaybackProtection() }
    }
    private var timeObserver: Any?
    private var itemObservations: [NSKeyValueObservation] = []
    private var timeControlObserver: NSKeyValueObservation?
    private var endOfTrackObserver: NSObjectProtocol?
    private var streamResolvedAt: Date?
    private var userInitiatedPause: Bool = false
    /// Screen lock. UI sampling slows down and video buffers are released.
    @ObservationIgnored private var interfaceSuspended = false
    /// False until the current item has produced audio. Fast start keeps
    /// stall-waiting off until then; afterwards a short underrun can recover.
    @ObservationIgnored private var hasStartedPlaybackAudio = false
    @ObservationIgnored private var gapStartedAt: Date?
    @ObservationIgnored private var standbyPlayer: AVPlayer?
    @ObservationIgnored private var retainedOpusUpgrade: PreparedAudioUpgrade?
    func installedItemIdentity() -> ObjectIdentifier? {
        player?.currentItem.map { ObjectIdentifier($0) }
    }
    /// Avoid `setActive` and Now Playing churn on every stall retry.
    @ObservationIgnored private var playbackSessionEngaged = false
    @ObservationIgnored private var nowPlayingEngaged = false
    /// Set after Opus fails so the upgrade cannot be adopted again this track.
    @ObservationIgnored private var suppressOpusUpgrade = false
    @ObservationIgnored private var stallBudget = LockedScreenPlaybackRecovery()
    @ObservationIgnored private var stallBudgetVideoID: String?
    @ObservationIgnored private var stallRecoveryTask: Task<Void, Never>?
    @ObservationIgnored private var quietPauseKicks = 0
    @ObservationIgnored private var backgroundLease = PlaybackBackgroundLease()
    private struct RetainedAAC {
        var url: String
        var contentLength: Int64?
    }
    @ObservationIgnored private var retainedAAC: RetainedAAC?
    /// The next resume after standby seeks a drained buffer instead of waiting on it.
    @ObservationIgnored private var resumeNeedsKick = false
    @ObservationIgnored private var backgroundExpiryReloadAttempted = false
    private var isInterrupted = false
    private(set) var requiresManualPlaybackRecovery = false
    /// LOGIN_REQUIRED stays paused until the listener picks another upload or skips.
    private(set) var requiresListenerChoice = false
    private var unexpectedPause = UnexpectedPauseAdmission()
    private var automaticResolveGate = AutomaticResolveGate()
    private var installedItemGeneration: UInt64 = 0
    /// True while a stall is waiting out backoff or already resolving this video.
    var isAutomaticRecoveryPending: Bool {
        stallRecoveryTask != nil || stallBudget.resolveInFlight || stallBudget.waitingForBackoff
    }
    private var resumeAfterInterruption = false
    private var hasReportedPlaybackStart = false
    private var recoveryPosition: TimeInterval?
    var onPlaybackStarted: ((Song) -> Void)?
    /// Recovery accounting is independent of the optional listening-history sink.
    /// Emitted only when the current AVPlayer actually enters `.playing`.
    var onPlaybackConfirmed: ((Song) -> Void)?
    var onStreamCandidateFailure: ((String, String) -> Void)?
    var onStreamCandidateSuccess: ((String, String) -> Void)?
    /// Direct adaptive ranges stayed refused after a fresh signature.
    var onDirectAdaptiveRangeCap: (() -> Void)?
    private var cappedStreamEscalationGeneration: UInt64?
    private(set) var pendingSeekTime: TimeInterval?
    private var interruptionObserver: NSObjectProtocol?
    private var mediaServicesResetObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var errorLogObserver: NSObjectProtocol?
    private var accessLogObserver: NSObjectProtocol?
    private var downloadTask: URLSessionTask?
    private(set) var localFileURL: URL? {
        didSet { updateAudioCachePlaybackProtection() }
    }

    // Active playback owns these paths until the player releases them.
    private func updateAudioCachePlaybackProtection() {
        let primaryURL = (player?.currentItem?.asset as? AVURLAsset)?.url
        let crossfadeURL = (crossfadePlayer?.currentItem?.asset as? AVURLAsset)?.url
        audioCacheManager?.setPlaybackProtectedFiles(
            [localFileURL, primaryURL, crossfadeURL].compactMap { $0 }
        )
    }

    private struct GuardedResolvedContext {
        let descriptor: StreamDescriptor
        let qualified: QualifiedLegacyDescriptor
    }

    private struct GuardedConsentContext {
        let attempt: PlaybackTransferGateAttempt
        let challenge: FullTransferConsentChallenge
        let estimate: FullTransferEstimate
    }

    private struct GuardedPreparedRemuxContext {
        let fallbackSourceAttemptID: SourceAttemptID
        let resource: LegacyDownloadedResource
        let song: Song
        var isInstalled: Bool
    }

    private var guardedConfiguration: GuardedLegacyPlaybackConfiguration?
    private var guardedCoordinator: PlaybackCoordinator?
    private var guardedOwnerID: UUID?
    private var guardedQualificationTokens: ActivePlaybackTokens?
    private var guardedResolvedContext: GuardedResolvedContext?
    private var guardedConsentContext: GuardedConsentContext?
    private var guardedDownloadedResources: [SourceAttemptID: LegacyDownloadedResource] = [:]
    private var guardedPreparedRemuxContext: GuardedPreparedRemuxContext?
    private var guardedOwnedResources: [SourceAttemptID: LegacyDownloadedResource] = [:]
    private var guardedActiveRequest: LegacyPlaybackRequest?
    private var guardedResolutionFailureCount = 0
    private var guardedRemuxFailureCounts: [SourceAttemptID: Int] = [:]
    private var guardedPendingArtifactOwners: Set<UUID> = []
    private var guardedPendingConsentOwners: Set<UUID> = []
    private var guardedPendingGateAttempts: Set<PlaybackTransferGateAttemptID> = []
    private var guardedLatestNetworkSnapshot: NetworkSnapshot?
    private var guardedApplicationIsActive = true
    private var guardedPhoneUIAvailable = false

    var hasPendingGuardedArtifactOperation: Bool {
        !guardedPendingArtifactOwners.isEmpty
    }

    var hasPendingGuardedConsentOperation: Bool {
        !guardedPendingConsentOwners.isEmpty
    }

    var hasPendingGuardedGateOperation: Bool {
        !guardedPendingGateAttempts.isEmpty
    }

    var hasGuardedLegacyPlaybackConfiguration: Bool {
        guardedConfiguration != nil
    }

    var guardedPlaybackPhase: PlaybackPhase? {
        guardedCoordinator?.state.phase
    }

    @ObservationIgnored
    private lazy var guardedArtifactHostAdapter = AudioEngineGuardedArtifactHost(
        engine: self
    )

    var guardedLegacyArtifactHost: any GuardedLegacyArtifactHosting {
        guardedArtifactHostAdapter
    }

    // Stream-first playback: stream fMP4 immediately, download+remux in background
    private var resolveTask: Task<Void, Never>?
    private var streamRecoveryTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private(set) var isStreamingMode: Bool = false
    private var backgroundRemuxTask: Task<Void, Never>?
    // Progressive playback: loopback proxy for the current item, whether that
    // item has reached readyToPlay, and the song that must use download-then-play
    // because its progressive item failed before it ever became ready.
    private var segmentedProxy: LoopbackSegmentProxy?
    private var segmentedItemBecameReady = false
    private var segmentedFallbackSongID: String?

    // Gapless playback (delegated to GaplessPreFetchManager)
    private let prefetchManager = GaplessPreFetchManager()

    // Fisher-Yates shuffle state
    private struct ShuffleProgress {
        let indices: [Int]
        let position: Int
        let recentlyPlayedIndices: [Int]
    }
    private var shuffledIndices: [Int] = []
    private var shufflePosition: Int = 0
    private var recentlyPlayedIndices: [Int] = []

    // Crossfade between tracks (delegated to CrossfadeManager)
    let crossfadeManager = CrossfadeManager()
    private enum CrossfadeDestination: Equatable {
        case queue(index: Int)
        case autoplay
    }
    private struct CrossfadeReservation: Equatable {
        let sourceSongID: String
        let sourceIndex: Int
        let sourceWasAutoplay: Bool
        let nextSongID: String
        let destination: CrossfadeDestination
        let queueRevision: UInt64
        let autoplayRevision: UInt64
        let playbackPolicyRevision: UInt64
        let shuffleEnabled: Bool
        let repeatMode: RepeatMode
    }
    private struct CrossfadePreparationToken: Equatable {
        let generation: UInt64
        let reservation: CrossfadeReservation
    }
    private var queueRevision: UInt64 = 0
    private var autoplayRevision: UInt64 = 0
    private var playbackPolicyRevision: UInt64 = 0
    private var crossfadePreparationGeneration: UInt64 = 0
    private var crossfadePreparationTask: Task<Void, Never>?
    private var crossfadeReservation: CrossfadeReservation?
    private var reservedShuffleProgress: ShuffleProgress?
    private var attemptedCrossfadeReservation: CrossfadeReservation?
    private var attemptedCrossfadeLocalURL: URL?
    private var activeCrossfadeToken: CrossfadePreparationToken?
    /// Secondary AVPlayer used exclusively during crossfade transitions.
    private var crossfadePlayer: AVPlayer? {
        didSet { updateAudioCachePlaybackProtection() }
    }
    /// Observers attached to the crossfade player item.
    private var crossfadeItemObservations: [NSKeyValueObservation] = []
    /// Time observer for the crossfade player.
    private var crossfadeTimeObserver: Any?

    // Video playback (delegated to VideoPlaybackManager)
    private let videoManager = VideoPlaybackManager()
    var isVideoMode: Bool { videoManager.isVideoMode }
    var videoLoadState: VideoPlaybackManager.VideoLoadState { videoManager.videoLoadState }
    var videoPlayerItem: AVPlayerItem? { videoManager.videoPlayerItem }
    /// The AVPlayer instance used for video streaming (separate from audio player)
    var videoPlayer: AVPlayer? { videoManager.videoPlayer }

    // Equalizer
    private let eqProcessor = EQAudioProcessor()
    var equalizerManager: EqualizerManager? {
        didSet { applyEqualizer() }
    }
    private var equalizerObserver: NSObjectProtocol?

    // Skip Silence & Normalization
    private(set) var skipSilenceEnabled: Bool = false
    private(set) var normalizationEnabled: Bool = false
    private var skipSilenceObserver: NSObjectProtocol?
    private var normalizationObserver: NSObjectProtocol?
    private var normalizedVolume: Float = 1.0
    private var crossfadeDurationObserver: NSObjectProtocol?

    private let nowPlayingManager = NowPlayingManager()
    private let remoteCommandManager = RemoteCommandManager()
    private let recoveryClock: (any PlaybackRecoveryClock)?
    private let recoveryScheduler: (any PlaybackRecoveryScheduling)?
    private let audioTransferSession: URLSession
    // false keeps download-then-play as the only remote path (its regression tests).
    private let progressiveStreaming: Bool
    @ObservationIgnored
    private lazy var recoveryService: PlaybackRecoveryService = {
        PlaybackRecoveryService(clock: recoveryClock, scheduler: recoveryScheduler, eventSink: { [weak self] event in
            self?.receivePlaybackRecoveryEvent(event)
        })
    }()
    private static let maxStreamRecoveryAttempts = 2
    private var streamRecoveryAttemptCount: Int = 0
    private var loadingRecoveryAttemptCount = 0

    init(recoveryClock: (any PlaybackRecoveryClock)? = nil,
         recoveryScheduler: (any PlaybackRecoveryScheduling)? = nil,
         audioTransferSession: URLSession = .shared,
         progressiveStreaming: Bool = true) {
        self.recoveryClock = recoveryClock
        self.recoveryScheduler = recoveryScheduler
        self.audioTransferSession = audioTransferSession
        self.progressiveStreaming = progressiveStreaming
        let savedSpeed = UserDefaults.standard.float(forKey: "playbackSpeed")
        playbackSpeed = savedSpeed > 0 ? savedSpeed : 1.0
        recoveryService.delegate = self
        setupRemoteCommands()
        setupInterruptionHandling()
        setupAudioProcessingObservers()
        AudioSessionManager.onResume = { [weak self] in
            guard let self, self.isInterrupted, self.resumeAfterInterruption, !self.userInitiatedPause else { return }
            self.isInterrupted = false
            self.resumeAfterInterruption = false
            self.recoveryService.resetRetry()
            self.setPlaybackIntent(true)
        }
        PlaybackSceneBridge.shared.attach(self)
    }

    /// Live player clock used by karaoke fill. Mapping it through
    /// `LyricPlaybackClock` keeps Opus and AAC on the lyric timeline.
    func lyricPlayerTime() -> TimeInterval {
        if let seconds = player?.currentTime().seconds, seconds.isFinite, seconds >= 0 {
            return seconds
        }
        return currentTime
    }

    /// Lock screen: stop UI-rate observation, release the muted video item,
    /// and do not keep preparing Opus while the screen is off. AAC already
    /// playing is left alone.
    func applicationDidEnterBackground() {
        guard !interfaceSuspended else { return }
        interfaceSuspended = true
        PlaybackInterfaceGate.shared.setSuspended(true)
        RuntimeDiagnosticLog.shared.noteLifecycle("background")
        resumeNeedsKick = true
        backgroundExpiryReloadAttempted = false
        upgradeTask?.cancel()
        upgradeTask = nil
        setupTimeObserver()
        player?.automaticallyWaitsToMinimizeStalling = true
        videoManager.suspendForBackground()
        if !isPlaying || userInitiatedPause {
            parkExpiredPlaybackIfNeeded()
        }
        RuntimeDiagnosticLog.shared.append(
            "background: ui-sample \(PlaybackInterfaceBudget.backgroundSampleSeconds)s video-suspended=\(videoManager.isVideoSuspended) playing=\(isPlaying)"
        )
    }

    func applicationDidReceiveMemoryWarning() {
        if interfaceSuspended {
            videoManager.suspendForBackground()
            upgradeTask?.cancel()
            upgradeTask = nil
        }
        PlaybackDiagnostics.shared.record(.init(
            phase: .memoryWarning, videoID: currentTrack?.id, isPlaying: isPlaying,
            playbackRate: Double(player?.rate ?? 0)))
        RuntimeDiagnosticLog.shared.append("memory warning interfaceSuspended=\(interfaceSuspended) playing=\(isPlaying) video-suspended=\(videoManager.isVideoSuspended)")
    }

    deinit {
        // deinit is nonisolated, but for a @MainActor class we can use
        // assumeIsolated to perform all cleanup synchronously — never use
        // Task {} in deinit as it is fire-and-forget and may never execute.
        MainActor.assumeIsolated {
            self.recoveryService.stopStallDetection()
            if let tObs = self.timeObserver { self.player?.removeTimeObserver(tObs) }
            if let endObs = self.endOfTrackObserver {
                NotificationCenter.default.removeObserver(endObs)
            }
            if let intObs = self.interruptionObserver {
                NotificationCenter.default.removeObserver(intObs)
            }
            if let resetObs = self.mediaServicesResetObserver {
                NotificationCenter.default.removeObserver(resetObs)
            }
            if let routeObs = self.routeChangeObserver {
                NotificationCenter.default.removeObserver(routeObs)
            }
            if let errLogObs = self.errorLogObserver {
                NotificationCenter.default.removeObserver(errLogObs)
            }
            if let accLogObs = self.accessLogObserver {
                NotificationCenter.default.removeObserver(accLogObs)
            }
            if let skipObs = self.skipSilenceObserver {
                NotificationCenter.default.removeObserver(skipObs)
            }
            if let normObs = self.normalizationObserver {
                NotificationCenter.default.removeObserver(normObs)
            }
            if let crossObs = self.crossfadeDurationObserver {
                NotificationCenter.default.removeObserver(crossObs)
            }
            self.timeControlObserver?.invalidate()
            self.itemObservations.forEach { $0.invalidate() }
            self.resolveTask?.cancel()
            self.backgroundRemuxTask?.cancel()
            self.pauseInstalledGuardedArtifactIfNeeded()
            self.guardedCoordinator?.shutdown()
            if let configuration = self.guardedConfiguration {
                var resourcesBySourceAttempt: [
                    SourceAttemptID: LegacyDownloadedResource
                ] = [:]
                for resource in self.guardedDownloadedResources.values {
                    resourcesBySourceAttempt[
                        resource.request.tokens.currentSourceAttempt.id
                    ] = resource
                }
                for resource in self.guardedOwnedResources.values {
                    resourcesBySourceAttempt[
                        resource.request.tokens.currentSourceAttempt.id
                    ] = resource
                }
                if let prepared = self.guardedPreparedRemuxContext {
                    resourcesBySourceAttempt[
                        prepared.resource.request.tokens.currentSourceAttempt.id
                    ] = prepared.resource
                }
                self.guardedDownloadedResources.removeAll()
                self.guardedOwnedResources.removeAll()
                self.guardedPreparedRemuxContext = nil
                resourcesBySourceAttempt.values.forEach {
                    configuration.disposeCompletedArtifactSynchronously($0)
                }
            }
            self.crossfadePreparationTask?.cancel()
            self.prefetchManager.cancelPrefetch()
            self.crossfadeManager.cancelFade()
            self.cleanupCrossfadePlayer()

            self.remoteCommandManager.tearDown()
            AudioSessionManager.onResume = nil
        }
    }

    // MARK: - Public API

    private func pauseInstalledGuardedArtifactIfNeeded() {
        guard isPlaying, let configuration = guardedConfiguration else { return }
        let hasInstalledPreparedArtifact = guardedPreparedRemuxContext?.isInstalled == true
        let hasInstalledOwnedArtifact = !guardedOwnedResources.isEmpty
        let hasInstalledRawArtifact = guardedDownloadedResources.values.contains {
            $0.rawURL == localFileURL
        }
        guard hasInstalledPreparedArtifact
            || hasInstalledOwnedArtifact
            || hasInstalledRawArtifact
        else {
            return
        }
        configuration.artifactHost.pause()
        isPlaying = false
    }

    private func shutdownGuardedSession(clearError: Bool) {
        pauseInstalledGuardedArtifactIfNeeded()
        var downloadedOnlyBySourceAttempt: [
            SourceAttemptID: LegacyDownloadedResource
        ] = [:]
        for resource in guardedDownloadedResources.values {
            downloadedOnlyBySourceAttempt[
                resource.request.tokens.currentSourceAttempt.id
            ] = resource
        }
        var handedOffBySourceAttempt: [
            SourceAttemptID: LegacyDownloadedResource
        ] = [:]
        for resource in guardedOwnedResources.values {
            handedOffBySourceAttempt[
                resource.request.tokens.currentSourceAttempt.id
            ] = resource
        }
        if let preparedResource = guardedPreparedRemuxContext?.resource {
            handedOffBySourceAttempt[
                preparedResource.request.tokens.currentSourceAttempt.id
            ] = preparedResource
        }
        for sourceAttemptID in handedOffBySourceAttempt.keys {
            downloadedOnlyBySourceAttempt.removeValue(forKey: sourceAttemptID)
        }

        guardedCoordinator?.shutdown()
        guardedCoordinator = nil
        guardedOwnerID = nil
        transferConsentViewState = nil
        guardedConsentContext = nil
        guardedQualificationTokens = nil
        guardedResolvedContext = nil
        guardedActiveRequest = nil
        guardedDownloadedResources.removeAll()
        guardedPreparedRemuxContext = nil
        guardedOwnedResources.removeAll()
        guardedResolutionFailureCount = 0
        guardedRemuxFailureCounts.removeAll()
        if clearError { guardedPlaybackError = nil }

        guard let configuration = guardedConfiguration else { return }
        for resource in downloadedOnlyBySourceAttempt.values {
            Task {
                await configuration.legacyDriver.cancel(resource.request)
            }
        }
        for resource in handedOffBySourceAttempt.values {
            Task {
                await configuration.legacyDriver.dispose(resource)
            }
        }
    }

    private func disposeClaimedGuardedResourceIfPresent(
        sourceAttemptID: SourceAttemptID,
        resource: LegacyDownloadedResource,
        configuration: GuardedLegacyPlaybackConfiguration
    ) async {
        guard guardedOwnedResources[sourceAttemptID] == resource else { return }
        guardedOwnedResources.removeValue(forKey: sourceAttemptID)
        await configuration.legacyDriver.dispose(resource)
    }

    private func isCurrentGuardedOwner(
        _ ownerID: UUID,
        coordinator: PlaybackCoordinator
    ) -> Bool {
        guardedOwnerID == ownerID && guardedCoordinator === coordinator
    }

    func installGuardedLegacyPlayback(
        _ configuration: GuardedLegacyPlaybackConfiguration
    ) {
        shutdownGuardedSession(clearError: true)
        guardedConfiguration = configuration
        guardedLatestNetworkSnapshot = configuration.initialNetworkSnapshot
        guardedCoordinator = nil
        guardedQualificationTokens = nil
        guardedResolvedContext = nil
        guardedConsentContext = nil
        guardedDownloadedResources.removeAll()
        guardedPreparedRemuxContext = nil
        guardedOwnedResources.removeAll()
        guardedActiveRequest = nil
        transferConsentViewState = nil
        guardedPlaybackError = nil
    }

    func acceptsGuardedLegacyTokens(_ tokens: ActivePlaybackTokens) -> Bool {
        guard let coordinator = guardedCoordinator,
            coordinator.state.activeSessionID == tokens.sessionID,
            coordinator.state.activeSourceAttempt == tokens.currentSourceAttempt,
            tokens.currentSourceAttempt.source == .legacyDownloadRemux
        else {
            return false
        }
        return true
    }

    func respondToTransferConsent(_ disposition: TransferConsentUserDisposition) {
        guard let coordinator = guardedCoordinator,
            let ownerID = guardedOwnerID,
            let context = guardedConsentContext,
            let latestAttempt = coordinator.state.pendingTransferGateAttempt,
            latestAttempt.id == context.attempt.id
        else {
            return
        }

        transferConsentViewState = nil
        guardedConsentContext = nil
        switch disposition {
        case .decline, .dismissed:
            guardedPlaybackError = .transferConsentDeclined
            isPlaying = false
            isBuffering = false
            coordinator.send(.transferConsentDeclined(latestAttempt))

        case .accept:
            guard guardedApplicationIsActive, guardedPhoneUIAvailable,
                let configuration = guardedConfiguration
            else {
                guardedPlaybackError = .continueOnPhone
                isPlaying = false
                isBuffering = false
                coordinator.send(.transferConsentDeclined(latestAttempt))
                return
            }
            guardedPendingConsentOwners.insert(ownerID)
            Task { [weak self] in
                guard let self else { return }
                defer { self.guardedPendingConsentOwners.remove(ownerID) }
                let grant = await configuration.transferGate.acceptConsent(
                    context.challenge
                )
                guard self.isCurrentGuardedOwner(ownerID, coordinator: coordinator)
                else { return }
                guard self.guardedApplicationIsActive,
                    self.guardedPhoneUIAvailable,
                    coordinator.state.pendingTransferGateAttempt?.id == latestAttempt.id
                else {
                    self.guardedPlaybackError = .continueOnPhone
                    self.isPlaying = false
                    self.isBuffering = false
                    coordinator.send(.transferConsentDeclined(latestAttempt))
                    return
                }
                guard let grant,
                    let request = self.makeFullTransferRequest(for: latestAttempt)
                else {
                    self.guardedPlaybackError = .policyDenied(
                        .consentChallengeInvalidated
                    )
                    self.isPlaying = false
                    self.isBuffering = false
                    coordinator.send(
                        .fullTransferGateDenied(
                            latestAttempt,
                            denial: PlaybackTransferGateDenial(category: .transport)
                        )
                    )
                    return
                }
                let decision = await configuration.transferGate.evaluate(
                    request,
                    consentGrant: grant
                )
                guard self.isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                    coordinator.state.pendingTransferGateAttempt?.id == latestAttempt.id,
                    self.guardedApplicationIsActive,
                    self.guardedPhoneUIAvailable
                else {
                    if case .allow(let reservationID) = decision {
                        await configuration.transferGate.releaseReservation(
                            reservationID
                        )
                    }
                    if self.isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                        (!self.guardedApplicationIsActive || !self.guardedPhoneUIAvailable)
                    {
                        self.guardedPlaybackError = .continueOnPhone
                        self.isPlaying = false
                        self.isBuffering = false
                        coordinator.send(.transferConsentDeclined(latestAttempt))
                    }
                    return
                }
                self.handleAcceptedConsentDecision(
                    decision,
                    attempt: latestAttempt,
                    coordinator: coordinator
                )
            }
        }
    }

    func updateTransferConsentPresentation(
        applicationIsActive: Bool,
        phoneUIAvailable: Bool
    ) {
        guardedApplicationIsActive = applicationIsActive
        guardedPhoneUIAvailable = phoneUIAvailable
        guard !applicationIsActive || !phoneUIAvailable else { return }
        let hadConsentFlow = transferConsentViewState != nil
            || guardedConsentContext != nil
            || guardedPlaybackError == .transferConsentDeclined
            || hasPendingGuardedConsentOperation
        guard hadConsentFlow else { return }
        transferConsentViewState = nil
        guardedConsentContext = nil
        guardedPlaybackError = .continueOnPhone
        isPlaying = false
        isBuffering = false
        if let coordinator = guardedCoordinator,
            let attempt = coordinator.state.pendingTransferGateAttempt
        {
            coordinator.send(.transferConsentDeclined(attempt))
        }
    }

    func receivePlaybackNetworkSnapshot(_ snapshot: NetworkSnapshot) {
        guardedLatestNetworkSnapshot = snapshot
        guard let configuration = guardedConfiguration else { return }
        let coordinator = guardedCoordinator
        let presentedConsentIdentity: (
            attemptID: PlaybackTransferGateAttemptID,
            token: FailedActionToken
        )? = {
            guard let context = guardedConsentContext,
                let viewState = transferConsentViewState,
                context.attempt.request.token == viewState.token
            else {
                return nil
            }
            return (context.attempt.id, viewState.token)
        }()
        coordinator?.send(.networkSnapshotChanged(snapshot))
        if let presentedConsentIdentity,
            coordinator?.state.pendingTransferGateAttempt?.id
                != presentedConsentIdentity.attemptID,
            guardedConsentContext?.attempt.id == presentedConsentIdentity.attemptID,
            transferConsentViewState?.token == presentedConsentIdentity.token
        {
            guardedConsentContext = nil
            transferConsentViewState = nil
            guardedPlaybackError = .policyDenied(.consentChallengeInvalidated)
            isPlaying = false
            isBuffering = false
        }
        Task { [weak self] in
            await configuration.transferGate.updateNetwork(snapshot)
            guard let self else { return }
            guard coordinator == nil || self.guardedCoordinator === coordinator else { return }
        }
    }

    func retryGuardedPlayback() {
        guard guardedConfiguration != nil, let song = currentTrack else { return }
        startGuardedPlayback(song: song, initialPosition: currentTime)
    }

    func receivePlaybackRecoveryEvent(_ event: PlaybackRecoveryEvent) {
        switch event {
        case .loadingTimedOut(let trackID):
            guard currentTrack?.id == trackID, player?.currentItem == nil,
                  isPlaying, !userInitiatedPause, !isInterrupted,
                  let song = currentTrack else { return }
            recordPlaybackDiagnostic(.engineLoadingTimeout)
            if loadingRecoveryAttemptCount == 0 {
                loadingRecoveryAttemptCount += 1
                var freshSong = song
                freshSong.streamURL = nil
                freshSong.streamContentLength = nil
                currentTrack = freshSong
                updateQueuedStream(songID: song.id, streamURL: nil, contentLength: nil)
                loadAndPlay(song: freshSong, seekTo: currentTime, isLoadingRecovery: true)
            } else {
                loadGeneration &+= 1
                resolveTask?.cancel()
                resolveTask = nil
                backgroundRemuxTask?.cancel()
                backgroundRemuxTask = nil
                isPlaying = false
                isBuffering = false
                lastFailedSongId = song.id
                lastErrorKind = .transient
                lastError = "播放載入逾時，請按播放重試。"
                nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: currentTime, rate: 0)
                savePlaybackState()
            }
        case .stallDetected(let trackID, let position):
            guard currentTrack?.id == trackID, isPlaying, !userInitiatedPause,
                  !isInterrupted, !requiresManualPlaybackRecovery else { return }
            recoveryPosition = position.isFinite ? max(0, position) : currentTime
            recordPlaybackDiagnostic(.engineStall)
            if let coordinator = guardedCoordinator {
                pauseInstalledGuardedArtifactIfNeeded()
                guardedPlaybackError = .legacyTransportFailed
                isPlaying = false
                isBuffering = false
                coordinator.send(.stop)
            } else if currentTrack != nil {
                beginStallRecovery(reason: "stall")
            }
        }
    }

    func reportPlaybackItemFailure() {
        if let coordinator = guardedCoordinator {
            pauseInstalledGuardedArtifactIfNeeded()
            guardedPlaybackError = .legacyTransportFailed
            isPlaying = false
            isBuffering = false
            coordinator.send(.stop)
            return
        }
        guard currentTrack != nil else { return }
        beginStallRecovery(reason: "item-failed")
    }

    func stop() {
        userInitiatedPause = true
        resumeAfterInterruption = false
        loadGeneration &+= 1
        streamRecoveryTask?.cancel()
        streamRecoveryTask = nil
        recoveryPosition = nil
        shutdownGuardedSession(clearError: true)
        resolveTask?.cancel()
        backgroundRemuxTask?.cancel()
        downloadTask?.cancel()
        cleanupPlayer()
        isPlaying = false
        isBuffering = false
    }

    func play(song: Song, fromQueue: [Song] = [], seekTo: TimeInterval? = nil) {
        noteSourceInteraction()
        let song = sourcePreparedSong(song)
        hasReportedPlaybackStart = false
        let continuingCurrentSong = fromQueue.isEmpty && currentTrack?.id == song.id
        PersonalMusicTaste.shared.begin(song)
        // Round 2 — Fix 1 (review.md M1 / review-codex MED #5):
        // Reset `lastError` at entry so consumers (e.g. CarPlay
        // `handleSongTap`) can detect a *new* failure when two consecutive
        // attempts fail with an identical message. Without this reset, the
        // second attempt's diff against the snapshot baseline would compare
        // equal and the failure would be invisible.
        lastError = nil
        lastErrorKind = .transient
        shutdownGuardedSession(clearError: true)
        invalidateCrossfadePreparation(clearReservation: true)
        resolveTask?.cancel()
        resolveTask = nil
        backgroundRemuxTask?.cancel()
        backgroundRemuxTask = nil
        prefetchManager.cancelPrefetch()
        crossfadeManager.cancelFade()
        cleanupCrossfadePlayer()
        if !continuingCurrentSong {
            isPlayingFromAutoplay = false
            queue = fromQueue.isEmpty ? [song] : fromQueue
            currentIndex = queue.firstIndex(where: { $0.id == song.id }) ?? 0
            autoplayQueue.removeAll()
            if shuffleEnabled { generateShuffledOrder() }
        }
        currentTrack = song
        loadAndPlay(song: song, seekTo: seekTo)
    }

    func pause() {
        setPlaybackIntent(false)
    }

    func playPause() {
        setPlaybackIntent(!isPlaying, explicitUserAction: true)
    }

    /// Returning to the app must reconcile the real player, not just its UI flag.
    /// An active interruption still requires a system end notification or explicit play.
    /// A manual pause stays paused. A dead item is dropped so the next play rebuilds
    /// it instead of waiting out a stall.
    func applicationDidBecomeActive() {
        reestablishRemotePlaybackSurface()
        let returning = interfaceSuspended
        if returning {
            interfaceSuspended = false
            PlaybackInterfaceGate.shared.setSuspended(false)
            RuntimeDiagnosticLog.shared.noteLifecycle("foreground")
            player?.automaticallyWaitsToMinimizeStalling = hasStartedPlaybackAudio
            setupTimeObserver()
            videoManager.resumeAfterBackground(song: isVideoMode ? currentTrack : nil)
            if let seconds = player?.currentTime().seconds, seconds.isFinite, seconds >= 0 {
                currentTime = seconds
            }
            warmForForeground()
            if isPlaying, activeAudioCodec == "aac", localFileURL == nil, let song = currentTrack {
                scheduleHighQualityUpgrade(song: song, generation: loadGeneration)
            }
            RuntimeDiagnosticLog.shared.append("foreground: ui clock resumed playing=\(isPlaying)")
        }
        guard !isInterrupted else { return }
        if !isPlaying || userInitiatedPause {
            parkExpiredPlaybackIfNeeded()
            return
        }
        setPlaybackIntent(true)
    }

    /// After standby, a paused song should not pay for a cold audio session or
    /// a signed URL that has already expired. Opus is not prepared here.
    private func warmForForeground() {
        guard currentTrack != nil else { return }
        let decision = PlaybackInterfaceBudget.foregroundWarmth(
            returningFromBackground: true,
            hasTrack: true,
            isPlaying: isPlaying,
            userPaused: userInitiatedPause,
            remoteExpired: remoteStreamExpired(),
            otherAudioOwnsSession: AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint,
            itemReady: player?.currentItem?.status == .readyToPlay
        )
        if player == nil, decision.keepPlayerGraph {
            player = AVPlayer()
            player?.automaticallyWaitsToMinimizeStalling = false
            setupPlayerObservers()
        }
        if decision.dropExpiredItem {
            parkExpiredPlaybackIfNeeded()
        }
        if decision.warmExpiredSource {
            prefetchPausedStream()
        }
        if decision.activateAudioSession {
            _ = audioSessionActivator()
        }
        if decision.prerollReadyItem {
            player?.preroll(atRate: max(playbackSpeed, Float(0.1)), completionHandler: nil)
        }
    }

    private func reloadSelectedTrack() {
        guard var song = currentTrack else { return }
        let position = savedPlaybackPosition()
        // A failed/missing player must not reuse its expired remote URL. Local
        // downloads and cache are still preferred inside loadAndPlay.
        let existingURL = song.streamURL.flatMap { URL(string: $0) }
        let remoteIsFresh = existingURL?.isFileURL == false
            && streamResolvedAt.map { Date().timeIntervalSince($0) < 6 * 3600 } == true
            && existingURL.map { !YouTubeStreamExpiry.isExpired($0) } == true
        let missingFile = existingURL?.isFileURL == true
            && FileManager.default.fileExists(atPath: existingURL?.path ?? "") == false
        if !remoteIsFresh && (existingURL?.isFileURL != true || missingFile) {
            song.streamURL = nil
            song.streamContentLength = nil
            currentTrack = song
            updateQueuedStream(songID: song.id, streamURL: nil, contentLength: nil)
        }
        loadAndPlay(song: song, seekTo: position)
    }

    struct SourcePreviewToken {
        let selection: UInt64
        let interaction: UInt64
        let song: Song?
        let item: AVPlayerItem?
        let position: TimeInterval
        let wasPlaying: Bool
    }
    func beginSourcePreview() -> SourcePreviewToken {
        let originalSong = currentTrack
        let originalItem = player?.currentItem
        let position = currentTime
        let playing = isPlaying
        pause()
        return SourcePreviewToken(selection: loadGeneration, interaction: sourceInteractionRevision,
                                  song: originalSong, item: originalItem, position: position, wasPlaying: playing)
    }
    func sourcePreviewIsCurrent(_ token: SourcePreviewToken) -> Bool {
        token.selection == loadGeneration && token.interaction == sourceInteractionRevision && !isInterrupted
            && token.song?.id == currentTrack?.id
            && token.song?.playbackPlaylistID == currentTrack?.playbackPlaylistID
    }
    func finishSourcePreview(_ token: SourcePreviewToken, resume: Bool = true) {
        sourcePreviewCancellation = nil
        guard sourcePreviewIsCurrent(token) else { return }
        nowPlayingManager.updateNowPlayingInfo(song: currentTrack, duration: duration)
        if resume && token.wasPlaying { setPlaybackIntent(true) }
        else { nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: currentTime, rate: 0) }
    }
    func invalidatePlaylistSource(playlistID: String, originalID: String) {
        prefetchManager.cancelPrefetch()
        invalidateCrossfadePreparation(clearReservation: true)
        for i in queue.indices where queue[i].id == originalID && queue[i].playbackPlaylistID == playlistID {
            queue[i].streamURL = nil
            queue[i].streamContentLength = nil
            queue[i].resolvedSourceID = nil
        }
        savePlaybackState()
    }
    /// Prepare a fresh item from the already auditioned asset. Never associate
    /// one AVPlayerItem with two players. Retain the old item for rollback.
    func handoffPlaylistSource(asset: AVAsset, original: Song, sourceID: String,
                               token: SourcePreviewToken) async -> Bool {
        guard sourcePreviewIsCurrent(token), currentTrack?.id == original.id,
              currentTrack?.playbackPlaylistID == original.playbackPlaylistID else { return false }
        sourcePreviewCancellation = nil
        let item = AVPlayerItem(asset: asset)
        resolveTask?.cancel(); resolveTask = nil
        streamRecoveryTask?.cancel(); streamRecoveryTask = nil
        backgroundRemuxTask?.cancel(); backgroundRemuxTask = nil
        downloadTask?.cancel(); downloadTask = nil
        invalidatePlaylistSource(playlistID: original.playbackPlaylistID ?? "", originalID: original.id)
        cleanupPlayer()
        var preparedSong = original
        preparedSong.streamURL = nil
        preparedSong.streamContentLength = nil
        preparedSong.resolvedSourceID = sourceID
        currentTrack = preparedSong
        isPlaying = false
        userInitiatedPause = true
        isBuffering = true
        configurePlayer(with: item)
        setupPlayerItemObserver(item)
        duration = TimeInterval(original.duration ?? 0)
        nowPlayingManager.updateNowPlayingInfo(song: original, duration: duration)
        do {
            for _ in 0..<150 where item.status == .unknown {
                try await Task.sleep(nanoseconds: 100_000_000)
                guard sourcePreviewIsCurrent(token), player?.currentItem === item else { return false }
            }
            guard !Task.isCancelled, sourcePreviewIsCurrent(token), item.status == .readyToPlay,
                  let activePlayer = player else { throw CancellationError() }
            let sought = await withCheckedContinuation { continuation in
                activePlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) {
                    continuation.resume(returning: $0)
                }
            }
            guard sought, !Task.isCancelled, sourcePreviewIsCurrent(token), player?.currentItem === item else {
                throw CancellationError()
            }
            currentTime = 0
            isBuffering = false
            userInitiatedPause = !token.wasPlaying
            isPlaying = token.wasPlaying
            lastError = nil
            lastFailedSongId = nil
            if token.wasPlaying {
                resumePlayback(refreshSession: !self.playbackSessionEngaged)
                guard isPlaying else { throw CancellationError() }
            }
            savePlaybackState()
            return true
        } catch {
            guard sourcePreviewIsCurrent(token), player?.currentItem === item else { return false }
            cleanupPlayer()
            currentTrack = token.song
            if let old = token.item {
                configurePlayer(with: old)
                setupPlayerItemObserver(old)
            }
            currentTime = token.position
            duration = TimeInterval(token.song?.duration ?? 0)
            isBuffering = false
            isPlaying = false
            userInitiatedPause = true
            nowPlayingManager.updateNowPlayingInfo(song: token.song, duration: duration)
            nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: token.position, rate: 0)
            return false
        }
    }

    func releaseListenerChoice() {
        requiresListenerChoice = false
        userInitiatedPause = false
    }

    private func setPlaybackIntent(_ shouldPlay: Bool, explicitUserAction: Bool = false) {
        noteSourceInteraction()
        guard !shouldPlay || currentTrack != nil else { return }
        if shouldPlay, requiresListenerChoice {
            isPlaying = false
            userInitiatedPause = true
            nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: currentTime, rate: 0)
            return
        }
        // iOS may omit interruption-ended while the process is suspended.
        // Only an explicit play can challenge that stale state; activation failure
        // keeps the interruption intact instead of pretending playback resumed.
        if shouldPlay, explicitUserAction, isInterrupted {
            guard audioSessionActivator() else {
                requiresManualPlaybackRecovery = true
                lastError = "音訊工作階段暫時無法恢復，請稍後按播放重試。"
                return
            }
            isInterrupted = false
            resumeAfterInterruption = false
            // One fresh recovery budget for this completed interruption only.
            recoveryService.resetRetry()
        }
        if shouldPlay { requiresManualPlaybackRecovery = false }
        if !shouldPlay && !isPlaying && userInitiatedPause { return }
        userInitiatedPause = !shouldPlay
        if !shouldPlay && explicitUserAction {
            playbackSessionEngaged = false
            nowPlayingEngaged = false
        }
        if !shouldPlay { resumeAfterInterruption = false }
        if isInterrupted {
            resumeAfterInterruption = shouldPlay
            isPlaying = false
            nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: currentTime, rate: 0)
            return
        }
        if let coordinator = guardedCoordinator,
            coordinator.state.phase != .idle
        {
            if !shouldPlay {
                coordinator.send(.userPaused)
                player?.pause()
                isPlaying = false
            } else {
                coordinator.send(.userPlayed)
                if player?.currentItem != nil {
                    isPlaying = true
                    resumePlayback(refreshSession: !self.playbackSessionEngaged)
                }
            }
        } else if !shouldPlay {
            invalidateCrossfadePreparation(clearReservation: false)
            player?.pause()
            isPlaying = false
            savePlaybackState()
        } else {
            isPlaying = true
            // Bring the audio session back before touching the item. A dead
            // item must not sit in `.readyToPlay` until the stall timer gives
            // up; rebuild it at the saved position and let AAC start immediately.
            // A resolve left over from before the pause is not "work in progress":
            // leaving it running is why play did nothing until Retry appeared.
            guard activateAudioSessionForPlayback() else { return }
            if installedPlaybackNeedsRebuild() {
                resolveTask?.cancel()
                resolveTask = nil
                backgroundRemuxTask?.cancel()
                backgroundRemuxTask = nil
                Log.audio.warning(
                    "Resume: rebuilding dead or expired playback at \(self.savedPlaybackPosition())s"
                )
                reloadSelectedTrack()
            } else {
                resumePlayback(refreshSession: !self.playbackSessionEngaged)
            }
        }
        // The `isPlaying` didSet above mirrors playback state onto the
        // muted video layer — no manual sync needed here.
        nowPlayingManager.updatePlaybackState(
            isPlaying: isPlaying,
            currentTime: currentTime,
            rate: isPlaying ? Double(playbackSpeed) : 0.0
        )
    }

    func next(userInitiated: Bool) {
        guard ListenerPlaybackChoice.allowsAutomaticAdvance(
            signInRequired: requiresListenerChoice, userInitiated: userInitiated
        ) else { return }
        if userInitiated { requiresListenerChoice = false }
        hasReportedPlaybackStart = false
        streamRecoveryTask?.cancel()
        streamRecoveryTask = nil
        if userInitiated { PersonalMusicTaste.shared.skip() }
        shutdownGuardedSession(clearError: true)
        let reservedQueueIndex: Int?
        if let reservation = crossfadeReservation,
            isCrossfadeReservationValid(reservation),
            case .queue(let index) = reservation.destination
        {
            reservedQueueIndex = index
            commitReservedShuffleProgress(for: reservation)
        } else {
            reservedQueueIndex = nil
        }
        invalidateCrossfadePreparation(clearReservation: true)

        // Cancel any in-progress crossfade — user explicitly skipped
        crossfadeManager.cancelFade()
        cleanupCrossfadePlayer()
        resolveTask?.cancel()
        resolveTask = nil
        backgroundRemuxTask?.cancel()
        backgroundRemuxTask = nil
        recoveryService.resetRetry()

        // If currently playing from autoplay queue
        if isPlayingFromAutoplay {
            if !autoplayQueue.isEmpty {
                playNextFromAutoplay()
                return
            } else if repeatMode == .all && !queue.isEmpty {
                isPlayingFromAutoplay = false
                if shuffleEnabled { generateShuffledOrder() }
                currentIndex = shuffleEnabled ? (shuffledIndices.first ?? 0) : 0
            } else if onQueueExhausted != nil {
                onQueueExhausted?()
                return
            } else {
                isPlaying = false
                isPlayingFromAutoplay = false
                return
            }
        } else {
            guard !queue.isEmpty else { return }

            if shuffleEnabled {
                currentIndex = reservedQueueIndex ?? getNextShuffledIndex()
            } else {
                let nextIdx = currentIndex + 1
                if nextIdx >= queue.count {
                    // End of user queue in sequential mode
                    if repeatMode == .off && !autoplayQueue.isEmpty {
                        playNextFromAutoplay()
                        return
                    }
                    currentIndex = 0
                } else {
                    currentIndex = nextIdx
                }
            }
        }

        let song = sourcePreparedSong(queue[currentIndex])
        PersonalMusicTaste.shared.begin(song)
        currentTrack = song
        currentTime = 0
        duration = 0

        // Use pre-fetched item if available for this song
        if let prefetched = prefetchManager.prefetchedPlayerItem,
            prefetchManager.prefetchedSongId == song.id,
            prefetchManager.prefetchedSourceID == playbackSourceID(for: song)
        {
            recordPlaybackDiagnostic(.playbackSelection)
            let fileURL = prefetchManager.prefetchedLocalFileURL
            prefetchManager.cancelPrefetch()
            cleanupPlayer()

            isStreamingMode = false
            localFileURL = fileURL
            isBuffering = true
            isPlaying = true
            userInitiatedPause = false

            configurePlayer(with: prefetched)
            setupPlayerItemObserver(prefetched)

            // Metadata write before activation + playback (D-2, D-3).
            if let songDuration = song.duration, songDuration > 0 {
                duration = TimeInterval(songDuration)
            }
            nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)

            resumePlayback(refreshSession: !self.playbackSessionEngaged)
            applyAudioProcessing()
            recoveryService.startStallDetection()
            Log.audio.info("Using pre-fetched item for: \(song.title, privacy: .public)")
        } else {
            prefetchManager.cancelPrefetch()
            loadAndPlay(song: song)
        }
    }

    /// Deterministic local-only prefetch seam used by the guarded lifecycle tests.
    func prepareNextLocalItemForPlayback() {
        syncPrefetchDependencies()
        prefetchManager.prefetchNextTrack()
    }

    func previous() {
        invalidateCrossfadePreparation(clearReservation: true)
        // Cancel any in-progress crossfade — user explicitly went back
        crossfadeManager.cancelFade()
        cleanupCrossfadePlayer()
        resolveTask?.cancel()
        resolveTask = nil
        backgroundRemuxTask?.cancel()
        backgroundRemuxTask = nil
        prefetchManager.cancelPrefetch()
        guard !queue.isEmpty else { return }
        if currentTime > 3 {
            PersonalMusicTaste.shared.begin(currentTrack)
            seek(to: 0)
            return
        }
        // If playing from autoplay, go back to last song in user queue
        if isPlayingFromAutoplay {
            isPlayingFromAutoplay = false
            let song = sourcePreparedSong(queue[currentIndex])
            PersonalMusicTaste.shared.begin(song)
            currentTrack = song
            currentTime = 0
            duration = 0
            loadAndPlay(song: song)
            return
        }
        currentIndex = currentIndex > 0 ? currentIndex - 1 : queue.count - 1
        let song = sourcePreparedSong(queue[currentIndex])
        PersonalMusicTaste.shared.begin(song)
        currentTrack = song
        currentTime = 0
        duration = 0
        loadAndPlay(song: song)
    }

    private var isSeeking: Bool = false

    func seek(to time: TimeInterval) {
        PersonalMusicTaste.shared.suspend()
        // Seeking changes the playback timeline but not the selected next-track
        // candidate. Cancel any pending/active fade and allow a later trigger
        // to retry the same reservation.
        invalidateCrossfadePreparation(clearReservation: false)

        if let coordinator = guardedCoordinator,
            coordinator.state.phase != .idle,
            time.isFinite,
            time >= 0
        {
            coordinator.send(.requestSeek(targetSeconds: time))
            currentTime = time
            if let viewState = transferConsentViewState {
                transferConsentViewState = TransferConsentViewState(
                    token: viewState.token,
                    targetSeconds: time,
                    networkUpperBoundBytes: viewState.networkUpperBoundBytes,
                    temporaryStorageUpperBoundBytes: viewState.temporaryStorageUpperBoundBytes
                )
            }
            return
        }

        // In streaming mode (fMP4), AVPlayer cannot seek (empty stbl).
        // Queue the seek — it will be applied after handoff to local remuxed file.
        if isStreamingMode {
            Log.audio.info("Seek queued at \(time)s — waiting for background download to complete")
            pendingSeekTime = time
            currentTime = time
            isBuffering = true
            nowPlayingManager.updatePlaybackState(
                isPlaying: isPlaying, currentTime: time,
                rate: isPlaying ? Double(playbackSpeed) : 0.0
            )
            return
        }

        isBuffering = true
        Log.audio.debug("Seeking to \(time)s")

        guard let player = player, let seekingItem = player.currentItem else {
            Log.audio.warning("No player or item for seek")
            isBuffering = false
            return
        }

        // Remuxed standard MP4 has populated stbl (sample tables),
        // so AVPlayer seek(to:) works natively with byte-accurate random access.
        isSeeking = true
        player.pause()
        // Pause the muted video too — otherwise it keeps playing during the
        // scrub, accumulating drift. It will resume in the completion below.
        videoManager.videoPlayer?.pause()

        let cmTime = CMTime(seconds: time, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) {
            [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, finished, self.player === player,
                      player.currentItem === seekingItem else { return }
                self.isSeeking = false
                self.currentTime = time
                Log.audio.debug("Seek completed: finished=\(finished, privacy: .public)")
                if self.isPlaying {
                    self.resumePlayback(refreshSession: !self.playbackSessionEngaged)
                }
                self.syncVideoToAudioTime(time)
                if self.isPlaying { self.videoManager.videoPlayer?.play() }
                self.isBuffering = false
                self.nowPlayingManager.updatePlaybackState(
                    isPlaying: self.isPlaying, currentTime: time,
                    rate: self.isPlaying ? Double(self.playbackSpeed) : 0.0
                )
            }
        }
    }

    func addToQueue(_ song: Song) {
        queue.append(song)
        if shuffleEnabled { regenerateShuffleForQueueChange() }
        savePlaybackState()
    }

    func addToQueue(songs: [Song]) {
        queue.append(contentsOf: songs)
        if shuffleEnabled { regenerateShuffleForQueueChange() }
        savePlaybackState()
    }

    // MARK: - Autoplay Queue Management

    func setAutoplayQueue(_ songs: [Song]) {
        autoplayQueue = shuffleEnabled ? ArtistSeparatedShuffle.spread(songs) : songs
        savePlaybackState()
    }

    func appendToAutoplayQueue(_ songs: [Song]) {
        autoplayQueue.append(contentsOf: songs)
        if shuffleEnabled { autoplayQueue = ArtistSeparatedShuffle.spread(autoplayQueue) }
        savePlaybackState()
    }

    func clearAutoplayQueue() {
        autoplayQueue.removeAll()
        savePlaybackState()
    }

    /// Play the next song from the autoplay queue.
    func playNextFromAutoplay() {
        guard !autoplayQueue.isEmpty else { return }
        invalidateCrossfadePreparation(clearReservation: true)
        resolveTask?.cancel()
        resolveTask = nil
        backgroundRemuxTask?.cancel()
        backgroundRemuxTask = nil
        prefetchManager.cancelPrefetch()
        crossfadeManager.cancelFade()
        cleanupCrossfadePlayer()

        let song = autoplayQueue.removeFirst()
        isPlayingFromAutoplay = true
        PersonalMusicTaste.shared.begin(song)
        currentTrack = song
        currentTime = 0
        duration = 0
        loadAndPlay(song: song)
        savePlaybackState()

        // Pre-fetch more when running low
        if autoplayQueue.count <= 2 {
            onQueueExhausted?()
        }
    }

    /// Skip to a specific index in the autoplay queue and start playing.
    func skipAutoplayTo(index: Int) {
        guard index < autoplayQueue.count else { return }
        autoplayQueue.removeFirst(index)
        playNextFromAutoplay()
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        prefetchManager.cancelPrefetch()
        queue.remove(at: index)
        if index < currentIndex {
            currentIndex -= 1
        }
        currentIndex = min(currentIndex, max(0, queue.count - 1))
        if shuffleEnabled { regenerateShuffleForQueueChange() }
        savePlaybackState()
    }

    func moveInQueue(from source: IndexSet, to destination: Int) {
        prefetchManager.cancelPrefetch()
        let currentId = currentTrack?.id
        queue.move(fromOffsets: source, toOffset: destination)
        if let id = currentId, let newIdx = queue.firstIndex(where: { $0.id == id }) {
            currentIndex = newIdx
        }
        if shuffleEnabled { regenerateShuffleForQueueChange() }
        savePlaybackState()
    }

    /// Insert a song at a specific queue position without changing playback.
    /// Clamps `index` to `[0, queue.count]`. If the song is already in the queue,
    /// it is moved (not duplicated). Adjusts `currentIndex` so the
    /// currently-playing track keeps its identity-based position.
    func insertInQueue(_ song: Song, at index: Int) {
        let clamped = max(0, min(index, queue.count))
        let currentId = currentTrack?.id

        // Dedupe: if song is already in the queue, remove its existing entry first.
        if let existing = queue.firstIndex(where: { $0.id == song.id }) {
            // Don't move the currently-playing song.
            if existing == currentIndex { return }
            queue.remove(at: existing)
            // Account for the shift when computing final insert position.
            let adjusted = existing < clamped ? clamped - 1 : clamped
            queue.insert(song, at: max(0, min(adjusted, queue.count)))
        } else {
            queue.insert(song, at: clamped)
        }

        // Re-anchor currentIndex to the still-playing track by id.
        if let id = currentId, let newIdx = queue.firstIndex(where: { $0.id == id }) {
            currentIndex = newIdx
        }

        if shuffleEnabled { regenerateShuffleForQueueChange() }
        savePlaybackState()
    }

    /// Player clock when it is still meaningful; otherwise the last UI time.
    /// A failed item often reports 0, which must not wipe a paused position.
    private func savedPlaybackPosition() -> TimeInterval {
        if let pending = pendingSeekTime, pending.isFinite, pending >= 0 { return pending }
        let observed = player?.currentTime().seconds
        if let observed, observed.isFinite, observed > 0.05 { return observed }
        return max(0, currentTime.isFinite ? currentTime : 0)
    }

    private func remoteStreamExpired(now: Date = Date()) -> Bool {
        guard localFileURL == nil else { return false }
        guard let raw = currentTrack?.streamURL, let remote = URL(string: raw), remote.isFileURL == false else {
            return false
        }
        if YouTubeStreamExpiry.isExpired(remote, now: now) { return true }
        if let resolvedAt = streamResolvedAt, now.timeIntervalSince(resolvedAt) > 6 * 3600 { return true }
        return false
    }

    private func itemHasTerminalMediaFailure(_ item: AVPlayerItem) -> Bool {
        guard let code = item.errorLog()?.events.last?.errorStatusCode else { return false }
        let http = abs(code)
        if http == 403 || http == 410 { return true }
        switch code {
        case NSURLErrorTimedOut,
             NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorDataNotAllowed:
            return true
        default:
            return false
        }
    }

    /// True when play() would hit an item that can no longer produce audio.
    /// An inactive audio session is not itself a reason to rebuild.
    private func installedPlaybackNeedsRebuild() -> Bool {
        if let local = localFileURL, FileManager.default.fileExists(atPath: local.path) == false {
            return true
        }
        guard let item = player?.currentItem else { return true }
        if item.status == .failed || player?.status == .failed { return true }
        if let proxy = segmentedProxy, proxy.isRunning == false { return true }
        if itemHasTerminalMediaFailure(item) { return true }
        if remoteStreamExpired() { return true }
        return false
    }

    /// Fill a paused song's stream URL after standby cleared an expired one.
    /// Playback stays paused. The following play uses this URL instead of
    /// waiting on another lookup, and Opus is not scheduled from here.
    private func prefetchPausedStream() {
        guard userInitiatedPause, !isPlaying, resolveTask == nil, backgroundRemuxTask == nil,
              let song = currentTrack, song.streamURL == nil,
              let resolver = streamResolver(for: song) else { return }
        let generation = loadGeneration
        let songID = song.id
        resolveTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled, self.loadGeneration == generation { self.resolveTask = nil }
            }
            do {
                let result = try await resolver(songID)
                guard !Task.isCancelled, self.loadGeneration == generation,
                      self.userInitiatedPause, !self.isPlaying,
                      let current = self.currentTrack, current.id == songID else { return }
                var updated = current
                updated.streamURL = result.url
                updated.streamContentLength = result.contentLength
                self.streamResolvedAt = Date()
                self.currentTrack = updated
                self.updateQueuedStream(
                    songID: songID, streamURL: result.url, contentLength: result.contentLength)
                self.rememberAACIfNeeded(updated)
            } catch {
                return
            }
        }
    }

    /// Drop a dead item while a manual pause is in effect. Does not start audio
    /// and does not zero the saved position the way `cleanupPlayer` does.
    private func parkExpiredPlaybackIfNeeded() {
        guard currentTrack != nil, resolveTask == nil, backgroundRemuxTask == nil else { return }
        let hasInstallation = player?.currentItem != nil || segmentedProxy != nil
        guard hasInstallation || remoteStreamExpired() else { return }
        guard installedPlaybackNeedsRebuild() else { return }
        let position = savedPlaybackPosition()
        itemObservations.forEach { $0.invalidate() }
        itemObservations.removeAll()
        if let observer = errorLogObserver {
            NotificationCenter.default.removeObserver(observer)
            errorLogObserver = nil
        }
        if let observer = accessLogObserver {
            NotificationCenter.default.removeObserver(observer)
            accessLogObserver = nil
        }
        if let observer = endOfTrackObserver {
            NotificationCenter.default.removeObserver(observer)
            endOfTrackObserver = nil
        }
        segmentedProxy?.stop()
        segmentedProxy = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        if var song = currentTrack {
            let existing = song.streamURL.flatMap { URL(string: $0) }
            if existing?.isFileURL != true {
                song.streamURL = nil
                song.streamContentLength = nil
                currentTrack = song
                updateQueuedStream(songID: song.id, streamURL: nil, contentLength: nil)
            }
        }
        currentTime = position
        pendingSeekTime = position
        userInitiatedPause = true
        isPlaying = false
        isBuffering = false
        requiresManualPlaybackRecovery = false
    }

    private func activateAudioSessionForPlayback(allowExisting: Bool = false) -> Bool {
        if allowExisting && playbackSessionEngaged { return true }
        guard audioSessionActivator() else {
            invalidateCrossfadePreparation(clearReservation: false)
            player?.pause()
            isPlaying = false
            isBuffering = false
            resumeAfterInterruption = false
            requiresManualPlaybackRecovery = true
            lastError = "音訊工作階段暫時無法恢復，請稍後按播放重試。"
            nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: currentTime, rate: 0)
            savePlaybackState()
            playbackSessionEngaged = false
            return false
        }
        playbackSessionEngaged = true
        return true
    }

    func suspendSegmentedProxyForResumeProbe() {
        segmentedProxy?.stop()
    }

    func rewriteInstalledStreamURLForResumeProbe(_ url: String) {
        guard var song = currentTrack else { return }
        song.streamURL = url
        currentTrack = song
    }

    func installFailedItemForResumeProbe() {
        let position = savedPlaybackPosition()
        pendingSeekTime = position
        currentTime = position
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("evantube-missing-\(UUID().uuidString).m4a")
        player?.replaceCurrentItem(with: AVPlayerItem(url: missing))
    }

    func setLyricTimelineOffsetForResumeProbe(_ offset: TimeInterval) {
        lyricTimelineOffset = offset
    }

    var installedPlaybackItemFailed: Bool {
        player?.currentItem?.status == .failed || player?.status == .failed
    }

    var hasInstalledPlaybackItem: Bool {
        player?.currentItem != nil
    }

    func resumePlayer() {
        resumePlayback(refreshSession: !self.playbackSessionEngaged)
    }

    /// `refreshSession` is for the first start of a listening session. Stall
    /// kicks leave it false so retries do not reactivate audio or Now Playing.
    private func resumePlayback(refreshSession: Bool) {
        guard isPlaying, !userInitiatedPause, !isInterrupted, player?.currentItem != nil else { return }
        let activate = refreshSession || !self.playbackSessionEngaged
        guard activateAudioSessionForPlayback(allowExisting: !activate) else { return }
        let needsKick = resumeNeedsKick
        resumeNeedsKick = false
        let likelyToKeepUp = player?.currentItem?.isPlaybackLikelyToKeepUp == true
        assert(!PlaybackInterfaceBudget.seeksBeforeResumeRate(
            resumeNeedsKick: needsKick, playbackLikelyToKeepUp: likelyToKeepUp))
        // The item is already installed. Waiting for a zero-tolerance seek, or for
        // AVPlayer to fill a stall buffer, is the 2–3s gap on the lock screen and
        // on headphone play. Stall recovery covers an item that then stays at zero.
        // A short underrun should recover by itself once audio has started.
        // The background setting stays in place: resume must not force this off
        // while the interface is suspended.
        if interfaceSuspended {
            player?.automaticallyWaitsToMinimizeStalling = true
        } else if hasStartedPlaybackAudio {
            player?.automaticallyWaitsToMinimizeStalling = true
        } else {
            player?.automaticallyWaitsToMinimizeStalling = false
        }
        player?.rate = playbackSpeed
        nowPlayingManager.updatePlaybackState(
            isPlaying: isPlaying, currentTime: currentTime,
            rate: Double(player?.rate ?? 0)
        )
        if refreshSession || !nowPlayingEngaged {
            nowPlayingManager.activateForCurrentPlayback()
            nowPlayingEngaged = true
        }
    }

    /// Persist current playback state (called on significant state changes)
    func savePlaybackState() {
        playbackStatePersistence?.save(
            queue: queue,
            autoplayQueue: autoplayQueue,
            currentIndex: currentIndex,
            currentTime: currentTime,
            isPlaying: isPlaying,
            shuffleEnabled: shuffleEnabled,
            repeatMode: repeatMode.rawValue,
            currentSong: currentTrack,
            isPlayingFromAutoplay: isPlayingFromAutoplay
        )
    }

    /// Restore queue and position from persisted state (does NOT auto-play)
    func restorePlaybackState(_ state: PlaybackStatePersistence.PersistedPlaybackState) {
        stop()
        self.queue = state.queue
        self.autoplayQueue = state.autoplayQueue
        self.currentIndex = state.currentIndex
        if UserDefaults.standard.object(forKey: "playbackShuffleEnabled") == nil {
            self.shuffleEnabled = state.shuffleEnabled
        }
        if UserDefaults.standard.object(forKey: "playbackRepeatMode") == nil,
           let mode = RepeatMode(rawValue: state.repeatMode) {
            self.repeatMode = mode
        }
        if shuffleEnabled { generateShuffledOrder() }
        // Set current track so the UI shows the restored song, but don't trigger playback
        if let song = state.currentSong {
            isPlayingFromAutoplay = state.isPlayingFromAutoplay
            currentTrack = song
        } else if state.currentIndex >= 0, state.currentIndex < state.queue.count {
            isPlayingFromAutoplay = false
            self.currentTrack = state.queue[state.currentIndex]
        } else {
            isPlayingFromAutoplay = false
            currentTrack = nil
        }
        if currentTrack != nil {
            duration = TimeInterval(max(0, currentTrack?.duration ?? 0))
            currentTime = state.currentTime.isFinite ? max(0, state.currentTime) : 0
            if duration > 0 { currentTime = min(currentTime, duration) }
            nowPlayingManager.updateNowPlayingInfo(song: currentTrack, duration: duration)
            nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: currentTime, rate: 0)
        }
        reestablishRemotePlaybackSurface()
    }

    /// After a process killed in the background, the new process can report
    /// isPlaying with a zero rate and an empty lock screen. Bind the player,
    /// the remote commands, and the audio session once, then start a single time.
    private func reestablishRemotePlaybackSurface() {
        let relaunched = RuntimeDiagnosticLog.shared.claimBackgroundRelaunch()
        guard relaunched else { return }
        if player == nil {
            player = AVPlayer()
            setupPlayerObservers()
        }
        if let player {
            let session = nowPlayingManager.attachPlayer(player)
            remoteCommandManager.bind(session: session)
        }
        if let song = currentTrack {
            nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)
        }
        guard isPlaying, !userInitiatedPause else {
            nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: currentTime, rate: 0)
            return
        }
        guard audioSessionActivator() else { return }
        if player?.currentItem != nil {
            nowPlayingManager.activateForCurrentPlayback()
            resumePlayback(refreshSession: true)
        }
    }

    /// Title and artwork reach CarPlay as soon as the queue index changes.
    /// The signed media URL is not required for that screen.
    private func publishNowPlayingMetadata(_ song: Song) {
        if let songDuration = song.duration, songDuration > 0 {
            duration = TimeInterval(songDuration)
        }
        if player == nil {
            player = AVPlayer()
            setupPlayerObservers()
        }
        if let player {
            let session = nowPlayingManager.attachPlayer(player)
            remoteCommandManager.bind(session: session)
        }
        nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)
    }

    // MARK: - Artist-separated shuffle

    /// Upcoming rows in the order they will actually play.
    /// Shuffle used to permute hidden indices while Up Next kept walking the
    /// original, artist-grouped queue. The list now follows the spread order.
    func upcomingQueueEntries() -> [(index: Int, song: Song)] {
        if shuffleEnabled, shuffledIndices.count == queue.count, queue.count > 1 {
            let start = min(max(shufflePosition + 1, 0), shuffledIndices.count)
            return shuffledIndices[start...].compactMap { index in
                guard queue.indices.contains(index) else { return nil }
                return (index, queue[index])
            }
        }
        guard currentIndex + 1 < queue.count else { return [] }
        return ((currentIndex + 1)..<queue.count).map { ($0, queue[$0]) }
    }

    /// Reorder the rows shown in Up Next. While shuffle is on, that list is the
    /// spread order, so the edit has to move those indices rather than the
    /// underlying playlist.
    func moveUpcoming(from source: IndexSet, to destination: Int) {
        if shuffleEnabled, shuffledIndices.count == queue.count, !shuffledIndices.isEmpty {
            let start = min(max(shufflePosition + 1, 0), shuffledIndices.count)
            var tail = Array(shuffledIndices[start...])
            guard !tail.isEmpty, source.allSatisfy({ tail.indices.contains($0) }) else { return }
            let head = Array(shuffledIndices[..<start])
            tail.move(fromOffsets: source, toOffset: max(0, min(destination, tail.count)))
            shuffledIndices = head + tail
            prefetchManager.cancelPrefetch()
            playbackPolicyRevision &+= 1
            invalidateCrossfadePreparation(clearReservation: true)
            savePlaybackState()
            return
        }
        let base = currentIndex + 1
        guard source.allSatisfy({ queue.indices.contains($0 + base) }) else { return }
        moveInQueue(from: IndexSet(source.map { $0 + base }), to: destination + base)
    }

    /// Build a spread order and keep the current song at position 0.
    private func generateShuffledOrder() {
        guard !queue.isEmpty else {
            shuffledIndices = []
            shufflePosition = 0
            recentlyPlayedIndices = []
            return
        }
        shuffledIndices = makeShuffledIndices()
        shufflePosition = 0
        recentlyPlayedIndices = [currentIndex]
    }

    private func makeShuffledIndices() -> [Int] {
        guard queue.count > 1 else { return Array(queue.indices) }
        var generator = SystemRandomNumberGenerator()
        let pinned = queue.indices.contains(currentIndex) ? currentIndex : nil
        return ArtistSeparatedShuffle.order(
            Array(queue.indices),
            artistKey: { index in
                ArtistSeparatedShuffle.artistKey(
                    id: self.queue[index].artistId,
                    name: self.queue[index].artistName,
                    fallback: self.queue[index].id
                )
            },
            pinning: pinned,
            using: &generator
        )
    }

    private func makeNextShuffleSelection() -> (index: Int, progress: ShuffleProgress)? {
        var indices = shuffledIndices
        var position = shufflePosition
        var recent = recentlyPlayedIndices

        if indices.isEmpty {
            indices = makeShuffledIndices()
            guard !indices.isEmpty else { return nil }
            position = 0
            recent = [currentIndex]
        }

        if indices.count == 1 {
            return (
                index: indices[0],
                progress: ShuffleProgress(
                    indices: indices,
                    position: 0,
                    recentlyPlayedIndices: [indices[0]]
                )
            )
        }

        position += 1
        if position >= indices.count {
            indices = makeShuffledIndices()
            guard indices.count > 1 else { return nil }
            position = 1  // Skip position 0 (current song)
            recent = [currentIndex]
        }

        var candidate = indices[position]

        // No-repeat-recent: try to avoid last 5 played indices when queue is large enough
        if recent.contains(candidate) && queue.count > 5 {
            let startPosition = position
            var attempts = 0
            repeat {
                position += 1
                if position >= indices.count {
                    position = 0
                }
                candidate = indices[position]
                attempts += 1
            } while recent.contains(candidate)
                && attempts < indices.count
                && position != startPosition
        }

        recent.append(candidate)
        if recent.count > 5 {
            recent.removeFirst()
        }

        return (
            index: candidate,
            progress: ShuffleProgress(
                indices: indices,
                position: position,
                recentlyPlayedIndices: recent
            )
        )
    }

    private func applyShuffleProgress(_ progress: ShuffleProgress) {
        shuffledIndices = progress.indices
        shufflePosition = progress.position
        recentlyPlayedIndices = progress.recentlyPlayedIndices
    }

    /// Get the next index from the shuffled order, avoiding recent repeats.
    private func getNextShuffledIndex() -> Int {
        guard let selection = makeNextShuffleSelection() else { return 0 }
        applyShuffleProgress(selection.progress)
        return selection.index
    }

    /// Regenerate shuffle order when queue changes (add/remove/move) while preserving current position.
    private func regenerateShuffleForQueueChange() {
        guard shuffleEnabled, !queue.isEmpty else { return }
        let currentSongId = currentTrack?.id
        generateShuffledOrder()
        if let id = currentSongId, let idx = queue.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            if let pos = shuffledIndices.firstIndex(of: idx) {
                shuffledIndices.swapAt(0, pos)
            }
            shufflePosition = 0
        }
    }

    /// Syncs dynamic state into the prefetch manager before a prefetch operation.
    private func syncPrefetchDependencies() {
        prefetchManager.queue = queue
        prefetchManager.currentIndex = currentIndex
        prefetchManager.shuffleEnabled = shuffleEnabled
        prefetchManager.repeatMode = repeatMode
        prefetchManager.audioCacheManager = audioCacheManager
        prefetchManager.downloadManager = downloadManager
        prefetchManager.playbackSourceIDResolver = playbackSourceIDResolver
        prefetchManager.songSourceIDResolver = playlistSourceIDResolver
    }

    // MARK: - Private

    private func updateQueuedStream(songID: String, streamURL: String?, contentLength: Int64?) {
        guard let index = queue.firstIndex(where: { $0.id == songID }) else { return }
        queue[index].streamURL = streamURL
        queue[index].streamContentLength = contentLength
        queue[index].resolvedSourceID = playbackSourceID(for: queue[index])
    }

    private func recordPlaybackDiagnostic(_ phase: PlaybackDiagnostics.Phase, interruptionShouldResume: Bool? = nil) {
        PlaybackDiagnostics.shared.record(.init(phase: phase, videoID: currentTrack?.id,
            shuffleEnabled: shuffleEnabled, repeatMode: repeatMode.rawValue,
            queueSource: isPlayingFromAutoplay ? .autoplay : .userQueue,
            queueCount: queue.count, currentIndex: isPlayingFromAutoplay ? nil : currentIndex,
            autoplayCount: autoplayQueue.count, positionSeconds: currentTime,
            isPlaying: isPlaying, isBuffering: isBuffering,
            audioMixingEnabled: AVAudioSession.sharedInstance().categoryOptions.contains(.mixWithOthers),
            playbackRate: Double(player?.rate ?? 0), manualPause: userInitiatedPause,
            routeOutputCount: AVAudioSession.sharedInstance().currentRoute.outputs.count,
            interruptionShouldResume: interruptionShouldResume,
            codec: activeAudioCodec, sourceType: currentSourceType(),
            bufferedSeconds: bufferedSecondsAhead()))
    }

    private func noteTrackSelection(_ song: Song) {
        guard stallBudgetVideoID != song.id else { return }
        stallBudgetVideoID = song.id
        stallBudget.reset()
        retainedAAC = nil
        retainedOpusUpgrade = nil
        suppressOpusUpgrade = false
        quietPauseKicks = 0
        unexpectedPause.reset()
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        endBackgroundLease()
    }

    private func rememberAACIfNeeded(_ song: Song) {
        guard !suppressOpusUpgrade, activeAudioCodec != "opus" else { return }
        guard let raw = song.streamURL, let url = URL(string: raw) else { return }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "https" || scheme == "http" else { return }
        retainedAAC = RetainedAAC(url: raw, contentLength: song.streamContentLength)
    }

    private func noteResolveAttemptFinished() {
        stallBudget.noteResolveFinished()
    }

    private func notePlaybackBecameHealthy() {
        stallBudget.reset()
        quietPauseKicks = 0
        unexpectedPause.reset()
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        endBackgroundLease()
    }

    private func endBackgroundLease() {
        backgroundLease.end()
    }

    private func beginBackgroundLeaseIfNeeded() {
        guard interfaceSuspended else { return }
        backgroundLease.begin(name: "evantube-stall-recovery") { [weak self] in
            guard let self else { return }
            self.stallRecoveryTask?.cancel()
            self.stallRecoveryTask = nil
            self.stallBudget.noteResolveFinished()
            let videoID = self.currentTrack?.id ?? "-"
            RuntimeDiagnosticLog.shared.append("recovery background task expired video=\(videoID)")
            self.skipUnplayableTrack(reason: "background-expired")
        }
    }

    private func recordRecovery(
        _ phase: PlaybackDiagnostics.Phase, attempt: Int?, delay: TimeInterval?
    ) {
        PlaybackDiagnostics.shared.record(.init(
            phase: phase, videoID: currentTrack?.id,
            positionSeconds: currentTime, isPlaying: isPlaying, isBuffering: isBuffering,
            playbackRate: Double(player?.rate ?? 0),
            recoveryAttempt: attempt, retryDelaySeconds: delay))
    }

    /// Opus drops back to the AAC that already started. Later failures wait
    /// 1s, 2s, then 4s, and then the queue advances. A second resolve for the
    /// same video does not start while one is in flight.
    func beginStallRecovery(reason: String, forceSkip: Bool = false) {
        guard let song = currentTrack, isPlaying, !userInitiatedPause, !isInterrupted else { return }
        if forceSkip {
            skipUnplayableTrack(reason: reason)
            return
        }
        let playingOpus = activeAudioCodec == "opus"
        let action = stallBudget.action(
            playingOpus: playingOpus, hasAACFallback: playingOpus && retainedAAC != nil)
        switch action {
        case .waitForInFlight:
            return
        case .fallBackToAAC:
            stallBudget.noteFallback()
            recordRecovery(.codecFallback, attempt: stallBudget.resolveAttempts, delay: nil)
            RuntimeDiagnosticLog.shared.append("codec fallback opus->aac video=\(song.id)")
            fallBackToRetainedAAC(song: song)
        case .retryAfter(let delay):
            stallBudget.noteRetryScheduled()
            recordRecovery(.retryBackoff, attempt: stallBudget.resolveAttempts, delay: delay)
            RuntimeDiagnosticLog.shared.append(
                "retry backoff \(delay)s attempt \(stallBudget.resolveAttempts) video=\(song.id) reason=\(reason)")
            beginBackgroundLeaseIfNeeded()
            let generation = loadGeneration
            stallRecoveryTask?.cancel()
            stallRecoveryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, self.loadGeneration == generation,
                      self.currentTrack?.id == song.id, self.isPlaying, !self.userInitiatedPause else {
                    self?.stallRecoveryTask = nil
                    return
                }
                let seconds = self.player?.currentTime().seconds ?? 0
                let advanced = seconds.isFinite && seconds > 0.75
                // Reload only when the installed item failed or the proxy is dead.
                // A short underrun that recovered during the backoff keeps this item.
                if !self.installedPlaybackNeedsRebuild() {
                    if self.player?.timeControlStatus == .playing, advanced {
                        self.stallBudget.noteBackoffCancelled(timeAdvanced: true)
                        self.notePlaybackBecameHealthy()
                    } else if self.isPlaying, !self.userInitiatedPause {
                        self.stallBudget.noteResolveFinished()
                        self.resumePlayback(refreshSession: false)
                    } else {
                        self.stallBudget.noteResolveFinished()
                    }
                    self.stallRecoveryTask = nil
                    self.endBackgroundLease()
                    return
                }
                self.stallRecoveryTask = nil
                self.resolveCurrentTrackOnce(song: song)
            }
        case .skip:
            skipUnplayableTrack(reason: reason)
        }
    }

    private func fallBackToRetainedAAC(song: Song) {
        recordItemReplacement(.aacFallback)
        guard let retained = retainedAAC else {
            beginStallRecovery(reason: "aac-missing")
            return
        }
        suppressOpusUpgrade = true
        upgradeTask?.cancel()
        upgradeTask = nil
        activeAudioCodec = "aac"
        var fallback = song
        fallback.streamURL = retained.url
        fallback.streamContentLength = retained.contentLength
        loadAndPlay(
            song: fallback, seekTo: max(0, currentTime),
            isRecoveryReload: true, bypassLocalAudioCache: true)
    }

    private func resolveCurrentTrackOnce(song: Song) {
        let now = Date().timeIntervalSinceReferenceDate
        guard automaticResolveGate.allow(
            videoID: song.id, now: now, inFlight: resolveTask != nil
        ) else { return }
        stallBudget.noteResolveStarted()
        recordRecovery(.retryScheduled, attempt: stallBudget.resolveAttempts, delay: nil)
        let resumeAt = max(recoveryPosition ?? currentTime, 0)
        let generation = loadGeneration
        guard let resolver = streamResolver(for: song) else {
            var fresh = song
            fresh.streamURL = nil
            fresh.streamContentLength = nil
            loadAndPlay(
                song: fresh, seekTo: resumeAt,
                isRecoveryReload: true, bypassLocalAudioCache: true)
            return
        }
        // Resolve before tearing the item down. A failed refresh must not stop
        // a track that is still installed, and it must not publish engineError
        // over that playback.
        resolveTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await resolver(song.id)
                guard !Task.isCancelled, self.loadGeneration == generation,
                      self.currentTrack?.id == song.id else { return }
                self.resolveTask = nil
                var fresh = song
                fresh.streamURL = result.url
                fresh.streamContentLength = result.contentLength
                self.loadAndPlay(
                    song: fresh, seekTo: resumeAt,
                    isRecoveryReload: true, bypassLocalAudioCache: true)
            } catch {
                guard !Task.isCancelled, self.loadGeneration == generation,
                      self.currentTrack?.id == song.id else { return }
                self.resolveTask = nil
                self.noteResolveAttemptFinished()
                if self.player?.currentItem != nil {
                    self.isBuffering = true
                    self.isPlaying = true
                    return
                }
                let permanent = (error as? InnerTubeError)?.isPermanent == true
                self.isBuffering = false
                self.isPlaying = false
                self.lastFailedSongId = song.id
                self.lastErrorKind = permanent ? .permanent : .transient
                self.lastError = error.localizedDescription
            }
        }
    }

    private func skipUnplayableTrack(reason: String) {
        let before = currentTrack?.id
        let attempts = stallBudget.resolveAttempts
        recordRecovery(.recoverySkip, attempt: attempts, delay: nil)
        RuntimeDiagnosticLog.shared.append(
            "recovery skip video=\(before ?? "-") reason=\(reason) attempts=\(attempts)")
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        stallBudget.noteResolveFinished()
        endBackgroundLease()
        let indexBefore = currentIndex
        next(userInitiated: false)
        if currentTrack?.id == before, currentIndex == indexBefore {
            isPlaying = false
            isBuffering = false
            lastFailedSongId = before
            lastErrorKind = .transient
            lastError = "Playback failed"
        }
    }

    private func loadAndPlay(song: Song, seekTo initialSeek: TimeInterval? = nil,
                             isLoadingRecovery: Bool = false,
                             isRecoveryReload: Bool = false,
                             bypassLocalAudioCache: Bool = false) {
        requiresManualPlaybackRecovery = false
        if !isLoadingRecovery { loadingRecoveryAttemptCount = 0 }
        awaitingOfficialAudio = false
        noteSourceInteraction()
        noteTrackSelection(song)
        if !isRecoveryReload {
            stallRecoveryTask?.cancel()
            stallRecoveryTask = nil
        }
        loadGeneration &+= 1
        hasStartedPlaybackAudio = false
        gapStartedAt = nil
        recordItemReplacement(isRecoveryReload ? .stallReload : .trackChange)
        let generation = loadGeneration
        streamRecoveryTask?.cancel()
        streamRecoveryTask = nil
        recoveryPosition = nil
        userInitiatedPause = false
        shutdownGuardedSession(clearError: true)
        cleanupPlayer()
        currentTime = initialSeek ?? 0
        pendingSeekTime = initialSeek
        isPlaying = !isInterrupted
        // The source (video or its official audio) must be known before any cache lookup.
        if !isLoadingRecovery && !isRecoveryReload {
            requiresListenerChoice = false
        }
        if let officialAudio, officialAudio.needsLookup(song) {
            currentTrack = song
            publishNowPlayingMetadata(song)
            isBuffering = true
            awaitingOfficialAudio = true
            resolveTask?.cancel()
            resolveTask = Task { [weak self] in
                await officialAudio.prepare(song)
                guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
                self.loadAndPlay(song: song, seekTo: initialSeek, isLoadingRecovery: isLoadingRecovery,
                                  isRecoveryReload: isRecoveryReload, bypassLocalAudioCache: bypassLocalAudioCache)
            }
            return
        }
        var songToPlay = sourcePreparedSong(song)
        currentTrack = songToPlay
        publishNowPlayingMetadata(songToPlay)
        lastError = nil
        lastFailedSongId = nil
        lastErrorKind = .transient
        recordPlaybackDiagnostic(.playbackSelection)
        isReconnecting = false
        streamRecoveryAttemptCount = 0
        recoveryService.resetRetry()
        crossfadeManager.resetTrigger()

        // Drop a signed URL whose `expire=` has passed, or one resolved more
        // than six hours ago. Resume also checks this before calling play.
        if let raw = songToPlay.streamURL, let remote = URL(string: raw), remote.isFileURL == false {
            let agedOut = streamResolvedAt.map { Date().timeIntervalSince($0) > 6 * 3600 } ?? false
            if agedOut || YouTubeStreamExpiry.isExpired(remote) {
                Log.audio.warning("Stream URL likely expired, re-resolving...")
                songToPlay.streamURL = nil
                songToPlay.streamContentLength = nil
                updateQueuedStream(songID: songToPlay.id, streamURL: nil, contentLength: nil)
            }
        }

        // S1: Offline-first ordering. Before invoking the network resolver,
        // short-circuit to a downloaded copy or a cached remuxed file if one
        // exists. `performLoadAndPlay` already prefers these branches, so we
        // bypass the resolver entirely and let it handle local playback.
        // This restores playback while offline (no resolver call required).
        let hasDownloadedFile = downloadManager?.localFileURL(songId: playbackSourceID(for: songToPlay)) != nil
        let hasCachedFile =
            !bypassLocalAudioCache
            && !hasDownloadedFile
            && (audioCacheManager?.getFile(for: playbackSourceID(for: songToPlay)) != nil)
        let hasBundledFile =
            !hasDownloadedFile
            && !hasCachedFile
            && (Bundle.main.url(forResource: playbackSourceID(for: songToPlay), withExtension: "m4a") != nil)

        if hasDownloadedFile || hasCachedFile || hasBundledFile {
            // Cancel any in-flight resolver task (re-entrancy guard).
            resolveTask?.cancel()
            resolveTask = nil
            Log.audio.info(
                "Offline-first: using local file for \(songToPlay.id, privacy: .public) (downloaded=\(hasDownloadedFile), cached=\(hasCachedFile), bundled=\(hasBundledFile))"
            )
            rememberAACIfNeeded(songToPlay)
            performLoadAndPlay(song: songToPlay, seekTo: initialSeek, bypassLocalAudioCache: bypassLocalAudioCache)
            noteResolveAttemptFinished()
            return
        }

        if guardedConfiguration != nil {
            startGuardedPlayback(song: songToPlay, initialPosition: initialSeek ?? 0)
            return
        }

        if songToPlay.streamURL == nil, let resolver = streamResolver(for: songToPlay) {
            resolveTask?.cancel()
            isBuffering = true
            recoveryService.startLoadingDetection()
            resolveTask = Task { [weak self] in
                guard let self else { return }
                defer { if !Task.isCancelled, self.loadGeneration == generation { self.resolveTask = nil } }
                do {
                    self.isBuffering = true
                    Log.audio.info("Resolving stream URL for: \(songToPlay.id, privacy: .public)")
                    let result = try await resolver(songToPlay.id)
                    guard !Task.isCancelled, self.loadGeneration == generation else { return }
                    Log.audio.info("Stream resolution completed")
                    songToPlay.streamURL = result.url
                    songToPlay.streamContentLength = result.contentLength
                    self.streamResolvedAt = Date()
                    self.currentTrack = songToPlay
                    self.updateQueuedStream(songID: songToPlay.id,
                        streamURL: result.url, contentLength: result.contentLength)
                    self.rememberAACIfNeeded(songToPlay)
                    self.noteResolveAttemptFinished()
                    self.performLoadAndPlay(song: songToPlay, seekTo: initialSeek,
                                            bypassLocalAudioCache: bypassLocalAudioCache)
                } catch {
                    guard !Task.isCancelled, self.loadGeneration == generation else { return }
                    self.noteResolveAttemptFinished()
                    self.recoveryService.stopStallDetection()
                    let permanent = (error as? InnerTubeError)?.isPermanent == true
                    if permanent {
                        // The view model counts these and stops after three. Skipping
                        // here wraps a queue of unavailable songs forever, because the
                        // failure budget never sees the error.
                        self.isBuffering = false
                        self.isPlaying = false
                        self.lastFailedSongId = songToPlay.id
                        self.lastErrorKind = .permanent
                        self.lastError = error.localizedDescription
                        if ListenerPlaybackChoice.isSignInRequired(error.localizedDescription) {
                            self.requiresListenerChoice = true
                            self.userInitiatedPause = true
                            self.stallRecoveryTask?.cancel()
                            self.stallRecoveryTask = nil
                            self.nowPlayingManager.updatePlaybackState(
                                isPlaying: false, currentTime: self.currentTime, rate: 0)
                        }
                        return
                    }
                    if !self.userInitiatedPause, self.currentTrack?.id == songToPlay.id {
                        self.isBuffering = false
                        self.isPlaying = true
                        self.beginStallRecovery(reason: "resolve-failed")
                        return
                    }
                    self.isBuffering = false
                    self.isPlaying = false
                    self.lastFailedSongId = songToPlay.id
                    self.lastErrorKind = .transient
                    self.lastError = error.localizedDescription
                    Log.audio.error(
                        "Stream resolution failed, code=\((error as NSError).code)"
                    )
                    #if DEBUG
                    #endif
                }
            }
        } else {
            rememberAACIfNeeded(songToPlay)
            noteResolveAttemptFinished()
            performLoadAndPlay(song: songToPlay, seekTo: initialSeek, bypassLocalAudioCache: bypassLocalAudioCache)
        }
    }

    private func startGuardedPlayback(
        song: Song,
        initialPosition: TimeInterval
    ) {
        guard let configuration = guardedConfiguration else { return }
        shutdownGuardedSession(clearError: true)
        guardedResolvedContext = nil
        guardedConsentContext = nil
        guardedDownloadedResources.removeAll()
        guardedPreparedRemuxContext = nil
        guardedActiveRequest = nil
        guardedResolutionFailureCount = 0
        transferConsentViewState = nil
        guardedPlaybackError = nil
        isPlaying = false
        isBuffering = true

        guard guardedApplicationIsActive, guardedPhoneUIAvailable else {
            guardedPlaybackError = .continueOnPhone
            isBuffering = false
            return
        }

        let tokens = ActivePlaybackTokens.freshSession(
            source: .legacyDownloadRemux
        )
        let ownerID = UUID()
        guardedOwnerID = ownerID
        guardedQualificationTokens = tokens
        let coordinatorBox = GuardedCoordinatorBox()
        let coordinator = PlaybackCoordinator(
            effectOperation: { [weak self, coordinatorBox] effect in
                switch effect {
                case .releaseStorageReservation(let reservationID):
                    await configuration.transferGate.releaseReservation(reservationID)
                    return nil
                case .releaseReservationAndEvaluateFullResourceTransferGate(
                    let oldReservationID,
                    let attempt
                ):
                    await configuration.transferGate.releaseReservation(oldReservationID)
                    guard let self,
                        let coordinator = coordinatorBox.coordinator,
                        self.isCurrentGuardedOwner(ownerID, coordinator: coordinator)
                    else {
                        return nil
                    }
                    return await self.evaluateGuardedTransferGate(
                        attempt,
                        ownerID: ownerID,
                        coordinator: coordinator,
                        configuration: configuration
                    )
                default:
                    break
                }
                guard let self else { return nil }
                guard let coordinator = coordinatorBox.coordinator else {
                    return nil
                }
                return await self.performGuardedPlaybackEffect(
                    effect,
                    ownerID: ownerID,
                    coordinator: coordinator,
                    configuration: configuration
                )
            },
            monotonicClock: configuration.monotonicClock,
            watchdogScheduler: configuration.watchdogScheduler,
            networkSnapshot: guardedLatestNetworkSnapshot
                ?? configuration.initialNetworkSnapshot
        )
        coordinatorBox.coordinator = coordinator
        guardedCoordinator = coordinator
        coordinator.send(
            .replaceSession(
                sessionID: tokens.sessionID,
                desiredIntent: .playing,
                initialPosition: initialPosition
            )
        )
    }

    private func performGuardedPlaybackEffect(
        _ effect: PlaybackEffect,
        ownerID: UUID,
        coordinator: PlaybackCoordinator,
        configuration: GuardedLegacyPlaybackConfiguration
    ) async -> PlaybackEvent? {
        if case .releaseStorageReservation(let reservationID) = effect {
            await configuration.transferGate.releaseReservation(reservationID)
            return nil
        }
        if case .releaseReservationAndEvaluateFullResourceTransferGate(
            let oldReservationID,
            let attempt
        ) = effect {
            await configuration.transferGate.releaseReservation(oldReservationID)
            guard isCurrentGuardedOwner(ownerID, coordinator: coordinator) else {
                return nil
            }
            return await evaluateGuardedTransferGate(
                attempt,
                ownerID: ownerID,
                coordinator: coordinator,
                configuration: configuration
            )
        }
        guard isCurrentGuardedOwner(ownerID, coordinator: coordinator) else {
            return nil
        }

        switch effect {
        case .resolveDescriptor(let sessionID):
            guard let song = currentTrack,
                let tokens = guardedQualificationTokens,
                tokens.sessionID == sessionID
            else {
                return nil
            }
            do {
                let descriptor = try await configuration.descriptorResolver(song.id)
                try Task.checkCancellation()
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator) else {
                    return nil
                }
                let qualified = try await configuration.descriptorQualifier.qualify(
                    descriptor: descriptor,
                    tokens: tokens
                )
                try Task.checkCancellation()
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator) else {
                    return nil
                }
                guardedResolvedContext = GuardedResolvedContext(
                    descriptor: descriptor,
                    qualified: qualified
                )
                guardedResolutionFailureCount = 0
                return .descriptorResolved(
                    sessionID: sessionID,
                    sources: PlaybackSourceAvailability(
                        hasExplicitDownload: false,
                        hasValidLocalRemux: false,
                        rangeEligible: configuration.isRangeEligible(descriptor),
                        generationFingerprint: qualified.generationScope.localFingerprint
                    )
                )
            } catch is CancellationError {
                return nil
            } catch {
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator) else {
                    return nil
                }
                let qualificationError = error as? LegacyDescriptorQualificationError
                    ?? .cannotEstablishValidatedGeneration
                guardedResolutionFailureCount += 1
                if guardedResolutionFailureCount >= 2 {
                    guardedPlaybackError = .descriptorQualificationFailed(
                        qualificationError
                    )
                    isPlaying = false
                    isBuffering = false
                }
                return .descriptorResolutionFailed(
                    sessionID: sessionID,
                    category: .resolution
                )
            }

        case .evaluateFullResourceTransferGate(let attempt):
            return await evaluateGuardedTransferGate(
                attempt,
                ownerID: ownerID,
                coordinator: coordinator,
                configuration: configuration
            )

        case .releaseReservationAndEvaluateFullResourceTransferGate(
            _, _
        ):
            return nil

        case .presentFullTransferConsent(let attempt):
            guard let context = guardedConsentContext,
                context.attempt.id == attempt.id
            else {
                return nil
            }
            guard guardedApplicationIsActive, guardedPhoneUIAvailable else {
                guardedConsentContext = nil
                transferConsentViewState = nil
                guardedPlaybackError = .continueOnPhone
                isPlaying = false
                isBuffering = false
                return .transferConsentDeclined(attempt)
            }
            transferConsentViewState = TransferConsentViewState(
                token: attempt.request.token,
                targetSeconds: attempt.request.targetSeconds,
                networkUpperBoundBytes: context.estimate.networkUpperBoundBytes,
                temporaryStorageUpperBoundBytes: context.estimate
                    .temporaryStorageUpperBoundBytes
            )
            isPlaying = false
            return nil

        case .releaseStorageReservation(let reservationID):
            await configuration.transferGate.releaseReservation(reservationID)
            return nil

        case .startLegacyTransfer(let attempt):
            guard let resolved = guardedResolvedContext,
                currentTrack != nil
            else {
                return nil
            }
            guard let tokens = ActivePlaybackTokens.validatedLegacyFallback(attempt) else {
                guardedPlaybackError = .descriptorQualificationFailed(
                    .generationScopeMismatch
                )
                isPlaying = false
                isBuffering = false
                return .legacyTransferFailed(
                    attempt,
                    currentNetwork: coordinator.state.networkSnapshot,
                    failure: .localArtifact
                )
            }
            guard case .attemptOnly(let sessionID, let sourceAttemptID, _) =
                resolved.qualified.generationScope,
                sessionID == tokens.sessionID,
                sourceAttemptID == tokens.currentSourceAttempt.id
            else {
                guardedPlaybackError = .descriptorQualificationFailed(
                    .generationScopeMismatch
                )
                isPlaying = false
                isBuffering = false
                return .legacyTransferFailed(
                    attempt,
                    currentNetwork: coordinator.state.networkSnapshot,
                    failure: .localArtifact
                )
            }
            let request = LegacyPlaybackRequest(
                descriptor: resolved.descriptor,
                validatedContentLength: resolved.qualified.validatedContentLength,
                targetSeconds: attempt.targetSeconds,
                intent: attempt.intent,
                reservationID: attempt.reservationID,
                tokens: tokens
            )
            guardedActiveRequest = request
            let startedSnapshot = coordinator.state.networkSnapshot
            do {
                let downloaded = try await configuration.legacyDriver.download(
                    request,
                    progressSink: { [weak self] progress in
                        await self?.forwardGuardedLegacyProgress(progress)
                    }
                )
                guard !Task.isCancelled,
                    isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                    case .legacyDownloading(let currentAttempt) = coordinator.state.phase,
                    currentAttempt.sourceAttempt == attempt.sourceAttempt,
                    currentAttempt.reservationID == attempt.reservationID
                else {
                    await configuration.legacyDriver.cancel(request)
                    return nil
                }
                guardedDownloadedResources[attempt.sourceAttempt.id] = downloaded
                if currentAttempt.targetSeconds == 0,
                    coordinator.state.latestRequestedTarget == nil,
                    coordinator.state.desiredPlaybackIntent == .playing,
                    let song = currentTrack
                {
                    configuration.hostCommandSink(.playRawArtifact)
                    configuration.artifactHost.installArtifact(
                        downloaded.rawURL,
                        song: song,
                        isRaw: true
                    )
                    configuration.artifactHost.play()
                    isStreamingMode = true
                    localFileURL = downloaded.rawURL
                    isPlaying = true
                }
                return .legacyTransferCompleted(
                    attempt,
                    trackDurationSeconds: TimeInterval(currentTrack?.duration ?? 0)
                )
            } catch is CancellationError {
                await configuration.legacyDriver.cancel(request)
                return nil
            } catch let error as LegacyPlaybackDriverError {
                let currentNetwork = await configuration.currentNetworkSnapshot()
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator) else {
                    return nil
                }
                if case .transportRequiresRegate = error {
                    if isMetered(startedSnapshot) {
                        guardedPlaybackError = .legacyTransportFailed
                        isPlaying = false
                        isBuffering = false
                    }
                    return .legacyTransferFailed(
                        attempt,
                        currentNetwork: currentNetwork,
                        failure: .transport
                    )
                }
                guardedPlaybackError = .legacyTransportFailed
                isPlaying = false
                isBuffering = false
                return .legacyTransferFailed(
                    attempt,
                    currentNetwork: currentNetwork,
                    failure: .localArtifact
                )
            } catch {
                let currentNetwork = await configuration.currentNetworkSnapshot()
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator) else {
                    return nil
                }
                guardedPlaybackError = .legacyTransportFailed
                isPlaying = false
                isBuffering = false
                return .legacyTransferFailed(
                    attempt,
                    currentNetwork: currentNetwork,
                    failure: .localArtifact
                )
            }

        case .startLegacyRemux(let attempt, _),
            .retryLegacyRemux(let attempt, _):
            configuration.legacyRemuxWillBegin(attempt)
            guard !Task.isCancelled,
                isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                case .legacyRemuxing(let currentAttempt) = coordinator.state.phase,
                currentAttempt == attempt
            else {
                return nil
            }
            guard let resource = guardedDownloadedResources[attempt.sourceAttempt.id]
            else {
                return .legacyRemuxFailed(attempt)
            }
            do {
                _ = try await configuration.legacyDriver.remux(
                    resource,
                    progressSink: { [weak self] progress in
                        await self?.forwardGuardedLegacyProgress(progress)
                    }
                )
                guard !Task.isCancelled,
                    isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                    case .legacyRemuxing(let currentAttempt) = coordinator.state.phase,
                    currentAttempt.sourceAttempt == attempt.sourceAttempt,
                    let song = currentTrack
                else {
                    await configuration.legacyDriver.cancel(resource.request)
                    return nil
                }
                let observedRawPosition = configuration.artifactHost.currentPosition
                let handoffTarget: TimeInterval
                if let explicitTarget = coordinator.state.latestRequestedTarget {
                    handoffTarget = explicitTarget
                } else if currentAttempt.targetSeconds > 0 {
                    handoffTarget = currentAttempt.targetSeconds
                } else {
                    handoffTarget = max(0, observedRawPosition)
                }
                if abs(handoffTarget - currentAttempt.targetSeconds) > 0.001
                    || (coordinator.state.latestRequestedTarget == nil
                        && handoffTarget > 0)
                {
                    coordinator.send(.requestSeek(targetSeconds: handoffTarget))
                }
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                    case .legacyRemuxing(let latestAttempt) = coordinator.state.phase,
                    latestAttempt.sourceAttempt == attempt.sourceAttempt
                else {
                    await configuration.legacyDriver.cancel(resource.request)
                    return nil
                }
                guardedPreparedRemuxContext = GuardedPreparedRemuxContext(
                    fallbackSourceAttemptID: attempt.sourceAttempt.id,
                    resource: resource,
                    song: song,
                    isInstalled: false
                )
                guardedRemuxFailureCounts.removeValue(forKey: attempt.sourceAttempt.id)
                isBuffering = false
                return .legacyRemuxSucceeded(attempt)
            } catch is CancellationError {
                await configuration.legacyDriver.cancel(resource.request)
                return nil
            } catch {
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator) else {
                    await configuration.legacyDriver.cancel(resource.request)
                    return nil
                }
                let failureCount = (guardedRemuxFailureCounts[attempt.sourceAttempt.id] ?? 0) + 1
                guardedRemuxFailureCounts[attempt.sourceAttempt.id] = failureCount
                if failureCount >= 2 {
                    guardedPlaybackError = .legacyRemuxFailed
                    isPlaying = false
                    isBuffering = false
                    configuration.artifactHost.pause()
                    guardedDownloadedResources.removeValue(
                        forKey: attempt.sourceAttempt.id
                    )
                    await configuration.legacyDriver.dispose(resource)
                }
                return .legacyRemuxFailed(attempt)
            }

        case .startSource(let attempt):
            guard attempt.source == .remuxCache else {
                guardedPlaybackError = .rangePathUnavailable
                isPlaying = false
                isBuffering = false
                return nil
            }
            guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                case .preparing(let currentAttempt) = coordinator.state.phase,
                currentAttempt == attempt
            else {
                return nil
            }
            guard var prepared = guardedPreparedRemuxContext else {
                guardedPlaybackError = .legacyRemuxFailed
                isPlaying = false
                isBuffering = false
                return nil
            }
            guardedPreparedRemuxContext = nil
            guardedDownloadedResources.removeValue(
                forKey: prepared.fallbackSourceAttemptID
            )
            guardedOwnedResources[attempt.id] = prepared.resource
            await configuration.legacyDriver.finish(prepared.resource)
            guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                case .preparing(let currentAttempt) = coordinator.state.phase,
                currentAttempt == attempt
            else {
                await disposeClaimedGuardedResourceIfPresent(
                    sourceAttemptID: attempt.id,
                    resource: prepared.resource,
                    configuration: configuration
                )
                return nil
            }
            if !prepared.isInstalled {
                configuration.hostCommandSink(.installRemuxedArtifact)
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                    case .preparing(let currentAttempt) = coordinator.state.phase,
                    currentAttempt == attempt,
                    guardedOwnedResources[attempt.id] == prepared.resource
                else {
                    await disposeClaimedGuardedResourceIfPresent(
                        sourceAttemptID: attempt.id,
                        resource: prepared.resource,
                        configuration: configuration
                    )
                    return nil
                }
                configuration.artifactHost.installArtifact(
                    prepared.resource.remuxedURL,
                    song: prepared.song,
                    isRaw: false
                )
                prepared.isInstalled = true
            }
            isStreamingMode = false
            localFileURL = prepared.resource.remuxedURL
            if coordinator.state.desiredPlaybackIntent == .playing {
                configuration.artifactHost.play()
                isPlaying = true
            } else {
                configuration.artifactHost.pause()
                isPlaying = false
            }
            isBuffering = false
            return .sourceBecamePlayable(attempt)

        case .startSeek(let attempt):
            guard attempt.sourceAttempt.source == .remuxCache else {
                guardedPlaybackError = .rangePathUnavailable
                isPlaying = false
                isBuffering = false
                return nil
            }
            guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                case .seeking(let currentAttempt) = coordinator.state.phase,
                currentAttempt == attempt
            else {
                return nil
            }
            if var prepared = guardedPreparedRemuxContext,
                !prepared.isInstalled
            {
                guardedPreparedRemuxContext = nil
                guardedDownloadedResources.removeValue(
                    forKey: prepared.fallbackSourceAttemptID
                )
                guardedOwnedResources[attempt.sourceAttempt.id] = prepared.resource
                await configuration.legacyDriver.finish(prepared.resource)
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                    case .seeking(let currentAttempt) = coordinator.state.phase,
                    currentAttempt == attempt,
                    guardedOwnedResources[attempt.sourceAttempt.id]
                        == prepared.resource
                else {
                    await disposeClaimedGuardedResourceIfPresent(
                        sourceAttemptID: attempt.sourceAttempt.id,
                        resource: prepared.resource,
                        configuration: configuration
                    )
                    return nil
                }
                configuration.hostCommandSink(.installRemuxedArtifact)
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                    case .seeking(let currentAttempt) = coordinator.state.phase,
                    currentAttempt == attempt,
                    guardedOwnedResources[attempt.sourceAttempt.id]
                        == prepared.resource
                else {
                    await disposeClaimedGuardedResourceIfPresent(
                        sourceAttemptID: attempt.sourceAttempt.id,
                        resource: prepared.resource,
                        configuration: configuration
                    )
                    return nil
                }
                configuration.artifactHost.installArtifact(
                    prepared.resource.remuxedURL,
                    song: prepared.song,
                    isRaw: false
                )
                prepared.isInstalled = true
                isStreamingMode = false
                localFileURL = prepared.resource.remuxedURL
            }
            guard guardedPreparedRemuxContext != nil
                || guardedOwnedResources[attempt.sourceAttempt.id] != nil
            else {
                guardedPlaybackError = .legacyRemuxFailed
                isPlaying = false
                isBuffering = false
                return nil
            }
            guardedPendingArtifactOwners.insert(ownerID)
            defer { guardedPendingArtifactOwners.remove(ownerID) }
            configuration.hostCommandSink(
                .seekLocalArtifact(targetSeconds: attempt.targetSeconds)
            )
            guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                case .seeking(let currentAttempt) = coordinator.state.phase,
                currentAttempt == attempt
            else {
                if let resource = guardedOwnedResources[attempt.sourceAttempt.id] {
                    await disposeClaimedGuardedResourceIfPresent(
                        sourceAttemptID: attempt.sourceAttempt.id,
                        resource: resource,
                        configuration: configuration
                    )
                }
                return nil
            }
            let confirmedPosition = await configuration.artifactHost.seek(
                to: attempt.targetSeconds
            )
            guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                case .seeking(let currentAttempt) = coordinator.state.phase,
                currentAttempt == attempt
            else {
                if let resource = guardedOwnedResources[attempt.sourceAttempt.id] {
                    await disposeClaimedGuardedResourceIfPresent(
                        sourceAttemptID: attempt.sourceAttempt.id,
                        resource: resource,
                        configuration: configuration
                    )
                }
                return nil
            }
            guard let confirmedPosition,
                abs(confirmedPosition - attempt.targetSeconds) <= 0.5
            else {
                guardedPlaybackError = .legacyRemuxFailed
                isPlaying = false
                isBuffering = false
                return nil
            }
            currentTime = confirmedPosition
            return .seekPrepared(attempt)

        case .startSeekVerification(let attempt):
            guard attempt.sourceAttempt.source == .remuxCache else {
                guardedPlaybackError = .rangePathUnavailable
                isPlaying = false
                isBuffering = false
                return nil
            }
            let confirmedPosition = configuration.artifactHost.currentPosition
            guard confirmedPosition.isFinite,
                confirmedPosition >= 0,
                abs(confirmedPosition - attempt.targetSeconds) <= 0.5
            else {
                guardedPlaybackError = .legacyRemuxFailed
                isPlaying = false
                isBuffering = false
                return nil
            }
            if let prepared = guardedPreparedRemuxContext {
                await configuration.legacyDriver.finish(prepared.resource)
                guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                    case .verifyingSeek(let currentAttempt) = coordinator.state.phase,
                    currentAttempt == attempt
                else {
                    await configuration.legacyDriver.dispose(prepared.resource)
                    return nil
                }
                guardedDownloadedResources.removeValue(
                    forKey: prepared.fallbackSourceAttemptID
                )
                guardedOwnedResources[attempt.sourceAttempt.id] = prepared.resource
                guardedPreparedRemuxContext = nil
            }
            currentTime = confirmedPosition
            if coordinator.state.desiredPlaybackIntent == .playing {
                configuration.artifactHost.play()
                isPlaying = true
            } else {
                configuration.artifactHost.pause()
                isPlaying = false
            }
            isBuffering = false
            return .seekVerified(
                attempt,
                confirmedPosition: confirmedPosition
            )

        case .resumeSource(let attempt):
            guard attempt.source == .remuxCache else { return nil }
            configuration.artifactHost.play()
            isPlaying = true
            return nil

        case .cancelAllEffects, .cancelAllEffectsAndReleaseLegacy,
            .cancelSeekEffects, .cancelActiveRangeMonitor, .cancelTransferGate,
            .monitorActiveRange, .retryRangeTransport,
            .retrySeekUpstream:
            return nil
        }
    }

    private func evaluateGuardedTransferGate(
        _ attempt: PlaybackTransferGateAttempt,
        ownerID: UUID,
        coordinator: PlaybackCoordinator,
        configuration: GuardedLegacyPlaybackConfiguration
    ) async -> PlaybackEvent? {
        guard isCurrentGuardedOwner(ownerID, coordinator: coordinator),
            let descriptor = guardedResolvedContext?.descriptor,
            let qualificationTokens = ActivePlaybackTokens
                .validatedLegacyGateAttempt(attempt)
        else {
            return nil
        }
        guardedPendingGateAttempts.insert(attempt.id)
        defer { guardedPendingGateAttempts.remove(attempt.id) }
        let qualified: QualifiedLegacyDescriptor
        do {
            qualified = try await configuration.descriptorQualifier.qualify(
                descriptor: descriptor,
                tokens: qualificationTokens
            )
        } catch is CancellationError {
            return nil
        } catch {
            guard !Task.isCancelled,
                isCurrentGuardedOwner(ownerID, coordinator: coordinator),
                coordinator.state.pendingTransferGateAttempt?.id == attempt.id
            else {
                return nil
            }
            guardedPlaybackError = .descriptorQualificationFailed(
                error as? LegacyDescriptorQualificationError
                    ?? .cannotEstablishValidatedGeneration
            )
            isPlaying = false
            isBuffering = false
            return .fullTransferGateDenied(
                attempt,
                denial: PlaybackTransferGateDenial(category: .resolution)
            )
        }
        guard !Task.isCancelled,
            isCurrentGuardedOwner(ownerID, coordinator: coordinator),
            coordinator.state.pendingTransferGateAttempt?.id == attempt.id
        else {
            return nil
        }
        guardedResolvedContext = GuardedResolvedContext(
            descriptor: descriptor,
            qualified: qualified
        )
        guard let request = makeFullTransferRequest(
            for: attempt,
            qualified: qualified
        ) else {
            return nil
        }
        let currentNetwork = await configuration.currentNetworkSnapshot()
        guard !Task.isCancelled,
            isCurrentGuardedOwner(ownerID, coordinator: coordinator),
            coordinator.state.pendingTransferGateAttempt?.id == attempt.id
        else {
            return nil
        }
        await configuration.transferGate.updateNetwork(currentNetwork)
        guard !Task.isCancelled,
            isCurrentGuardedOwner(ownerID, coordinator: coordinator),
            coordinator.state.pendingTransferGateAttempt?.id == attempt.id
        else {
            return nil
        }
        let decision = await configuration.transferGate.evaluate(
            request,
            consentGrant: nil
        )
        guard !Task.isCancelled,
            isCurrentGuardedOwner(ownerID, coordinator: coordinator),
            coordinator.state.pendingTransferGateAttempt?.id == attempt.id
        else {
            if case .allow(let reservationID) = decision {
                await configuration.transferGate.releaseReservation(reservationID)
            }
            return nil
        }
        switch decision {
        case .allow(let reservationID):
            guardedConsentContext = nil
            transferConsentViewState = nil
            return .fullTransferGateAllowed(
                attempt,
                reservationID: reservationID
            )
        case .requireTransferConsent(let estimate, _, let challenge):
            guardedConsentContext = GuardedConsentContext(
                attempt: attempt,
                challenge: challenge,
                estimate: estimate
            )
            return .fullTransferGateRequiresConsent(attempt)
        case .deny(let denial):
            guardedPlaybackError = .policyDenied(denial)
            isPlaying = false
            isBuffering = false
            return .fullTransferGateDenied(
                attempt,
                denial: PlaybackTransferGateDenial(
                    category: denial == .offline ? .transport : .storage
                )
            )
        }
    }

    private func makeFullTransferRequest(
        for attempt: PlaybackTransferGateAttempt,
        qualified explicitQualification: QualifiedLegacyDescriptor? = nil
    ) -> FullResourceTransferRequest? {
        guard let qualified = explicitQualification ?? guardedResolvedContext?.qualified
        else { return nil }
        return FullResourceTransferRequest(
            sessionID: attempt.request.sourceAttempt.sessionID,
            actionID: attempt.request.token.actionID,
            initialGeneration: qualified.generationScope,
            failureCategory: attempt.request.token.failureCategory,
            intent: attempt.request.token.intent,
            validatedContentLength: qualified.validatedContentLength,
            latestSeekTargetSeconds: attempt.request.targetSeconds
        )
    }

    private func handleAcceptedConsentDecision(
        _ decision: FullResourceTransferDecision,
        attempt: PlaybackTransferGateAttempt,
        coordinator: PlaybackCoordinator
    ) {
        switch decision {
        case .allow(let reservationID):
            guardedPlaybackError = nil
            coordinator.send(
                .transferConsentAccepted(
                    attempt,
                    reservationID: reservationID
                )
            )
        case .deny(let denial):
            guardedPlaybackError = .policyDenied(denial)
            isPlaying = false
            isBuffering = false
            coordinator.send(
                .fullTransferGateDenied(
                    attempt,
                    denial: PlaybackTransferGateDenial(category: .storage)
                )
            )
        case .requireTransferConsent:
            guardedPlaybackError = .policyDenied(.consentChallengeInvalidated)
            isPlaying = false
            isBuffering = false
            coordinator.send(
                .fullTransferGateDenied(
                    attempt,
                    denial: PlaybackTransferGateDenial(category: .transport)
                )
            )
        }
    }

    private func forwardGuardedLegacyProgress(
        _ progress: LegacyPlaybackProgress
    ) {
        guard let coordinator = guardedCoordinator,
            let request = guardedActiveRequest,
            request.tokens == progress.tokens,
            let watchdogToken = coordinator.activeWatchdogTokens.first(where: {
                $0.matches(request.tokens.currentSourceAttempt)
            })
        else {
            return
        }
        switch progress {
        case .validatedResponseBodyBytes(_, let totalUniqueBytes):
            coordinator.receiveWatchdogSignal(
                .validatedResponseBodyBytes(totalUniqueBytes: totalUniqueBytes),
                token: watchdogToken
            )
        case .remuxOutputBytes(_, let totalBytes):
            coordinator.receiveWatchdogSignal(
                .remuxOutputBytes(totalBytes: totalBytes),
                token: watchdogToken
            )
        }
    }

    var guardedObservedPosition: TimeInterval {
        let observed = player?.currentTime().seconds ?? currentTime
        return observed.isFinite && observed >= 0 ? observed : max(0, currentTime)
    }

    fileprivate func installGuardedHostArtifact(
        _ url: URL,
        song: Song,
        isRaw: Bool
    ) {
        installGuardedArtifact(url, song: song, isRaw: isRaw, autoplay: false)
    }

    fileprivate func physicallySeekGuardedHostArtifact(
        to targetSeconds: TimeInterval
    ) async -> TimeInterval? {
        guard targetSeconds.isFinite, targetSeconds >= 0, let player else {
            return nil
        }
        let target = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        let finished = await withCheckedContinuation { continuation in
            player.seek(
                to: target,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { finished in
                continuation.resume(returning: finished)
            }
        }
        guard finished else { return nil }
        let observed = player.currentTime().seconds
        guard observed.isFinite, observed >= 0 else { return nil }
        currentTime = observed
        return observed
    }

    fileprivate func playGuardedHostArtifact() {
        userInitiatedPause = false
        isPlaying = true
        resumePlayback(refreshSession: !self.playbackSessionEngaged)
    }

    fileprivate func pauseGuardedHostArtifact() {
        player?.pause()
        isPlaying = false
    }

    private func installGuardedArtifact(
        _ url: URL,
        song: Song,
        isRaw: Bool,
        autoplay: Bool
    ) {
        cleanupPlayer()
        isStreamingMode = isRaw
        localFileURL = url
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        item.preferredForwardBufferDuration = 0
        configurePlayer(with: item)
        setupPlayerItemObserver(item)
        if let songDuration = song.duration, songDuration > 0 {
            duration = TimeInterval(songDuration)
        }
        nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)
        if autoplay {
            isPlaying = true
            resumePlayback(refreshSession: !self.playbackSessionEngaged)
        } else {
            player?.pause()
            isPlaying = false
        }
    }

    private func seekInstalledGuardedArtifact(to targetSeconds: TimeInterval) {
        currentTime = targetSeconds
        let target = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func isMetered(_ snapshot: NetworkSnapshot) -> Bool {
        snapshot.classification != .wifiUnconstrained
            || snapshot.isExpensive
            || snapshot.isConstrained
    }

    func performLoadAndPlay(
        song: Song, seekTo initialSeek: TimeInterval? = nil, bypassLocalAudioCache: Bool = false
    ) {
        // HLS (m3u8) from VISIONOS client takes priority — bypass local cache.
        // AVPlayer handles HLS natively with full duration and seek.
        if let streamURL = song.streamURL,
           (streamURL.contains("/manifest/hls") || streamURL.hasSuffix(".m3u8")),
           let url = URL(string: streamURL) {
            cleanupPlayer()
            isBuffering = true
            isPlaying = !userInitiatedPause && !isInterrupted
            Log.audio.info("HLS stream: using direct AVPlayer for \(song.title, privacy: .public)")
            // For YouTube HLS, signed URLs work without custom headers —
            // AVURLAssetHTTPHeaderFieldsKey can interfere with HLS sub-requests.
            startHLSStreaming(url: url, song: song, seekTo: initialSeek)
            return
        }

        // Check for downloaded file first (offline playback)
        if let downloadedURL = downloadManager?.localFileURL(songId: playbackSourceID(for: song)) {
            Log.audio.info(
                "Playing from downloaded file: \(downloadedURL.lastPathComponent, privacy: .public)"
            )
            isStreamingMode = false
            playLocalFile(downloadedURL, song: song, seekTo: initialSeek)
            return
        }

        // Check LRU cache for a previously remuxed file (seekable local playback)
        if !bypassLocalAudioCache, let cachedURL = audioCacheManager?.getFile(for: playbackSourceID(for: song)) {
            Log.audio.info(
                "Playing from cached remuxed file: \(cachedURL.lastPathComponent, privacy: .public)"
            )
            isStreamingMode = false
            playLocalFile(cachedURL, song: song, seekTo: initialSeek)
            return
        }

        // Check for bundled audio file (demo/review mode)
        if let bundledURL = Bundle.main.url(forResource: playbackSourceID(for: song), withExtension: "m4a") {
            Log.audio.info(
                "Playing from bundled file: \(bundledURL.lastPathComponent, privacy: .public)"
            )
            isStreamingMode = false
            playLocalFile(bundledURL, song: song, seekTo: initialSeek)
            return
        }

        guard let streamURL = song.streamURL, let url = URL(string: streamURL) else {
            lastError = "Invalid stream URL"
            isBuffering = false
            isPlaying = false
            Log.audio.error("Invalid or nil stream URL for \(song.title, privacy: .public)")
            return
        }

        // Direct local playback for file:// URLs (e.g. resolved demo/local resources)
        if url.isFileURL {
            Log.audio.info(
                "Playing from local file URL: \(url.lastPathComponent, privacy: .public)"
            )
            isStreamingMode = false
            playLocalFile(url, song: song, seekTo: initialSeek)
            return
        }

        cleanupPlayer()

        isBuffering = true
        isPlaying = !userInitiatedPause && !isInterrupted

        Log.audio.info("Download-and-play for: \(song.title, privacy: .public)")
        currentTime = initialSeek ?? 0
        pendingSeekTime = initialSeek
        recoveryService.startLoadingDetection()

        let headers: [String: String] =
            streamHeaders.isEmpty ? AppConstants.youtubeStreamHeaders : streamHeaders

        // YouTube serves DASH fMP4 (fragmented MP4 with empty stbl + sidx segments).
        // AVPlayer CANNOT stream fMP4 from network (causes stall at 0s / unknown error),
        // but it plays fMP4 inside HLS: stream it progressively through a sidx-built
        // playlist. Fallback: download to local file → play raw fMP4 → remux in
        // background → seamless handoff to remuxed file for seek capability.
        if progressiveStreaming, segmentedFallbackSongID != song.id {
            startSegmentedStreaming(url: url, headers: headers, song: song, seekTo: initialSeek)
        } else {
            startDownloadThenPlay(url: url, headers: headers, song: song, seekTo: initialSeek)
        }
    }

    /// Reads the fMP4 index (sidx), then plays the song as HLS through a loopback
    /// proxy so audio starts after the first fragment instead of the whole file.
    private func startSegmentedStreaming(
        url: URL, headers: [String: String], song: Song, seekTo initialSeek: TimeInterval?
    ) {
        let generation = loadGeneration
        backgroundRemuxTask = Task { [weak self] in
            guard let self else { return }
            // The index load is finished once this task returns. Leaving the
            // handle set blocked a later resume from rebuilding a dead item.
            defer { if !Task.isCancelled, self.loadGeneration == generation { self.backgroundRemuxTask = nil } }
            var baseRequest = URLRequest(url: url)
            baseRequest.timeoutInterval = 30
            for (key, value) in headers {
                baseRequest.setValue(value, forHTTPHeaderField: key)
            }
            do {
                let probeRequest = try YouTubeCDNRangeRequest.applying(0..<4096, to: baseRequest)
                var (header, response) = try await self.audioTransferSession.data(for: probeRequest)
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                let probe = try AudioTransferIntegrity.validateProbe(
                    response: response,
                    receivedBytes: Int64(header.count),
                    expectedTotal: song.streamContentLength
                )
                let totalBytes = probe.totalBytes
                PlaybackDiagnostics.shared.record(.init(
                    phase: .audioTransferProbe, videoID: song.id,
                    httpStatus: (response as? HTTPURLResponse)?.statusCode, transferStage: .probe,
                    transferReceivedBytes: Int64(header.count), transferExpectedBytes: totalBytes
                ))
                // Long songs have a sidx larger than the 4 KB probe.
                if let needed = SIDXIndex.requiredHeaderLength(header),
                   needed > header.count, Int64(needed) < totalBytes {
                    let indexRange = 0..<Int64(needed)
                    (header, response) = try await self.audioTransferSession.data(
                        for: try YouTubeCDNRangeRequest.applying(indexRange, to: baseRequest)
                    )
                    guard !Task.isCancelled, self.loadGeneration == generation else { return }
                    _ = try AudioTransferIntegrity.validate(
                        response: response, receivedBytes: Int64(header.count),
                        requestedRange: indexRange, expectedTotal: totalBytes
                    )
                }
                guard let index = SIDXIndex.parse(header) else {
                    throw AudioTransferIntegrityError.invalidIndex
                }

                let fetcher = SegmentedCDNFetcher(
                    request: baseRequest, totalBytes: totalBytes,
                    session: self.audioTransferSession,
                    refresh: { [weak self] rejecting in
                        guard let self else { throw CancellationError() }
                        return try await self.refreshSegmentedStreamURL(
                            song: song, totalBytes: totalBytes, generation: generation,
                            rejecting: rejecting
                        )
                    }
                )
                var fragmentStart = Int64(index.firstSegmentOffset)
                var fragments: [Range<Int64>] = []
                if index.boxStart > 0 {
                    fragments.append(0..<Int64(index.boxStart))
                }
                for reference in index.references {
                    let end = fragmentStart + Int64(reference.size)
                    fragments.append(fragmentStart..<end)
                    fragmentStart = end
                }
                await fetcher.setFragmentRanges(fragments)
                // The proxy worker blocks until this fetch returns. This closure
                // must stay off the main actor: stopping the player can wait for
                // that worker, and hopping to the main actor from the worker
                // deadlocks. Escalation is scheduled and the cap is rethrown.
                let escalateOnCap: @Sendable () -> Void = { [weak self] in
                    Task { @MainActor in
                        await self?.escalateCappedDirectStream(song: song, generation: generation)
                    }
                }
                let proxy = try LoopbackSegmentProxy(totalBytes: totalBytes) { range in
                    do {
                        return try await fetcher.fetch(range)
                    } catch AudioTransferIntegrityError.rangeCapped {
                        escalateOnCap()
                        throw AudioTransferIntegrityError.rangeCapped
                    }
                }
                let playlistURL = try await proxy.start { mediaURI in
                    SegmentedHLSPlaylist.make(mediaURI: mediaURI, index: index, totalBytes: totalBytes)
                }
                guard !Task.isCancelled, self.loadGeneration == generation else {
                    proxy.stop()
                    return
                }
                Log.audio.info(
                    "Segmented streaming: \(index.references.count) fragments, \(totalBytes)B for \(song.id, privacy: .public)"
                )
                self.playSegmentedStream(playlistURL, proxy: proxy, song: song, seekTo: initialSeek,
                                         timelineOffset: index.earliestPresentationTime)
            } catch {
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                Log.audio.warning(
                    "Segmented streaming unavailable, code=\((error as NSError).code); downloading instead"
                )
                self.segmentedFallbackSongID = song.id
                self.startDownloadThenPlay(url: url, headers: headers, song: song, seekTo: initialSeek)
            }
        }
    }

    private func playSegmentedStream(
        _ playlistURL: URL, proxy: LoopbackSegmentProxy, song: Song, seekTo initialSeek: TimeInterval?,
        timelineOffset: TimeInterval
    ) {
        segmentedProxy = proxy
        segmentedItemBecameReady = false
        isStreamingMode = false // HLS is seekable
        lyricTimelineOffset = timelineOffset.isFinite ? timelineOffset : 0
        activeAudioCodec = "aac"
        let playerItem = AVPlayerItem(asset: AVURLAsset(url: playlistURL))
        configurePlayer(with: playerItem)
        pendingSeekTime = initialSeek
        if let initialSeek { currentTime = initialSeek }
        setupPlayerItemObserver(playerItem)
        if let songDuration = song.duration, songDuration > 0 {
            duration = TimeInterval(songDuration)
        }
        nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)
        resumePlayback(refreshSession: !self.playbackSessionEngaged)
        applyAudioProcessing()
        recoveryService.startStallDetection()
        // AAC is already running. Opus preparation must not move this call.
        scheduleHighQualityUpgrade(song: song, generation: loadGeneration)
    }

    /// Downloads and remuxes Opus after AAC has started, then switches the
    /// existing AVPlayer at the current position. A failure leaves AAC playing.
    private func scheduleHighQualityUpgrade(song: Song, generation: UInt64) {
        // Opus is prepared only while the interface is awake. AAC is already
        // playing, so deferring this cannot move time-to-first-audio.
        guard !interfaceSuspended, !suppressOpusUpgrade else { return }
        upgradeTask?.cancel()
        let sourceID = playbackSourceID(for: song)
        upgradeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let prepared: PreparedAudioUpgrade?
            if let highQualityUpgrade {
                prepared = await highQualityUpgrade(sourceID)
            } else if let remote = self.opusUpgradeLocator?(sourceID), let url = URL(string: remote.url),
                      url.scheme?.lowercased() == "https" {
                let headers = self.streamHeaders.isEmpty ? AppConstants.youtubeStreamHeaders : self.streamHeaders
                prepared = await WebMOpus.downloadAndPrepare(
                    remote: url, headers: headers, contentLength: remote.contentLength,
                    session: self.audioTransferSession)
            } else {
                prepared = nil
            }
            guard let prepared, !Task.isCancelled else { return }
            self.retainedOpusUpgrade = prepared
            await self.adoptUpgrade(prepared, song: song, generation: generation)
        }
    }

    private func adoptUpgrade(_ upgrade: PreparedAudioUpgrade, song: Song, generation: UInt64) async {
        guard loadGeneration == generation, currentTrack?.id == song.id, player?.currentItem != nil else { return }
        let asset = AVURLAsset(url: upgrade.fileURL)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard playable, !tracks.isEmpty, !Task.isCancelled,
              loadGeneration == generation, currentTrack?.id == song.id,
              let activePlayer = player, activePlayer.currentItem != nil else {
            Log.audio.warning("High-quality upgrade is not playable; staying on AAC")
            return
        }
        let position = activePlayer.currentTime().seconds
        let handoffTime = position.isFinite ? max(0, position) : currentTime
        let wasPlaying = isPlaying && !userInitiatedPause
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = 0
        if let audioMix = eqProcessor.createAudioMix(for: playerItem.asset) {
            playerItem.audioMix = audioMix
        }
        // Seek the local Opus item before AAC stops. The old item stays
        // installed until the replacement is ready at the same position.
        let incoming = AVPlayer(playerItem: playerItem)
        incoming.automaticallyWaitsToMinimizeStalling = true
        standbyPlayer = incoming
        let deadline = Date().addingTimeInterval(4)
        while playerItem.status == .unknown, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard playerItem.status == .readyToPlay, !Task.isCancelled,
              loadGeneration == generation, currentTrack?.id == song.id,
              player?.currentItem != nil else {
            incoming.replaceCurrentItem(with: nil)
            standbyPlayer = nil
            Log.audio.warning("High-quality upgrade is not playable; staying on AAC")
            return
        }
        let live = player?.currentTime().seconds ?? handoffTime
        let resumeAt = pendingSeekTime ?? (live.isFinite ? max(0, live) : handoffTime)
        if resumeAt > 0.35 {
            await incoming.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600),
                                toleranceBefore: .zero, toleranceAfter: .zero)
        }
        guard !Task.isCancelled, loadGeneration == generation, currentTrack?.id == song.id,
              player?.currentItem != nil else {
            incoming.replaceCurrentItem(with: nil)
            standbyPlayer = nil
            return
        }
        if let observer = endOfTrackObserver {
            NotificationCenter.default.removeObserver(observer)
            endOfTrackObserver = nil
        }
        itemObservations.forEach { $0.invalidate() }
        itemObservations.removeAll()
        let outgoing = player
        if let observer = timeObserver {
            outgoing?.removeTimeObserver(observer)
            timeObserver = nil
        }
        player = incoming
        standbyPlayer = nil
        outgoing?.pause()
        outgoing?.replaceCurrentItem(with: nil)
        nowPlayingManager.attachPlayer(incoming)
        setupPlayerItemObserver(playerItem)
        setupTimeControlObserver()
        setupTimeObserver()
        lyricTimelineOffset = upgrade.timelineOffset.isFinite ? upgrade.timelineOffset : 0
        activeAudioCodec = upgrade.codec
        localFileURL = upgrade.fileURL
        retainedOpusUpgrade = upgrade
        segmentedProxy?.stop()
        segmentedProxy = nil
        pendingSeekTime = nil
        currentTime = resumeAt
        isBuffering = false
        if wasPlaying { resumePlayback(refreshSession: false) }
        recordItemReplacement(.opusHandover)
        nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)
        Log.audio.info("High-quality upgrade adopted codec=\(upgrade.codec, privacy: .public) at \(resumeAt)s")
    }

    /// A loopback range refusal is recovered by refreshing or by switching to
    /// HLS. Recording it as engineError made a still-recoverable song look dead.
    private func recordSegmentOrMediaFailure(
        videoID: String?, statusCode: Int?, errorCode: Int? = nil
    ) {
        guard segmentedProxy != nil else {
            PlaybackDiagnostics.shared.recordMediaFailure(
                videoID: videoID, statusCode: statusCode, errorCode: errorCode)
            return
        }
        let httpStatus = statusCode.flatMap { value -> Int? in
            guard (-599...599).contains(value) else { return nil }
            let code = abs(value)
            return (100...599).contains(code) ? code : nil
        }
        PlaybackDiagnostics.shared.record(.init(
            phase: .audioTransferFailure, videoID: videoID, httpStatus: httpStatus,
            transportErrorCode: errorCode, transferStage: .segment,
            transferFailure: .incompleteResource))
    }

    /// Re-resolves the current song's signed media URL for the segment fetcher.
    /// A 403 usually means this signed URL spent its range budget, not that the
    /// client is unusable. Mint a fresh URL first and keep the current item
    /// playing. Reject the source only when the resolver returns that same URL.
    /// A different resource length means a different file: never splice it in;
    /// restart the stream on it at the current position instead.
    private func refreshSegmentedStreamURL(
        song: Song, totalBytes: Int64, generation: UInt64, rejecting: URL?
    ) async throws -> URL {
        guard let resolver = streamResolver(for: song) else {
            throw AudioTransferIntegrityError.incompleteResource
        }
        let refreshed: (url: String, contentLength: Int64?)
        do {
            refreshed = try await resolver(song.id)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            refreshed = try await resolver(song.id)
        }
        guard loadGeneration == generation, currentTrack?.id == song.id else {
            throw CancellationError()
        }
        if let rejecting, refreshed.url == rejecting.absoluteString {
            rejectPlaybackCandidate(for: song, streamURL: rejecting.absoluteString)
            let replacement = try await resolver(song.id)
            guard loadGeneration == generation, currentTrack?.id == song.id else {
                throw CancellationError()
            }
            if Self.isHLSStreamURL(replacement.url)
                || (replacement.contentLength != nil && replacement.contentLength != totalBytes) {
                // The proxy worker is waiting for this refresh. Escalation
                // keeps the current item playing, and it has to start after
                // this call returns. The current URL keeps serving until then.
                Task { @MainActor [weak self] in
                    await self?.escalateCappedDirectStream(song: song, generation: generation)
                }
                return try currentDirectStreamURL()
            }
            return try adoptRefreshedStreamURL(
                replacement, song: song, totalBytes: totalBytes)
        }
        if Self.isHLSStreamURL(refreshed.url) || (refreshed.contentLength != nil && refreshed.contentLength != totalBytes) {
            Task { @MainActor [weak self] in
                await self?.escalateCappedDirectStream(song: song, generation: generation)
            }
            return try currentDirectStreamURL()
        }
        return try adoptRefreshedStreamURL(refreshed, song: song, totalBytes: totalBytes)
    }

    /// A direct adaptive URL that still refuses the current range after it was
    /// re-signed cannot finish the song. Switch to VisionOS HLS and continue
    /// from the position already reached. The current item keeps playing its
    /// buffered audio while the replacement is resolved, buffered, and seeked.
    func escalateCappedDirectStream(song: Song, generation: UInt64) async {
        guard loadGeneration == generation, currentTrack?.id == song.id, isPlaying,
              !userInitiatedPause else { return }
        if cappedStreamEscalationGeneration == generation { return }
        cappedStreamEscalationGeneration = generation
        onDirectAdaptiveRangeCap?()
        let playerSeconds = player?.currentTime().seconds ?? 0
        let resumeAt = max(currentTime, playerSeconds.isFinite ? playerSeconds : 0, 0)
        recordRecovery(.engineRecovery, attempt: stallBudget.resolveAttempts, delay: nil)
        RuntimeDiagnosticLog.shared.append(
            "direct range capped video=\(song.id) resume=\(resumeAt)")
        guard let resolver = streamResolver(for: song) else { return }
        do {
            let result = try await resolver(song.id)
            guard loadGeneration == generation, currentTrack?.id == song.id else { return }
            var fresh = song
            fresh.streamURL = result.url
            fresh.streamContentLength = result.contentLength
            currentTrack = fresh
            pendingSeekTime = resumeAt
            let replacement = result.url
            Task { @MainActor [weak self] in
                await self?.switchToReplacementKeepingPlayback(
                    urlString: replacement, song: fresh, seekTo: resumeAt,
                    generation: generation, reason: .hlsEscalation)
            }
        } catch is CancellationError {
            return
        } catch {
            guard loadGeneration == generation, currentTrack?.id == song.id else { return }
            if player?.currentItem != nil {
                isBuffering = true
                isPlaying = true
            }
        }
    }

    /// Prepares the replacement on a second player, seeks it, and only then
    /// replaces the item that is still playing.
    private func switchToReplacementKeepingPlayback(
        urlString: String, song: Song, seekTo: TimeInterval,
        generation: UInt64, reason: PlaybackDiagnostics.ItemReplacementReason
    ) async {
        guard let url = URL(string: urlString) else { return }
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = hasStartedPlaybackAudio ? 12 : 2
        let incoming = AVPlayer(playerItem: item)
        incoming.automaticallyWaitsToMinimizeStalling = true
        standbyPlayer = incoming
        let deadline = Date().addingTimeInterval(8)
        while item.status == .unknown, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard loadGeneration == generation, currentTrack?.id == song.id else {
            incoming.replaceCurrentItem(with: nil)
            standbyPlayer = nil
            return
        }
        guard item.status == .readyToPlay else {
            incoming.replaceCurrentItem(with: nil)
            standbyPlayer = nil
            var fresh = song
            fresh.streamURL = urlString
            loadAndPlay(song: fresh, seekTo: seekTo, isRecoveryReload: true, bypassLocalAudioCache: true)
            return
        }
        let bufferDeadline = Date().addingTimeInterval(4)
        while !item.isPlaybackLikelyToKeepUp, Date() < bufferDeadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard loadGeneration == generation, currentTrack?.id == song.id, player?.currentItem != nil else {
            incoming.replaceCurrentItem(with: nil)
            standbyPlayer = nil
            return
        }
        let live = player?.currentTime().seconds ?? seekTo
        let target = live.isFinite ? max(seekTo, live) : seekTo
        await incoming.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
        guard loadGeneration == generation, player?.currentItem != nil else {
            incoming.replaceCurrentItem(with: nil)
            standbyPlayer = nil
            return
        }
        let outgoing = player
        if let observer = timeObserver {
            outgoing?.removeTimeObserver(observer)
            timeObserver = nil
        }
        player = incoming
        standbyPlayer = nil
        outgoing?.pause()
        outgoing?.replaceCurrentItem(with: nil)
        nowPlayingManager.attachPlayer(incoming)
        segmentedProxy?.stop()
        segmentedProxy = nil
        pendingSeekTime = nil
        currentTime = target
        setupPlayerItemObserver(item)
        setupTimeControlObserver()
        setupTimeObserver()
        if isPlaying, !userInitiatedPause { resumePlayback(refreshSession: false) }
        recordItemReplacement(reason)
        if reason == .hlsEscalation {
            if let retained = retainedOpusUpgrade {
                await adoptUpgrade(retained, song: song, generation: loadGeneration)
            } else if upgradeTask == nil {
                scheduleHighQualityUpgrade(song: song, generation: loadGeneration)
            }
        }
    }

    private func markPlaybackAudioStarted() {
        hasStartedPlaybackAudio = true
        if !interfaceSuspended {
            player?.automaticallyWaitsToMinimizeStalling = true
        }
        if segmentedProxy != nil || Self.isHLSStreamURL(currentTrack?.streamURL ?? "") {
            player?.currentItem?.preferredForwardBufferDuration = 12
        }
        finishGapIfNeeded()
    }

    private func noteBufferingChange() {
        let buffered = bufferedSecondsAhead()
        PlaybackDiagnostics.shared.recordContinuity(.init(
            phase: .engineBuffering, videoID: currentTrack?.id,
            positionSeconds: currentTime, isPlaying: isPlaying, isBuffering: isBuffering,
            codec: activeAudioCodec, sourceType: currentSourceType(),
            bufferedSeconds: buffered))
        if isBuffering, isPlaying, !userInitiatedPause, gapStartedAt == nil {
            gapStartedAt = Date()
        } else if !isBuffering {
            finishGapIfNeeded()
        }
    }

    private func finishGapIfNeeded() {
        guard let gapStartedAt else { return }
        let silence = Date().timeIntervalSince(gapStartedAt)
        self.gapStartedAt = nil
        guard silence >= 0.05 else { return }
        PlaybackDiagnostics.shared.recordContinuity(.init(
            phase: .playbackGap, videoID: currentTrack?.id,
            positionSeconds: currentTime, isPlaying: isPlaying,
            codec: activeAudioCodec, sourceType: currentSourceType(),
            bufferedSeconds: bufferedSecondsAhead(), silenceSeconds: silence))
    }

    private func bufferedSecondsAhead() -> TimeInterval? {
        guard let item = player?.currentItem else { return nil }
        let now = item.currentTime().seconds
        guard now.isFinite else { return nil }
        let end = item.loadedTimeRanges.compactMap { value -> TimeInterval? in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let duration = range.duration.seconds
            guard start.isFinite, duration.isFinite else { return nil }
            return start + duration
        }.max()
        guard let end else { return 0 }
        return max(0, end - now)
    }

    private func currentSourceType() -> PlaybackDiagnostics.SourceType {
        if activeAudioCodec == "opus" { return .localOpus }
        if let url = currentTrack?.streamURL, Self.isHLSStreamURL(url) { return .visionOSHLS }
        if segmentedProxy != nil { return .loopback }
        if localFileURL != nil { return .localFile }
        return .direct
    }

    private func recordItemReplacement(_ reason: PlaybackDiagnostics.ItemReplacementReason) {
        PlaybackDiagnostics.shared.recordContinuity(.init(
            phase: .itemReplaced, videoID: currentTrack?.id,
            positionSeconds: currentTime, codec: activeAudioCodec,
            sourceType: currentSourceType(), itemReplacementReason: reason))
    }

    private static func routeChangeReasonName(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .unknown: return "unknown"
        case .newDeviceAvailable: return "newDeviceAvailable"
        case .oldDeviceUnavailable: return "oldDeviceUnavailable"
        case .categoryChange: return "categoryChange"
        case .override: return "override"
        case .wakeFromSleep: return "wakeFromSleep"
        case .noSuitableRouteForCategory: return "noSuitableRouteForCategory"
        case .routeConfigurationChange: return "routeConfigurationChange"
        @unknown default: return "unknown"
        }
    }

    private func currentDirectStreamURL() throws -> URL {
        guard let raw = currentTrack?.streamURL, let url = URL(string: raw),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              !Self.isHLSStreamURL(raw) else {
            throw AudioTransferIntegrityError.resourceChanged
        }
        return url
    }

    private static func isHLSStreamURL(_ url: String) -> Bool {
        url.contains("/manifest/hls") || url.hasSuffix(".m3u8")
            || URL(string: url)?.pathExtension.lowercased() == "m3u8"
    }

    private func adoptRefreshedStreamURL(
        _ refreshed: (url: String, contentLength: Int64?), song: Song, totalBytes: Int64
    ) throws -> URL {
        guard let url = URL(string: refreshed.url),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        else { throw AudioTransferIntegrityError.invalidResponse }
        if let declared = refreshed.contentLength, declared != totalBytes {
            if let current = currentTrack { attemptStreamRecovery(for: current) }
            throw AudioTransferIntegrityError.resourceChanged
        }
        if var current = currentTrack {
            current.streamURL = refreshed.url
            current.streamContentLength = refreshed.contentLength
            currentTrack = current
            updateQueuedStream(songID: song.id, streamURL: refreshed.url,
                               contentLength: refreshed.contentLength)
        }
        return url
    }

    /// Plays a local audio file directly (for downloaded/offline/cached tracks).
    private func playLocalFile(_ fileURL: URL, song: Song, seekTo initialSeek: TimeInterval? = nil)
    {
        cleanupPlayer()

        isStreamingMode = false
        isBuffering = true
        isPlaying = !userInitiatedPause && !isInterrupted

        self.localFileURL = fileURL
        let asset = AVURLAsset(url: fileURL)
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = 0
        self.configurePlayer(with: playerItem)

        self.setupPlayerItemObserver(playerItem)

        if let seekTime = initialSeek {
            self.pendingSeekTime = seekTime
            self.currentTime = seekTime
        }

        // Write Now Playing metadata BEFORE activating + starting playback so
        // iOS samples a fully-populated dictionary at the moment it binds this
        // app as the current Now Playing app (F1/F2 — D-2, D-3).
        // Use Song.duration (domain) as deterministic first-write value; the
        // KVO `.readyToPlay` observer will refine it from AVPlayerItem if needed.
        if let songDuration = song.duration, songDuration > 0 {
            self.duration = TimeInterval(songDuration)
        }
        self.nowPlayingManager.updateNowPlayingInfo(song: song, duration: self.duration)

        // Activate the audio session immediately before playback begins (D-1).
        self.resumePlayback(refreshSession: !self.playbackSessionEngaged)
        self.applyAudioProcessing()
        self.recoveryService.startStallDetection()
        // Local AAC has started. Opus preparation must not move this call.
        scheduleHighQualityUpgrade(song: song, generation: loadGeneration)
    }

    /// Downloads YouTube fMP4 audio, remuxes to standard MP4 for seekable playback.
    /// YouTube serves DASH fMP4 (empty stbl + sidx segments) which AVPlayer cannot
    /// seek in — even from a local file. Remuxing via AVAssetReader/Writer produces
    /// a standard MP4 with populated stbl sample tables for proper random access.
    private func downloadToLocalFile(
        url: URL, headers: [String: String], videoId: String,
        completion: @escaping @Sendable (URL?) -> Void
    ) {
        let cacheManager = self.audioCacheManager

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LovelyMusic", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let remuxedURL = cacheDir.appendingPathComponent("\(videoId)_remuxed.m4a")

        // Check LRU cache for a valid remuxed file
        if let cachedURL = cacheManager?.getFile(for: videoId) {
            Log.audio.info("Using cached remuxed file for \(videoId, privacy: .public)")
            completion(cachedURL)
            return
        }

        // Add &range=0- to bypass YouTube's progressive download throttling.
        var downloadURL = url
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            var items = components.queryItems ?? []
            items.removeAll { $0.name == "range" }
            items.append(URLQueryItem(name: "range", value: "0-"))
            components.queryItems = items
            if let newURL = components.url {
                downloadURL = newURL
            }
        }

        var request = URLRequest(url: downloadURL)
        request.timeoutInterval = 30
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        Log.audio.info("Downloading audio for \(videoId, privacy: .public)...")
        let task = URLSession.shared.downloadTask(with: request) { tempURL, response, error in
            if let error {
                Log.audio.error("Download failed, code=\((error as NSError).code)")
                completion(nil)
                return
            }
            guard let tempURL else {
                Log.audio.error("Download returned no file")
                completion(nil)
                return
            }
            let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            Log.audio.debug("Downloaded to temp file (HTTP \(httpStatus))")

            // Move downloaded file from temp location to raw URL for remuxing
            let rawURL = cacheDir.appendingPathComponent("\(videoId)_raw.m4a")
            do {
                try? FileManager.default.removeItem(at: rawURL)
                try FileManager.default.moveItem(at: tempURL, to: rawURL)
            } catch {
                Log.audio.error("Failed to move raw file, code=\((error as NSError).code)")
                completion(nil)
                return
            }

            // Remux fMP4 → standard MP4 with populated stbl for seekable playback
            Task {
                // Reserve the cache slot BEFORE the remux/move writes the file
                // to disk, so a concurrent `removeOrphans` Pass 2 cannot treat
                // the freshly-written `_remuxed.m4a` as an orphan. The slot is
                // overwritten with the real size by `registerFile` below.
                cacheManager?.reserveSlot(videoId: videoId, fileURL: remuxedURL)
                let success = await Self.remuxToStandardMP4(source: rawURL, destination: remuxedURL)
                if success {
                    try? FileManager.default.removeItem(at: rawURL)
                    cacheManager?.registerFile(videoId: videoId, fileURL: remuxedURL)
                    Log.audio.info("Remuxed to standard MP4 successfully")
                    completion(remuxedURL)
                } else {
                    Log.audio.warning("Remux failed, falling back to raw fMP4")
                    do {
                        try? FileManager.default.removeItem(at: remuxedURL)
                        try FileManager.default.moveItem(at: rawURL, to: remuxedURL)
                        cacheManager?.registerFile(videoId: videoId, fileURL: remuxedURL)
                        completion(remuxedURL)
                    } catch {
                        try? FileManager.default.removeItem(at: rawURL)
                        completion(nil)
                    }
                }
            }
        }
        self.downloadTask = task
        task.resume()
    }

    /// HLS streaming via VISIONOS client — no custom headers needed (URLs are self-signed).
    private func startHLSStreaming(url: URL, song: Song, seekTo initialSeek: TimeInterval? = nil) {
        isStreamingMode = false
        let asset = AVURLAsset(url: url)
        let playerItem = AVPlayerItem(asset: asset)
        // YouTube HLS uses DVR-style manifest — disable live edge positioning
        playerItem.automaticallyPreservesTimeOffsetFromLive = false
        playerItem.preferredForwardBufferDuration = 2
        configurePlayer(with: playerItem)
        // pendingSeekTime = 0 so readyToPlay seeks to start (DVR defaults to live edge)
        pendingSeekTime = initialSeek ?? 0
        setupPlayerItemObserver(playerItem)
        if let d = song.duration, d > 0 { duration = TimeInterval(d) }
        nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)
        resumePlayback(refreshSession: !self.playbackSessionEngaged)
        applyAudioProcessing()
        recoveryService.startStallDetection()
        // HLS has started. Opus preparation must not move this call, and a
        // missing Opus file leaves the HLS stream playing.
        scheduleHighQualityUpgrade(song: song, generation: loadGeneration)
        Log.audio.info("HLS streaming for: \(song.title, privacy: .public)")
    }

    /// Downloads fMP4 to a local file, starts playback from the raw file immediately
    /// (linear playback works on local fMP4), then remuxes in background for seek.
    /// YouTube DASH fMP4 cannot be streamed from network by AVPlayer (causes
    /// err=-12371/-12864 and UI freeze), but local file playback works fine.
    private func startDownloadThenPlay(
        url: URL, headers: [String: String], song: Song, seekTo initialSeek: TimeInterval? = nil
    ) {
        let generation = loadGeneration
        let sourceID = playbackSourceID(for: song)
        backgroundRemuxTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled, self.loadGeneration == generation { self.backgroundRemuxTask = nil } }

            let cacheManager = self.audioCacheManager
            let cacheDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("LovelyMusic", isDirectory: true)
            try? FileManager.default.createDirectory(
                at: cacheDir, withIntermediateDirectories: true)
            let rawURL = cacheDir.appendingPathComponent("\(sourceID)_raw.m4a")
            let remuxedURL = cacheDir.appendingPathComponent("\(sourceID)_remuxed.m4a")
            var transferStage: PlaybackDiagnostics.TransferStage = .probe
            var transferCandidateURL = url.absoluteString
            var transferHTTPStatus: Int?
            var transferReceivedBytes: Int64?
            var transferExpectedBytes = song.streamContentLength

            // Check LRU cache (may have been populated by prefetch)
            if let cachedURL = cacheManager?.getFile(for: sourceID) {
                guard !Task.isCancelled else { return }
                Log.audio.info("Found cached remuxed file for \(song.id, privacy: .public)")
                self.isStreamingMode = false
                self.playLocalFile(cachedURL, song: song, seekTo: initialSeek)
                return
            }

            // YouTube CDN enforces segment-aligned access via sidx box boundaries.
            // Download: (1) header to parse sidx, (2) each segment by exact byte range.
            var baseRequest = URLRequest(url: url)
            baseRequest.timeoutInterval = 60
            for (key, value) in headers {
                baseRequest.setValue(value, forHTTPHeaderField: key)
            }
            let sessionCookieStr = HTTPCookieStorage.shared.cookies(for: URL(string: "https://www.youtube.com")!)
                .map { $0.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") } ?? ""
            let authCookieStr = authCookieProvider?() ?? ""
            let merged = [sessionCookieStr, authCookieStr].filter { !$0.isEmpty }.joined(separator: "; ")
            if !merged.isEmpty {
                baseRequest.setValue(merged, forHTTPHeaderField: "Cookie")
            }

            Log.audio.info("Downloading audio for \(song.id, privacy: .public)...")

            do {
                let startTime = Date()


                // A partial HTTP response is NOT a playable song. Derive the
                // authoritative resource length from Content-Range and verify
                // each subsequent byte transfer before writing any playback item.
                let headerRequest = try YouTubeCDNRangeRequest.applying(
                    0..<4096, to: baseRequest
                )
                transferHTTPStatus = nil
                transferReceivedBytes = nil
                let (headerData, headerResponse) = try await self.audioTransferSession.data(for: headerRequest)
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                transferHTTPStatus = (headerResponse as? HTTPURLResponse)?.statusCode
                transferReceivedBytes = Int64(headerData.count)
                // A CDN may ignore HTTP Range and send the entire resource.
                // Accept that body only when it matches an independently
                // declared song content length; never accept a 400 KB preview.
                let probe = try AudioTransferIntegrity.validateProbe(
                    response: headerResponse,
                    receivedBytes: Int64(headerData.count),
                    expectedTotal: song.streamContentLength
                )
                let expectedTotal = probe.totalBytes
                transferExpectedBytes = expectedTotal
                PlaybackDiagnostics.shared.record(.init(
                    phase: .audioTransferProbe, videoID: song.id,
                    httpStatus: transferHTTPStatus, transferStage: .probe,
                    transferReceivedBytes: transferReceivedBytes,
                    transferExpectedBytes: transferExpectedBytes
                ))
                self.recoveryService.recordLoadingProgress()

                let (headerEnd, segmentSizes) = parseSIDX(headerData)
                Log.audio.info(
                    "Audio index: header=\(headerEnd)B segments=\(segmentSizes.count) total=\(expectedTotal)B"
                )

                try? FileManager.default.removeItem(at: rawURL)
                guard FileManager.default.createFile(atPath: rawURL.path, contents: nil) else {
                    throw URLError(.cannotCreateFile)
                }
                let fileHandle = try FileHandle(forWritingTo: rawURL)
                defer { fileHandle.closeFile() }

                if probe.containsFullResource {
                    // This is an independently validated complete body; do
                    // not request a second copy or truncate an already full song.
                    fileHandle.write(headerData)
                } else if segmentSizes.isEmpty {
                    transferStage = .fullDownload
                    // Some formats have no sidx. Download the whole resource,
                    // never the former 400 KB preview-sized fallback.
                    // URLSession.download keeps the whole response off-heap.
                    transferHTTPStatus = nil
                    transferReceivedBytes = nil
                    let (temporaryURL, fullResponse) = try await self.audioTransferSession.download(for: baseRequest)
                    guard !Task.isCancelled, self.loadGeneration == generation else { return }
                    transferHTTPStatus = (fullResponse as? HTTPURLResponse)?.statusCode
                    let attributes = try FileManager.default.attributesOfItem(atPath: temporaryURL.path)
                    guard let actualSize = (attributes[.size] as? NSNumber)?.int64Value else {
                        throw AudioTransferIntegrityError.incompleteResource
                    }
                    transferReceivedBytes = actualSize
                    _ = try AudioTransferIntegrity.validate(
                        response: fullResponse,
                        receivedBytes: actualSize,
                        requestedRange: nil,
                        expectedTotal: expectedTotal
                    )
                    let sourceHandle = try FileHandle(forReadingFrom: temporaryURL)
                    defer { sourceHandle.closeFile() }
                    while true {
                        try Task.checkCancellation()
                        let chunk = sourceHandle.readData(ofLength: 1024 * 1024)
                        if chunk.isEmpty { break }
                        fileHandle.write(chunk)
                        self.recoveryService.recordLoadingProgress()
                    }
                } else {
                    guard headerEnd > 0, Int64(headerEnd) < expectedTotal else {
                        throw AudioTransferIntegrityError.invalidIndex
                    }

                    // Download and verify the complete initialization/index
                    // prefix, including any first_offset recorded by sidx.
                    if headerEnd <= headerData.count {
                        fileHandle.write(headerData.prefix(headerEnd))
                    } else {
                        transferStage = .initializationPrefix
                        let prefixRequest = try YouTubeCDNRangeRequest.applying(
                            0..<Int64(headerEnd), to: baseRequest
                        )
                        transferHTTPStatus = nil
                        transferReceivedBytes = nil
                        let (prefixData, prefixResponse) = try await self.audioTransferSession.data(for: prefixRequest)
                        guard !Task.isCancelled, self.loadGeneration == generation else { return }
                        transferHTTPStatus = (prefixResponse as? HTTPURLResponse)?.statusCode
                        transferReceivedBytes = Int64(prefixData.count)
                        _ = try AudioTransferIntegrity.validate(
                            response: prefixResponse,
                            receivedBytes: Int64(prefixData.count),
                            requestedRange: 0..<Int64(headerEnd),
                            expectedTotal: expectedTotal
                        )
                        fileHandle.write(prefixData)
                    }

                    // Every sidx reference must be present. Also include a
                    // trailing box if the index doesn't reach the HTTP EOF.
                    var segmentStart = Int64(headerEnd)
                    var requiredRanges: [Range<Int64>] = []
                    for size in segmentSizes {
                        let segmentLength = Int64(size)
                        guard segmentLength > 0, segmentLength <= expectedTotal - segmentStart else {
                            throw AudioTransferIntegrityError.invalidIndex
                        }
                        let segmentEnd = segmentStart + segmentLength
                        requiredRanges.append(segmentStart..<segmentEnd)
                        segmentStart = segmentEnd
                    }
                    if segmentStart < expectedTotal {
                        requiredRanges.append(segmentStart..<expectedTotal)
                    }

                    // A CDN can retire signed media URLs mid-transfer. Refresh
                    // the same song/quality, but reject changed resource length.
                    let refreshSignedRequest: () async throws -> URLRequest = {
                        guard let resolver = self.streamResolver(for: song) else {
                            throw AudioTransferIntegrityError.incompleteResource
                        }
                        let refreshed = try await resolver(song.id)
                        guard !Task.isCancelled, self.loadGeneration == generation,
                              self.currentTrack?.id == song.id else { throw CancellationError() }
                        guard let refreshedURL = URL(string: refreshed.url),
                              ["http", "https"].contains(refreshedURL.scheme?.lowercased() ?? "")
                        else {
                            throw AudioTransferIntegrityError.invalidResponse
                        }
                        if let declared = refreshed.contentLength, declared != expectedTotal {
                            throw AudioTransferIntegrityError.resourceChanged
                        }
                        transferCandidateURL = refreshed.url
                        // Repository provenance follows the newest descriptor. Keep
                        // later integrity, native decode and success callbacks on
                        // that exact candidate without accepting stale song loads.
                        if var current = self.currentTrack {
                            current.streamURL = refreshed.url
                            current.streamContentLength = refreshed.contentLength
                            self.currentTrack = current
                            self.updateQueuedStream(songID: song.id, streamURL: refreshed.url,
                                                    contentLength: refreshed.contentLength)
                        }
                        var refreshedRequest = baseRequest
                        refreshedRequest.url = refreshedURL
                        return refreshedRequest
                    }

                    var currentRequest = baseRequest
                    var rangesOnCurrentURL = 0
                    for requiredRange in requiredRanges {
                        transferStage = .segment
                        guard !Task.isCancelled, self.loadGeneration == generation else { return }
                        if rangesOnCurrentURL >= 5 {
                            transferHTTPStatus = nil
                            transferReceivedBytes = nil
                            currentRequest = try await refreshSignedRequest()
                            rangesOnCurrentURL = 0
                        }

                        var received: Data?
                        for retry in 0..<2 {
                            let segmentRequest = try YouTubeCDNRangeRequest.applying(
                                requiredRange, to: currentRequest
                            )
                            transferHTTPStatus = nil
                            transferReceivedBytes = nil
                            let (bytes, response) = try await self.audioTransferSession.data(for: segmentRequest)
                            guard !Task.isCancelled, self.loadGeneration == generation else { return }
                            transferHTTPStatus = (response as? HTTPURLResponse)?.statusCode
                            transferReceivedBytes = Int64(bytes.count)
                            if let http = response as? HTTPURLResponse,
                               [403, 410, 429].contains(http.statusCode),
                               retry == 0 {
                                transferHTTPStatus = nil
                                transferReceivedBytes = nil
                                currentRequest = try await refreshSignedRequest()
                                rangesOnCurrentURL = 0
                                continue
                            }
                            _ = try AudioTransferIntegrity.validate(
                                response: response,
                                receivedBytes: Int64(bytes.count),
                                requestedRange: requiredRange,
                                expectedTotal: expectedTotal
                            )
                            received = bytes
                            break
                        }
                        guard let received else {
                            throw AudioTransferIntegrityError.incompleteResource
                        }
                        fileHandle.write(received)
                        rangesOnCurrentURL += 1
                        self.recoveryService.recordLoadingProgress()
                    }
                }

                transferStage = .fileComplete
                fileHandle.closeFile()
                let writtenBytes = (try? FileManager.default.attributesOfItem(atPath: rawURL.path)[.size] as? Int64) ?? 0
                Log.audio.info("Download complete for \(song.id, privacy: .public): \(writtenBytes)B in \(String(format: "%.2f", Date().timeIntervalSince(startTime)))s")

                // Never install, remux or cache an incomplete audio artifact.
                // Otherwise AVPlayer reports its shortened duration (e.g. 1:09)
                // and fires DidPlayToEnd as though the song really finished.
                guard writtenBytes == expectedTotal else {
                    throw AudioTransferIntegrityError.incompleteResource
                }
                transferStage = .durationCheck
                if let songSeconds = song.duration, songSeconds >= 90,
                   let assetDuration = try? await AVURLAsset(url: rawURL).load(.duration) {
                    let measuredSeconds = assetDuration.seconds
                    if AudioTrackDurationIntegrity.isIncomplete(
                        measuredSeconds: measuredSeconds,
                        expectedSeconds: songSeconds
                    ) {
                        throw AudioTransferIntegrityError.durationMismatch
                    }
                }


                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: rawURL)
                    return
                }

                // Verify still playing the same song after download
                guard self.currentTrack?.id == song.id else {
                    try? FileManager.default.removeItem(at: rawURL)
                    return
                }

                // Play the raw fMP4 immediately — linear playback works from local file.
                // Seeking won't work yet (empty stbl) but audio starts right away.
                self.playRawFile(rawURL, song: song, seekTo: initialSeek)
                Log.audio.info(
                    "Playing from raw fMP4, starting background remux for seek capability")

                guard !Task.isCancelled else { return }

                // Remux in background for seekable playback
                // Reserve the cache slot BEFORE the remux writes to disk so a
                // concurrent `removeOrphans` Pass 2 cannot delete the file in
                // the window between write and `registerFile`.
                cacheManager?.reserveSlot(videoId: sourceID, fileURL: remuxedURL)
                let success = await Self.remuxToStandardMP4(source: rawURL, destination: remuxedURL)
                guard !Task.isCancelled, self.currentTrack?.id == song.id else {
                    try? FileManager.default.removeItem(at: remuxedURL)
                    return
                }

                if success {
                    cacheManager?.registerFile(videoId: sourceID, fileURL: remuxedURL)
                    Log.audio.info("Background remux completed for \(song.id, privacy: .public)")
                    self.handoffToLocalFile(remuxedURL, song: song)
                    try? FileManager.default.removeItem(at: rawURL)
                } else {
                    Log.audio.warning(
                        "Background remux failed for \(song.id, privacy: .public), seek unavailable"
                    )
                    // Keep isStreamingMode = true — raw fMP4 has no seek capability.
                    // Do NOT cache the raw file to avoid future plays loading unseekable audio.
                    try? FileManager.default.removeItem(at: remuxedURL)
                }
            } catch {
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                // Broken downloads must not survive into a later playback/cache hit.
                try? FileManager.default.removeItem(at: rawURL)
                if PlaybackCandidateFailurePolicy.shouldReject(error, httpStatus: transferHTTPStatus) {
                    self.rejectPlaybackCandidate(for: song, streamURL: transferCandidateURL)
                }
                self.recoveryService.stopStallDetection()
                self.isBuffering = false
                self.isPlaying = false
                // Record the concrete transport/integrity failure before
                // publishing lastError. lastError's didSet emits the generic
                // engineError event, and observers/tests may react to it
                // immediately. Keeping the causal transfer event first avoids
                // a race and preserves useful diagnostic ordering.
                let nsError = error as NSError
                PlaybackDiagnostics.shared.record(.init(
                    phase: .audioTransferFailure, videoID: song.id,
                    httpStatus: transferHTTPStatus,
                    transportErrorCode: nsError.domain == NSURLErrorDomain ? nsError.code : nil,
                    transferStage: transferStage,
                    transferFailure: .classify(error),
                    transferReceivedBytes: transferReceivedBytes,
                    transferExpectedBytes: transferExpectedBytes
                ))
                self.lastError = error is AudioTransferIntegrityError
                    ? "Incomplete audio stream. Please retry."
                    : "Download failed"
                Log.audio.error(
                    "Download failed, code=\((error as NSError).code)"
                )
                #if DEBUG
                #endif
            }
        }
    }

    /// Installs the downloaded fMP4 before its seekable remux is ready.
    func playRawFile(_ rawURL: URL, song: Song, seekTo initialSeek: TimeInterval? = nil) {
        isStreamingMode = true
        localFileURL = rawURL
        let playerItem = AVPlayerItem(asset: AVURLAsset(url: rawURL))
        playerItem.preferredForwardBufferDuration = 0
        configurePlayer(with: playerItem)
        setupPlayerItemObserver(playerItem)
        if let seekTime = initialSeek {
            pendingSeekTime = seekTime
            currentTime = seekTime
        }
        if let songDuration = song.duration, songDuration > 0 {
            duration = TimeInterval(songDuration)
        }
        nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)
        resumePlayback(refreshSession: !self.playbackSessionEngaged)
        applyAudioProcessing()
        recoveryService.startStallDetection()
    }

    /// Seamlessly replaces the raw fMP4 player item with a remuxed local file.
    /// Records the current playback position and seeks to it after replacement,
    /// giving the user full seek capability without audible interruption.
    func handoffToLocalFile(_ localURL: URL, song: Song) {
        // Guard: only handoff if still playing the same song
        guard currentTrack?.id == song.id else {
            Log.audio.debug("Handoff skipped: song changed from \(song.id, privacy: .public)")
            return
        }
        // Guard: only handoff if currently in streaming mode (playing raw fMP4)
        guard isStreamingMode else {
            Log.audio.debug("Handoff skipped: not in streaming mode")
            return
        }

        let handoffTime = player?.currentTime().seconds ?? currentTime
        let wasPlaying = isPlaying

        Log.audio.info(
            "Handoff: switching to remuxed file at \(handoffTime)s for \(song.title, privacy: .public)"
        )

        // Remove old observers before replacing item
        if let observer = endOfTrackObserver {
            NotificationCenter.default.removeObserver(observer)
            endOfTrackObserver = nil
        }
        if let observer = errorLogObserver {
            NotificationCenter.default.removeObserver(observer)
            errorLogObserver = nil
        }
        if let observer = accessLogObserver {
            NotificationCenter.default.removeObserver(observer)
            accessLogObserver = nil
        }
        itemObservations.forEach { $0.invalidate() }
        itemObservations.removeAll()

        // Create new player item from remuxed file
        localFileURL = localURL
        let asset = AVURLAsset(url: localURL)
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = 0

        // Replace in-place on existing AVPlayer (avoids audio graph teardown)
        player?.replaceCurrentItem(with: playerItem)
        setupTimeControlObserver()
        isStreamingMode = false
        recoveryService.resetRetry()

        // Re-attach EQ processing tap
        if let audioMix = eqProcessor.createAudioMix(for: playerItem.asset) {
            playerItem.audioMix = audioMix
        }

        // Setup observers for the new item
        setupPlayerItemObserver(playerItem)

        // Seek to where playback left off (or apply any pending seek)
        let targetTime = pendingSeekTime ?? handoffTime
        pendingSeekTime = nil

        if targetTime > 0.5 {
            let cmTime = CMTime(seconds: targetTime, preferredTimescale: 600)
            player?.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) {
                [weak self] finished in
                Task { @MainActor [weak self] in
                    guard finished, let self, self.player?.currentItem === playerItem else { return }
                    self.currentTime = targetTime
                    self.isBuffering = false
                    if wasPlaying && self.isPlaying && !self.userInitiatedPause {
                        self.resumePlayback(refreshSession: !self.playbackSessionEngaged)
                    }
                    self.syncVideoToAudioTime(targetTime)
                    Log.audio.info(
                        "Handoff seek completed at \(targetTime)s, finished=\(finished, privacy: .public)"
                    )
                }
            }
        } else {
            isBuffering = false
            if wasPlaying {
                resumePlayback(refreshSession: !self.playbackSessionEngaged)
            }
        }

        nowPlayingManager.updateNowPlayingInfo(song: song, duration: duration)
        Log.audio.info("Handoff complete: now playing from remuxed file with seek capability")
    }

    /// Remuxes a fragmented MP4 (fMP4) to a standard interleaved MP4 using
    /// AVAssetReader + AVAssetWriter. The output has populated stbl (sample table)
    /// atoms, enabling AVPlayer to perform byte-accurate seeking.
    /// This is a passthrough operation — no transcoding, just container reformatting.
    nonisolated static func remuxToStandardMP4(
        source: URL, destination: URL
    ) async -> Bool {
        try? FileManager.default.removeItem(at: destination)

        let asset = AVURLAsset(url: source)
        guard let reader = try? AVAssetReader(asset: asset),
            let writer = try? AVAssetWriter(url: destination, fileType: .m4a)
        else {
            Log.audio.error("Remux: failed to create AVAssetReader/Writer")
            return false
        }

        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first else {
            Log.audio.error("Remux: no audio track found")
            return false
        }

        let readerOutput = AVAssetReaderTrackOutput(
            track: audioTrack, outputSettings: nil
        )
        readerOutput.alwaysCopiesSampleData = false

        guard reader.canAdd(readerOutput) else {
            Log.audio.error("Remux: cannot add reader output")
            return false
        }
        reader.add(readerOutput)

        guard let formatDesc = try? await audioTrack.load(.formatDescriptions).first else {
            Log.audio.error("Remux: no format description available")
            return false
        }

        let writerInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: nil,
            sourceFormatHint: formatDesc
        )
        writerInput.expectsMediaDataInRealTime = false

        guard writer.canAdd(writerInput) else {
            Log.audio.error("Remux: cannot add writer input")
            return false
        }
        writer.add(writerInput)

        guard reader.startReading() else {
            Log.audio.error(
                "Remux: reader failed to start"
            )
            return false
        }
        guard writer.startWriting() else {
            Log.audio.error(
                "Remux: writer failed to start"
            )
            return false
        }
        writer.startSession(atSourceTime: .zero)

        // Bridge the pull-loop to async via checked continuation
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let queue = DispatchQueue(label: "com.lovelymusic.remux")
            writerInput.requestMediaDataWhenReady(on: queue) {
                while writerInput.isReadyForMoreMediaData {
                    if let sampleBuffer = readerOutput.copyNextSampleBuffer() {
                        writerInput.append(sampleBuffer)
                    } else {
                        writerInput.markAsFinished()
                        continuation.resume()
                        return
                    }
                }
            }
        }

        guard reader.status == .completed else {
            Log.audio.error(
                "Remux: reader ended with status \(reader.status.rawValue)"
            )
            return false
        }

        await writer.finishWriting()
        let success = writer.status == .completed
        if !success {
            Log.audio.error(
                "Remux: writer ended with status \(writer.status.rawValue)"
            )
        }
        return success
    }

    private func setupTimeObserver() {
        if let observer = timeObserver {
            player?.removeTimeObserver(observer)
            timeObserver = nil
        }
        guard player != nil else { return }
        let seconds = PlaybackInterfaceBudget.timeObserverInterval(interfaceActive: !interfaceSuspended)
        let interval = CMTime(seconds: seconds, preferredTimescale: 600)
        timeObserver = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) {
            [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.player?.currentItem != nil, time.seconds.isFinite else { return }
                // Suppress updates while a pending seek is queued to prevent
                // the scrubber from flickering between actual and desired position
                guard self.pendingSeekTime == nil else { return }
                if self.interfaceSuspended, self.isPlaying, !self.userInitiatedPause,
                   !self.backgroundExpiryReloadAttempted, self.remoteStreamExpired() {
                    self.backgroundExpiryReloadAttempted = true
                    self.reloadSelectedTrack()
                    return
                }
                self.currentTime = time.seconds
                if time.seconds > 0.75,
                   self.installedItemGeneration == self.loadGeneration,
                   self.resolveTask == nil,
                   self.stallBudget.resolveAttempts > 0 || self.stallRecoveryTask != nil || self.quietPauseKicks > 0 || self.unexpectedPause.kicks > 0 {
                    self.notePlaybackBecameHealthy()
                }

                // Pre-fetch next track when playback reaches 75%
                if self.duration > 0 && self.prefetchManager.isIdle {
                    let progress = self.currentTime / self.duration
                    if progress > 0.75 {
                        self.syncPrefetchDependencies()
                        self.prefetchManager.prefetchNextTrack()
                    }
                }

                // Trigger crossfade when approaching end of track
                if self.duration > 0,
                    self.crossfadeManager.shouldTrigger(
                        currentTime: self.currentTime,
                        duration: self.duration,
                        repeatMode: self.repeatMode
                    )
                {
                    self.beginCrossfade()
                }
            }
        }
    }

    private func setupPlayerItemObserver(_ item: AVPlayerItem) {
        let observedPlayer = player
        let observedSongID = currentTrack?.id
        let observedGeneration = loadGeneration
        let diagnosticVideoID = observedSongID
        // Status observer with retry logic.
        // `.initial` ensures we receive the current value at attach time so we
        // don't miss `.readyToPlay` if the item transitioned synchronously
        // before observation began (F3 — KVO race on cold-start local-file
        // playback).
        let statusObs = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player?.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    PlaybackDiagnostics.shared.record(.init(phase: .engineReady, videoID: diagnosticVideoID))
                    // Refine duration from the player item only if it provides a
                    // valid finite value. We may have already populated duration
                    // from Song.duration (D-3) — don't clobber it with NaN/0.
                    let itemDuration = item.duration.seconds
                    let hlsURL = self.currentTrack?.streamURL ?? ""
                    let isHLS = hlsURL.contains("/manifest/hls")
                        || URL(string: hlsURL)?.pathExtension.lowercased() == "m3u8"
                    if isHLS && AudioTrackDurationIntegrity.isIncomplete(
                        measuredSeconds: itemDuration,
                        expectedSeconds: self.currentTrack?.duration
                    ) {
                        // The player advertises a short live/DVR window, not the
                        // full recording. Never report it as a finished song.
                        self.player?.pause()
                        self.isPlaying = false
                        self.isBuffering = false
                        if let song = self.currentTrack { self.rejectPlaybackCandidate(for: song) }
                        self.lastError = "Audio source is shorter than the song. Please retry."
                        Log.audio.error("Rejected incomplete HLS playback window")
                        return
                    }
                    if itemDuration.isFinite, itemDuration > 0 {
                        self.duration = itemDuration
                    }
                    self.segmentedItemBecameReady = true
                    self.lastError = nil
                    Log.audio.info("Ready to play, duration: \(self.duration)s")
                    self.nowPlayingManager.updateNowPlayingInfo(
                        song: self.currentTrack,
                        duration: self.duration
                    )
                    self.nowPlayingManager.updatePlaybackState(
                        isPlaying: self.isPlaying, currentTime: self.currentTime,
                        rate: Double(self.player?.rate ?? 0)
                    )
                    if self.isPlaying { self.nowPlayingManager.activateForCurrentPlayback() }

                    // Raw fMP4 cannot seek; keep the target for the seekable remux handoff.
                    if let seekTime = self.pendingSeekTime, !self.isStreamingMode {
                        self.pendingSeekTime = nil
                        let cmTime = CMTime(seconds: seekTime, preferredTimescale: 600)
                        self.player?.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
                        { [weak self] finished in
                            Task { @MainActor [weak self] in
                                guard let self, finished, self.player?.currentItem === item else { return }
                                self.currentTime = seekTime
                                Log.audio.debug(
                                    "Deferred seek completed: finished=\(finished, privacy: .public)"
                                )
                                if self.isPlaying {
                                    self.resumePlayback(refreshSession: !self.playbackSessionEngaged)
                                }
                                self.syncVideoToAudioTime(seekTime)
                                self.isBuffering = false
                            }
                        }
                    } else {
                        self.isBuffering = false
                        // With automaticallyWaitsToMinimizeStalling off, a rate set
                        // before the first bytes arrive stalls to 0 and never resumes;
                        // only a seek used to restart it. Re-apply the user's intent.
                        if self.isPlaying, self.player?.rate == 0 { self.resumePlayback(refreshSession: !self.playbackSessionEngaged) }
                    }
                    // Status and time-control KVO can arrive in either order.
                    // Re-evaluate the installed selection only after the HLS
                    // integrity check; readiness alone never confirms playback.
                    if let observedPlayer, let observedSongID {
                        self.confirmPlaybackStartIfReady(
                            player: observedPlayer, item: item,
                            generation: observedGeneration, songID: observedSongID
                        )
                    }
                case .failed:
                    let mediaStatus = item.errorLog()?.events.last?.errorStatusCode
                    self.recordSegmentOrMediaFailure(
                        videoID: diagnosticVideoID, statusCode: mediaStatus,
                        errorCode: (item.error as NSError?)?.code)
                    if self.guardedCoordinator != nil {
                        self.reportPlaybackItemFailure()
                        return
                    }
                    // AVPlayer rejected the generated playlist itself: keep the
                    // song playable through the proven download-then-play path.
                    if self.segmentedProxy != nil, !self.segmentedItemBecameReady,
                       let song = self.currentTrack {
                        let resumeAt = self.pendingSeekTime
                        Log.audio.warning("Segmented stream failed before ready; downloading instead")
                        self.segmentedFallbackSongID = song.id
                        self.performLoadAndPlay(song: song, seekTo: resumeAt)
                        return
                    }
                    if let error = item.error, let song = self.currentTrack,
                       PlaybackCandidateFailurePolicy.shouldReject(error, httpStatus: mediaStatus) {
                        self.rejectPlaybackCandidate(for: song)
                    }
                    self.beginStallRecovery(reason: "item-failed")
                default:
                    break
                }
            }
        }
        itemObservations.append(statusObs)

        // Buffer empty → set buffering state
        let bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new, .initial]) {
            [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player?.currentItem === item else { return }
                if item.isPlaybackBufferEmpty {
                    self.isBuffering = true
                    Log.audio.debug("Buffer empty")
                }
            }
        }
        itemObservations.append(bufferEmptyObs)

        // Buffer likely to keep up → resume if was buffering
        let bufferKeepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new, .initial]) {
            [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player?.currentItem === item else { return }
                // Also restart a stalled start (rate 0 while the user wants playback).
                if item.isPlaybackLikelyToKeepUp
                    && (self.isBuffering || (self.isPlaying && !self.isSeeking && self.player?.rate == 0)) {
                    self.isBuffering = false
                    if self.isPlaying {
                        self.resumePlayback(refreshSession: !self.playbackSessionEngaged)
                    }
                    Log.audio.info("Buffer recovered, resuming playback")
                }
            }
        }
        itemObservations.append(bufferKeepUpObs)

        // Buffer full (monitoring only)
        let bufferFullObs = item.observe(\.isPlaybackBufferFull, options: [.new, .initial]) {
            [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard self != nil else { return }
                Log.audio.debug("Buffer full")
            }
        }
        itemObservations.append(bufferFullObs)

        endOfTrackObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleTrackEnd()
            }
        }

        // Observe error log entries for HTTP-level diagnostics during seeking
        errorLogObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewErrorLogEntry,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let event = item.errorLog()?.events.last {
                    self.recordSegmentOrMediaFailure(
                        videoID: diagnosticVideoID, statusCode: event.errorStatusCode)
                    Log.audio.error("Media request failed, status=\(event.errorStatusCode)")
                    let httpCode = abs(event.errorStatusCode)
                    // The loopback proxy refreshes a refused CDN URL in place.
                    // Reloading the whole item here stops a song that can keep playing.
                    if (httpCode == 403 || httpCode == 410), self.isPlaying, self.currentTrack != nil,
                       self.segmentedProxy == nil {
                        self.beginStallRecovery(reason: "http-\(httpCode)")
                    }
                }
            }
        }

        // Observe access log for HTTP request details
        accessLogObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewAccessLogEntry,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self != nil else { return }
                if let log = item.accessLog(), let event = log.events.last {
                    Log.audio.debug(
                        "Media transfer: bytes=\(event.numberOfBytesTransferred) stalls=\(event.numberOfStalls)"
                    )
                }
            }
        }
    }

    func handleTrackEnd() {
        Log.audio.debug("Track ended: repeat=\(self.repeatMode.rawValue, privacy: .public)")
        // If crossfade is active, the next track is already playing — ignore the end notification
        // from the outgoing player.
        guard !crossfadeManager.isCrossfading else { return }

        switch repeatMode {
        case .one:
            PersonalMusicTaste.shared.begin(currentTrack)
            seek(to: 0)
            resumePlayback(refreshSession: !self.playbackSessionEngaged)
        case .all:
            next(userInitiated: false)
        case .off:
            if isPlayingFromAutoplay {
                if !autoplayQueue.isEmpty {
                    playNextFromAutoplay()
                } else if onQueueExhausted != nil {
                    onQueueExhausted?()
                } else {
                    isPlaying = false
                    isPlayingFromAutoplay = false
                }
            } else if shuffleEnabled && queue.count > 1 {
                next(userInitiated: false)
            } else if currentIndex < queue.count - 1 {
                next(userInitiated: false)
            } else if !autoplayQueue.isEmpty {
                playNextFromAutoplay()
            } else if onQueueExhausted != nil {
                onQueueExhausted?()
            } else {
                isPlaying = false
            }
        }
    }

    // MARK: - Stream Expiry Recovery

    /// Checks whether an AVPlayerItem error indicates an expired stream URL.
    private func isStreamExpiryError(_ error: Error?) -> Bool {
        guard let nsError = error as? NSError else { return false }
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorUserAuthenticationRequired,  // -1012
                NSURLErrorNoPermissionsToReadFile,  // -1102
                NSURLErrorFileDoesNotExist:  // -1100
                return true
            default:
                break
            }
        }
        // Check underlying errors recursively
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isStreamExpiryError(underlying)
        }
        return false
    }

    /// Expired URLs use the same bounded backoff as a stall. The old per-failure
    /// resolve reset its counter inside `cleanupPlayer` and retried forever.
    private func attemptStreamRecovery(for song: Song) {
        guard currentTrack?.id == song.id else { return }
        beginStallRecovery(reason: "stream-expiry")
    }

    // MARK: - Video Playback (delegated to VideoPlaybackManager)

    func setVideoMode(_ enabled: Bool) {
        let sourceBefore = currentTrack.map { playbackSourceID(for: $0) }
        officialAudio?.isEnabled = !enabled
        videoManager.setVideoMode(enabled)
        // The official audio and the video are different recordings: switch the sound too.
        // Video mode no longer waits for the lookup either.
        if let song = currentTrack, let sourceBefore,
           sourceBefore != playbackSourceID(for: song) || (enabled && awaitingOfficialAudio && resolveTask != nil) {
            let wasPlaying = isPlaying
            loadAndPlay(song: song, seekTo: currentTime)
            if !wasPlaying { pause() }
        }
    }

    func loadVideoStream(for song: Song) {
        videoManager.isPlaying = isPlaying
        videoManager.loadVideoStream(for: song)
    }

    func cleanupVideoPlayer() {
        videoManager.cleanupVideoPlayer()
    }

    /// Re-anchor the muted video layer to a specific audio time. Called
    /// from every seek completion path (direct seek, deferred-on-ready
    /// seek, fMP4→remux handoff seek) so the two streams never drift —
    /// the drift is invisible until the user opens the fullscreen video
    /// viewer, which is exactly the bug we're guarding against.
    private func syncVideoToAudioTime(_ time: TimeInterval) {
        videoManager.seek(to: time)
    }

    // MARK: - Time Control Status

    private func confirmPlaybackStartIfReady(
        player observedPlayer: AVPlayer, item observedItem: AVPlayerItem,
        generation: UInt64, songID: String
    ) {
        guard player === observedPlayer, observedPlayer.currentItem === observedItem,
              loadGeneration == generation, currentTrack?.id == songID,
              isPlaying, !userInitiatedPause, !isInterrupted,
              observedItem.status == .readyToPlay,
              observedPlayer.timeControlStatus == .playing,
              let song = currentTrack else { return }
        let streamURL = song.streamURL ?? ""
        let isHLS = streamURL.contains("/manifest/hls")
            || URL(string: streamURL)?.pathExtension.lowercased() == "m3u8"
        // The playing notification may precede the ready handler's HLS check.
        // An incomplete window must not clear candidate failure or skip budgets.
        guard !isHLS || !AudioTrackDurationIntegrity.isIncomplete(
            measuredSeconds: observedItem.duration.seconds, expectedSeconds: song.duration
        ) else { return }

        isBuffering = false
        markPlaybackAudioStarted()
        let progressed = observedPlayer.currentTime().seconds
        if progressed.isFinite, progressed > 0.75 {
            notePlaybackBecameHealthy()
        }
        recordPlaybackDiagnostic(.enginePlaying)
        guard !hasReportedPlaybackStart else { return }
        hasReportedPlaybackStart = true
        if let streamURL = song.streamURL {
            onStreamCandidateSuccess?(playbackSourceID(for: song), streamURL)
        }
        onPlaybackConfirmed?(song)
        onPlaybackStarted?(song)
    }

    private func setupTimeControlObserver() {
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        guard let observedPlayer = player, let observedItem = observedPlayer.currentItem,
              let observedSongID = currentTrack?.id else { return }
        let observedGeneration = loadGeneration
        timeControlObserver = observedPlayer.observe(\.timeControlStatus, options: [.new, .initial]) {
            [weak self] player, change in
            let observedStatus = change.newValue ?? player.timeControlStatus
            Task { @MainActor [weak self] in
                // AVPlayer is reused across songs. A queued KVO callback belongs
                // to the item/selection installed when this observer was bound,
                // never to a new song that is still resolving without an item.
                guard let self, self.player === player,
                      player.currentItem === observedItem,
                      self.loadGeneration == observedGeneration,
                      self.currentTrack?.id == observedSongID,
                      player.timeControlStatus == observedStatus else { return }
                switch observedStatus {
                case .paused:
                    // Skip recovery if player has no item (song transition in progress)
                    guard player.currentItem != nil else { return }
                    // Skip recovery if at end of file — partial download reached EOF normally
                    let ct = player.currentTime()
                    let dur = player.currentItem?.duration ?? .invalid
                    let atEOF = dur.isValid && !dur.isIndefinite &&
                                CMTimeGetSeconds(ct) >= CMTimeGetSeconds(dur) - 0.5
                    if !self.userInitiatedPause && !self.isSeeking && self.isPlaying && !atEOF
                        && !self.isBuffering
                    {
                        if self.interfaceSuspended {
                            self.player?.automaticallyWaitsToMinimizeStalling = true
                        }
                        switch self.unexpectedPause.admit(
                            now: Date().timeIntervalSinceReferenceDate,
                            recoveryBusy: self.isAutomaticRecoveryPending
                        ) {
                        case .ignore:
                            return
                        case .kick:
                            self.quietPauseKicks += 1
                            self.resumePlayback(refreshSession: false)
                        case .recover:
                            self.quietPauseKicks += 1
                            self.beginStallRecovery(reason: "unexpected-pause")
                        }
                    }
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                    Log.audio.debug("Waiting to play at specified rate")
                case .playing:
                    self.confirmPlaybackStartIfReady(
                        player: player, item: observedItem,
                        generation: observedGeneration, songID: observedSongID
                    )
                @unknown default:
                    Log.audio.warning("Unexpected state encountered")
                }
            }
        }
    }

    private func rejectPlaybackCandidate(for song: Song, streamURL candidateURL: String? = nil) {
        guard currentTrack?.id == song.id, let streamURL = candidateURL ?? song.streamURL,
              let remote = URL(string: streamURL), remote.scheme == "https" else { return }
        onStreamCandidateFailure?(playbackSourceID(for: song), streamURL)
        updateQueuedStream(songID: song.id, streamURL: nil, contentLength: nil)
    }

    private func cleanupPlayer() {
        // Invalidation stops future delivery; the captured item/generation
        // guards also discard callbacks already queued on the main actor.
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        isSeeking = false
        pendingSeekTime = nil
        isReconnecting = false
        streamRecoveryAttemptCount = 0
        resolveTask?.cancel()
        resolveTask = nil
        backgroundRemuxTask?.cancel()
        backgroundRemuxTask = nil
        downloadTask?.cancel()
        downloadTask = nil
        upgradeTask?.cancel()
        upgradeTask = nil
        standbyPlayer?.pause()
        standbyPlayer?.replaceCurrentItem(with: nil)
        standbyPlayer = nil
        lyricTimelineOffset = 0
        activeAudioCodec = "aac"
        segmentedProxy?.stop()
        segmentedProxy = nil
        if let observer = endOfTrackObserver {
            NotificationCenter.default.removeObserver(observer)
            endOfTrackObserver = nil
        }
        if let observer = errorLogObserver {
            NotificationCenter.default.removeObserver(observer)
            errorLogObserver = nil
        }
        if let observer = accessLogObserver {
            NotificationCenter.default.removeObserver(observer)
            accessLogObserver = nil
        }
        itemObservations.forEach { $0.invalidate() }
        itemObservations.removeAll()
        recoveryService.stopStallDetection()
        // Suppress watchdog without discarding the user's playback intent.
        isPlaying = false
        // Reset stale state from previous song
        isStreamingMode = false
        localFileURL = nil
        currentTime = 0
        duration = 0
        // Remove current item to prevent the recovery observer from resuming
        // the old song during song transitions, then pause.
        player?.replaceCurrentItem(with: nil)
        player?.pause()
        updateAudioCachePlaybackProtection()
    }

    // MARK: - Crossfade

    /// Invalidates every async preparation token and safely tears down an active
    /// fade. Callers explicitly choose whether the reserved next-track candidate
    /// survives (seek/system pause) or is discarded (track/queue/policy change).
    private func invalidateCrossfadePreparation(clearReservation: Bool) {
        let wasCrossfading = crossfadeManager.isCrossfading
        let hadCrossfadePlayer = crossfadePlayer != nil
        crossfadePreparationGeneration &+= 1
        crossfadePreparationTask?.cancel()
        crossfadePreparationTask = nil
        activeCrossfadeToken = nil

        crossfadeManager.cancelFade()
        if hadCrossfadePlayer {
            cleanupCrossfadePlayer()
        }
        if wasCrossfading {
            player?.volume = normalizationEnabled ? normalizedVolume : Float(1.0)
        }
        crossfadeManager.resetTrigger()

        attemptedCrossfadeReservation = nil
        attemptedCrossfadeLocalURL = nil
        if clearReservation {
            crossfadeReservation = nil
            reservedShuffleProgress = nil
        }
    }

    private func commitReservedShuffleProgress(for reservation: CrossfadeReservation) {
        guard reservation == crossfadeReservation,
            reservation.shuffleEnabled,
            let reservedShuffleProgress
        else { return }
        applyShuffleProgress(reservedShuffleProgress)
        self.reservedShuffleProgress = nil
    }

    private func validatedLocalCrossfadeFile(for song: Song) -> CrossfadeLocalFile? {
        // Speculative next-track lookup uses its current mapping, not an old queue source.
        let sourceID = playbackSourceID(for: song)
        let candidateURL = audioCacheManager?.getFile(for: sourceID)
            ?? downloadManager?.localFileURL(songId: sourceID)
            ?? Bundle.main.url(forResource: sourceID, withExtension: "m4a")
        guard let candidateURL,
            candidateURL.isFileURL,
            FileManager.default.fileExists(atPath: candidateURL.path)
        else { return nil }
        return CrossfadeLocalFile(url: candidateURL)
    }

    private func localCrossfadeURL(for song: Song) -> URL? {
        validatedLocalCrossfadeFile(for: song)?.url
    }

    private func isCrossfadeReservationValid(_ reservation: CrossfadeReservation) -> Bool {
        guard reservation.sourceSongID == currentTrack?.id,
            reservation.sourceIndex == currentIndex,
            reservation.sourceWasAutoplay == isPlayingFromAutoplay,
            reservation.queueRevision == queueRevision,
            reservation.autoplayRevision == autoplayRevision,
            reservation.playbackPolicyRevision == playbackPolicyRevision,
            reservation.shuffleEnabled == shuffleEnabled,
            reservation.repeatMode == repeatMode
        else { return false }

        switch reservation.destination {
        case .queue(let index):
            return queue.indices.contains(index) && queue[index].id == reservation.nextSongID
        case .autoplay:
            return autoplayQueue.first?.id == reservation.nextSongID
        }
    }

    private func reserveNextCrossfadeCandidate() -> CrossfadeReservation? {
        if let reservation = crossfadeReservation,
            isCrossfadeReservationValid(reservation)
        {
            return reservation
        }

        crossfadeReservation = nil
        reservedShuffleProgress = nil
        attemptedCrossfadeReservation = nil
        attemptedCrossfadeLocalURL = nil

        guard let sourceSongID = currentTrack?.id else { return nil }

        let nextSong: Song
        let destination: CrossfadeDestination
        if isPlayingFromAutoplay {
            guard let autoplaySong = autoplayQueue.first else { return nil }
            nextSong = autoplaySong
            destination = .autoplay
        } else {
            guard !queue.isEmpty else { return nil }
            if shuffleEnabled && queue.count > 1 {
                guard let selection = makeNextShuffleSelection() else { return nil }
                let nextIndex = selection.index
                guard queue.indices.contains(nextIndex) else { return nil }
                reservedShuffleProgress = selection.progress
                nextSong = queue[nextIndex]
                destination = .queue(index: nextIndex)
            } else if currentIndex + 1 < queue.count {
                let nextIndex = currentIndex + 1
                nextSong = queue[nextIndex]
                destination = .queue(index: nextIndex)
            } else if repeatMode == .all {
                guard let firstSong = queue.first else { return nil }
                nextSong = firstSong
                destination = .queue(index: 0)
            } else if let autoplaySong = autoplayQueue.first {
                nextSong = autoplaySong
                destination = .autoplay
            } else {
                return nil
            }
        }

        let reservation = CrossfadeReservation(
            sourceSongID: sourceSongID,
            sourceIndex: currentIndex,
            sourceWasAutoplay: isPlayingFromAutoplay,
            nextSongID: nextSong.id,
            destination: destination,
            queueRevision: queueRevision,
            autoplayRevision: autoplayRevision,
            playbackPolicyRevision: playbackPolicyRevision,
            shuffleEnabled: shuffleEnabled,
            repeatMode: repeatMode
        )
        crossfadeReservation = reservation
        return reservation
    }

    private func song(for reservation: CrossfadeReservation) -> Song? {
        switch reservation.destination {
        case .queue(let index):
            guard queue.indices.contains(index) else { return nil }
            return queue[index]
        case .autoplay:
            return autoplayQueue.first
        }
    }

    private func isCrossfadeTokenValid(_ token: CrossfadePreparationToken) -> Bool {
        token.generation == crossfadePreparationGeneration
            && token.reservation == crossfadeReservation
            && isCrossfadeReservationValid(token.reservation)
    }

    private func clearCrossfadePreparationTask(for token: CrossfadePreparationToken) {
        guard token.generation == crossfadePreparationGeneration else { return }
        crossfadePreparationTask = nil
    }

    private func scheduleCrossfadePreparation(
        for reservation: CrossfadeReservation,
        nextSong: Song
    ) -> Task<Void, Never>? {
        guard isCrossfadeReservationValid(reservation) else { return nil }

        if attemptedCrossfadeReservation == reservation,
            let crossfadePreparationTask
        {
            return crossfadePreparationTask
        }

        let localURL = localCrossfadeURL(for: nextSong)
        if attemptedCrossfadeReservation == reservation,
            attemptedCrossfadeLocalURL == localURL
        {
            return nil
        }

        attemptedCrossfadeReservation = reservation
        attemptedCrossfadeLocalURL = localURL
        let token = CrossfadePreparationToken(
            generation: crossfadePreparationGeneration,
            reservation: reservation
        )

        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.clearCrossfadePreparationTask(for: token) }

            do {
                let item = try await self.prepareCrossfadePlayerItem(for: nextSong)
                guard !Task.isCancelled,
                    self.isCrossfadeTokenValid(token),
                    !self.crossfadeManager.isCrossfading
                else { return }

                switch reservation.destination {
                case .queue(let nextIndex):
                    self.startCrossfadePlayback(
                        with: item,
                        nextSong: nextSong,
                        nextIndex: nextIndex,
                        localFileURL: self.localCrossfadeURL(for: nextSong),
                        token: token
                    )
                case .autoplay:
                    self.startAutoplayCrossfadePlayback(
                        with: item,
                        nextSong: nextSong,
                        token: token
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.isCrossfadeTokenValid(token) else { return }
                Log.audio.error(
                    "Crossfade: preparation failed, code=\((error as NSError).code)"
                )
            }
        }
        crossfadePreparationTask = task
        return task
    }

    /// Determines the next song for crossfade and starts the dual-player transition.
    @discardableResult
    func beginCrossfade() -> Task<Void, Never>? {
        guard let reservation = reserveNextCrossfadeCandidate(),
            let nextSong = song(for: reservation)
        else {
            if isPlayingFromAutoplay || (!queue.isEmpty && !shuffleEnabled) {
                onQueueExhausted?()
            }
            return nil
        }

        Log.audio.info("Crossfade: preparing next track \(nextSong.title, privacy: .public)")

        if case .queue(let nextIndex) = reservation.destination,
            let prefetchedItem = prefetchManager.prefetchedPlayerItem,
            prefetchManager.prefetchedSongId == nextSong.id,
            prefetchManager.prefetchedSourceID == playbackSourceID(for: nextSong)
        {
            let fileURL = prefetchManager.prefetchedLocalFileURL
            prefetchManager.cancelPrefetch()
            let token = CrossfadePreparationToken(
                generation: crossfadePreparationGeneration,
                reservation: reservation
            )
            startCrossfadePlayback(
                with: prefetchedItem,
                nextSong: nextSong,
                nextIndex: nextIndex,
                localFileURL: fileURL,
                token: token
            )
            return nil
        }

        prefetchManager.cancelPrefetch()
        return scheduleCrossfadePreparation(for: reservation, nextSong: nextSong)
    }

    /// Builds a speculative crossfade item only from bytes already on-device.
    /// Internal visibility is intentional so the zero-network policy can be
    /// tested through the production decision boundary without exposing it as
    /// public API.
    func prepareCrossfadePlayerItem(for song: Song) async throws -> AVPlayerItem {
        guard let localFile = validatedLocalCrossfadeFile(for: song) else {
            throw CrossfadePreparationError.notLocallyAvailable
        }
        if let crossfadeLocalPreparationBarrier {
            await crossfadeLocalPreparationBarrier(localFile)
        }
        try Task.checkCancellation()

        let asset = AVURLAsset(url: localFile.url)
        return AVPlayerItem(asset: asset)
    }

    /// Prepares crossfade transition for an autoplay song (no queue index).
    /// Starts local-only autoplay crossfade preparation. Returning the task
    /// lets internal policy tests await the real failure path deterministically.
    @discardableResult
    func prepareCrossfadeForAutoplay(nextSong: Song) -> Task<Void, Never> {
        Log.audio.info("Crossfade: preparing autoplay track \(nextSong.title, privacy: .public)")
        let reservation: CrossfadeReservation
        if let existing = crossfadeReservation,
            existing.nextSongID == nextSong.id,
            existing.destination == .autoplay,
            isCrossfadeReservationValid(existing)
        {
            reservation = existing
        } else {
            guard let sourceSongID = currentTrack?.id,
                autoplayQueue.first?.id == nextSong.id
            else { return Task {} }

            attemptedCrossfadeReservation = nil
            attemptedCrossfadeLocalURL = nil
            reservedShuffleProgress = nil
            reservation = CrossfadeReservation(
                sourceSongID: sourceSongID,
                sourceIndex: currentIndex,
                sourceWasAutoplay: isPlayingFromAutoplay,
                nextSongID: nextSong.id,
                destination: .autoplay,
                queueRevision: queueRevision,
                autoplayRevision: autoplayRevision,
                playbackPolicyRevision: playbackPolicyRevision,
                shuffleEnabled: shuffleEnabled,
                repeatMode: repeatMode
            )
            crossfadeReservation = reservation
        }

        return scheduleCrossfadePreparation(for: reservation, nextSong: nextSong) ?? Task {}
    }

    private func startAutoplayCrossfadePlayback(
        with playerItem: AVPlayerItem,
        nextSong: Song,
        token: CrossfadePreparationToken
    ) {
        guard isCrossfadeTokenValid(token),
            let outgoing = player
        else { return }

        let incoming = AVPlayer(playerItem: playerItem)
        incoming.automaticallyWaitsToMinimizeStalling = false
        incoming.volume = 0.0
        incoming.rate = playbackSpeed
        crossfadePlayer = incoming

        if let audioMix = eqProcessor.createAudioMix(for: playerItem.asset) {
            playerItem.audioMix = audioMix
        }

        activeCrossfadeToken = token
        let currentVolume = normalizationEnabled ? normalizedVolume : Float(1.0)
        crossfadeManager.start(
            outgoing: outgoing,
            incoming: incoming,
            volume: currentVolume
        ) { [weak self] in
            guard let self,
                self.activeCrossfadeToken == token,
                self.isCrossfadeTokenValid(token)
            else { return }

            self.activeCrossfadeToken = nil
            // Adopt the incoming player before publishing autoplay state changes.
            // Their observers invalidate speculative work; while the player is
            // still stored in `crossfadePlayer`, that teardown would empty the
            // very item we are committing as active playback.
            self.completeCrossfade(
                incomingPlayer: incoming,
                nextSong: nextSong,
                nextIndex: self.currentIndex,
                localFileURL: self.localCrossfadeURL(for: nextSong)
            )
            if self.autoplayQueue.first?.id == token.reservation.nextSongID {
                self.autoplayQueue.removeFirst()
            }
            self.isPlayingFromAutoplay = true
            self.recordPlaybackDiagnostic(.playbackSelection)
            self.savePlaybackState()
            if self.autoplayQueue.count <= 2 {
                self.onQueueExhausted?()
            }
        }

        Log.audio.info(
            "Crossfade: incoming autoplay player started for \(nextSong.title, privacy: .public)"
        )
    }

    /// Starts playing the next track on the crossfade player and begins the volume fade.
    private func startCrossfadePlayback(
        with playerItem: AVPlayerItem,
        nextSong: Song,
        nextIndex: Int,
        localFileURL: URL?,
        token: CrossfadePreparationToken
    ) {
        guard isCrossfadeTokenValid(token),
            let outgoing = player
        else { return }

        // Create crossfade player
        let incoming = AVPlayer(playerItem: playerItem)
        incoming.automaticallyWaitsToMinimizeStalling = false
        incoming.volume = 0.0
        incoming.rate = playbackSpeed
        crossfadePlayer = incoming

        // Attach EQ processing tap to the crossfade player item
        if let audioMix = eqProcessor.createAudioMix(for: playerItem.asset) {
            playerItem.audioMix = audioMix
        }

        // Store references for completion
        let capturedIndex = nextIndex
        let capturedSong = nextSong
        let capturedLocalURL = localFileURL

        let currentVolume = normalizationEnabled ? normalizedVolume : Float(1.0)

        activeCrossfadeToken = token
        crossfadeManager.start(
            outgoing: outgoing,
            incoming: incoming,
            volume: currentVolume
        ) { [weak self] in
            guard let self,
                self.activeCrossfadeToken == token,
                self.isCrossfadeTokenValid(token)
            else { return }
            self.commitReservedShuffleProgress(for: token.reservation)
            self.activeCrossfadeToken = nil
            self.completeCrossfade(
                incomingPlayer: incoming,
                nextSong: capturedSong,
                nextIndex: capturedIndex,
                localFileURL: capturedLocalURL
            )
            self.recordPlaybackDiagnostic(.playbackSelection)
        }

        Log.audio.info("Crossfade: incoming player started for \(nextSong.title, privacy: .public)")
    }

    /// Called when crossfade volume animation finishes. Swaps players and updates state.
    private func completeCrossfade(
        incomingPlayer: AVPlayer,
        nextSong: Song,
        nextIndex: Int,
        localFileURL: URL?
    ) {
        let oldPlayer = player

        // Swap player references — incoming becomes the main player
        player = incomingPlayer
        crossfadePlayer = nil

        // Remove time observer from old player and attach to new one
        if let tObs = timeObserver {
            oldPlayer?.removeTimeObserver(tObs)
            timeObserver = nil
        }
        timeControlObserver?.invalidate()
        timeControlObserver = nil

        // Clean up old player observers
        if let observer = endOfTrackObserver {
            NotificationCenter.default.removeObserver(observer)
            endOfTrackObserver = nil
        }
        if let observer = errorLogObserver {
            NotificationCenter.default.removeObserver(observer)
            errorLogObserver = nil
        }
        if let observer = accessLogObserver {
            NotificationCenter.default.removeObserver(observer)
            accessLogObserver = nil
        }
        itemObservations.forEach { $0.invalidate() }
        itemObservations.removeAll()
        crossfadeItemObservations.forEach { $0.invalidate() }
        crossfadeItemObservations.removeAll()
        recoveryService.stopStallDetection()

        // Clean up old outgoing player
        crossfadeManager.cleanupOutgoingPlayer()
        oldPlayer?.pause()
        oldPlayer?.replaceCurrentItem(with: nil)

        // Update track state
        currentIndex = nextIndex
        PersonalMusicTaste.shared.begin(nextSong)
        currentTrack = nextSong
        currentTime = 0
        isStreamingMode = false
        self.localFileURL = localFileURL
        streamRecoveryAttemptCount = 0
        isReconnecting = false

        // Re-setup observers on new player
        setupPlayerObservers()
        if let item = player?.currentItem {
            setupPlayerItemObserver(item)
        }

        recoveryService.resetRetry()
        recoveryService.startStallDetection()
        crossfadeManager.resetTrigger()

        // Update Now Playing info
        if let item = player?.currentItem,
            item.duration.seconds.isFinite && item.duration.seconds > 0
        {
            duration = item.duration.seconds
        }
        nowPlayingManager.updateNowPlayingInfo(song: nextSong, duration: duration)
        nowPlayingManager.updatePlaybackState(
            isPlaying: isPlaying,
            currentTime: 0,
            rate: Double(playbackSpeed)
        )

        // Trigger pre-fetch for the next-next track
        syncPrefetchDependencies()
        prefetchManager.prefetchNextTrack()

        savePlaybackState()
        Log.audio.info("Crossfade complete: now playing \(nextSong.title, privacy: .public)")
    }

    /// Cleans up the secondary crossfade player and its observers.
    private func cleanupCrossfadePlayer() {
        if let tObs = crossfadeTimeObserver {
            crossfadePlayer?.removeTimeObserver(tObs)
            crossfadeTimeObserver = nil
        }
        crossfadeItemObservations.forEach { $0.invalidate() }
        crossfadeItemObservations.removeAll()
        crossfadePlayer?.pause()
        crossfadePlayer?.replaceCurrentItem(with: nil)
        crossfadePlayer = nil
    }

    /// Reuses an existing AVPlayer via `replaceCurrentItem` to avoid the cost of
    /// tearing down and re-creating the AVPlayer graph on every track change.
    /// Time-control observation is rebound to each installed item/selection.
    private func configurePlayer(with playerItem: AVPlayerItem) {
        if let existingPlayer = player {
            existingPlayer.replaceCurrentItem(with: playerItem)
            setupTimeControlObserver()
        } else {
            player = AVPlayer(playerItem: playerItem)
            setupPlayerObservers()
        }
        player?.automaticallyWaitsToMinimizeStalling = interfaceSuspended
        installedItemGeneration = loadGeneration
        if let player {
            let session = nowPlayingManager.attachPlayer(player)
            remoteCommandManager.bind(session: session)
            nowPlayingManager.activateForCurrentPlayback()
        }

        // Attach real-time EQ processing tap to the audio pipeline
        if let audioMix = eqProcessor.createAudioMix(for: playerItem.asset) {
            playerItem.audioMix = audioMix
        }
    }

    /// One-time setup of player-level observers (time observer, time control status).
    /// Called only when a new AVPlayer instance is created.
    private func setupPlayerObservers() {
        setupTimeObserver()
        setupTimeControlObserver()
        NotificationCenter.default.addObserver(
            forName: .premiumStatusChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.revalidatePremiumState()
        }
    }

    func handleRemotePlay() {
        recordPlaybackDiagnostic(.remotePlay)
        setPlaybackIntent(true, explicitUserAction: true)
    }

    func handleRemotePause() {
        recordPlaybackDiagnostic(.remotePause)
        setPlaybackIntent(false)
    }

    private func setupRemoteCommands() {
        remoteCommandManager.onPlay = { [weak self] in self?.handleRemotePlay() }
        remoteCommandManager.onPause = { [weak self] in self?.handleRemotePause() }
        remoteCommandManager.onNext = { [weak self] in
            self?.recordPlaybackDiagnostic(.remoteNext)
            self?.next(userInitiated: true)
        }
        remoteCommandManager.onPrevious = { [weak self] in
            self?.recordPlaybackDiagnostic(.remotePrevious)
            self?.previous()
        }
        remoteCommandManager.onSeek = { [weak self] time in self?.seek(to: time) }
        remoteCommandManager.setup()
    }

    private func setupAudioProcessingObservers() {
        // Remove old observers first to prevent leaks on re-registration
        if let observer = skipSilenceObserver {
            NotificationCenter.default.removeObserver(observer)
            skipSilenceObserver = nil
        }
        if let observer = normalizationObserver {
            NotificationCenter.default.removeObserver(observer)
            normalizationObserver = nil
        }
        if let observer = equalizerObserver {
            NotificationCenter.default.removeObserver(observer)
            equalizerObserver = nil
        }
        if let observer = crossfadeDurationObserver {
            NotificationCenter.default.removeObserver(observer)
            crossfadeDurationObserver = nil
        }

        // Load initial state from UserDefaults
        skipSilenceEnabled = UserDefaults.standard.bool(forKey: "skipSilence")
        normalizationEnabled = UserDefaults.standard.bool(forKey: "audioNormalization")

        skipSilenceObserver = NotificationCenter.default.addObserver(
            forName: .skipSilenceChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.skipSilenceEnabled = UserDefaults.standard.bool(forKey: "skipSilence")
                self?.applyAudioProcessing()
            }
        }

        normalizationObserver = NotificationCenter.default.addObserver(
            forName: .audioNormalizationChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.normalizationEnabled = UserDefaults.standard.bool(
                    forKey: "audioNormalization")
                self?.applyAudioProcessing()
            }
        }

        equalizerObserver = NotificationCenter.default.addObserver(
            forName: .equalizerChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyEqualizer()
            }
        }

        crossfadeDurationObserver = NotificationCenter.default.addObserver(
            forName: .crossfadeDurationChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let duration = UserDefaults.standard.double(forKey: "crossfade_duration")
                self?.crossfadeManager.crossfadeDuration = duration
            }
        }
    }

    private func applyAudioProcessing() {
        if skipSilenceEnabled || playbackSpeed != 1.0 {
            player?.currentItem?.audioTimePitchAlgorithm = .timeDomain
        } else {
            player?.currentItem?.audioTimePitchAlgorithm = .timeDomain
        }

        if normalizationEnabled {
            normalizedVolume = 0.85
            player?.volume = normalizedVolume
        } else {
            normalizedVolume = 1.0
            player?.volume = 1.0
        }
    }

    private func applyEqualizer() {
        guard let em = equalizerManager else { return }
        let isActive = em.isEnabled
        eqProcessor.updateBands(em.customBands, enabled: isActive)
    }

    /// Re-evaluates premium-gated audio features when premium status changes at runtime.
    func revalidatePremiumState() {
        applyEqualizer()
    }

    /// Media-service resets invalidate AVPlayer and its observers. Keep the
    /// selected song/queue/position, then let play rebuild the audio session.
    func handleMediaServicesReset() {
        let position = pendingSeekTime ?? currentTime
        recordPlaybackDiagnostic(.audioMediaServicesReset)
        invalidateCrossfadePreparation(clearReservation: false)
        prefetchManager.cancelPrefetch()
        stop()
        requiresManualPlaybackRecovery = true
        if let observer = timeObserver { player?.removeTimeObserver(observer) }
        timeObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        player = nil
        isInterrupted = false
        resumeAfterInterruption = false
        currentTime = position
        pendingSeekTime = position
        AudioSessionManager.setCategory()
        lastError = "音訊工作階段已重設，按播放可接續目前歌曲。"
        nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: position, rate: 0)
        savePlaybackState()
    }

    private func setupInterruptionHandling() {
        mediaServicesResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleInterruption(notification)
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleRouteChange(notification)
            }
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
            let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else { return }

        switch type {
        case .began:
            noteSourceInteraction()
            playbackSessionEngaged = false
            nowPlayingEngaged = false
            recordPlaybackDiagnostic(.interruptionBegan)
            resumeAfterInterruption = isPlaying && !userInitiatedPause
            isInterrupted = true
            invalidateCrossfadePreparation(clearReservation: false)
            if isPlaying {
                // Mark as user-initiated so the watchdog doesn't fire recovery loops
                // while the system holds the audio session (phone call, Siri, etc.)
                player?.pause()
                isPlaying = false
            }
            nowPlayingManager.updatePlaybackState(isPlaying: false, currentTime: currentTime, rate: 0)
        case .ended:
            let wasInterrupted = isInterrupted
            isInterrupted = false
            let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let shouldResume = wasInterrupted && resumeAfterInterruption && !userInitiatedPause && options.contains(.shouldResume)
            resumeAfterInterruption = false
            if shouldResume {
                // A second independent interruption must not inherit the first
                // interruption's exhausted retry. Duplicate end/play events do.
                recoveryService.resetRetry()
                setPlaybackIntent(true)
            }
            recordPlaybackDiagnostic(.interruptionEnded, interruptionShouldResume: shouldResume)
        @unknown default:
            Log.audio.warning("Unexpected state encountered")
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
            let reasonValue = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
            let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue)
        else { return }

        recordPlaybackDiagnostic(.audioRouteChanged)
        PlaybackDiagnostics.shared.recordContinuity(.init(
            phase: .audioRouteChanged, videoID: currentTrack?.id,
            routeOutputCount: AVAudioSession.sharedInstance().currentRoute.outputs.count,
            routeChangeReason: Self.routeChangeReasonName(reason)))
        if reason == .oldDeviceUnavailable {
            invalidateCrossfadePreparation(clearReservation: false)
            if isPlaying {
                userInitiatedPause = true
                resumeAfterInterruption = false
                player?.pause()
                isPlaying = false
            }
        }
    }
}

// MARK: - PlaybackRecoveryDelegate

extension AudioEngine: PlaybackRecoveryDelegate {
    /// Recovery is automatic and must never count as a dislike.
    func next() { next(userInitiated: false) }

    // `duration`, `isPlaying`, `isBuffering`, `currentTime` are already declared on AudioEngine.
    var currentTrackID: String? { currentTrack?.id }

    /// Protocol-required entry point (delegates to the full overload).
    func performRecoveryLoadAndPlay(song: Song) {
        let observed = player?.currentTime().seconds ?? currentTime
        let position = recoveryPosition ?? (observed.isFinite ? max(0, observed) : currentTime)
        recoveryPosition = nil
        recordPlaybackDiagnostic(.engineRecovery)
        performLoadAndPlay(song: song, seekTo: position)
    }

    func updateRetryState(song: Song, streamURL: String, contentLength: Int64?) {
        guard currentTrack?.id == song.id else { return }
        if streamURL.isEmpty {
            // Retry failed or no resolver
            isBuffering = false
            isPlaying = false
            lastError =
                streamURLResolver == nil && contextualStreamURLResolver == nil
                ? "No stream URL resolver available for retry"
                : "Retry failed"
        } else {
            streamResolvedAt = Date()
            var recoveredSong = song
            recoveredSong.streamURL = streamURL
            recoveredSong.streamContentLength = contentLength
            currentTrack = recoveredSong
            updateQueuedStream(songID: song.id, streamURL: streamURL, contentLength: contentLength)
        }
    }
}

/// Parse a fully present sidx table. A truncated table must NOT be treated
/// as the end of the track. first_offset is relative to the end of sidx.
func parseSIDX(_ data: Data) -> (headerEnd: Int, segmentSizes: [Int]) {
    guard let index = SIDXIndex.parse(data) else { return (0, []) }
    return (index.firstSegmentOffset, index.references.map(\.size))
}


/// Byte ranges go only in the HTTP Range header. A `range=` query makes the
/// CDN serve that slice as a new resource: Content-Range then reports the
/// slice length as the total (`bytes 0-4095/4096`, Build38 resourceChanged)
/// and any later header range returns 416. A query range also does not lift
/// the CDN's 403 on later offsets (verified 2026-10-22). Keep the signed query
/// intact and drop only a pre-existing range parameter.
enum YouTubeCDNRangeRequest {
    static func applying(
        _ range: Range<Int64>, to request: URLRequest
    ) throws -> URLRequest {
        guard range.lowerBound >= 0, range.upperBound > range.lowerBound,
              let sourceURL = request.url,
              var components = URLComponents(
                  url: sourceURL, resolvingAgainstBaseURL: false
              )
        else {
            throw AudioTransferIntegrityError.invalidIndex
        }

        let value = "\(range.lowerBound)-\(range.upperBound - 1)"
        var encodedParts = components.percentEncodedQuery?
            .split(separator: "&")
            .map(String.init) ?? []
        encodedParts.removeAll { part in
            let name = part.split(
                separator: "=", maxSplits: 1, omittingEmptySubsequences: false
            ).first.map(String.init) ?? ""
            return name.caseInsensitiveCompare("range") == .orderedSame
        }
        components.percentEncodedQuery = encodedParts.isEmpty
            ? nil : encodedParts.joined(separator: "&")

        guard let rangedURL = components.url else {
            throw AudioTransferIntegrityError.invalidResponse
        }

        var rangedRequest = request
        rangedRequest.url = rangedURL
        rangedRequest.setValue(
            "bytes=\(value)", forHTTPHeaderField: "Range"
        )
        // A compressed transfer would make Content-Range/body byte accounting
        // ambiguous. YouTube media itself is already compressed.
        rangedRequest.setValue(
            "identity", forHTTPHeaderField: "Accept-Encoding"
        )
        return rangedRequest
    }
}

enum AudioTransferIntegrityError: Error, Equatable {
    case invalidResponse
    case incompleteResource
    case resourceChanged
    case invalidIndex
    case durationMismatch
    /// The refreshed direct URL still refused this byte range. Re-signing the
    /// same client cannot move past the cutoff; the song has to change source.
    case rangeCapped
}

/// Authoritative HTTP body/range checks for full-track playback. On
/// incomplete or untrusted responses the caller cannot create a player item.
enum AudioTransferIntegrity {
    struct ContentRange: Equatable {
        let start: Int64
        let endExclusive: Int64
        let total: Int64
    }

    struct Probe: Equatable {
        let totalBytes: Int64
        let containsFullResource: Bool
    }

    /// A 206 probe must precisely honor bytes=0-4095. A 200 response
    /// is accepted only when a known descriptor length proves that every
    /// byte was received. Never infer a complete song from a short 200.
    static func validateProbe(
        response: URLResponse, receivedBytes: Int64, expectedTotal: Int64?
    ) throws -> Probe {
        if let http = response as? HTTPURLResponse, http.statusCode == 200 {
            guard let expectedTotal, expectedTotal > 0,
                  receivedBytes <= 64 * 1024 * 1024 else {
                throw AudioTransferIntegrityError.incompleteResource
            }
            let total = try validate(
                response: response, receivedBytes: receivedBytes,
                requestedRange: nil, expectedTotal: expectedTotal
            )
            return Probe(totalBytes: total, containsFullResource: true)
        }
        let total = try validate(
            response: response, receivedBytes: receivedBytes,
            requestedRange: 0..<4096, expectedTotal: expectedTotal
        )
        return Probe(totalBytes: total, containsFullResource: false)
    }

    static func parseContentRange(_ raw: String?) -> ContentRange? {
        guard let raw else { return nil }
        let tokens = raw.split(separator: " ")
        guard tokens.count == 2, tokens[0].lowercased() == "bytes" else { return nil }
        let halves = tokens[1].split(separator: "/", omittingEmptySubsequences: false)
        guard halves.count == 2, let total = Int64(halves[1]), total > 0 else {
            return nil
        }
        let bounds = halves[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0]), let inclusiveEnd = Int64(bounds[1]),
              start >= 0, inclusiveEnd >= start, inclusiveEnd < total
        else { return nil }
        return ContentRange(start: start, endExclusive: inclusiveEnd + 1, total: total)
    }

    @discardableResult
    static func validate(
        response: URLResponse,
        receivedBytes: Int64,
        requestedRange: Range<Int64>?,
        expectedTotal: Int64?
    ) throws -> Int64 {
        guard let http = response as? HTTPURLResponse, receivedBytes > 0 else {
            throw AudioTransferIntegrityError.invalidResponse
        }
        switch http.statusCode {
        case 206:
            guard let range = parseContentRange(
                http.value(forHTTPHeaderField: "Content-Range")
            ), range.endExclusive - range.start == receivedBytes else {
                throw AudioTransferIntegrityError.incompleteResource
            }
            if let requestedRange {
                guard range.start == requestedRange.lowerBound,
                      range.endExclusive <= requestedRange.upperBound,
                      (range.endExclusive == requestedRange.upperBound ||
                       range.endExclusive == range.total)
                else { throw AudioTransferIntegrityError.incompleteResource }
            } else {
                guard range.start == 0, range.endExclusive == range.total else {
                    throw AudioTransferIntegrityError.incompleteResource
                }
            }
            if let expectedTotal, range.total != expectedTotal {
                throw AudioTransferIntegrityError.resourceChanged
            }
            return range.total
        case 200:
            guard requestedRange == nil else {
                throw AudioTransferIntegrityError.invalidResponse
            }
            let advertisedLength = http.value(forHTTPHeaderField: "Content-Length")
                .flatMap(Int64.init)
            if let advertisedLength, advertisedLength != receivedBytes {
                throw AudioTransferIntegrityError.incompleteResource
            }
            guard let authoritativeLength = expectedTotal ?? advertisedLength,
                  authoritativeLength > 0, receivedBytes == authoritativeLength else {
                throw AudioTransferIntegrityError.incompleteResource
            }
            return authoritativeLength
        default:
            throw AudioTransferIntegrityError.invalidResponse
        }
    }
}


/// Reject only a successfully delivered but unusable media candidate. Network,
/// authorization, throttling and device/session errors retain their own recovery.
enum PlaybackCandidateFailurePolicy {
    static func shouldReject(_ error: Error, httpStatus: Int?) -> Bool {
        if let httpStatus, (100...599).contains(httpStatus),
           httpStatus != 200 && httpStatus != 206 { return false }
        if error is AudioTransferIntegrityError {
            return httpStatus == 200 || httpStatus == 206
        }
        let nsError = error as NSError
        guard nsError.domain == AVFoundationErrorDomain else { return false }
        let mediaCodes: Set<Int> = [
            AVError.Code.fileFormatNotRecognized.rawValue,
            AVError.Code.decoderNotFound.rawValue,
            AVError.Code.decodeFailed.rawValue,
            AVError.Code.invalidSourceMedia.rawValue,
        ]
        guard mediaCodes.contains(nsError.code) else { return false }
        var underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        for _ in 0..<8 {
            guard let nested = underlying else { break }
            if nested.domain == NSURLErrorDomain { return false }
            if nested.domain == AVFoundationErrorDomain,
               [AVError.Code.contentIsNotAuthorized.rawValue,
                AVError.Code.contentIsProtected.rawValue].contains(nested.code) { return false }
            underlying = nested.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return true
    }
}

/// Avoid treating a short CDN/HLS window as a completed long recording.
/// Ignore near matches: catalog times are often rounded to whole seconds.
enum AudioTrackDurationIntegrity {
    static func isIncomplete(
        measuredSeconds: TimeInterval,
        expectedSeconds: Int?
    ) -> Bool {
        guard let expectedSeconds, expectedSeconds >= 90,
              measuredSeconds.isFinite, measuredSeconds > 0 else {
            return false
        }
        return measuredSeconds < TimeInterval(expectedSeconds) * 0.7
    }
}
