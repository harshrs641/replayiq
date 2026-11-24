package com.replayiq.android.internal

import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener
import java.net.URLDecoder
import java.net.URLEncoder

/**
 * Always-masked data (recording API v1.2 §4), applied on the device in both data modes: secret
 * header values, card numbers (Luhn) and values of sensitive keys in JSON / form bodies and query
 * strings. A port of the web SDK's `redact.js`; the server applies the same rules again.
 */
internal class Redactor(redactHeaders: Collection<String> = emptyList(), maskBodyKeys: Collection<String> = emptyList()) {
    private val headers: Set<String> = SECRET_HEADERS + redactHeaders.map { it.lowercase() }
    private val keys: Set<String> = SENSITIVE_KEYS + maskBodyKeys.map(::norm)

    fun sensitive(key: String) = norm(key) in keys

    /** Card numbers in [s] → `[redacted]`. Cheap when [s] has fewer than 13 digits. */
    fun cards(s: String): String {
        if (s.length < 13) return s
        var digits = 0
        for (ch in s) if (ch in '0'..'9') { digits++; if (digits >= 13) break }
        if (digits < 13) return s
        return CARD.replace(s) { m ->
            val d = m.value.filter { it in '0'..'9' }
            if (d.length in 13..19 && luhn(d)) REDACTED else m.value
        }
    }

    fun headers(h: Map<String, String>): Map<String, String> {
        val out = LinkedHashMap<String, String>(h.size)
        for ((k, v) in h) {
            val name = k.lowercase()
            out[name] = if (name in headers) REDACTED else cards(v)
        }
        return out
    }

    /** [url] with sensitive query values redacted and card numbers removed. */
    fun url(url: String): String {
        val q = url.indexOf('?')
        if (q < 0) return cards(url)
        val hash = url.indexOf('#', q)
        val query = if (hash >= 0) url.substring(q + 1, hash) else url.substring(q + 1)
        val rest = if (hash >= 0) url.substring(hash) else ""
        return cards(url.substring(0, q + 1) + params(query) + rest)
    }

    /** `a=1&b=2` with sensitive values redacted; keeps the original encoding of the other pairs. */
    fun params(qs: String): String {
        if (qs.isEmpty()) return qs
        return qs.split('&').joinToString("&") { pair ->
            val eq = pair.indexOf('=')
            if (eq < 0) return@joinToString pair
            val k = pair.substring(0, eq)
            val key = try { URLDecoder.decode(k, "UTF-8") } catch (_: Exception) { k }
            if (sensitive(key)) "$k=" + URLEncoder.encode(REDACTED, "UTF-8")
            else {
                val v = pair.substring(eq + 1)
                val dec = try { URLDecoder.decode(v, "UTF-8") } catch (_: Exception) { v }
                val red = cards(dec)
                if (red == dec) pair else "$k=" + URLEncoder.encode(red, "UTF-8")
            }
        }
    }

    /** A request / response / console body: JSON, form or plain text. */
    fun body(text: String, contentType: String? = null): String {
        if (text.isEmpty()) return text
        val t = text.trim()
        if (t.startsWith("{") || t.startsWith("[")) {
            try {
                val v = JSONTokener(t).nextValue()
                if (v is JSONObject || v is JSONArray) return json(v, 0).toString()
            } catch (_: Exception) {
                // Not JSON, or cut off by truncation: redact "key": value pairs textually.
            }
            return cards(jsonPairs(text))
        }
        val ct = contentType?.lowercase().orEmpty()
        if (ct.contains("x-www-form-urlencoded") || (FORM.matches(t) && !t.contains(' '))) return params(t)
        return cards(text)
    }

    /** A JSON value (org.json) with sensitive keys' values and card numbers redacted. */
    fun json(v: Any?, depth: Int = 0): Any? {
        if (depth > 20) return v
        return when (v) {
            is JSONObject -> {
                val out = JSONObject()
                val it = v.keys()
                while (it.hasNext()) {
                    val k = it.next()
                    val value = v.opt(k)
                    out.put(k, if (sensitive(k) && value != null && value != JSONObject.NULL) REDACTED else json(value, depth + 1))
                }
                out
            }
            is JSONArray -> JSONArray().also { a -> for (i in 0 until v.length()) a.put(json(v.opt(i), depth + 1)) }
            is String -> cards(v)
            else -> v
        }
    }

    /** `"key": value` pairs in text that isn't valid JSON (e.g. a truncated body or a log line). */
    fun jsonPairs(s: String): String = JSON_PAIR.replace(s) { m ->
        if (sensitive(m.groupValues[1])) "\"${m.groupValues[1]}\"${m.groupValues[2]}\"$REDACTED\"" else m.value
    }

    /** A free-text console line: card numbers, `"key": value` and `key=value` pairs. */
    fun text(s: String): String {
        var out = s
        if (out.indexOf('"') >= 0 && out.indexOf(':') >= 0) out = jsonPairs(out)
        if (out.indexOf('=') >= 0) out = KV_PAIR.replace(out) { m -> if (sensitive(m.groupValues[1])) "${m.groupValues[1]}=$REDACTED" else m.value }
        return cards(out)
    }

    companion object {
        const val REDACTED = "[redacted]"

        /** The built-in rules only. */
        val DEFAULT: Redactor by lazy { Redactor() }

        private val SECRET_HEADERS = setOf(
            "authorization", "proxy-authorization", "cookie", "set-cookie",
            "x-api-key", "x-auth-token", "x-csrf-token", "x-xsrf-token",
        )

        private val SENSITIVE_KEYS = setOf(
            "password", "passwd", "pwd", "secret", "clientsecret", "token", "accesstoken", "refreshtoken",
            "idtoken", "authtoken", "apikey", "privatekey", "otp", "pin", "cvv", "cvc", "cvv2",
            "cardnumber", "pan", "securitycode", "ssn",
        )

        private val CARD = Regex("""(?<![0-9])[0-9](?:[ -]?[0-9]){12,18}(?![0-9])""")
        private val FORM = Regex("""^[^\s{<]+=.*""", RegexOption.DOT_MATCHES_ALL)
        private val JSON_PAIR = Regex(""""([^"\\]{1,64})"(\s*:\s*)("(?:[^"\\]|\\.)*"|-?[0-9][0-9.eE+-]*|true|false)""")
        private val KV_PAIR = Regex("""\b([A-Za-z][A-Za-z0-9_-]{1,40})=([^\s&,;"']+)""")

        fun norm(k: String): String {
            val sb = StringBuilder(k.length)
            for (ch in k) if (ch != '_' && ch != '-' && !ch.isWhitespace()) sb.append(ch.lowercaseChar())
            return sb.toString()
        }

        fun luhn(d: String): Boolean {
            var sum = 0
            var double = false
            for (i in d.length - 1 downTo 0) {
                var n = d[i] - '0'
                if (double) { n *= 2; if (n > 9) n -= 9 }
                sum += n
                double = !double
            }
            return sum % 10 == 0
        }
    }
}
