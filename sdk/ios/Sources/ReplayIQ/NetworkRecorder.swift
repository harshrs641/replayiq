import Foundation

private var uploadBodyKey: UInt8 = 0

/// `network` events (Recording API v1.2 §3) for the app's URLSession
/// requests: URLProtocol registration (URLSession.shared) plus the default
/// and ephemeral configurations, data and upload tasks. Records the full URL,
/// headers, text bodies (truncated), sizes, protocol, cache use and
/// `URLSessionTaskMetrics` timing, with the always-masked rules applied.
enum NetworkRecorder {
    struct Config {
        var ignoredHosts: Set<String> = []
        var ignoreUrls: [String] = []
        var endpoint: URL?
        var includeQuery = true
        var captureBodies = true
        var maxBodyBytes = 65_536
        var redactor = Redactor()
    }

    static let config = Locked(Config())
    /// Tests: receives events instead of the recorder (and enables capture).
    static let sink = Locked<(([String: Any]) -> Void)?>(nil)
    static var capturing: Bool { Recorder.shared?.isRecording == true || sink.get != nil }
    private static var installed = false
    /// The SDK's own upload routes on the ingest endpoint, never recorded.
    static let ownRoutes = ["/api/v1/sessions", "/api/v1/events", "/api/v1/assets"]

    static func install(options: ReplayIQOptions, endpoint: URL?, redactor: Redactor) {
        config.set(Config(ignoredHosts: Set(options.networkIgnoredHosts.map { $0.lowercased() }),
                          ignoreUrls: options.network.ignoreUrls, endpoint: endpoint,
                          includeQuery: options.networkIncludeQuery, captureBodies: options.capture.networkBodies,
                          maxBodyBytes: max(0, options.network.maxBodyBytes), redactor: redactor))
        installHooks()
    }

    static func installHooks() {
        guard !installed else { return }
        installed = true
        URLProtocol.registerClass(ReplayIQURLProtocol.self)
        riqSwizzleClass(URLSessionConfiguration.self, #selector(getter: URLSessionConfiguration.default),
                        #selector(getter: URLSessionConfiguration.riq_default))
        riqSwizzleClass(URLSessionConfiguration.self, #selector(getter: URLSessionConfiguration.ephemeral),
                        #selector(getter: URLSessionConfiguration.riq_ephemeral))
        // Upload tasks keep their body outside the request: remember it on the
        // task so the protocol can send (and record) it.
        let cls: AnyClass = type(of: URLSession.shared)
        riqSwizzle(cls, #selector(URLSession.uploadTask(with:from:) as (URLSession) -> (URLRequest, Data) -> URLSessionUploadTask),
                   #selector(URLSession.riq_uploadTask(with:from:)))
        riqSwizzle(cls, #selector(URLSession.uploadTask(with:from:completionHandler:) as (URLSession) -> (URLRequest, Data?, @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask),
                   #selector(URLSession.riq_uploadTask(with:from:completionHandler:)))
        riqSwizzle(cls, #selector(URLSession.uploadTask(with:fromFile:) as (URLSession) -> (URLRequest, URL) -> URLSessionUploadTask),
                   #selector(URLSession.riq_uploadTask(with:fromFile:)))
        riqSwizzle(cls, #selector(URLSession.uploadTask(with:fromFile:completionHandler:) as (URLSession) -> (URLRequest, URL, @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask),
                   #selector(URLSession.riq_uploadTask(with:fromFile:completionHandler:)))
    }

    static func uploadBody(of task: URLSessionTask) -> Any? {
        objc_getAssociatedObject(task, &uploadBodyKey)
    }

    static func setUploadBody(_ body: Any?, on task: URLSessionTask) {
        objc_setAssociatedObject(task, &uploadBodyKey, body, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    // MARK: - Filtering

    static func shouldRecord(_ request: URLRequest) -> Bool {
        guard let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        let c = config.get
        if let host = url.host?.lowercased(), c.ignoredHosts.contains(host) { return false }
        let s = url.absoluteString
        if c.ignoreUrls.contains(where: { !$0.isEmpty && s.hasPrefix($0) }) { return false }
        if isOwnUpload(url) { return false }
        return true
    }

    static func isOwnUpload(_ url: URL) -> Bool {
        guard let own = config.get.endpoint, url.host?.lowercased() == own.host?.lowercased(),
              (url.port ?? defaultPort(url)) == (own.port ?? defaultPort(own)) else { return false }
        return ownRoutes.contains { url.path.hasPrefix($0) }
    }

    private static func defaultPort(_ url: URL) -> Int { url.scheme?.lowercased() == "https" ? 443 : 80 }

    // MARK: - Event fields

    /// The URL as recorded: no credentials or fragment; the query string with
    /// sensitive values masked (or dropped when `networkIncludeQuery` is off).
    static func displayURL(_ url: URL?) -> String {
        guard let url else { return "" }
        let c = config.get
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return c.redactor.url(url.absoluteString) }
        comps.user = nil
        comps.password = nil
        comps.fragment = nil
        if !c.includeQuery { comps.query = nil }
        return c.redactor.url(comps.string ?? url.absoluteString)
    }

    static func isTextual(_ contentType: String) -> Bool {
        let t = contentType.lowercased()
        if t.contains("multipart") { return false }
        return t.hasPrefix("text/") || t.contains("json") || t.contains("xml") || t.contains("x-www-form-urlencoded")
            || t.contains("graphql") || t.contains("javascript")
    }

    /// `request` / `response` object: headers, text body (truncated), size.
    static func part(headers: [AnyHashable: Any]?, body: Data?, size: Int?, contentType: String?, response: Bool) -> [String: Any] {
        let c = config.get
        var p: [String: Any] = ["headers": c.redactor.headers(headers ?? [:])]
        let total = size ?? body?.count ?? 0
        p["size"] = total
        var truncated = false
        if c.captureBodies, let body, !body.isEmpty, isTextual(contentType ?? guessType(body)) {
            var slice = body.prefix(c.maxBodyBytes)
            truncated = total > slice.count || body.count > slice.count
            // Don't cut a UTF-8 sequence in half (drop up to 3 trailing bytes).
            var text = String(data: slice, encoding: .utf8)
            var dropped = 0
            while text == nil, truncated, dropped < 3, !slice.isEmpty {
                slice = slice.dropLast()
                dropped += 1
                text = String(data: slice, encoding: .utf8)
            }
            if let text {
                // A truncated body can't be parsed as JSON: still mask cards and keys line by line.
                p["body"] = c.redactor.body(text, contentType: contentType ?? "")
            }
        }
        p["truncated"] = truncated
        if response, let contentType, !contentType.isEmpty { p["content_type"] = contentType }
        return p
    }

    /// Guesses JSON / form bodies sent without a Content-Type.
    private static func guessType(_ d: Data) -> String {
        guard let first = d.first(where: { $0 != 0x20 && $0 != 0x0a && $0 != 0x0d && $0 != 0x09 }) else { return "" }
        if first == UInt8(ascii: "{") || first == UInt8(ascii: "[") { return "application/json" }
        return ""
    }

    /// Timing (ms), protocol and cache use from the task's metrics.
    static func timing(_ metrics: URLSessionTaskMetrics?) -> (timing: [String: Int64]?, proto: String?, cached: Bool) {
        guard let t = metrics?.transactionMetrics.last else { return (nil, nil, false) }
        func ms(_ a: Date?, _ b: Date?) -> Int64? {
            guard let a, let b else { return nil }
            return max(0, Int64((b.timeIntervalSince(a) * 1000).rounded()))
        }
        var out: [String: Int64] = [:]
        out["dns"] = ms(t.domainLookupStartDate, t.domainLookupEndDate)
        out["connect"] = ms(t.connectStartDate, t.connectEndDate)
        out["tls"] = ms(t.secureConnectionStartDate, t.secureConnectionEndDate)
        out["ttfb"] = ms(t.requestStartDate, t.responseStartDate)
        out["download"] = ms(t.responseStartDate, t.responseEndDate)
        return (out.isEmpty ? nil : out, t.networkProtocolName, t.resourceFetchType == .localCache)
    }

    static func event(method: String, url: URL?, status: Int, duration: Int64, error: String?,
                      request: [String: Any], response: [String: Any]?, metrics: URLSessionTaskMetrics?) -> [String: Any] {
        var e: [String: Any] = [
            "type": 5, "subtype": "network", "timestamp": RIQ.now(),
            "method": method, "url": displayURL(url), "status": status, "duration": duration,
            "initiator": "urlsession", "request": request,
        ]
        if let response { e["response"] = response }
        if let error, !error.isEmpty { e["error"] = config.get.redactor.cards(error) }
        let m = timing(metrics)
        if let t = m.timing { e["timing"] = t }
        if let p = m.proto { e["protocol"] = p }
        e["cached"] = m.cached
        return e
    }

    static func emit(_ e: [String: Any]) {
        if let sink = sink.get { sink(e); return }
        Recorder.shared?.record(e, bytes: (try? JSONSerialization.data(withJSONObject: e).count) ?? 400)
        Recorder.shared?.activity() // the response may change the UI
    }

    /// `ReplayIQ.recordNetwork(...)`: a request made outside URLSession.
    static func recordManual(method: String, url: String, status: Int, duration: TimeInterval,
                             requestHeaders: [String: String]?, requestBody: String?,
                             responseHeaders: [String: String]?, responseBody: String?,
                             error: String?, timing: [String: NSNumber]?) {
        guard capturing else { return }
        func ctype(_ h: [String: String]?) -> String? {
            h?.first { $0.key.lowercased() == "content-type" }?.value
        }
        let reqType = ctype(requestHeaders) ?? (requestBody.map { guessType(Data($0.utf8)) } ?? "")
        let request = part(headers: requestHeaders, body: requestBody.map { Data($0.utf8) }, size: nil,
                           contentType: reqType, response: false)
        let response = part(headers: responseHeaders, body: responseBody.map { Data($0.utf8) }, size: nil,
                            contentType: ctype(responseHeaders) ?? "", response: true)
        var e = event(method: method.uppercased(), url: URL(string: url), status: status,
                      duration: Int64((duration * 1000).rounded()), error: error,
                      request: request, response: response, metrics: nil)
        if URL(string: url) == nil { e["url"] = config.get.redactor.url(url) }
        e["initiator"] = "manual"
        e.removeValue(forKey: "cached")
        if let timing, !timing.isEmpty { e["timing"] = timing.mapValues { $0.int64Value } }
        emit(e)
    }
}

extension URLSessionConfiguration {
    @objc class var riq_default: URLSessionConfiguration {
        let c = self.riq_default // the original getter
        c.protocolClasses = ReplayIQURLProtocol.prepend(c.protocolClasses)
        return c
    }

    @objc class var riq_ephemeral: URLSessionConfiguration {
        let c = self.riq_ephemeral
        c.protocolClasses = ReplayIQURLProtocol.prepend(c.protocolClasses)
        return c
    }
}

extension URLSession {
    @objc func riq_uploadTask(with request: URLRequest, from data: Data) -> URLSessionUploadTask {
        let t = riq_uploadTask(with: request, from: data) // the original
        NetworkRecorder.setUploadBody(data, on: t)
        return t
    }

    @objc func riq_uploadTask(with request: URLRequest, from data: Data?,
                              completionHandler: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask {
        let t = riq_uploadTask(with: request, from: data, completionHandler: completionHandler)
        NetworkRecorder.setUploadBody(data ?? Data(), on: t)
        return t
    }

    @objc func riq_uploadTask(with request: URLRequest, fromFile file: URL) -> URLSessionUploadTask {
        let t = riq_uploadTask(with: request, fromFile: file)
        NetworkRecorder.setUploadBody(file, on: t)
        return t
    }

    @objc func riq_uploadTask(with request: URLRequest, fromFile file: URL,
                              completionHandler: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionUploadTask {
        let t = riq_uploadTask(with: request, fromFile: file, completionHandler: completionHandler)
        NetworkRecorder.setUploadBody(file, on: t)
        return t
    }
}

/// Records one request by running it on an inner session and relaying the
/// response, data and completion to the original loader. Install it on a
/// configuration with `ReplayIQ.urlSessionConfiguration(_:)`.
@objc(ReplayIQURLProtocol)
public final class ReplayIQURLProtocol: URLProtocol {
    static let handledKey = "io.replayiq.handled"
    /// Request bodies larger than this are forwarded but not read into memory.
    static let maxBufferedBody = 10 * 1024 * 1024

    static func prepend(_ classes: [AnyClass]?) -> [AnyClass] {
        var list = (classes ?? []).filter { $0 != ReplayIQURLProtocol.self }
        list.insert(ReplayIQURLProtocol.self, at: 0)
        return list
    }

    private static let inner: InnerSession = InnerSession()

    private var innerTask: URLSessionDataTask?
    private var start = Date()
    private var finished = false
    private let lock = NSLock()
    // Inner-session queue only.
    fileprivate var requestBody: Data?
    fileprivate var requestSize: Int?
    fileprivate var responseData = Data()
    fileprivate var responseSize = 0
    fileprivate var metrics: URLSessionTaskMetrics?

    override public class func canInit(with request: URLRequest) -> Bool {
        guard NetworkRecorder.capturing,
              URLProtocol.property(forKey: handledKey, in: request) == nil else { return false }
        return NetworkRecorder.shouldRecord(request)
    }

    override public class func canInit(with task: URLSessionTask) -> Bool {
        if task is URLSessionStreamTask || task is URLSessionWebSocketTask { return false }
        // Upload tasks only when we know their body (streamed uploads: no).
        if task is URLSessionUploadTask, NetworkRecorder.uploadBody(of: task) == nil { return false }
        guard let r = task.currentRequest ?? task.originalRequest else { return false }
        return canInit(with: r)
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override public func startLoading() {
        guard let m = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else { return }
        URLProtocol.setProperty(true, forKey: ReplayIQURLProtocol.handledKey, in: m)
        // The body: an upload task's data/file, the request's body or its stream.
        if let t = task, let up = NetworkRecorder.uploadBody(of: t) {
            if let d = up as? Data {
                m.httpBody = d
                requestBody = d
            } else if let file = up as? URL {
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                requestSize = size
                if size <= ReplayIQURLProtocol.maxBufferedBody, let d = try? Data(contentsOf: file) {
                    m.httpBody = d
                    requestBody = d
                } else {
                    m.httpBodyStream = InputStream(url: file)
                }
            }
        } else if let body = request.httpBody {
            requestBody = body
        } else if let stream = request.httpBodyStream {
            // Bodies set on data tasks arrive here as streams: read them once
            // and forward the bytes. Very large ones are forwarded unread.
            let declared = request.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init)
            if (declared ?? 0) <= ReplayIQURLProtocol.maxBufferedBody, let d = ReplayIQURLProtocol.read(stream) {
                m.httpBodyStream = nil
                m.httpBody = d
                requestBody = d
            } else {
                requestSize = declared
            }
        }
        start = Date()
        innerTask = ReplayIQURLProtocol.inner.start(m as URLRequest, for: self)
    }

    /// Reads a body stream into memory (nil on a read error).
    static func read(_ stream: InputStream) -> Data? {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n < 0 { return nil }
            if n == 0 { break }
            data.append(buf, count: n)
        }
        return data
    }

    override public func stopLoading() {
        innerTask?.cancel()
        lock.lock()
        let done = finished
        finished = true
        lock.unlock()
        if !done { record(response: nil, error: "cancelled") }
    }

    private func record(response: URLResponse?, error: String?) {
        let http = response as? HTTPURLResponse
        let reqHeaders = request.allHTTPHeaderFields ?? [:]
        let reqType = reqHeaders.first { $0.key.lowercased() == "content-type" }?.value
        let reqSize = requestSize ?? requestBody?.count
            ?? reqHeaders.first { $0.key.lowercased() == "content-length" }.flatMap { Int($0.value) } ?? 0
        let req = NetworkRecorder.part(headers: reqHeaders, body: requestBody, size: reqSize, contentType: reqType, response: false)
        var resp: [String: Any]?
        if let http {
            resp = NetworkRecorder.part(headers: http.allHeaderFields, body: responseData, size: responseSize,
                                        contentType: http.value(forHTTPHeaderField: "Content-Type"), response: true)
        }
        let e = NetworkRecorder.event(method: request.httpMethod ?? "GET", url: request.url, status: http?.statusCode ?? 0,
                                      duration: Int64(Date().timeIntervalSince(start) * 1000), error: error,
                                      request: req, response: resp, metrics: metrics)
        NetworkRecorder.emit(e)
    }

    fileprivate func complete(response: URLResponse?, error: Error?) {
        lock.lock()
        let done = finished
        finished = true
        lock.unlock()
        if !done {
            record(response: response, error: (response == nil || error != nil) ? error.map { ($0 as NSError).localizedDescription } : nil)
        }
        if let error { client?.urlProtocol(self, didFailWithError: error) } else { client?.urlProtocolDidFinishLoading(self) }
    }

    /// One shared session for every intercepted request.
    fileprivate final class InnerSession: NSObject, URLSessionDataDelegate {
        private var session: URLSession!
        private let owners = Locked<[Int: ReplayIQURLProtocol]>([:])

        override init() {
            super.init()
            let config = URLSessionConfiguration.default
            config.protocolClasses = (config.protocolClasses ?? []).filter { $0 != ReplayIQURLProtocol.self }
            let q = OperationQueue()
            q.maxConcurrentOperationCount = 1
            q.name = "io.replayiq.network"
            session = URLSession(configuration: config, delegate: self, delegateQueue: q)
        }

        func start(_ request: URLRequest, for owner: ReplayIQURLProtocol) -> URLSessionDataTask {
            let t = session.dataTask(with: request)
            owners.mutate { $0[t.taskIdentifier] = owner }
            t.resume()
            return t
        }

        private func owner(_ t: URLSessionTask) -> ReplayIQURLProtocol? { owners.get[t.taskIdentifier] }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let o = owner(dataTask) {
                o.client?.urlProtocol(o, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard let o = owner(dataTask) else { return }
            o.responseSize += data.count
            let keep = NetworkRecorder.config.get.maxBodyBytes + 4 - o.responseData.count
            if keep > 0 { o.responseData.append(data.prefix(keep)) }
            o.client?.urlProtocol(o, didLoad: data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            owner(task)?.metrics = metrics
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let o = owners.mutate { $0.removeValue(forKey: task.taskIdentifier) }
            o?.complete(response: task.response, error: error)
        }
    }
}
