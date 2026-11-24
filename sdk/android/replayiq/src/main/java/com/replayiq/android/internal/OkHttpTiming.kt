package com.replayiq.android.internal

import okhttp3.Call
import okhttp3.Connection
import okhttp3.EventListener
import okhttp3.Handshake
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.util.Collections
import java.util.WeakHashMap

/**
 * Network timing (recording API v1.2 §3) from an OkHttp [EventListener]: dns, connect, tls, ttfb
 * and download in ms. The interceptor hands the call's record to its listener, which sends the
 * event when the call ends (after the app read the body), with the timing and the full duration.
 */
internal class OkHttpTiming : EventListener() {
    private var callStart = 0L
    private var dnsStart = 0L; private var dnsEnd = 0L
    private var connectStart = 0L; private var connectEnd = 0L
    private var tlsStart = 0L; private var tlsEnd = 0L
    private var requestSent = 0L
    private var headersStart = 0L; private var headersEnd = 0L
    private var bodyEnd = 0L

    @Volatile private var record: NetworkRecord? = null
    @Volatile private var done = false

    /** Called by the interceptor: send [r] when the call ends. False when the call already ended. */
    fun attach(r: NetworkRecord): Boolean = synchronized(this) {
        if (done) return false
        record = r
        true
    }

    /** The call failed in the interceptor (which records the error itself). */
    fun cancel() = synchronized(this) { done = true; record = null }

    private fun now() = System.nanoTime()
    private fun ms(a: Long, b: Long): Long? = if (a > 0 && b >= a) (b - a) / 1_000_000 else null

    internal fun timing(): Map<String, Long> {
        val t = LinkedHashMap<String, Long>()
        ms(dnsStart, dnsEnd)?.let { t["dns"] = it }
        ms(connectStart, connectEnd)?.let { t["connect"] = it }
        ms(tlsStart, tlsEnd)?.let { t["tls"] = it }
        ms(requestSent, headersStart)?.let { t["ttfb"] = it }
        ms(headersEnd, bodyEnd)?.let { t["download"] = it }
        return t
    }

    private fun finish(error: String?) {
        val r: NetworkRecord
        synchronized(this) {
            if (done) return
            done = true
            r = record ?: return
            record = null
        }
        val total = ms(callStart, now()) ?: r.durationMs
        val out = NetworkRecord(r.method, r.url, r.status, maxOf(total, r.durationMs), r.error ?: error, r.protocol, r.cached,
            r.initiator, r.request, r.response, timing(), r.startedAt)
        Recorder.current?.network(out)
    }

    override fun callStart(call: Call) { callStart = now() }
    override fun dnsStart(call: Call, domainName: String) { dnsStart = now() }
    override fun dnsEnd(call: Call, domainName: String, inetAddressList: List<InetAddress>) { dnsEnd = now() }
    override fun connectStart(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy) { connectStart = now() }
    override fun secureConnectStart(call: Call) { tlsStart = now() }
    override fun secureConnectEnd(call: Call, handshake: Handshake?) { tlsEnd = now() }
    override fun connectEnd(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy, protocol: Protocol?) { connectEnd = now() }
    override fun connectFailed(call: Call, inetSocketAddress: InetSocketAddress, proxy: Proxy, protocol: Protocol?, ioe: IOException) { connectEnd = now() }
    override fun connectionAcquired(call: Call, connection: Connection) {}
    override fun requestHeadersEnd(call: Call, request: Request) { requestSent = now() }
    override fun requestBodyEnd(call: Call, byteCount: Long) { requestSent = now() }
    override fun responseHeadersStart(call: Call) { headersStart = now() }
    override fun responseHeadersEnd(call: Call, response: Response) { headersEnd = now() }
    override fun responseBodyEnd(call: Call, byteCount: Long) { bodyEnd = now() }
    override fun callEnd(call: Call) { finish(null); calls.remove(call) }
    override fun callFailed(call: Call, ioe: IOException) { finish(ioe.message ?: ioe.javaClass.simpleName); calls.remove(call) }
    override fun canceled(call: Call) {}

    companion object {
        private val calls: MutableMap<Call, OkHttpTiming> = Collections.synchronizedMap(WeakHashMap())

        val factory = Factory { call -> OkHttpTiming().also { calls[call] = it } }

        fun forCall(call: Call): OkHttpTiming? = calls[call]

        /**
         * Installs the timing listener on [builder] unless the app set its own (theirs is kept: the
         * requests are still recorded, without timing).
         */
        fun install(builder: OkHttpClient.Builder): Boolean {
            // The builder has no public getter: OkHttp's own (`getEventListenerFactory$okhttp`).
            val getter = builder.javaClass.methods.firstOrNull { it.name.startsWith("getEventListenerFactory") && it.parameterCount == 0 }
            val current = try { getter?.invoke(builder) } catch (_: Throwable) { null }
            if (getter == null || current == null) {
                Log.d("can't read the OkHttp client's EventListener: network timing not recorded")
                return false
            }
            if (current === factory) return true
            if (current != null && !current.javaClass.name.startsWith("okhttp3.")) {
                Log.d("OkHttp client has its own EventListener: network timing not recorded")
                return false
            }
            builder.eventListenerFactory(factory)
            return true
        }
    }
}
