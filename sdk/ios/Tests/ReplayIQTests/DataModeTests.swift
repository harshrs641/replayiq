import UIKit
import XCTest
@testable import ReplayIQ

/// Recording API v1.2: always-masked rules, console and network capture,
/// raw vs masked payloads.
final class RedactorTests: XCTestCase {
    let r = Redactor(redactHeaders: ["X-Tenant-Secret"], maskBodyKeys: ["dob"])

    func testCardNumbersNeedLuhn() {
        XCTAssertEqual(r.cards("card 4242 4242 4242 4242 ok"), "card [redacted] ok")
        XCTAssertEqual(r.cards("4111-1111-1111-1111"), "[redacted]")
        XCTAssertEqual(r.cards("order 1234567890123 shipped"), "order 1234567890123 shipped", "fails Luhn")
        XCTAssertEqual(r.cards("short 4242"), "short 4242")
    }

    func testHeaders() {
        let h = r.headers(["Authorization": "Bearer abc", "Cookie": "a=b", "X-Tenant-Secret": "s",
                           "Content-Type": "application/json", "X-Card": "4242424242424242"])
        XCTAssertEqual(h["authorization"], "[redacted]")
        XCTAssertEqual(h["cookie"], "[redacted]")
        XCTAssertEqual(h["x-tenant-secret"], "[redacted]")
        XCTAssertEqual(h["content-type"], "application/json")
        XCTAssertEqual(h["x-card"], "[redacted]")
    }

    func testJSONBodies() throws {
        let body = #"{"amount":65,"card_number":"4242424242424242","CVV":"123","user":{"Access-Token":"t","dob":"1990"},"note":"pay 4242 4242 4242 4242","items":[{"password":"x"}],"missing":null}"#
        let out = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r.body(body).utf8)) as? [String: Any])
        XCTAssertEqual(out["amount"] as? Int, 65)
        XCTAssertEqual(out["card_number"] as? String, "[redacted]")
        XCTAssertEqual(out["CVV"] as? String, "[redacted]")
        XCTAssertEqual((out["user"] as? [String: Any])?["Access-Token"] as? String, "[redacted]")
        XCTAssertEqual((out["user"] as? [String: Any])?["dob"] as? String, "[redacted]", "maskBodyKeys")
        XCTAssertEqual(out["note"] as? String, "pay [redacted]")
        XCTAssertEqual(((out["items"] as? [[String: Any]])?.first)?["password"] as? String, "[redacted]")
        XCTAssertTrue(out["missing"] is NSNull)
    }

    func testFormBodiesQueriesAndText() {
        XCTAssertEqual(r.body("user=jane&password=hunter2&pan=4242424242424242", contentType: "application/x-www-form-urlencoded"),
                       "user=jane&password=%5Bredacted%5D&pan=%5Bredacted%5D")
        XCTAssertEqual(r.url("https://a.com/pay?api_key=k&order=42&card=4242424242424242#x"),
                       "https://a.com/pay?api_key=%5Bredacted%5D&order=42&card=%5Bredacted%5D#x")
        XCTAssertEqual(r.body("plain text with 4242 4242 4242 4242", contentType: "text/plain"), "plain text with [redacted]")
    }
}

final class ConsoleCaptureTests: XCTestCase {
    func testStreamTapPassesThroughAndSplitsLines() throws {
        // Stand-in for stdout: a descriptor whose output we can read back.
        var sink: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&sink), 0)
        let fd = dup(sink[1])
        let lines = Locked<[String]>([])
        let tap = try XCTUnwrap(StreamTap(fd: fd) { line in lines.mutate { $0.append(line) } })
        _ = "hello\nwor".withCString { write(fd, $0, 9) }
        _ = "ld\n".withCString { write(fd, $0, 3) }
        // Pass-through: everything reaches the original target, unchanged.
        var got = Data()
        var buf = [UInt8](repeating: 0, count: 64)
        let deadline = Date().addingTimeInterval(3)
        while got.count < 12, Date() < deadline {
            let n = read(sink[0], &buf, buf.count)
            if n > 0 { got.append(buf, count: n) }
        }
        XCTAssertEqual(String(decoding: got, as: UTF8.self), "hello\nworld\n")
        let wait = Date().addingTimeInterval(2)
        while lines.get.count < 2, Date() < wait { usleep(10_000) }
        XCTAssertEqual(lines.get, ["hello", "world"])
        tap.restore()
    }

    func testRealStdoutStillReachesTheConsole() throws {
        // Tap the process's real stdout for a moment: print() output must be
        // captured and still written to the original stdout.
        let lines = Locked<[String]>([])
        let tap = try XCTUnwrap(StreamTap(fd: STDOUT_FILENO) { line in lines.mutate { $0.append(line) } })
        setvbuf(stdout, nil, _IOLBF, 0)
        print("riq-test-line 42")
        fflush(stdout)
        let wait = Date().addingTimeInterval(2)
        while !lines.get.contains("riq-test-line 42"), Date() < wait { usleep(10_000) }
        tap.restore()
        XCTAssertTrue(lines.get.contains("riq-test-line 42"))
    }

    func testNSLogPrefixIsParsed() {
        let p = ConsoleRecorder.parse("2026-11-20 12:01:02.123456+0530 ReplayIQExample[123:4567ab] Checkout loaded", stream: "stderr")
        XCTAssertEqual(p.message, "Checkout loaded")
        XCTAssertEqual(p.logger, "NSLog")
        XCTAssertEqual(ConsoleRecorder.parse("plain", stream: "stdout").logger, "print")
        // NSLog on iOS 26 prints no time zone.
        XCTAssertEqual(ConsoleRecorder.parse("2026-11-20 20:21:26.346 ReplayIQExample[32163:47488039] demo: NSLog line 42",
                                             stream: "stderr").message, "demo: NSLog line 42")
    }

    func testStdioCaptureIsRateLimited() {
        let t0: TimeInterval = 1_000_000
        var kept = 0
        for i in 0..<200 where ConsoleRecorder.admit(now: t0 + Double(i) * 0.001).keep { kept += 1 }
        XCTAssertEqual(kept, ConsoleRecorder.maxLinesPerSecond)
        // The next second keeps lines again and reports what was dropped.
        let next = ConsoleRecorder.admit(now: t0 + 1.5)
        XCTAssertTrue(next.keep)
        XCTAssertEqual(next.droppedBefore, 200 - ConsoleRecorder.maxLinesPerSecond)
    }

    func testConsoleArgsAreRedactedAndCapped() throws {
        let r = Redactor()
        let args = try XCTUnwrap(Recorder.consoleArgs([["cart": 3, "token": "abc", "card": "4242424242424242"]], redactor: r))
        let first = try XCTUnwrap(args.first as? [String: Any])
        XCTAssertEqual(first["cart"] as? Int, 3)
        XCTAssertEqual(first["token"] as? String, "[redacted]")
        XCTAssertEqual(first["card"] as? String, "[redacted]")
        let big = try XCTUnwrap(Recorder.consoleArgs([String(repeating: "x", count: 20_000)], redactor: r))
        XCTAssertLessThanOrEqual((big.first as? String)?.utf8.count ?? 0, 8200)
        XCTAssertEqual(ConsoleRecorder.level(.fault), "error")
        XCTAssertEqual(ConsoleRecorder.level(.notice), "log")
    }
}

final class NetworkCaptureTests: XCTestCase {
    override func tearDown() {
        NetworkRecorder.sink.set(nil)
        NetworkRecorder.config.set(NetworkRecorder.Config())
    }

    func testPartTruncatesAndSkipsBinary() throws {
        NetworkRecorder.config.set(NetworkRecorder.Config(maxBodyBytes: 10))
        let p = NetworkRecorder.part(headers: ["Content-Type": "application/json"], body: Data("{\"a\":\"0123456789\"}".utf8),
                                     size: nil, contentType: "application/json", response: true)
        XCTAssertEqual(p["truncated"] as? Bool, true)
        XCTAssertEqual((p["body"] as? String)?.count, 10)
        XCTAssertEqual(p["size"] as? Int, 18)
        XCTAssertEqual(p["content_type"] as? String, "application/json")
        let bin = NetworkRecorder.part(headers: [:], body: Data([0xFF, 0xD8, 0xFF]), size: nil, contentType: "image/jpeg", response: true)
        XCTAssertNil(bin["body"])
        XCTAssertEqual(bin["size"] as? Int, 3)
        NetworkRecorder.config.set(NetworkRecorder.Config(captureBodies: false))
        XCTAssertNil(NetworkRecorder.part(headers: [:], body: Data("{}".utf8), size: nil, contentType: "application/json", response: false)["body"])
    }

    /// A real request through the protocol to the local stack (skipped when
    /// it isn't running): headers, bodies, sizes, timing, protocol, uploads.
    func testRealRequestsAreRecordedInFull() throws {
        let probe = expectation(description: "probe")
        var up = false
        URLSession(configuration: .ephemeral).dataTask(with: URL(string: "http://localhost:8080/health")!) { _, r, _ in
            up = (r as? HTTPURLResponse) != nil
            probe.fulfill()
        }.resume()
        wait(for: [probe], timeout: 5)
        try XCTSkipUnless(up, "local stack (./dev.sh up) not running")

        NetworkRecorder.installHooks()
        let events = Locked<[[String: Any]]>([])
        NetworkRecorder.sink.set { e in events.mutate { $0.append(e) } }
        let session = URLSession(configuration: ReplayIQ.urlSessionConfiguration(URLSessionConfiguration.ephemeral))

        // A data task with a JSON body (secrets inside) and a secret header.
        var req = URLRequest(url: URL(string: "http://localhost:8080/api/v1/events?token=abc&order=42")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer verify", forHTTPHeaderField: "Authorization")
        req.httpBody = Data(#"{"password":"hunter2","card":"4242 4242 4242 4242","amount":65}"#.utf8)
        let done = expectation(description: "data task")
        var appStatus = 0
        session.dataTask(with: req) { _, r, _ in
            appStatus = (r as? HTTPURLResponse)?.statusCode ?? 0
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)

        // An upload task: its body lives outside the request.
        var upReq = URLRequest(url: URL(string: "http://localhost:8080/api/v1/sessions")!)
        upReq.httpMethod = "POST"
        upReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let uploaded = expectation(description: "upload task")
        session.uploadTask(with: upReq, from: Data(#"{"api_key":"k","x":1}"#.utf8)) { _, _, _ in uploaded.fulfill() }.resume()
        wait(for: [uploaded], timeout: 10)

        let wait = Date().addingTimeInterval(3)
        while events.get.count < 2, Date() < wait { usleep(20_000) }
        let all = events.get
        let e = try XCTUnwrap(all.first { ($0["url"] as? String)?.contains("/api/v1/events") == true })
        XCTAssertEqual(e["method"] as? String, "POST")
        XCTAssertEqual(e["url"] as? String, "http://localhost:8080/api/v1/events?token=%5Bredacted%5D&order=42")
        XCTAssertEqual(e["status"] as? Int, appStatus, "the app saw the same response")
        XCTAssertEqual(e["initiator"] as? String, "urlsession")
        XCTAssertNotNil(e["protocol"] as? String)
        XCTAssertNotNil(e["cached"] as? Bool)
        let request = try XCTUnwrap(e["request"] as? [String: Any])
        XCTAssertEqual((request["headers"] as? [String: String])?["authorization"], "[redacted]")
        let reqBody = try XCTUnwrap(request["body"] as? String)
        XCTAssertFalse(reqBody.contains("hunter2"))
        XCTAssertFalse(reqBody.contains("4242"))
        XCTAssertTrue(reqBody.contains("65"))
        XCTAssertEqual(request["size"] as? Int, req.httpBody?.count)
        let response = try XCTUnwrap(e["response"] as? [String: Any])
        XCTAssertNotNil(response["headers"] as? [String: String])
        XCTAssertGreaterThan(response["size"] as? Int ?? 0, 0)
        XCTAssertNotNil(response["body"] as? String, "JSON error body captured")
        let timing = try XCTUnwrap(e["timing"] as? [String: Int64])
        XCTAssertNotNil(timing["ttfb"])
        XCTAssertNotNil(timing["download"])

        let u = try XCTUnwrap(all.first { ($0["url"] as? String)?.contains("/api/v1/sessions") == true })
        let ub = try XCTUnwrap((u["request"] as? [String: Any])?["body"] as? String)
        XCTAssertTrue(ub.contains("[redacted]"), "upload body recorded and masked: \(ub)")
        XCTAssertFalse(ub.contains("\"k\""))
    }

    func testManualRecordNetwork() throws {
        let events = Locked<[[String: Any]]>([])
        NetworkRecorder.sink.set { e in events.mutate { $0.append(e) } }
        ReplayIQ.recordNetwork(method: "post", url: "https://api.acme.com/pay?order=42&cvv=123", status: 502, duration: 1.9,
                               requestHeaders: ["Authorization": "x", "Content-Type": "application/json"],
                               requestBody: #"{"amount":65,"card":"4242424242424242"}"#,
                               responseHeaders: ["Content-Type": "application/json"], responseBody: #"{"error":"gateway"}"#,
                               error: nil, timing: ["ttfb": 1820])
        let e = try XCTUnwrap(events.get.first)
        XCTAssertEqual(e["method"] as? String, "POST")
        XCTAssertEqual(e["url"] as? String, "https://api.acme.com/pay?order=42&cvv=%5Bredacted%5D")
        XCTAssertEqual(e["duration"] as? Int64, 1900)
        XCTAssertEqual(e["initiator"] as? String, "manual")
        XCTAssertEqual((e["timing"] as? [String: Int64])?["ttfb"], 1820)
        XCTAssertEqual(((e["request"] as? [String: Any])?["headers"] as? [String: String])?["authorization"], "[redacted]")
        let sent = try XCTUnwrap(((e["request"] as? [String: Any])?["body"] as? String).flatMap {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        })
        XCTAssertEqual(sent["amount"] as? Int, 65)
        XCTAssertEqual(sent["card"] as? String, "[redacted]")
        XCTAssertEqual((e["response"] as? [String: Any])?["body"] as? String, #"{"error":"gateway"}"#)
    }
}

final class DataModeTests: XCTestCase {
    func options(_ mode: ReplayIQDataMode) -> ReplayIQOptions {
        let o = ReplayIQOptions()
        o.dataMode = mode
        return o
    }

    func all(_ n: DomNode) -> [DomNode] { [n] + n.children.flatMap(all) }

    func window() -> UIWindow {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let field = UITextField(frame: CGRect(x: 10, y: 10, width: 200, height: 40))
        field.text = "Jane Appleseed"
        w.addSubview(field)
        let secure = UITextField(frame: CGRect(x: 10, y: 60, width: 200, height: 40))
        secure.isSecureTextEntry = true
        secure.text = "hunter2"
        w.addSubview(secure)
        let card = UIView(frame: CGRect(x: 10, y: 120, width: 300, height: 80))
        card.replayIQMasked = true
        let l = UILabel(frame: CGRect(x: 0, y: 0, width: 300, height: 20))
        l.text = "Member #88-1234"
        card.addSubview(l)
        w.addSubview(card)
        return w
    }

    func testMaskedModeSendsNoValuesOrMaskedContent() {
        let nodes = all(DomWalker(options: options(.masked)).walk(window()).root)
        XCTAssertTrue(nodes.filter { $0.kind == .input }.allSatisfy { $0.input?.value == nil })
        XCTAssertTrue(nodes.contains { $0.kind == .mask })
        XCTAssertFalse(nodes.contains { $0.text?.value.contains("Member") == true })
        XCTAssertFalse(nodes.contains { $0.masked })
    }

    func testRawModeSendsValuesAndFlagsMaskedContent() throws {
        let nodes = all(DomWalker(options: options(.raw)).walk(window()).root)
        let inputs = nodes.filter { $0.kind == .input }
        XCTAssertEqual(inputs.first { $0.input?.type != "password" }?.input?.value, "Jane Appleseed")
        let secure = try XCTUnwrap(inputs.first { $0.input?.type == "password" })
        XCTAssertNil(secure.input?.value, "secure fields: never a value")
        XCTAssertNil(secure.input?.length, "secure fields: never a length")
        XCTAssertFalse(nodes.contains { $0.kind == .mask })
        let flagged = try XCTUnwrap(nodes.first { $0.masked })
        XCTAssertTrue(all(flagged).contains { $0.text?.value == "Member #88-1234" }, "content sent under the flag")
    }

    func testMaskPredicateWorksInBothModes() {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let v = UIView(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        v.accessibilityIdentifier = "rn-mask"
        let l = UILabel(frame: v.bounds)
        l.text = "secret"
        v.addSubview(l)
        w.addSubview(v)
        ReplayIQ.maskPredicate = { $0.accessibilityIdentifier == "rn-mask" }
        defer { ReplayIQ.maskPredicate = nil }
        XCTAssertTrue(all(DomWalker(options: options(.masked)).walk(w).root).contains { $0.kind == .mask })
        XCTAssertTrue(all(DomWalker(options: options(.raw)).walk(w).root).contains { $0.masked })
    }

    func testBatchesCarryDataMode() throws {
        for mode in [ReplayIQDataMode.masked, .raw] {
            var s = SessionState.new(key: "k", now: 0, sampleRate: 1, random: { 0 })
            let body = try XCTUnwrap(Recorder.encodeBatches([["type": 5, "timestamp": Int64(1)]], custom: [], session: &s,
                                                            options: options(mode)).first)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(obj["data_mode"] as? String, mode == .raw ? "raw" : "masked")
            XCTAssertEqual(obj["device_masked"] as? Bool, mode == .masked ? true : nil)
        }
    }

    func testScreenshotMasksSplitSecureFromOthers() {
        let w = window()
        let split = Masking.splitRects(in: w, maskTextInputs: true, maskAllText: false)
        XCTAssertEqual(split.always.count, 1, "the secure field is painted in every mode")
        XCTAssertEqual(split.masked.count, 2, "the plain field and the masked view become mask_rects in raw mode")
        XCTAssertEqual(ScreenRecorder.rectsJSON([CGRect(x: 1.04, y: 2, width: 3, height: 4)]), [[1, 2, 3, 4]])
    }

    func testOptionsDefaults() {
        let o = ReplayIQOptions()
        XCTAssertEqual(o.dataMode, .masked)
        XCTAssertTrue(o.capture.replay && o.capture.console && o.capture.network && o.capture.networkBodies)
        XCTAssertEqual(o.network.maxBodyBytes, 65_536)
        o.captureScreens = false
        XCTAssertFalse(o.capture.replay, "legacy flag forwards to capture.replay")
    }
}
