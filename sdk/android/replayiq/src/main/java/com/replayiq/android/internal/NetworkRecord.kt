package com.replayiq.android.internal

/** One side of an HTTP exchange as captured (before redaction). [size] -1 when unknown. */
internal class HttpSide(
    val headers: Map<String, String>,
    val body: String?,
    val size: Long,
    val truncated: Boolean,
    val contentType: String?,
)

/** One HTTP request as captured (before redaction), for the `network` event (v1.2 §3). */
internal class NetworkRecord(
    val method: String,
    val url: String,
    val status: Int,
    val durationMs: Long,
    val error: String? = null,
    val protocol: String? = null,
    val cached: Boolean? = null,
    val initiator: String? = null,
    val request: HttpSide? = null,
    val response: HttpSide? = null,
    /** ms: dns, connect, tls, ttfb, download. */
    val timing: Map<String, Long>? = null,
    /** When the request started (epoch ms); 0 = now. */
    val startedAt: Long = 0,
)
