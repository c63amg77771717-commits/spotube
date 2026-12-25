import Darwin
import Foundation

// Progressive playback for YouTube DASH audio (fMP4 + sidx).
//
// AVPlayer cannot stream the bare fMP4 from the network (err -12371/-12864),
// but it does play fMP4 inside HLS. The sidx index gives every fragment's byte
// range and duration, so a VOD playlist with EXT-X-MAP/EXT-X-BYTERANGE lets
// AVPlayer start after the first fragment and seek anywhere. AVPlayer reads
// the playlist and fragments from a loopback proxy because the CDN only allows
// a few ranges per signed URL; the proxy's fetcher rotates URLs as needed.

/// A complete fMP4 `sidx` box: where media starts and each fragment's byte
/// size and duration.
struct SIDXIndex: Equatable {
    struct Reference: Equatable {
        let size: Int
        let duration: UInt32
    }

    /// Offset of the sidx box; everything before it is ftyp + moov.
    let boxStart: Int
    let firstSegmentOffset: Int
    let timescale: UInt32
    /// Video-timeline position of the first sample, in seconds. The HLS
    /// playlist starts at player time 0 on that sample, so lyric clocks add this.
    let earliestPresentationTime: TimeInterval
    let references: [Reference]

    var mediaEnd: Int { references.reduce(firstSegmentOffset) { $0 + $1.size } }

    /// Bytes from offset 0 needed to hold the whole sidx box, or nil while the
    /// box header itself is not present. Long songs have sidx boxes far larger
    /// than a 4 KB probe (a 3.5 h mix: 15 KB).
    static func requiredHeaderLength(_ data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard let start = sidxBoxStart(bytes), start + 8 <= bytes.count else { return nil }
        let size = Int(word(bytes, start))
        guard size >= 32 else { return nil }
        return start + size
    }

    /// Parses a fully present sidx box. A truncated box returns nil so later
    /// references are never silently dropped.
    static func parse(_ data: Data) -> SIDXIndex? {
        let bytes = [UInt8](data)
        guard let boxStart = sidxBoxStart(bytes) else { return nil }
        let boxSize = word(bytes, boxStart)
        guard boxSize >= 32, boxSize <= UInt64(bytes.count - boxStart) else { return nil }
        let boxEnd = boxStart + Int(boxSize)
        var cursor = boxStart + 8
        guard cursor + 4 <= boxEnd else { return nil }
        let version = bytes[cursor]
        guard version == 0 || version == 1 else { return nil }
        cursor += 4 // version and flags
        cursor += 4 // reference_id
        guard cursor + 4 <= boxEnd else { return nil }
        let timescale = UInt32(word(bytes, cursor))
        cursor += 4
        let firstOffset: UInt64
        let earliestTicks: UInt64
        if version == 0 {
            guard cursor + 8 <= boxEnd else { return nil }
            earliestTicks = word(bytes, cursor)
            cursor += 4
            firstOffset = word(bytes, cursor)
            cursor += 4
        } else {
            guard cursor + 16 <= boxEnd else { return nil }
            earliestTicks = (word(bytes, cursor) << 32) | word(bytes, cursor + 4)
            cursor += 8
            firstOffset = (word(bytes, cursor) << 32) | word(bytes, cursor + 4)
            cursor += 8
        }
        guard firstOffset <= UInt64(Int.max - boxEnd), cursor + 4 <= boxEnd else { return nil }
        cursor += 2 // reserved
        let count = Int(bytes[cursor]) << 8 | Int(bytes[cursor + 1])
        cursor += 2
        guard count > 0, count <= (boxEnd - cursor) / 12 else { return nil }

        var references: [Reference] = []
        references.reserveCapacity(count)
        for _ in 0..<count {
            let entry = word(bytes, cursor)
            // Hierarchical references point at another index, not media.
            guard (entry & 0x8000_0000) == 0 else { return nil }
            let size = Int(entry & 0x7FFF_FFFF)
            guard size > 0 else { return nil }
            references.append(Reference(size: size, duration: UInt32(word(bytes, cursor + 4))))
            cursor += 12
        }
        return SIDXIndex(
            boxStart: boxStart,
            firstSegmentOffset: boxEnd + Int(firstOffset),
            timescale: timescale,
            earliestPresentationTime: timescale > 0 ? Double(earliestTicks) / Double(timescale) : 0,
            references: references
        )
    }

    private static func sidxBoxStart(_ bytes: [UInt8]) -> Int? {
        let tag: [UInt8] = [0x73, 0x69, 0x64, 0x78]
        guard bytes.count >= 8 else { return nil }
        for i in 4...(bytes.count - 4) where Array(bytes[i..<(i + 4)]) == tag {
            return i - 4
        }
        return nil
    }

    private static func word(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        UInt64(bytes[offset]) << 24 | UInt64(bytes[offset + 1]) << 16
            | UInt64(bytes[offset + 2]) << 8 | UInt64(bytes[offset + 3])
    }
}

/// HLS VOD playlist over one fMP4 resource, addressed by byte range.
enum SegmentedHLSPlaylist {
    /// Returns nil when the index cannot describe the resource (no init
    /// section, zero timescale, or fragments running past the resource end).
    static func make(mediaURI: String, index: SIDXIndex, totalBytes: Int64) -> String? {
        guard index.boxStart > 0, index.timescale > 0, !index.references.isEmpty,
              Int64(index.mediaEnd) <= totalBytes,
              !mediaURI.contains("\""), !mediaURI.contains("\n"), !mediaURI.contains("\r")
        else { return nil }
        let timescale = Double(index.timescale)
        let longest = Double(index.references.map(\.duration).max() ?? 0) / timescale
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(max(1, Int(longest.rounded(.up))))",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MAP:URI=\"\(mediaURI)\",BYTERANGE=\"\(index.boxStart)@0\"",
        ]
        var offset = index.firstSegmentOffset
        for reference in index.references {
            lines.append(String(format: "#EXTINF:%.6f,", Double(reference.duration) / timescale))
            lines.append("#EXT-X-BYTERANGE:\(reference.size)@\(offset)")
            lines.append(mediaURI)
            offset += reference.size
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// The parts of an HTTP/1.1 request the loopback proxy needs.
struct LoopbackHTTPRequest: Equatable {
    let method: String
    let path: String
    let rangeHeader: String?

    /// nil until the full header block (terminated by CRLFCRLF) has arrived.
    init?(parsing data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8)
        else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        method = String(requestLine[0])
        path = String(requestLine[1])
        rangeHeader = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { String($0.dropFirst("range:".count)).trimmingCharacters(in: .whitespaces) }
    }

    /// The requested byte range clamped to the resource, at most `cap` bytes.
    /// A missing Range header means the whole resource. Invalid or
    /// unsatisfiable ranges return nil (HTTP 416).
    func byteRange(totalBytes: Int64, cap: Int64) -> Range<Int64>? {
        guard totalBytes > 0 else { return nil }
        guard let rangeHeader else { return 0..<min(totalBytes, cap) }
        guard rangeHeader.lowercased().hasPrefix("bytes="), !rangeHeader.contains(",") else { return nil }
        let spec = rangeHeader.dropFirst("bytes=".count)
        let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let start: Int64
        var endExclusive: Int64
        if bounds[0].isEmpty {
            guard let suffix = Int64(bounds[1]), suffix > 0 else { return nil }
            start = max(0, totalBytes - suffix)
            endExclusive = totalBytes
        } else {
            guard let first = Int64(bounds[0]), first < totalBytes else { return nil }
            start = first
            if bounds[1].isEmpty {
                endExclusive = totalBytes
            } else {
                guard let last = Int64(bounds[1]), last >= first else { return nil }
                endExclusive = min(last + 1, totalBytes)
            }
        }
        endExclusive = min(endExclusive, start + cap)
        return start..<endExclusive
    }
}

enum LoopbackHTTPResponse {
    static func make(status: Int, reason: String, headers: [(String, String)], body: Data) -> Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in headers + [("Content-Length", "\(body.count)"), ("Connection", "close")] {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        return Data(head.utf8) + body
    }
}

/// Serves one playlist and its media byte ranges on 127.0.0.1 for AVPlayer.
/// Paths carry a random token so other local processes cannot guess them.
/// Plain BSD sockets: an NWListener in the app host reset every accepted
/// connection (SO_NECP_LISTENUUID failed), so clients saw -1005.
final class LoopbackSegmentProxy: @unchecked Sendable {
    typealias Fetch = @Sendable (Range<Int64>) async throws -> Data

    // AVPlayer asks for one fragment per request; bound open-ended requests.
    static let maximumResponseBytes: Int64 = 4 * 1024 * 1024

    private let listenFD: Int32
    private let port: UInt16
    private let queue = DispatchQueue(label: "EvanTube.LoopbackSegmentProxy")
    private let token = UUID().uuidString
    private let totalBytes: Int64
    private let fetch: Fetch
    private let lock = NSLock()
    private var playlist = Data()
    private var acceptSource: DispatchSourceRead?
    private var stopped = false

    init(totalBytes: Int64, fetch: @escaping Fetch) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw URLError(.cannotConnectToHost) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard bound == 0, named == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw URLError(.cannotConnectToHost)
        }
        listenFD = fd
        port = UInt16(bigEndian: address.sin_port)
        self.totalBytes = totalBytes
        self.fetch = fetch
    }

    deinit {
        stop()
    }

    var mediaPath: String { "/\(token)/media" }

    /// Starts accepting and returns the playlist URL. `makePlaylist` receives
    /// the media URI to reference.
    func start(makePlaylist: (String) -> String?) async throws -> URL {
        let base = "http://127.0.0.1:\(port)"
        guard let text = makePlaylist(base + mediaPath),
              let url = URL(string: "\(base)/\(token)/index.m3u8")
        else {
            stop()
            throw AudioTransferIntegrityError.invalidIndex
        }
        lock.lock()
        playlist = Data(text.utf8)
        lock.unlock()

        let fd = listenFD
        lock.lock()
        guard !stopped else {
            lock.unlock()
            throw CancellationError()
        }
        // Created under the lock so stop() either sees it or closes fd itself.
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard let self else { close(client); return }
            DispatchQueue.global(qos: .userInitiated).async { self.serve(client) }
        }
        source.setCancelHandler { close(fd) }
        acceptSource = source
        lock.unlock()
        source.resume()
        return url
    }

    /// False after `stop()`, and before `start()` has installed the accept source.
    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !stopped && acceptSource != nil
    }

    func stop() {
        lock.lock()
        let source = acceptSource
        acceptSource = nil
        let closeNow = source == nil && !stopped
        stopped = true
        lock.unlock()
        // A started source closes the socket in its cancel handler.
        source?.cancel()
        if closeNow { close(listenFD) }
    }

    /// Blocking request/response on a worker thread; one request per connection.
    private func serve(_ client: Int32) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        defer { close(client) }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        var request: LoopbackHTTPRequest?
        while request == nil, buffer.count <= 64 * 1024 {
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }
            buffer.append(contentsOf: chunk[0..<count])
            request = LoopbackHTTPRequest(parsing: buffer)
        }
        guard let request else { return }

        let started = Date()
        let response = makeResponse(to: request)
        Log.audio.info("PROXY \(self.port) \(request.method, privacy: .public) \(String(request.path.suffix(12)), privacy: .public) range=\(request.rangeHeader ?? "-", privacy: .public) bytes=\(response.count) in \(Int(Date().timeIntervalSince(started) * 1000))ms")
        response.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let sent = send(client, pointer, remaining, 0)
                guard sent > 0 else { return }
                pointer += sent
                remaining -= sent
            }
        }
        // Half-close, then drain until the client closes so close() cannot
        // turn unread input into a reset that discards the response.
        shutdown(client, SHUT_WR)
        let draining = Date()
        while recv(client, &chunk, chunk.count, 0) > 0 {}
        Log.audio.info("PROXY \(self.port) closed after \(Int(Date().timeIntervalSince(draining) * 1000))ms drain")
    }

    private func makeResponse(to request: LoopbackHTTPRequest) -> Data {
        guard request.method == "GET" || request.method == "HEAD" else {
            return LoopbackHTTPResponse.make(status: 405, reason: "Method Not Allowed", headers: [], body: Data())
        }
        let bodyless = request.method == "HEAD"
        if request.path == "/\(token)/index.m3u8" {
            lock.lock()
            let body = playlist
            lock.unlock()
            return LoopbackHTTPResponse.make(
                status: 200, reason: "OK",
                headers: [("Content-Type", "application/vnd.apple.mpegurl")],
                body: bodyless ? Data() : body
            )
        }
        guard request.path == mediaPath else {
            return LoopbackHTTPResponse.make(status: 404, reason: "Not Found", headers: [], body: Data())
        }
        guard let range = request.byteRange(totalBytes: totalBytes, cap: Self.maximumResponseBytes) else {
            return LoopbackHTTPResponse.make(
                status: 416, reason: "Range Not Satisfiable",
                headers: [("Content-Range", "bytes */\(totalBytes)")], body: Data()
            )
        }
        let headers: [(String, String)] = [
            ("Content-Type", "audio/mp4"),
            ("Accept-Ranges", "bytes"),
            ("Content-Range", "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(totalBytes)"),
        ]
        if bodyless {
            return LoopbackHTTPResponse.make(status: 206, reason: "Partial Content", headers: headers, body: Data())
        }
        // This worker thread waits for the async CDN fetch.
        let result = BlockingResult<Data>()
        let fetch = self.fetch
        Task.detached {
            do { result.finish(.success(try await fetch(range))) } catch { result.finish(.failure(error)) }
        }
        switch result.wait() {
        case .success(let body):
            return LoopbackHTTPResponse.make(status: 206, reason: "Partial Content", headers: headers, body: body)
        case .failure:
            return LoopbackHTTPResponse.make(status: 502, reason: "Bad Gateway", headers: [], body: Data())
        }
    }
}

private final class BlockingResult<Value>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private var result: Result<Value, Error>?

    func finish(_ value: Result<Value, Error>) {
        result = value
        semaphore.signal()
    }

    func wait() -> Result<Value, Error> {
        semaphore.wait()
        return result!
    }
}

/// Fetches validated byte ranges of one CDN resource. The CDN allows only a
/// few ranges per signed URL (~5) before 403, so the URL is refreshed
/// ahead of that limit and on 403/410/429.
actor SegmentedCDNFetcher {
    /// Returns a fresh signed URL. `rejecting` is the URL the CDN refused with
    /// 403/410: an IOS-client URL is cut off ~70 s into the media however often
    /// it is re-signed, so the resolver must move to another source.
    typealias Refresh = @Sendable (_ rejecting: URL?) async throws -> URL

    /// Start the background refresh after this many successful ranges, before
    /// the fifth range is required. The current URL keeps serving until the
    /// new URL is ready.
    static let refreshAheadAfterRanges = 3
    static let rangesPerSignedURL = 5

    private var request: URLRequest
    private var rangesOnCurrentURL = 0
    private var rangeIndex = 0
    private let totalBytes: Int64
    private let session: URLSession
    private let refresh: Refresh
    private var refreshInFlight = false
    private var pendingRefreshURL: URL?
    private var refreshStartedAt: Date?
    private var refreshRangeIndex = 0
    private var cache: [String: Data] = [:]
    private var fragmentRanges: [Range<Int64>] = []
    private var prefetching: Set<String> = []

    init(request: URLRequest, totalBytes: Int64, session: URLSession, refresh: @escaping Refresh) {
        self.request = request
        self.totalBytes = totalBytes
        self.session = session
        self.refresh = refresh
    }

    /// Fragment byte ranges from the sidx, used to fetch the next fragment
    /// while the current one is playing.
    func setFragmentRanges(_ ranges: [Range<Int64>]) {
        fragmentRanges = ranges
    }

    func fetch(_ range: Range<Int64>) async throws -> Data {
        let key = Self.cacheKey(range)
        if let cached = cache[key] {
            schedulePrefetch(after: range)
            return cached
        }
        adoptFinishedRefreshIfReady()
        let data = try await download(range)
        cache[key] = data
        trimCache()
        startRefreshAheadIfNeeded()
        schedulePrefetch(after: range)
        return data
    }

    private func download(_ range: Range<Int64>) async throws -> Data {
        for attempt in 0..<2 {
            let ranged = try YouTubeCDNRangeRequest.applying(range, to: request)
            let (data, response) = try await session.data(for: ranged)
            if let http = response as? HTTPURLResponse,
               [403, 410, 429].contains(http.statusCode), attempt == 0 {
                try await refreshURL(rejecting: http.statusCode == 429 ? nil : request.url)
                continue
            }
            if let http = response as? HTTPURLResponse,
               [403, 410].contains(http.statusCode) {
                // A freshly signed URL for the same client refused the range
                // again. Another signature of that client will do the same.
                throw AudioTransferIntegrityError.rangeCapped
            }
            _ = try AudioTransferIntegrity.validate(
                response: response, receivedBytes: Int64(data.count),
                requestedRange: range, expectedTotal: totalBytes
            )
            rangesOnCurrentURL += 1
            rangeIndex += 1
            return data
        }
        throw AudioTransferIntegrityError.incompleteResource
    }

    private func startRefreshAheadIfNeeded() {
        guard !refreshInFlight, pendingRefreshURL == nil,
              rangesOnCurrentURL >= Self.refreshAheadAfterRanges else { return }
        refreshInFlight = true
        refreshStartedAt = Date()
        refreshRangeIndex = rangeIndex
        let refresh = self.refresh
        PlaybackDiagnostics.shared.recordContinuity(.init(
            phase: .urlRefreshStarted, rangeIndex: refreshRangeIndex
        ))
        Task {
            let result: Result<URL, Error>
            do {
                result = .success(try await refresh(nil))
            } catch {
                result = .failure(error)
            }
            await self.storeBackgroundRefresh(result)
        }
    }

    private func storeBackgroundRefresh(_ result: Result<URL, Error>) {
        refreshInFlight = false
        let started = refreshStartedAt ?? Date()
        refreshStartedAt = nil
        switch result {
        case .success(let url):
            pendingRefreshURL = url
            PlaybackDiagnostics.shared.recordContinuity(.init(
                phase: .urlRefreshEnded,
                rangeIndex: refreshRangeIndex,
                refreshDurationSeconds: Date().timeIntervalSince(started)
            ))
            adoptFinishedRefreshIfReady()
        case .failure:
            // The next range keeps using the current URL. A refusal still
            // performs the blocking refresh that playback already requires.
            PlaybackDiagnostics.shared.recordContinuity(.init(
                phase: .urlRefreshEnded,
                rangeIndex: refreshRangeIndex,
                refreshDurationSeconds: Date().timeIntervalSince(started)
            ))
        }
    }

    /// Swap in a finished refresh without waiting. A refresh that is still
    /// running must not block the range that is about to be downloaded.
    /// The current URL keeps serving after five ranges until the new URL is ready.
    private func adoptFinishedRefreshIfReady() {
        guard rangesOnCurrentURL >= Self.rangesPerSignedURL, let url = pendingRefreshURL else { return }
        request.url = url
        pendingRefreshURL = nil
        rangesOnCurrentURL = 0
    }

    private func refreshURL(rejecting: URL?) async throws {
        if rejecting == nil, let pendingRefreshURL {
            request.url = pendingRefreshURL
            self.pendingRefreshURL = nil
            rangesOnCurrentURL = 0
            return
        }
        let started = Date()
        let index = rangeIndex
        PlaybackDiagnostics.shared.recordContinuity(.init(
            phase: .urlRefreshStarted, rangeIndex: index
        ))
        let url: URL
        do {
            url = try await refresh(rejecting)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // One failed mint must not stall the song. The resolver can still
            // return a fresh VisionOS URL on the immediate retry.
            url = try await refresh(rejecting)
        }
        pendingRefreshURL = nil
        request.url = url
        rangesOnCurrentURL = 0
        PlaybackDiagnostics.shared.recordContinuity(.init(
            phase: .urlRefreshEnded,
            rangeIndex: index,
            refreshDurationSeconds: Date().timeIntervalSince(started)
        ))
    }

    private func schedulePrefetch(after range: Range<Int64>) {
        guard let next = fragmentRanges.first(where: { $0.lowerBound >= range.upperBound }) else { return }
        let key = Self.cacheKey(next)
        guard cache[key] == nil, !prefetching.contains(key) else { return }
        prefetching.insert(key)
        Task { await self.prefetch(next) }
    }

    private func prefetch(_ range: Range<Int64>) async {
        let key = Self.cacheKey(range)
        defer { prefetching.remove(key) }
        guard cache[key] == nil else { return }
        adoptFinishedRefreshIfReady()
        if let data = try? await download(range) {
            cache[key] = data
            trimCache()
            startRefreshAheadIfNeeded()
        }
    }

    private func trimCache() {
        guard cache.count > 8, let oldest = cache.keys.sorted().first else { return }
        cache.removeValue(forKey: oldest)
    }

    private static func cacheKey(_ range: Range<Int64>) -> String {
        "\(range.lowerBound)-\(range.upperBound)"
    }
}
