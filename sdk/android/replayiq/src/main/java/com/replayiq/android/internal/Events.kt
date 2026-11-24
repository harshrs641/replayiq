package com.replayiq.android.internal

import org.json.JSONArray
import org.json.JSONObject

/** Builders for recording API v1 Custom events (type 5). */
internal object Events {
    private const val MAX_TEXT = 2_000
    private const val MAX_STACK = 16_000
    private const val MAX_CONSOLE = 4_000
    private const val MAX_URL = 8_000

    private fun custom(subtype: String, ts: Long) = JSONObject().put("type", 5).put("subtype", subtype).put("timestamp", ts)

    fun screen(ts: Long, widthDp: Int, heightDp: Int, jpegDataUrl: String, keyframe: Boolean): JSONObject =
        custom("screen", ts).put("width", widthDp).put("height", heightDp).put("image", jpegDataUrl).put("keyframe", keyframe)

    fun touch(ts: Long, xDp: Int, yDp: Int, phase: String): JSONObject =
        custom("touch", ts).put("x", xDp).put("y", yDp).put("phase", phase)

    fun navigate(ts: Long, url: String, message: String): JSONObject =
        custom("navigate", ts).put("url", url).put("message", message.take(MAX_TEXT))

    fun click(ts: Long, selector: String): JSONObject = custom("click", ts).put("selector", selector)

    fun rageClick(ts: Long, selector: String, xDp: Int, yDp: Int): JSONObject =
        custom("rage_click", ts).put("selector", selector).put("x", xDp).put("y", yDp)

    fun input(ts: Long, selector: String): JSONObject = custom("input", ts).put("selector", selector)

    /** `debug`, `info`, `log`, `warn` or `error` (v1.2 §2; `trace` / `verbose` → `debug`). */
    fun level(level: String?): String = when (level?.lowercase()) {
        "debug", "trace", "verbose", "v", "d" -> "debug"
        "info", "i" -> "info"
        "warn", "warning", "w" -> "warn"
        "error", "fatal", "assert", "severe", "e", "f", "a" -> "error"
        else -> "log"
    }

    /** `console` (v1.2 §2). Text is redacted with the always-masked rules. */
    fun console(
        ts: Long, level: String, message: String, stack: String?, redact: Redactor = Redactor.DEFAULT,
        args: JSONArray? = null, source: String? = null, logger: String? = null,
    ): JSONObject = custom("console", ts).put("level", level(level)).put("message", redact.text(message.take(MAX_CONSOLE)))
        .apply {
            if (args != null && args.length() > 0) put("args", redact.json(args))
            if (!source.isNullOrEmpty()) put("source", source.take(300))
            if (!logger.isNullOrEmpty()) put("logger", logger.take(200))
            if (!stack.isNullOrEmpty()) put("stack", redact.text(stack.take(MAX_STACK)))
        }

    /** `network` (v1.2 §3) from [r]: URL, headers and bodies redacted; bodies only when [bodies]. */
    fun network(ts: Long, r: NetworkRecord, redact: Redactor, bodies: Boolean, maxBody: Int, keepQuery: Boolean): JSONObject {
        val e = custom("network", ts).put("method", r.method.uppercase())
            .put("url", redact.url(sanitizeUrl(r.url, keepQuery)).take(MAX_URL)).put("status", r.status)
            .put("duration", r.durationMs.coerceAtLeast(0))
        if (!r.error.isNullOrEmpty()) e.put("error", redact.text(r.error.take(1000)))
        r.protocol?.let { e.put("protocol", it) }
        r.cached?.let { e.put("cached", it) }
        r.initiator?.let { e.put("initiator", it) }
        r.request?.let { e.put("request", side(it, redact, bodies, maxBody)) }
        r.response?.let { e.put("response", side(it, redact, bodies, maxBody).apply { it.contentType?.let { ct -> put("content_type", ct) } }) }
        r.timing?.takeIf { it.isNotEmpty() }?.let { t -> e.put("timing", JSONObject().also { o -> t.forEach { (k, v) -> if (v >= 0) o.put(k, v) } }) }
        return e
    }

    private fun side(s: HttpSide, redact: Redactor, bodies: Boolean, maxBody: Int): JSONObject {
        val o = JSONObject().put("headers", JSONObject(redact.headers(s.headers) as Map<*, *>))
        if (s.size >= 0) o.put("size", s.size)
        val body = s.body
        if (bodies && body != null && isText(s.contentType)) {
            val cut = body.length > maxBody
            o.put("body", redact.body(if (cut) body.take(maxBody) else body, s.contentType))
            o.put("truncated", cut || s.truncated)
            if (s.size < 0) o.put("size", body.length)
        }
        return o
    }

    private val TEXT_TYPES = Regex("json|text/|x-www-form-urlencoded|xml|graphql|javascript", RegexOption.IGNORE_CASE)

    /** Text-like content (bodies of other types are never recorded); unknown type counts as text. */
    fun isText(contentType: String?) = contentType.isNullOrEmpty() || TEXT_TYPES.containsMatchIn(contentType)

    fun runtimeError(ts: Long, message: String, stack: String?, filename: String?, line: Int, column: Int): JSONObject =
        custom("js_error", ts).put("message", message.take(MAX_TEXT)).apply {
            if (!stack.isNullOrEmpty()) put("stack", stack.take(MAX_STACK))
            if (!filename.isNullOrEmpty()) put("filename", filename)
            if (line > 0) put("lineno", line)
            if (column > 0) put("colno", column)
        }

    fun jsError(ts: Long, t: Throwable): JSONObject {
        val top = t.stackTrace.firstOrNull()
        val message = "${t.javaClass.name}: ${t.message ?: ""}".trimEnd(' ', ':')
        return custom("js_error", ts).put("message", message.take(MAX_TEXT))
            .put("filename", top?.let { it.fileName ?: it.className } ?: "")
            .put("lineno", (top?.lineNumber ?: 0).coerceAtLeast(0))
            .put("colno", 0)
            .put("stack", android.util.Log.getStackTraceString(t).ifEmpty { t.toString() }.take(MAX_STACK))
    }

    // ---- v1.1 mobile signals (recording API v1.1 §2)

    fun signal(subtype: String, ts: Long): JSONObject = custom(subtype, ts)

    fun gesture(ts: Long, kind: String, selector: String?, xDp: Float, yDp: Float, dxDp: Float = 0f, dyDp: Float = 0f, scale: Float = 0f): JSONObject =
        custom("gesture", ts).put("kind", kind).apply { selector?.let { put("selector", it) } }
            .put("x", DomNode.r1(xDp)).put("y", DomNode.r1(yDp))
            .apply { if (dxDp != 0f || dyDp != 0f) put("dx", DomNode.r1(dxDp)).put("dy", DomNode.r1(dyDp)) }
            .apply { if (scale > 0f) put("scale", DomNode.r2(scale)) }

    fun focus(ts: Long, focused: Boolean, selector: String): JSONObject = custom(if (focused) "focus" else "blur", ts).put("selector", selector)

    fun scroll(ts: Long, selector: String, xDp: Float, yDp: Float): JSONObject =
        custom("scroll", ts).put("selector", selector).put("x", DomNode.r1(xDp)).put("y", DomNode.r1(yDp))

    /** Strips the query/fragment (unless kept) so tokens in URLs aren't recorded. */
    fun sanitizeUrl(url: String, keepQuery: Boolean): String {
        if (keepQuery) return url
        val cut = url.indexOfAny(charArrayOf('?', '#'))
        return if (cut >= 0) url.substring(0, cut) else url
    }
}
