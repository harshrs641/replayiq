package com.replayiq.android

import com.replayiq.android.internal.Events
import com.replayiq.android.internal.HttpSide
import com.replayiq.android.internal.NetworkRecord
import com.replayiq.android.internal.OkHttpTiming
import com.replayiq.android.internal.Recorder
import okhttp3.Headers
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okio.Buffer
import java.io.IOException
import java.nio.charset.Charset

/**
 * Records every request made through an OkHttp client as a `network` event (recording API v1.2 §3):
 * method, full URL, status, duration, protocol, cache use, request / response headers and text
 * bodies (read with `peekBody`: the app's body is never consumed), sizes. Secret headers, card
 * numbers and sensitive keys are redacted on the device. With [ReplayIQ.okHttp] the client also
 * reports timing (dns, connect, tls, ttfb, download).
 *
 * ```kotlin
 * val client = ReplayIQ.okHttp(OkHttpClient.Builder()).build()
 * // or, without timing:
 * val client = OkHttpClient.Builder().addInterceptor(ReplayIQOkHttpInterceptor()).build()
 * ```
 *
 * OkHttp is an optional dependency of the SDK: add `com.squareup.okhttp3:okhttp` (4.x or 5.x) yourself.
 */
class ReplayIQOkHttpInterceptor : Interceptor {
    @Throws(IOException::class)
    override fun intercept(chain: Interceptor.Chain): Response {
        val request = chain.request()
        val rec = Recorder.current
        val url = request.url.toString()
        if (rec == null || !rec.options.captureNetwork || rec.ignoresUrl(url)) return chain.proceed(request)

        val startedAt = System.currentTimeMillis()
        val start = System.nanoTime()
        val bodies = rec.options.captureNetworkBodies
        val max = rec.options.maxBodyBytes
        val timing = try { OkHttpTiming.forCall(chain.call()) } catch (_: Throwable) { null }
        val req = try { requestSide(request, bodies, max) } catch (_: Throwable) { null }

        val response = try {
            chain.proceed(request)
        } catch (e: IOException) {
            timing?.cancel()
            rec.network(NetworkRecord(request.method, url, 0, elapsed(start), e.message ?: e.javaClass.simpleName,
                initiator = "okhttp", request = req, startedAt = startedAt))
            throw e
        }

        try {
            val record = NetworkRecord(
                request.method, url, response.code, elapsed(start), null,
                protocol = protocol(response.protocol),
                cached = response.cacheResponse != null && response.networkResponse == null,
                initiator = "okhttp",
                request = req,
                response = responseSide(response, bodies, max),
                startedAt = startedAt,
            )
            // With timing, the event is sent when the call ends (after the body was read).
            if (timing == null || !timing.attach(record)) rec.network(record)
        } catch (t: Throwable) {
            com.replayiq.android.internal.Log.d("network record failed: $t")
        }
        return response
    }

    private fun elapsed(startNs: Long) = (System.nanoTime() - startNs) / 1_000_000

    private fun headers(h: Headers): LinkedHashMap<String, String> {
        val out = LinkedHashMap<String, String>()
        for (i in 0 until h.size) {
            val k = h.name(i).lowercase()
            out[k] = out[k]?.let { it + ", " + h.value(i) } ?: h.value(i)
        }
        return out
    }

    private fun requestSide(request: Request, bodies: Boolean, max: Int): HttpSide {
        val h = headers(request.headers)
        val body = request.body
        val ct = body?.contentType()?.toString() ?: h["content-type"]
        if (ct != null && "content-type" !in h) h["content-type"] = ct
        val size = try { body?.contentLength() ?: 0L } catch (_: IOException) { -1L }
        var text: String? = null
        var truncated = false
        if (bodies && body != null && Events.isText(ct) && !body.isDuplex() && !body.isOneShot() && size <= MAX_COPY) {
            val buf = Buffer()
            body.writeTo(buf)
            truncated = buf.size > max
            text = buf.readString(minOf(buf.size, max.toLong()), charset(ct))
        }
        return HttpSide(h, text, size, truncated, ct)
    }

    private fun responseSide(response: Response, bodies: Boolean, max: Int): HttpSide {
        val h = headers(response.headers)
        val body = response.body
        val ct = body?.contentType()?.toString() ?: h["content-type"]
        var size = body?.contentLength() ?: -1L
        if (size < 0) size = h["content-length"]?.toLongOrNull() ?: -1L
        var text: String? = null
        var truncated = false
        val encoding = h["content-encoding"]
        if (bodies && body != null && ct != null && Events.isText(ct) && response.code != 101 && response.code != 204 &&
            response.code != 304 && !ct.contains("event-stream") && (encoding == null || encoding.equals("identity", true))) {
            // A copy of at most max + 1 bytes; the app reads the original.
            val bytes = response.peekBody(max.toLong() + 1).bytes()
            truncated = bytes.size > max
            text = String(bytes, 0, minOf(bytes.size, max), charset(ct))
            if (size < 0 && !truncated) size = bytes.size.toLong()
        }
        return HttpSide(h, text, size, truncated, ct)
    }

    private fun charset(ct: String?): Charset = try {
        ct?.toMediaTypeOrNull()?.charset() ?: Charsets.UTF_8
    } catch (_: Throwable) { Charsets.UTF_8 }

    private fun protocol(p: Protocol): String = when (p.toString()) {
        "h2_prior_knowledge", "h2" -> "h2"
        "quic", "h3" -> "h3"
        else -> p.toString()
    }

    private companion object {
        /** Request bodies larger than this are never copied (only their size is recorded). */
        const val MAX_COPY = 1024L * 1024
    }
}
