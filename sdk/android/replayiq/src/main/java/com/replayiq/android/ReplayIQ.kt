package com.replayiq.android

import android.app.Application
import android.content.Context
import android.view.View
import com.replayiq.android.internal.Log
import com.replayiq.android.internal.Recorder

/**
 * ReplayIQ session replay for Android.
 *
 * ```kotlin
 * class App : Application() {
 *     override fun onCreate() {
 *         super.onCreate()
 *         ReplayIQ.start(this, "<ingest key>")   // replay, console and network, data masked on the device
 *     }
 * }
 * ```
 *
 * The endpoint comes from `<meta-data android:name="com.replayiq.endpoint" android:value="https://…"/>`
 * in the manifest, or pass it: `ReplayIQ.start(this, key, "https://ingest.example.com", options)`.
 *
 * Every method is static for Java (`ReplayIQ.start(...)`), safe to call from any thread and
 * never throws: SDK failures are caught and only logged when [ReplayIQOptions.debug] is on.
 */
object ReplayIQ {
    /** `replayiq-android/<semver>`, sent as `sdk`. */
    const val SDK_NAME = "replayiq-android"

    @JvmStatic
    val sdkVersion: String
        get() = BuildConfig.SDK_VERSION

    /**
     * Start recording. Call once, from `Application.onCreate()` (calls after the first are ignored).
     *
     * @param context any context; the application context is kept.
     * @param key the project's ingest key (for now: the project id).
     * @param endpoint ingest base URL, e.g. `https://ingest.replayiq.example` (the emulator reaches
     *   a local stack at `http://10.0.2.2:8080`).
     */
    @JvmStatic
    @JvmOverloads
    fun start(context: Context, key: String, endpoint: String, options: ReplayIQOptions = ReplayIQOptions()) = safe {
        val app = context.applicationContext as? Application
            ?: error("ReplayIQ.start needs an Application context")
        Recorder.start(app, key, endpoint, options, context as? android.app.Activity)
    }

    /**
     * Start recording with the endpoint from the manifest (`com.replayiq.endpoint` meta-data, else
     * [DEFAULT_ENDPOINT]): the whole setup is `ReplayIQ.start(this, "<ingest key>")`.
     */
    @JvmStatic
    @JvmOverloads
    fun start(context: Context, key: String, options: ReplayIQOptions = ReplayIQOptions()) =
        start(context, key, manifestEndpoint(context) ?: DEFAULT_ENDPOINT, options)

    /** Ingest endpoint used when none is passed or set in the manifest. */
    const val DEFAULT_ENDPOINT = "https://ingest.replayiq.example"

    private fun manifestEndpoint(context: Context): String? = try {
        val pm = context.packageManager
        @Suppress("DEPRECATION")
        val ai = pm.getApplicationInfo(context.packageName, android.content.pm.PackageManager.GET_META_DATA)
        ai.metaData?.getString("com.replayiq.endpoint")?.takeIf { it.isNotBlank() }
    } catch (_: Throwable) { null }

    /** Set the user for this session (and the next). [traits] are stored as session metadata. */
    @JvmStatic
    @JvmOverloads
    fun identify(userId: String, traits: Map<String, String>? = null) = safe { Recorder.current?.identify(userId, traits) }

    /** Record one of the app's own named events (`custom_events`). Values should be strings, numbers or booleans. */
    @JvmStatic
    @JvmOverloads
    fun track(name: String, properties: Map<String, Any?>? = null) = safe { Recorder.current?.track(name, properties) }

    /** Name the current screen (`navigate`). Use for Compose / single-activity apps; activities and fragments are automatic. */
    @JvmStatic
    fun screen(name: String) = safe { Recorder.current?.screen(name) }

    /**
     * Add a `console` line (v1.2 §2). [level]: `debug`, `info`, `log`, `warn` or `error`. [data]
     * (a map, list or value) is sent as the line's `args`. The caller's file:line is the `source`.
     * Card numbers and sensitive keys (`password`, `token`, …) are redacted on the device.
     */
    @JvmStatic
    @JvmOverloads
    fun log(message: String, level: String = "log", data: Any? = null) = safe {
        Recorder.current?.log(message, level, null, data, callerSource())
    }

    /** Record a handled error as `console` (`error`) with its stack; [data] as its `args`. */
    @JvmStatic
    @JvmOverloads
    fun logError(throwable: Throwable, data: Any? = null) = safe { Recorder.current?.logError(throwable, data) }

    /**
     * Record one HTTP request (`network`) from a client the SDK doesn't hook. [status] 0 plus [error]
     * when no response arrived. Headers, bodies and [timing] (ms: `dns`, `connect`, `tls`, `ttfb`,
     * `download`) are optional; the same redaction applies as for automatic capture.
     */
    @JvmStatic
    @JvmOverloads
    fun recordNetwork(
        method: String,
        url: String,
        status: Int,
        durationMs: Long,
        error: String? = null,
        requestHeaders: Map<String, String>? = null,
        requestBody: String? = null,
        responseHeaders: Map<String, String>? = null,
        responseBody: String? = null,
        timing: Map<String, Long>? = null,
    ) = safe {
        fun side(h: Map<String, String>?, body: String?): com.replayiq.android.internal.HttpSide? {
            if (h == null && body == null) return null
            val headers = h.orEmpty().mapKeys { it.key.lowercase() }
            return com.replayiq.android.internal.HttpSide(headers, body, body?.length?.toLong() ?: -1L, false, headers["content-type"])
        }
        Recorder.current?.network(com.replayiq.android.internal.NetworkRecord(
            method, url, status, durationMs, error, initiator = "manual",
            request = side(requestHeaders, requestBody), response = side(responseHeaders, responseBody), timing = timing,
        ))
    }

    /**
     * Records every request of the OkHttp client built from [builder], with timing:
     * `val client = ReplayIQ.okHttp(OkHttpClient.Builder()).build()`. Adds [ReplayIQOkHttpInterceptor]
     * and an EventListener for dns / connect / tls / ttfb / download times (unless the app set its
     * own EventListener; requests are still recorded). Returns [builder].
     */
    @JvmStatic
    fun okHttp(builder: okhttp3.OkHttpClient.Builder): okhttp3.OkHttpClient.Builder {
        try {
            if (builder.interceptors().none { it is ReplayIQOkHttpInterceptor }) builder.addInterceptor(ReplayIQOkHttpInterceptor())
            com.replayiq.android.internal.OkHttpTiming.install(builder)
        } catch (t: Throwable) {
            Log.w("ReplayIQ.okHttp failed", t)
        }
        return builder
    }

    /** `File.kt:42` of the first frame outside the SDK. */
    private fun callerSource(): String? = try {
        Throwable().stackTrace.firstOrNull { !it.className.startsWith("com.replayiq.android.") }
            ?.let { "${it.fileName ?: it.className.substringAfterLast('.')}:${it.lineNumber}" }
    } catch (_: Throwable) { null }

    /**
     * Report that the app was opened from a notification (`push_open`). Firebase notification opens
     * and intents carrying the `replayiq_push_campaign` extra are detected automatically.
     */
    @JvmStatic
    fun pushOpened(campaign: String) = safe { Recorder.current?.signals?.pushOpen(campaign) }

    /** Report the answer to a permission prompt (`permission`); [result] is `granted`, `denied` or `limited`. */
    @JvmStatic
    fun permissionResult(name: String, result: String) = safe { Recorder.current?.signals?.permission(name, result) }

    /** Paint [view] (and everything inside it) over in recordings. Same as `android:tag="replayiq-mask"`. */
    /** Decides whether a view is masked; see [maskPredicate]. */
    fun interface MaskPredicate {
        fun shouldMask(view: View): Boolean
    }

    /**
     * Masks any view for which this returns true, in addition to [mask] and the
     * default rules. Called on the main thread for many views per capture: keep
     * it cheap. Wrappers use it to mask by their own markers (e.g. React
     * Native's `nativeID`).
     */
    @JvmStatic
    @Volatile
    var maskPredicate: MaskPredicate? = null

    /**
     * Records an error from the app's own runtime (e.g. JavaScript in React
     * Native) as `js_error`, with its stack and source location.
     */
    @JvmStatic
    @JvmOverloads
    fun recordError(message: String, stack: String? = null, filename: String? = null, line: Int = 0, column: Int = 0) =
        safe { Recorder.current?.recordError(message, stack, filename, line, column) }

    @JvmStatic
    fun mask(view: View) = safe { view.setTag(R.id.replayiq_mask, true) }

    /** Record [view] even though a default rule (e.g. maskAllInputs) would mask it. */
    @JvmStatic
    fun unmask(view: View) = safe { view.setTag(R.id.replayiq_mask, false) }

    /** Stop recording and sending, and forget the queued data, until [optIn]. Persisted across launches. */
    @JvmStatic
    fun optOut() = safe { Recorder.current?.optOut() }

    /** Allow recording again after [optOut]; starts a new session. */
    @JvmStatic
    fun optIn() = safe { Recorder.current?.optIn() }

    @JvmStatic
    val isOptedOut: Boolean
        get() = Recorder.current?.isOptedOut() ?: false

    /** End the session (logout / reset): queued data is sent and the next foreground starts a new session. */
    @JvmStatic
    fun stop() = safe { Recorder.current?.endSession(restart = false) }

    /** End the current session and start a new one immediately (e.g. after logout). */
    @JvmStatic
    fun reset() = safe { Recorder.current?.endSession(restart = true) }

    /** Change the sample rate for sessions started from now on. */
    @JvmStatic
    fun setSampleRate(rate: Double) = safe { Recorder.current?.setSampleRate(rate) }

    /** The current session id, or null when not recording (not started, opted out or not sampled). */
    @JvmStatic
    val sessionId: String?
        get() = Recorder.current?.recordingSessionId()

    /**
     * Diagnostics: what recording has cost since the last reset (bytes sent, events per minute,
     * walk / diff times, worst frame). Counters only fill with [ReplayIQOptions.debug] on.
     */
    @JvmStatic
    @JvmOverloads
    fun debugStats(reset: Boolean = false): String {
        val mode = Recorder.current?.let { it.mode } ?: "off"
        return com.replayiq.android.internal.Stats.summary(mode).also { if (reset) com.replayiq.android.internal.Stats.reset() }
    }

    /** Send buffered events now. */
    @JvmStatic
    fun flush() = safe { Recorder.current?.flushAsync() }

    private inline fun safe(block: () -> Unit) {
        try {
            block()
        } catch (t: Throwable) {
            Log.w("ReplayIQ call failed", t)
        }
    }
}
