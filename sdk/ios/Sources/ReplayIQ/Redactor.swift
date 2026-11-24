import Foundation

/// Always-masked data (Recording API v1.2 §4), applied on the device in both
/// data modes: secret header values, card numbers (Luhn) and values of
/// sensitive keys in JSON / form bodies and query strings. The server applies
/// the same rules again. Mirrors the web SDK's redact.js.
struct Redactor {
    static let redacted = "[redacted]"

    static let secretHeaders: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "set-cookie",
        "x-api-key", "x-auth-token", "x-csrf-token", "x-xsrf-token",
    ]

    static let sensitiveKeys: Set<String> = [
        "password", "passwd", "pwd", "secret", "clientsecret", "token", "accesstoken", "refreshtoken",
        "idtoken", "authtoken", "apikey", "privatekey", "otp", "pin", "cvv", "cvc", "cvv2",
        "cardnumber", "pan", "securitycode", "ssn",
    ]

    let headerNames: Set<String>
    let keys: Set<String>

    init(redactHeaders: [String] = [], maskBodyKeys: [String] = []) {
        headerNames = Redactor.secretHeaders.union(redactHeaders.map { $0.lowercased() })
        keys = Redactor.sensitiveKeys.union(maskBodyKeys.map(Redactor.norm))
    }

    static func norm(_ k: String) -> String {
        k.lowercased().filter { $0 != "_" && $0 != "-" && !$0.isWhitespace }
    }

    func isSensitive(_ key: String) -> Bool { keys.contains(Redactor.norm(key)) }

    // MARK: - Card numbers

    private static let cardPattern = try! NSRegularExpression(pattern: "\\b\\d(?:[ -]?\\d){12,18}\\b")

    /// Replaces card numbers (13–19 digits, optional spaces/dashes, Luhn-valid).
    func cards(_ s: String) -> String {
        // Cheap pre-check: most strings have nowhere near 13 digits.
        var digits = 0
        for c in s.utf8 where c >= 48 && c <= 57 {
            digits += 1
            if digits >= 13 { break }
        }
        guard digits >= 13 else { return s }
        let ns = s as NSString
        var out = s
        for m in Redactor.cardPattern.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
            let candidate = ns.substring(with: m.range)
            let d = candidate.filter(\.isNumber)
            if (13...19).contains(d.count), Redactor.luhn(d), let r = Range(m.range, in: out) {
                out.replaceSubrange(r, with: Redactor.redacted)
            }
        }
        return out
    }

    static func luhn(_ digits: String) -> Bool {
        var sum = 0
        var double = false
        for c in digits.reversed() {
            guard var n = c.wholeNumberValue else { return false }
            if double { n *= 2; if n > 9 { n -= 9 } }
            sum += n
            double.toggle()
        }
        return sum % 10 == 0
    }

    // MARK: - Structured data

    /// JSON values with sensitive keys' values replaced and card numbers removed.
    func json(_ v: Any, depth: Int = 0) -> Any {
        if depth > 20 { return v }
        if let a = v as? [Any] { return a.map { json($0, depth: depth + 1) } }
        if let d = v as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, val) in d {
                out[k] = isSensitive(k) && !(val is NSNull) ? Redactor.redacted : json(val, depth: depth + 1)
            }
            return out
        }
        if let s = v as? String { return cards(s) }
        return v
    }

    /// `a=1&b=2` with sensitive keys' values replaced.
    func params(_ qs: String) -> String {
        qs.split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawKey = String(parts[0])
            let key = rawKey.removingPercentEncoding ?? rawKey
            guard parts.count == 2 else { return rawKey }
            if isSensitive(key) { return "\(rawKey)=\(Redactor.redacted.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")" }
            let value = String(parts[1])
            let decoded = (value.replacingOccurrences(of: "+", with: " ")).removingPercentEncoding ?? value
            let masked = cards(decoded)
            return masked == decoded ? "\(rawKey)=\(value)"
                : "\(rawKey)=\(masked.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? masked)"
        }.joined(separator: "&")
    }

    func url(_ s: String) -> String {
        guard let q = s.firstIndex(of: "?") else { return cards(s) }
        let fragment = s[q...].firstIndex(of: "#")
        let query = String(s[s.index(after: q)..<(fragment ?? s.endIndex)])
        let rest = fragment.map { String(s[$0...]) } ?? ""
        return cards(String(s[..<q])) + "?" + params(query) + rest
    }

    func headers(_ h: [AnyHashable: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in h {
            let name = "\(k)".lowercased()
            out[name] = headerNames.contains(name) ? Redactor.redacted : cards("\(v)")
        }
        return out
    }

    func body(_ text: String, contentType: String = "") -> String {
        guard !text.isEmpty else { return text }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("{") || t.hasPrefix("["),
           let obj = try? JSONSerialization.jsonObject(with: Data(t.utf8), options: [.fragmentsAllowed]),
           let data = try? JSONSerialization.data(withJSONObject: json(obj), options: [.fragmentsAllowed, .withoutEscapingSlashes]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        if contentType.contains("x-www-form-urlencoded")
            || (t.range(of: "^[^\\s{<]+=", options: .regularExpression) != nil && !t.contains(" ")) {
            return params(t)
        }
        return cards(text)
    }
}
