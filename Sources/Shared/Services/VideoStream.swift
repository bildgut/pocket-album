import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Streamt Videos für `AVPlayer` über eine eigene `URLSession`, damit sowohl
/// Weiterleitungsschutz (``SichereWeiterleitung``) als auch Zertifikat-Pinning
/// (``ServerTrust``) greifen — `AVURLAsset` allein leitet sonst Header bei 3xx weiter
/// und lehnt selbstsignierte Server-Zertifikate ab.
final class VideoStream: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {

    /// Eigenes URL-Schema, bei dem `AVFoundation` den `AVAssetResourceLoader` fragt.
    static let scheme = "immich-stream"
    static let queue = DispatchQueue(label: "com.ralksta.immichmac.video-stream")

    private nonisolated(unsafe) static var keptKey: UInt8 = 0

    /// Erzeugt ein `AVURLAsset`, dessen Byte-Ranges über ``VideoStream`` geladen werden.
    static func asset(url source: URL, headers: [String: String] = [:]) -> AVURLAsset {
        asset(url: source, headers: headers, streamSession: .shared)
    }

    /// Testbare Variante mit injizierbarer ``StreamSession``.
    static func asset(
        url source: URL,
        headers: [String: String] = [:],
        streamSession: StreamSession
    ) -> AVURLAsset {
        var address = URLComponents(url: source, resolvingAgainstBaseURL: false)
        address?.scheme = scheme
        let asset = AVURLAsset(url: address?.url ?? source)
        let stream = VideoStream(source: source, headers: headers, streamSession: streamSession)
        asset.resourceLoader.setDelegate(stream, queue: queue)
        // `AVAssetResourceLoader` hält seinen Delegaten nur schwach — Lebensdauer an das Asset binden.
        objc_setAssociatedObject(asset, &keptKey, stream, .OBJC_ASSOCIATION_RETAIN)
        return asset
    }

    private let source: URL
    private let headers: [String: String]
    private let streamSession: StreamSession
    private let loadsLock = NSLock()
    private var loads: [ObjectIdentifier: URLSessionDataTask] = [:]

    private init(source: URL, headers: [String: String], streamSession: StreamSession) {
        self.source = source
        self.headers = headers
        self.streamSession = streamSession
    }

    deinit {
        loadsLock.lock()
        let active = Array(loads.values)
        loads.removeAll()
        loadsLock.unlock()
        for task in active {
            task.cancel()
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let (offset, length) = Self.range(of: loadingRequest)
        var request = URLRequest(url: source)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let end = length.map { String(offset + $0 - 1) } ?? ""
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")

        let task = streamSession.session.dataTask(with: request)
        let key = ObjectIdentifier(loadingRequest)

        loadsLock.lock()
        loads[key] = task
        loadsLock.unlock()

        let load = Load(request: loadingRequest, offset: offset, length: length) { [weak self] in
            guard let self else { return }
            self.loadsLock.lock()
            self.loads[key] = nil
            self.loadsLock.unlock()
        }
        streamSession.start(task, load)
        task.resume()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        loadsLock.lock()
        let task = loads.removeValue(forKey: key)
        loadsLock.unlock()
        task?.cancel()
    }

    // MARK: - Range & Header-Parsing

    /// Berechnet Start-Offset und angeforderte Byte-Anzahl eines Loading-Requests.
    /// Reine Metadaten-Anfragen ohne `dataRequest` fragen nur die ersten 2 Bytes an.
    static func range(of loading: AVAssetResourceLoadingRequest) -> (offset: Int64, length: Int64?) {
        guard let data = loading.dataRequest else { return (0, 2) }
        return range(
            requestedOffset: data.requestedOffset,
            currentOffset: data.currentOffset,
            requestedLength: data.requestedLength,
            requestsAllDataToEndOfResource: data.requestsAllDataToEndOfResource
        )
    }

    static func range(
        requestedOffset: Int64,
        currentOffset: Int64,
        requestedLength: Int,
        requestsAllDataToEndOfResource: Bool
    ) -> (offset: Int64, length: Int64?) {
        let offset = max(currentOffset, requestedOffset)
        if requestsAllDataToEndOfResource {
            return (offset, nil)
        }
        let consumed = max(0, offset - requestedOffset)
        return (offset, max(1, Int64(requestedLength) - consumed))
    }

    /// Liest die Gesamtgröße aus `Content-Range` (z. B. `bytes 0-1/12345`).
    static func totalLength(from response: HTTPURLResponse) -> Int64? {
        totalLength(contentRange: response.value(forHTTPHeaderField: "Content-Range"))
    }

    static func totalLength(contentRange: String?) -> Int64? {
        guard let last = contentRange?.split(separator: "/").last else { return nil }
        return Int64(last.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Schneidet einen Daten-Chunk für 200-Fallback (`skip`) und angeforderte Länge (`remaining`) zu.
    static func sliceChunk(
        _ data: Data,
        skip: Int64,
        remaining: Int64?
    ) -> (output: Data, nextSkip: Int64, nextRemaining: Int64?) {
        var bytes = data[...]
        var nextSkip = skip
        if nextSkip > 0 {
            let dropped = min(Int64(bytes.count), nextSkip)
            bytes = bytes.dropFirst(Int(dropped))
            nextSkip -= dropped
        }
        if let remaining, Int64(bytes.count) > remaining {
            bytes = bytes.prefix(Int(max(0, remaining)))
        }
        let output = Data(bytes)
        let nextRemaining = remaining.map { $0 - Int64(output.count) }
        return (output, nextSkip, nextRemaining)
    }

    /// Laufende Task-Anzahl (für Tests).
    var activeLoadCount: Int {
        loadsLock.lock()
        defer { loadsLock.unlock() }
        return loads.count
    }
}

// MARK: - Interner Transfer & Session

private final class Load {
    let request: AVAssetResourceLoadingRequest
    let offset: Int64
    var remaining: Int64?
    var skip: Int64 = 0
    let ended: () -> Void

    init(request: AVAssetResourceLoadingRequest, offset: Int64, length: Int64?, ended: @escaping () -> Void) {
        self.request = request
        self.offset = offset
        self.remaining = length
        self.ended = ended
    }
}

/// Gemeinsame Streaming-Session mit Redirect- und Server-Trust-Kontrolle.
final class StreamSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = StreamSession()

    private(set) var session: URLSession!
    private let loadsLock = NSLock()
    private var loads: [Int: Load] = [:]

    convenience override init() {
        self.init(sessionConfiguration: .default)
    }

    init(sessionConfiguration: URLSessionConfiguration) {
        super.init()
        let configuration = sessionConfiguration.copy() as! URLSessionConfiguration
        // Byte-Ranges gehen direkt an AVFoundation, kein HTTP-Cache nötig.
        configuration.urlCache = nil
        let queue = OperationQueue()
        queue.underlyingQueue = VideoStream.queue
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    fileprivate func start(_ task: URLSessionTask, _ load: Load) {
        loadsLock.lock()
        loads[task.taskIdentifier] = load
        loadsLock.unlock()
    }

    private func load(for taskIdentifier: Int) -> Load? {
        loadsLock.lock()
        defer { loadsLock.unlock() }
        return loads[taskIdentifier]
    }

    private func removeLoad(for taskIdentifier: Int) -> Load? {
        loadsLock.lock()
        defer { loadsLock.unlock() }
        return loads.removeValue(forKey: taskIdentifier)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        SichereWeiterleitung.shared.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: request,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        ServerTrust.answer(challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        ServerTrust.answer(challenge)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let load = load(for: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let error: APIError = status == 401 ? .apiKeyRejected : .httpError(status)
            finish(dataTask, error: error)
            completionHandler(.cancel)
            return
        }
        let whole = http.statusCode == 200
        if whole {
            load.skip = load.offset
        }
        if let information = load.request.contentInformationRequest {
            information.contentType = http.mimeType.flatMap { UTType(mimeType: $0)?.identifier }
                ?? UTType.mpeg4Movie.identifier
            information.contentLength = VideoStream.totalLength(from: http)
                ?? (whole ? max(0, http.expectedContentLength) : 0)
            information.isByteRangeAccessSupported = !whole
                || (http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") ?? false)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let load = load(for: dataTask.taskIdentifier) else { return }
        let sliced = VideoStream.sliceChunk(data, skip: load.skip, remaining: load.remaining)
        load.skip = sliced.nextSkip
        if !sliced.output.isEmpty {
            load.request.dataRequest?.respond(with: sliced.output)
        }
        if let nextRemaining = sliced.nextRemaining {
            load.remaining = nextRemaining
            if nextRemaining <= 0 {
                finish(dataTask, error: nil)
                dataTask.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let urlError = error as? URLError, urlError.code == .cancelled {
            removeLoad(for: task.taskIdentifier)?.ended()
            return
        }
        finish(task, error: error)
    }

    private func finish(_ task: URLSessionTask, error: Error?) {
        guard let load = removeLoad(for: task.taskIdentifier) else { return }
        if let error {
            load.request.finishLoading(with: error)
        } else {
            load.request.finishLoading()
        }
        load.ended()
    }
}
