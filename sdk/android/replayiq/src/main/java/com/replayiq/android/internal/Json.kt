package com.replayiq.android.internal

import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

internal object Json {
    private val iso = ThreadLocal.withInitial {
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
    }

    fun iso8601(ms: Long): String = iso.get()!!.format(Date(ms))

    /** Converts app-supplied values to JSON-safe ones (strings, numbers, booleans, maps, lists). */
    fun value(v: Any?): Any = when (v) {
        null -> JSONObject.NULL
        is String, is Boolean, is Int, is Long, is Double, is Float, is Short, is Byte -> v
        is Number -> v.toDouble()
        is Map<*, *> -> JSONObject().also { o -> v.forEach { (k, x) -> if (k != null) o.put(k.toString(), value(x)) } }
        is Iterable<*> -> JSONArray().also { a -> v.forEach { a.put(value(it)) } }
        is Array<*> -> JSONArray().also { a -> v.forEach { a.put(value(it)) } }
        else -> v.toString()
    }

    /**
     * Console `args` (v1.2 §2): [data] as JSON values, depth ≤ 4, cyclic values as `[circular]`,
     * ≤ 8 KB in all (else one truncated string). A list / array becomes several args.
     */
    fun args(data: Any?): JSONArray? {
        if (data == null) return null
        val seen = java.util.IdentityHashMap<Any, Boolean>()
        fun conv(v: Any?, depth: Int): Any = when (v) {
            null -> JSONObject.NULL
            is String -> if (v.length > 2000) v.take(2000) + "…" else v
            is Boolean, is Int, is Long, is Short, is Byte -> v
            is Double -> if (v.isNaN() || v.isInfinite()) v.toString() else v
            is Float -> if (v.isNaN() || v.isInfinite()) v.toString() else v.toDouble()
            is Number -> v.toDouble()
            is Throwable -> JSONObject().put("name", v.javaClass.name).put("message", v.message ?: "")
                .put("stack", android.util.Log.getStackTraceString(v).take(2000))
            is JSONObject, is JSONArray -> v
            else -> when {
                seen.containsKey(v) -> "[circular]"
                v is Map<*, *> -> if (depth >= 4) "[object]" else {
                    seen[v] = true
                    JSONObject().also { o -> v.entries.take(50).forEach { (k, x) -> if (k != null) o.put(k.toString(), conv(x, depth + 1)) } }
                }
                v is Iterable<*> -> if (depth >= 4) "[array]" else {
                    seen[v] = true
                    JSONArray().also { a -> v.take(50).forEach { a.put(conv(it, depth + 1)) } }
                }
                v is Array<*> -> if (depth >= 4) "[array ${v.size}]" else {
                    seen[v] = true
                    JSONArray().also { a -> v.take(50).forEach { a.put(conv(it, depth + 1)) } }
                }
                else -> v.toString()
            }
        }
        val out = when (data) {
            is Iterable<*> -> JSONArray().also { a -> data.take(50).forEach { a.put(conv(it, 1)) } }
            is Array<*> -> JSONArray().also { a -> data.take(50).forEach { a.put(conv(it, 1)) } }
            else -> JSONArray().put(conv(data, 0))
        }
        val s = out.toString()
        return if (s.length > 8192) JSONArray().put(s.take(8192) + "…") else out
    }
}
