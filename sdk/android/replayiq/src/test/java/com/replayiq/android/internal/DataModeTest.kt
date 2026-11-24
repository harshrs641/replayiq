package com.replayiq.android.internal

import android.app.Application
import android.os.Looper
import android.text.InputType
import android.view.View
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import androidx.test.core.app.ApplicationProvider
import com.replayiq.android.ReplayIQ
import com.replayiq.android.ReplayIQOkHttpInterceptor
import com.replayiq.android.ReplayIQOptions
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import java.io.ByteArrayInputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPInputStream

/** Recording API v1.2: redaction, Logcat parsing, network events, masked vs raw payloads. */
@RunWith(RobolectricTestRunner::class)
class DataModeTest {
    @get:Rule val tmp = TemporaryFolder()
    private val app: Application = ApplicationProvider.getApplicationContext()

    @After fun tearDown() { Recorder.current = null }

    // ---------------------------------------------------------------- always-masked rules

    private val r = Redactor(redactHeaders = listOf("X-Session"), maskBodyKeys = listOf("iban"))

    @Test fun secretHeadersAreRedactedAndNamesLowerCased() {
        val h = r.headers(mapOf("Authorization" to "Bearer abc", "Cookie" to "sid=1", "X-Session" to "s", "Content-Type" to "application/json"))
        assertEquals("[redacted]", h["authorization"])
        assertEquals("[redacted]", h["cookie"])
        assertEquals("[redacted]", h["x-session"])
        assertEquals("application/json", h["content-type"])
    }

    @Test fun cardNumbersPassingLuhnAreRedacted() {
        assertEquals("card [redacted] ok", r.cards("card 4242 4242 4242 4242 ok"))
        assertEquals("[redacted]", r.cards("4111-1111-1111-1111"))
        assertEquals("order 1234567890123", r.cards("order 1234567890123")) // fails Luhn
        assertEquals("phone +1 415 555 0100", r.cards("phone +1 415 555 0100"))
    }

    @Test fun sensitiveJsonKeysAreRedactedAtAnyDepth() {
        val out = JSONObject(r.body("""{"amount":65,"card_number":"4242424242424242","user":{"Access-Token":"t","iban":"DE89"},"list":[{"cvv":123}]}"""))
        assertEquals(65, out.getInt("amount"))
        assertEquals("[redacted]", out.getString("card_number"))
        assertEquals("[redacted]", out.getJSONObject("user").getString("Access-Token"))
        assertEquals("[redacted]", out.getJSONObject("user").getString("iban"))
        assertEquals("[redacted]", out.getJSONArray("list").getJSONObject(0).getString("cvv"))
    }

    @Test fun truncatedJsonFormAndQueryAreRedacted() {
        val cut = r.body("""{"password":"hunter2","note":"a long body that was cut of""")
        assertFalse(cut.contains("hunter2"))
        assertEquals("user=jane&password=%5Bredacted%5D", r.body("user=jane&password=hunter2", "application/x-www-form-urlencoded"))
        assertEquals("https://a.test/p?q=shoes&token=%5Bredacted%5D#top", r.url("https://a.test/p?q=shoes&token=abc#top"))
        assertEquals("login ok password=[redacted] for jane", r.text("login ok password=hunter2 for jane"))
    }

    @Test fun consoleArgsAreBoundedAndRedacted() {
        val cyclic = HashMap<String, Any?>(); cyclic["self"] = cyclic; cyclic["pin"] = "1234"
        val e = Events.console(0, "info", "paid with 4242424242424242", null, r, Json.args(cyclic), "Pay.kt:3", "payments")
        assertEquals("paid with [redacted]", e.getString("message"))
        val arg = e.getJSONArray("args").getJSONObject(0)
        assertEquals("[circular]", arg.getString("self"))
        assertEquals("[redacted]", arg.getString("pin"))
        assertEquals("Pay.kt:3", e.getString("source"))
        assertEquals("payments", e.getString("logger"))
        assertEquals(1, Json.args("x".repeat(10_000))!!.length())
        assertTrue(Json.args(listOf("x".repeat(3000), "y".repeat(3000), "z".repeat(3000)))!!.toString().length <= 8200)
    }

    // ---------------------------------------------------------------- Logcat

    @Test fun logcatLinesAreParsedMergedAndFiltered() {
        val out = ArrayList<LogcatCapture.Entry>()
        val c = LogcatCapture(1234, setOf("ReplayIQ"), { out.add(it) })
        val l = LogcatCapture.parse("  1795170000.123  1234  1250 I Checkout: loaded 3 items")!!
        assertEquals(1795170000123L, l.ts); assertEquals('I', l.priority); assertEquals("Checkout", l.tag); assertEquals("loaded 3 items", l.msg)
        assertNull(LogcatCapture.parse("--------- beginning of main"))

        c.onLine("  1795170000.123  1234  1250 I Checkout: loaded 3 items")
        c.onLine("  1795170000.200  9999  9999 I Other: another process")
        c.onLine("  1795170000.300  1234  1250 D ReplayIQ: the SDK's own line")
        // Log.e(tag, msg, throwable): one call, several lines with the same time / thread / tag.
        c.onLine("  1795170000.400  1234  1250 E Pay     : payment failed")
        c.onLine("  1795170000.400  1234  1250 E Pay     : java.io.IOException: timeout")
        c.onLine("  1795170000.400  1234  1250 E Pay     : \tat com.app.Pay.run(Pay.kt:12)")
        c.onLine("  1795170000.500  1234  1251 I System.out: hello from println")
        c.flushPending()

        assertEquals(listOf("Checkout", "Pay", "System.out"), out.map { it.tag })
        assertEquals("info", out[0].level)
        assertEquals("error", out[1].level)
        assertEquals("payment failed\njava.io.IOException: timeout", out[1].message)
        assertEquals("\tat com.app.Pay.run(Pay.kt:12)", out[1].stack)
        assertEquals("log", out[2].level)
    }

    @Test fun logcatFloodIsRateLimited() {
        val out = ArrayList<LogcatCapture.Entry>()
        val c = LogcatCapture(1, emptySet(), { out.add(it) })
        repeat(LogcatCapture.BURST + 50) { i -> c.onLine("  1795170000.%03d  1  1 I Spam: line $i".format(i % 1000)) }
        c.onLine("  1795170005.000  1  1 I Spam: later")
        c.flushPending()
        // 200 burst + ~12 refilled over the 250 ms of lines, + the "not recorded" note + "later".
        assertTrue(out.size in LogcatCapture.BURST..LogcatCapture.BURST + 20)
        assertTrue(out.any { it.message.contains("log lines not recorded") })
        assertEquals("later", out.last().message)
    }

    // ---------------------------------------------------------------- network + batches

    private val sent = ArrayList<JSONObject>()
    private val sender = HttpSender { url, _, gz ->
        val text = GZIPInputStream(ByteArrayInputStream(gz)).readBytes().toString(Charsets.UTF_8)
        synchronized(sent) { if (url.endsWith("/api/v1/events") || url.endsWith("/api/v1/sessions")) sent.add(JSONObject(text).put("_path", url)) }
        202 to null
    }

    private fun recorder(options: ReplayIQOptions): Recorder {
        val opts = options.toBuilder().captureConsole(false).build()
        return Recorder(app, "verify", "http://ingest.test", opts, sender, System::currentTimeMillis, { 0.0 }, tmp.newFolder()).also {
            it.init(null); idle(it); Recorder.current = it
        }
    }

    private fun idle(r: Recorder) = repeat(2) {
        val latch = CountDownLatch(1)
        r.worker.post { latch.countDown() }
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun flushed(r: Recorder): List<JSONObject> {
        r.worker.post { r.flush() }; idle(r)
        val deadline = System.currentTimeMillis() + 5000
        while (System.currentTimeMillis() < deadline) {
            synchronized(sent) { if (sent.any { it.getString("_path").endsWith("/events") }) return ArrayList(sent) }
            Thread.sleep(10)
        }
        return synchronized(sent) { ArrayList(sent) }
    }

    private fun events(batches: List<JSONObject>, subtype: String): List<JSONObject> =
        batches.filter { it.has("events") }.flatMap { b -> (0 until b.getJSONArray("events").length()).map { b.getJSONArray("events").getJSONObject(it) } }
            .filter { it.optString("subtype") == subtype }

    @Test fun okHttpRequestsAreRecordedInFullWithTiming() {
        val server = MockWebServer().apply { start() }
        try {
            val r = recorder(ReplayIQOptions.Builder().network(maxBodyBytes = 40).build())
            server.enqueue(MockResponse().setResponseCode(502).setHeader("Content-Type", "application/json")
                .setHeader("Set-Cookie", "sid=secret").setBody("""{"error":"gateway timeout","token":"abc"}"""))
            val client = ReplayIQ.okHttp(OkHttpClient.Builder()).build()
            val body = """{"amount":65,"card":"4242424242424242"}""".toRequestBody("application/json".toMediaType())
            val res = client.newCall(Request.Builder().url(server.url("/pay?order=42&access_token=t1")).header("Authorization", "Bearer x").post(body).build()).execute()
            assertEquals("""{"error":"gateway timeout","token":"abc"}""", res.body!!.string()) // the app's body is untouched
            res.close()

            val ev = events(flushed(r), "network").single()
            assertEquals("POST", ev.getString("method"))
            assertTrue(ev.getString("url").endsWith("/pay?order=42&access_token=%5Bredacted%5D"))
            assertEquals(502, ev.getInt("status"))
            assertEquals("okhttp", ev.getString("initiator"))
            assertEquals("http/1.1", ev.getString("protocol"))
            assertFalse(ev.getBoolean("cached"))
            val req = ev.getJSONObject("request")
            assertEquals("[redacted]", req.getJSONObject("headers").getString("authorization"))
            assertEquals("""{"amount":65,"card":"[redacted]"}""", req.getString("body"))
            assertEquals(39, req.getLong("size"))
            val resp = ev.getJSONObject("response")
            assertEquals("[redacted]", resp.getJSONObject("headers").getString("set-cookie"))
            assertTrue(resp.getBoolean("truncated"))          // 41 bytes, cut at maxBodyBytes (40)
            val cut = resp.getString("body")
            assertTrue(cut, cut.startsWith("""{"error":"gateway timeout","token":"[redacted]""""))
            assertFalse(cut.contains("abc"))
            assertEquals("application/json", resp.getString("content_type"))
            val timing = ev.getJSONObject("timing")
            assertTrue(timing.has("ttfb") && timing.has("download") && timing.has("connect"))
        } finally {
            server.shutdown()
        }
    }

    @Test fun bodiesOffAndIgnoredUrlsAndOwnUploads() {
        val server = MockWebServer().apply { start() }
        try {
            val r = recorder(ReplayIQOptions.Builder().captureNetworkBodies(false).ignoreUrls(listOf(server.url("/health").toString())).build())
            repeat(3) { server.enqueue(MockResponse().setBody("ok").setHeader("Content-Type", "text/plain")) }
            val client = OkHttpClient.Builder().addInterceptor(ReplayIQOkHttpInterceptor()).build()
            client.newCall(Request.Builder().url(server.url("/health")).build()).execute().close()
            client.newCall(Request.Builder().url(server.url("/items")).build()).execute().close()
            r.network(NetworkRecord("POST", "http://ingest.test/api/v1/events", 202, 5))
            val ev = events(flushed(r), "network").single()
            assertTrue(ev.getString("url").endsWith("/items"))
            assertFalse(ev.getJSONObject("response").has("body"))
            assertEquals(2, ev.getJSONObject("response").getLong("size"))
        } finally {
            server.shutdown()
        }
    }

    @Test fun batchesSayTheirDataMode() {
        val masked = flushed(recorder(ReplayIQOptions()).also { it.log("hi", "info", null) })
        val mBatch = masked.first { it.getString("_path").endsWith("/events") }
        assertEquals("masked", mBatch.getString("data_mode"))
        assertTrue(mBatch.getBoolean("device_masked"))
        assertEquals("masked", masked.first { it.getString("_path").endsWith("/sessions") }.getString("data_mode"))
        synchronized(sent) { sent.clear() }

        val raw = flushed(recorder(ReplayIQOptions.Builder().dataMode(ReplayIQOptions.DataMode.RAW).build()).also { it.log("hi", "info", null) })
        val rBatch = raw.first { it.getString("_path").endsWith("/events") }
        assertEquals("raw", rBatch.getString("data_mode"))
        assertFalse(rBatch.has("device_masked"))
    }

    // ---------------------------------------------------------------- Native DOM: masked vs raw

    private fun walk(mode: ReplayIQOptions.DataMode): DomNode {
        val o = ReplayIQOptions.Builder().dataMode(mode).build()
        val root = LinearLayout(app).apply {
            orientation = LinearLayout.VERTICAL
            addView(EditText(app).apply { hint = "Name"; setText("Jane Doe") })
            addView(EditText(app).apply { hint = "Card"; setText("4242 4242 4242 4242") })
            addView(EditText(app).apply { inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD; setText("hunter2") })
            addView(TextView(app).apply { text = "IBAN DE89 3704"; tag = "replayiq-mask" })
        }
        root.measure(View.MeasureSpec.makeMeasureSpec(400, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(800, View.MeasureSpec.EXACTLY))
        root.layout(0, 0, 400, 800)
        val assets = AssetStore(tmp.newFolder(), DiskQueue(tmp.newFolder()))
        return ViewWalker(o, ViewInspector(o), DrawableAssets(assets, android.os.Handler(Looper.getMainLooper()), 80) {}) { null }.walk(root).root
    }

    @Test fun maskedModeSendsNoValuesRawModeSendsThemWithMaskedFlags() {
        val masked = walk(ReplayIQOptions.DataMode.MASKED).fullJson().toString()
        for (leak in listOf("Jane Doe", "4242", "hunter2", "IBAN")) assertFalse("masked leaked $leak", masked.contains(leak))
        assertTrue(masked.contains("\"k\":\"mask\""))

        val rawTree = walk(ReplayIQOptions.DataMode.RAW)
        val raw = rawTree.fullJson().toString()
        assertTrue(raw.contains("\"v\":\"Jane Doe\""))
        assertTrue(raw.contains("\"v\":\"[redacted]\""))  // card numbers: always masked
        assertFalse(raw.contains("4242"))
        assertFalse(raw.contains("hunter2"))              // passwords: never
        assertTrue(raw.contains("IBAN DE89 3704"))
        assertFalse(raw.contains("\"k\":\"mask\""))
        val iban = findNode(rawTree) { it.masked }!!
        assertEquals("IBAN DE89 3704", (iban.tx ?: iban.c.firstOrNull()?.tx)!!.v)
        val pw = findNode(rawTree) { it.input?.type == "password" }!!
        assertEquals(0, pw.input!!.len)                   // no value, no length
        assertNull(pw.input!!.v)
    }

    private fun findNode(n: DomNode, p: (DomNode) -> Boolean): DomNode? {
        if (p(n)) return n
        for (c in n.c) findNode(c, p)?.let { return it }
        return null
    }
}
