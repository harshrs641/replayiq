import Foundation
import OSLog

/// Automatic console capture (Recording API v1.2 §2): `print` / `NSLog`
/// (the app's stdout and stderr, redirected through a pipe and passed on
/// unchanged to where they went before) and the app's own `os_log` /
/// `Logger` entries (OSLogStore, this process, polled).
enum ConsoleRecorder {
    private static var installed = false
    private static var taps: [StreamTap] = []
    private static var poller: AnyObject?

    static func install(options: ReplayIQOptions) {
        guard !installed else { return }
        installed = true
        let out = StreamTap(fd: STDOUT_FILENO) { line in ConsoleRecorder.capture(line, stream: "stdout") }
        let err = StreamTap(fd: STDERR_FILENO) { line in ConsoleRecorder.capture(line, stream: "stderr") }
        taps = [out, err].compactMap { $0 }
        // A pipe makes stdio fully buffered: keep print() output line by line.
        setvbuf(stdout, nil, _IOLBF, 0)
        if #available(iOS 15.0, *) {
            poller = OSLogPoller()
        }
    }

    private static let nslogPrefix = try! NSRegularExpression(
        pattern: "^\\d{4}-\\d\\d-\\d\\d \\d\\d:\\d\\d:\\d\\d\\.\\d+(?:[+-]\\d{4})? [^\\[]+\\[\\d+:[0-9a-fA-F]+\\] ")

    /// Lines kept per second from stdout/stderr. A run launched from Xcode
    /// (or under XCTest) mirrors system logging to stderr, which can be
    /// thousands of lines a second; past this they are counted, not sent.
    static let maxLinesPerSecond = 50
    private static let rateLock = NSLock()
    private static var windowStart: TimeInterval = 0
    private static var windowCount = 0
    private static var dropped = 0

    /// Whether to keep a line now, and how many were dropped before it.
    static func admit(now: TimeInterval) -> (keep: Bool, droppedBefore: Int) {
        rateLock.lock(); defer { rateLock.unlock() }
        var before = 0
        if now - windowStart >= 1 {
            before = dropped
            dropped = 0
            windowStart = now
            windowCount = 0
        }
        guard windowCount < maxLinesPerSecond else { dropped += 1; return (false, before) }
        windowCount += 1
        return (true, before)
    }

    /// One line from stdout/stderr.
    static func capture(_ raw: String, stream: String) {
        let line = raw.trimmingCharacters(in: .newlines)
        guard !line.isEmpty, !line.contains("[ReplayIQ]"), let r = Recorder.shared, r.isRecording else { return }
        let a = admit(now: ProcessInfo.processInfo.systemUptime)
        if a.droppedBefore > 0 {
            r.recordConsole(level: "warn", message: "[ReplayIQ] \(a.droppedBefore) console lines not recorded (over \(maxLinesPerSecond)/s)",
                            args: nil, source: nil, logger: "replayiq", stack: nil)
        }
        guard a.keep else { return }
        let p = parse(line, stream: stream)
        r.recordConsole(level: "log", message: p.message, args: nil, source: nil, logger: p.logger, stack: nil)
    }

    /// The message and logger of a stdout/stderr line: NSLog's date/process
    /// prefix is removed (logger "NSLog"); other lines are "print" / "stderr".
    static func parse(_ line: String, stream: String) -> (message: String, logger: String) {
        let ns = line as NSString
        if let m = nslogPrefix.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
            return (ns.substring(from: m.range.upperBound), "NSLog")
        }
        return (line, stream == "stdout" ? "print" : "stderr")
    }

    static func level(_ l: OSLogEntryLog.Level) -> String {
        switch l {
        case .debug: return "debug"
        case .info: return "info"
        case .notice: return "log"
        case .error, .fault: return "error"
        default: return "log"
        }
    }
}

/// Redirects a file descriptor through a pipe: every byte is written on to
/// the descriptor's previous target (never swallowed) and complete lines go
/// to `onLine`. The reader is a dedicated thread that never stops, so the
/// app can't block on a full pipe.
final class StreamTap {
    let fd: Int32
    private let original: Int32
    private let readEnd: Int32
    private let onLine: (String) -> Void
    private var pending = Data()

    /// Nil if the descriptor can't be redirected.
    init?(fd: Int32, onLine: @escaping (String) -> Void) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        let saved = dup(fd)
        guard saved >= 0, dup2(fds[1], fd) >= 0 else {
            close(fds[0]); close(fds[1])
            if saved >= 0 { close(saved) }
            return nil
        }
        close(fds[1])
        self.fd = fd
        original = saved
        readEnd = fds[0]
        self.onLine = onLine
        let t = Thread { [unowned self] in self.loop() }
        t.name = "io.replayiq.console"
        t.qualityOfService = .utility
        t.start()
    }

    /// Puts the descriptor back (tests).
    func restore() {
        dup2(original, fd)
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = read(readEnd, &buf, buf.count)
            if n < 0 { if errno == EINTR { continue } else { return } }
            if n == 0 { return } // every writer closed
            // Pass through first.
            var off = 0
            while off < n {
                let w = buf.withUnsafeBufferPointer { write(original, $0.baseAddress! + off, n - off) }
                if w <= 0 { if errno == EINTR { continue } else { break } }
                off += w
            }
            pending.append(buf, count: n)
            while let nl = pending.firstIndex(of: 0x0A) {
                let lineData = pending[pending.startIndex..<nl]
                pending.removeSubrange(pending.startIndex...nl)
                emit(lineData)
            }
            if pending.count > 4000 { // a very long line without a newline
                emit(pending)
                pending.removeAll()
            }
        }
    }

    private func emit(_ d: Data) {
        let s = String(decoding: d, as: UTF8.self)
        if !s.isEmpty { onLine(s) }
    }
}

/// Polls the app's own unified-log entries (os_log / Logger with a
/// subsystem) every few seconds. NSLog and print arrive through StreamTap.
@available(iOS 15.0, *)
final class OSLogPoller {
    private let store: OSLogStore?
    private var last = Date()
    private let q = DispatchQueue(label: "io.replayiq.oslog", qos: .utility)
    private var timer: DispatchSourceTimer?
    static let interval: TimeInterval = 5

    init() {
        store = try? OSLogStore(scope: .currentProcessIdentifier)
        guard store != nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + OSLogPoller.interval, repeating: OSLogPoller.interval, leeway: .seconds(1))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    func poll() {
        guard let store, let r = Recorder.shared, r.isRecording else { last = Date(); return }
        let since = last
        let predicate = NSPredicate(format: "subsystem != '' AND NOT (subsystem BEGINSWITH 'com.apple.')")
        guard let entries = try? store.getEntries(at: store.position(date: since), matching: predicate) else { return }
        for case let e as OSLogEntryLog in entries where e.date > since {
            last = max(last, e.date)
            // NSLog (no subsystem) already arrives through stderr; Apple's
            // own frameworks log under com.apple.*.
            if e.subsystem.isEmpty || e.subsystem.hasPrefix("com.apple.") { continue }
            let logger = e.category.isEmpty ? e.subsystem : "\(e.subsystem)/\(e.category)"
            r.recordConsole(level: ConsoleRecorder.level(e.level), message: e.composedMessage, args: nil,
                            source: e.sender, logger: logger, stack: nil,
                            timestamp: Int64((e.date.timeIntervalSince1970 * 1000).rounded()))
        }
    }
}
