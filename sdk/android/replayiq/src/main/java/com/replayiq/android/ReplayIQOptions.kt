package com.replayiq.android

import android.graphics.Color

/**
 * Recording options. Build from Java with [Builder]:
 *
 * ```java
 * ReplayIQOptions options = new ReplayIQOptions.Builder()
 *     .dataMode(ReplayIQOptions.DataMode.MASKED)
 *     .capture(true, true, true, true)          // replay, console, network, network bodies
 *     .network(65536, List.of("https://maps.example.com/"), List.of("x-session"), List.of("iban"))
 *     .sampleRate(0.5)
 *     .debug(BuildConfig.DEBUG)
 *     .build();
 * ```
 *
 * Every field has a safe default, so `ReplayIQOptions()` / `new ReplayIQOptions.Builder().build()` is fine.
 */
class ReplayIQOptions private constructor(b: Builder) {
    /** Fraction of sessions recorded, 0–1. Decided once per session, before anything is recorded. */
    val sampleRate: Double = b.sampleRate.coerceIn(0.0, 1.0)

    /** Paint over every EditText (and Compose text field). Default true. Opt single fields out with [ReplayIQ.unmask]. */
    val maskAllInputs: Boolean = b.maskAllInputs

    /** Paint over every TextView (and Compose Text). Default false. */
    val maskAllText: Boolean = b.maskAllText

    /** Paint over every ImageView (and Compose Image). Default false. */
    val maskAllImages: Boolean = b.maskAllImages

    /** Paint over WebViews (their content is not inspected). Default false. */
    val maskWebViews: Boolean = b.maskWebViews

    /**
     * What leaves the device (recording API v1.2 §4). [DataMode.MASKED] (default): masked views and
     * input values never leave the device. [DataMode.RAW]: everything is sent (input values, masked
     * views with `"masked": true`, unmasked screenshots with `mask_rects`) and the server keeps a raw
     * and a masked copy. In both modes passwords, secret headers, card numbers and sensitive keys are
     * always redacted on the device.
     */
    val dataMode: DataMode = b.dataMode

    enum class DataMode {
        /** Only masked data leaves the device (default). */
        MASKED,
        /** Unmasked data is sent; the server stores a raw and a masked copy. */
        RAW;

        /** `masked` / `raw`, as sent in `data_mode`. */
        val wire: String get() = name.lowercase()
    }

    /** Record the screen (Native DOM / screenshots): `capture.replay`. Default true. */
    val captureScreens: Boolean = b.captureScreens

    /** Same as [captureScreens] (`capture.replay` in the v1.2 options). */
    val captureReplay: Boolean get() = captureScreens

    /** Record the app's own Logcat (its process only) and `System.out` / `System.err` as `console`. Default true. */
    val captureConsole: Boolean = b.captureConsole

    /** Record OkHttp requests ([ReplayIQOkHttpInterceptor], [ReplayIQ.okHttp], React Native's client) as `network`. Default true. */
    val captureNetwork: Boolean = b.captureNetwork

    /** Record request / response text bodies (`capture.networkBodies`). Default true. */
    val captureNetworkBodies: Boolean = b.captureNetworkBodies

    /** Body size limit per request / response, then truncated (`network.maxBodyBytes`). Default 65536. */
    val maxBodyBytes: Int = b.maxBodyBytes.coerceIn(0, 1024 * 1024)

    /**
     * URLs never recorded (`network.ignoreUrls`): a prefix (`https://maps.example.com/`) or a pattern
     * where `*` matches anything (e.g. `*.analytics.example`). The SDK's own upload routes are always ignored.
     */
    val ignoreUrls: List<String> = b.ignoreUrls.toList()

    /** Extra header names whose values are redacted (`network.redactHeaders`). */
    val redactHeaders: List<String> = b.redactHeaders.toList()

    /** Extra JSON / form / query keys whose values are redacted (`network.maskBodyKeys`). */
    val maskBodyKeys: List<String> = b.maskBodyKeys.toList()

    /** Install the Window.Callback wrapper that records touches, clicks and rage clicks. Default true. */
    val captureTouches: Boolean = b.captureTouches

    /** Record uncaught exceptions as `js_error` (sent on the next launch). Default true. */
    val captureCrashes: Boolean = b.captureCrashes

    /**
     * Keep the query string of recorded network URLs. Default true (v1.2: full URLs, with sensitive
     * values such as `token=` redacted); false strips it.
     */
    val captureNetworkQuery: Boolean = b.captureNetworkQuery

    /** Screenshot resolution in pixels per dp (1.0 = one pixel per dp). Clamped to 0.5–2. */
    val imageScale: Float = b.imageScale.coerceIn(0.5f, 2f)

    /** JPEG quality, 1–100. Default 60. */
    val jpegQuality: Int = b.jpegQuality.coerceIn(1, 100)

    /** Max screenshots per second, ≤ 2 (the protocol limit). */
    val maxFps: Double = b.maxFps.coerceIn(0.1, 2.0)

    /** Colour painted over masked areas. */
    val maskColor: Int = b.maskColor

    /** Batch flush interval in ms. Default 5000. */
    val flushIntervalMs: Long = b.flushIntervalMs.coerceAtLeast(1000)

    /** A session ends after this long in the background. Default 30 min. */
    val sessionTimeoutMs: Long = b.sessionTimeoutMs.coerceAtLeast(10_000)

    /** Sent as `project_id`; when null the server takes the project from the key. */
    val projectId: String? = b.projectId

    /** Log SDK activity to Logcat (tag "ReplayIQ"). Turn on for debug builds only. */
    val debug: Boolean = b.debug

    /** `platform` reported to the server: `android`, or the wrapping SDK's (e.g. `react-native`). */
    val platform: String = b.platform

    /** `sdk` reported to the server, `<name>/<semver>`; null = `replayiq-android/<version>`. */
    val sdk: String? = b.sdk

    /**
     * How screens are recorded. [RecordingMode.AUTO] (default): Native DOM (the UI as a tree of
     * nodes, ~30x smaller than screenshots), switching to screenshots for a screen that is mostly
     * made of views the DOM can't describe (maps, video, games, custom drawing).
     */
    val recordingMode: RecordingMode = b.recordingMode

    enum class RecordingMode {
        /** Native DOM, with screenshots for screens that are mostly islands. */
        AUTO,
        /** Always Native DOM (recording API v1.1). */
        NATIVE_DOM,
        /** Always screenshots (recording API v1). */
        SCREENSHOT,
    }

    /** Defaults for everything. */
    constructor() : this(Builder())

    fun toBuilder(): Builder = Builder().also {
        it.sampleRate = sampleRate; it.maskAllInputs = maskAllInputs; it.maskAllText = maskAllText
        it.maskAllImages = maskAllImages; it.maskWebViews = maskWebViews; it.captureScreens = captureScreens
        it.captureTouches = captureTouches; it.captureCrashes = captureCrashes
        it.captureNetworkQuery = captureNetworkQuery; it.imageScale = imageScale; it.jpegQuality = jpegQuality
        it.maxFps = maxFps; it.maskColor = maskColor; it.flushIntervalMs = flushIntervalMs
        it.sessionTimeoutMs = sessionTimeoutMs; it.projectId = projectId; it.debug = debug
        it.platform = platform; it.sdk = sdk; it.recordingMode = recordingMode
        it.dataMode = dataMode; it.captureConsole = captureConsole; it.captureNetwork = captureNetwork
        it.captureNetworkBodies = captureNetworkBodies; it.maxBodyBytes = maxBodyBytes
        it.ignoreUrls = ignoreUrls; it.redactHeaders = redactHeaders; it.maskBodyKeys = maskBodyKeys
    }

    class Builder {
        internal var sampleRate = 1.0
        internal var maskAllInputs = true
        internal var maskAllText = false
        internal var maskAllImages = false
        internal var maskWebViews = false
        internal var captureScreens = true
        internal var captureTouches = true
        internal var captureCrashes = true
        internal var captureNetworkQuery = true
        internal var imageScale = 1.0f
        internal var jpegQuality = 60
        internal var maxFps = 2.0
        internal var maskColor = Color.rgb(0x9A, 0x9F, 0xA8)
        internal var flushIntervalMs = 5_000L
        internal var sessionTimeoutMs = 30 * 60_000L
        internal var projectId: String? = null
        internal var debug = false
        internal var platform = "android"
        internal var sdk: String? = null
        internal var recordingMode = RecordingMode.AUTO
        internal var dataMode = DataMode.MASKED
        internal var captureConsole = true
        internal var captureNetwork = true
        internal var captureNetworkBodies = true
        internal var maxBodyBytes = 65_536
        internal var ignoreUrls: List<String> = emptyList()
        internal var redactHeaders: List<String> = emptyList()
        internal var maskBodyKeys: List<String> = emptyList()

        fun sampleRate(value: Double) = apply { sampleRate = value }
        fun maskAllInputs(value: Boolean) = apply { maskAllInputs = value }
        fun maskAllText(value: Boolean) = apply { maskAllText = value }
        fun maskAllImages(value: Boolean) = apply { maskAllImages = value }
        fun maskWebViews(value: Boolean) = apply { maskWebViews = value }
        fun captureScreens(value: Boolean) = apply { captureScreens = value }
        fun captureTouches(value: Boolean) = apply { captureTouches = value }
        fun captureCrashes(value: Boolean) = apply { captureCrashes = value }
        fun captureNetworkQuery(value: Boolean) = apply { captureNetworkQuery = value }
        fun imageScale(value: Float) = apply { imageScale = value }
        fun jpegQuality(value: Int) = apply { jpegQuality = value }
        fun maxFps(value: Double) = apply { maxFps = value }
        fun maskColor(value: Int) = apply { maskColor = value }
        fun flushIntervalMs(value: Long) = apply { flushIntervalMs = value }
        fun sessionTimeoutMs(value: Long) = apply { sessionTimeoutMs = value }
        fun projectId(value: String?) = apply { projectId = value }
        fun debug(value: Boolean) = apply { debug = value }
        fun recordingMode(value: RecordingMode) = apply { recordingMode = value }
        fun dataMode(value: DataMode) = apply { dataMode = value }

        /** The v1.2 `capture` options in one call: screen, console, network, network bodies. */
        fun capture(replay: Boolean, console: Boolean, network: Boolean, networkBodies: Boolean) = apply {
            captureScreens = replay; captureConsole = console; captureNetwork = network; captureNetworkBodies = networkBodies
        }
        fun captureReplay(value: Boolean) = apply { captureScreens = value }
        fun captureConsole(value: Boolean) = apply { captureConsole = value }
        fun captureNetwork(value: Boolean) = apply { captureNetwork = value }
        fun captureNetworkBodies(value: Boolean) = apply { captureNetworkBodies = value }

        /** The v1.2 `network` options in one call. */
        @JvmOverloads
        fun network(
            maxBodyBytes: Int = 65_536,
            ignoreUrls: List<String> = emptyList(),
            redactHeaders: List<String> = emptyList(),
            maskBodyKeys: List<String> = emptyList(),
        ) = apply {
            this.maxBodyBytes = maxBodyBytes; this.ignoreUrls = ignoreUrls.toList()
            this.redactHeaders = redactHeaders.toList(); this.maskBodyKeys = maskBodyKeys.toList()
        }
        fun maxBodyBytes(value: Int) = apply { maxBodyBytes = value }
        fun ignoreUrls(value: List<String>) = apply { ignoreUrls = value.toList() }
        fun redactHeaders(value: List<String>) = apply { redactHeaders = value.toList() }
        fun maskBodyKeys(value: List<String>) = apply { maskBodyKeys = value.toList() }

        /** For SDKs built on this one (React Native): `wrapper("react-native", "replayiq-react-native/1.0.0")`. */
        fun wrapper(platform: String, sdk: String) = apply { this.platform = platform; this.sdk = sdk }
        fun build() = ReplayIQOptions(this)
    }
}
