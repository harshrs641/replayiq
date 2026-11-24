package com.replayiq.android.internal

import java.io.BufferedReader
import java.io.InputStreamReader
import java.util.Locale

/**
 * Automatic console capture (recording API v1.2 §2): the app's own Logcat (its process only, every
 * tag and level), which on Android also carries `System.out` (tag `System.out`) and `System.err`.
 *
 * A background thread runs `logcat` as the app's uid: since Android 4.1 an app reads its own log
 * lines without READ_LOGS. Lines of one `Log.x(tag, msg, throwable)` call (same time, thread, tag
 * and level) are merged into one entry with the stack separated. The SDK's own tags are skipped.
 */
internal class LogcatCapture(
    private val pid: Int,
    private val skipTags: Set<String>,
    private val emit: (Entry) -> Unit,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
) {
    /** One log call. [ts] epoch ms. */
    class Entry(val ts: Long, val level: String, val tag: String, val message: String, val stack: String?)

    /** One parsed `logcat -v epoch` line. */
    class Line(val ts: Long, val pid: Int, val tid: Int, val priority: Char, val tag: String, val msg: String)

    @Volatile private var process: Process? = null
    @Volatile private var thread: Thread? = null
    @Volatile private var running = false

    // Merging (reader thread only, plus the flush on stop).
    private var pending: Line? = null
    private val pendingLines = ArrayList<String>()
    private var lastTs = 0L

    // Rate limit: ≤ BURST entries, refilled at RATE per second; dropped lines are counted.
    private var tokens = BURST.toDouble()
    private var lastRefill = 0L
    private var dropped = 0

    fun start() {
        if (running) return
        running = true
        val t = Thread({ run() }, "ReplayIQ-logcat").apply { isDaemon = true; priority = Thread.MIN_PRIORITY }
        thread = t
        t.start()
    }

    fun stop() {
        running = false
        try { process?.destroy() } catch (_: Throwable) {}
        process = null
        thread?.interrupt()
        thread = null
    }

    private fun run() {
        var backoff = 1_000L
        while (running) {
            val since = nowMs()
            try {
                // -T: only lines from now on; --pid: only this process (filtered again below).
                val cmd = arrayOf("logcat", "-v", "epoch", "-T", String.format(Locale.US, "%d.%03d", since / 1000, since % 1000), "--pid=$pid")
                val p = ProcessBuilder(*cmd).redirectErrorStream(true).start()
                process = p
                BufferedReader(InputStreamReader(p.inputStream), 16 * 1024).use { r ->
                    while (running) {
                        val line = r.readLine() ?: break
                        onLine(line)
                        // More lines of the same call arrive together; when the pipe goes quiet, emit.
                        if (pending != null && !r.ready()) {
                            Thread.sleep(QUIET_MS)
                            if (!r.ready()) flushPending()
                        }
                    }
                }
                flushPending()
            } catch (_: InterruptedException) {
                return
            } catch (t: Throwable) {
                if (!running) return
                Log.d("logcat capture failed: $t")
            } finally {
                try { process?.destroy() } catch (_: Throwable) {}
            }
            if (!running) return
            // logcat exited (log buffer rotated, process killed): restart, slower each time.
            try { Thread.sleep(backoff) } catch (_: InterruptedException) { return }
            backoff = (backoff * 2).coerceAtMost(60_000)
        }
    }

    internal fun onLine(raw: String) {
        val l = parse(raw) ?: return
        if (l.pid != pid || l.tag in skipTags) return
        val p = pending
        if (p != null && p.tid == l.tid && p.priority == l.priority && p.tag == l.tag &&
            (l.ts == lastTs || (l.ts - lastTs in 0..MERGE_MS && isStackLine(l.msg)))) {
            // Same call (Log.e with a throwable), or a stack trace printed line by line (System.err).
            if (pendingLines.size < MAX_LINES) pendingLines.add(l.msg)
            lastTs = l.ts
            return
        }
        flushPending()
        pending = l
        lastTs = l.ts
        pendingLines.add(l.msg)
        // A single line usually stands alone; flush now unless it may continue (an error with a stack).
        if (l.priority != 'E' && l.priority != 'W' && l.priority != 'F') flushPending()
    }

    @Synchronized
    internal fun flushPending() {
        val p = pending ?: return
        pending = null
        val lines = ArrayList(pendingLines)
        pendingLines.clear()
        if (!allow(p.ts)) return
        val stackAt = lines.indexOfFirst { isStackLine(it) }.let { if (it == 0) 1 else it }
        val message: String
        val stack: String?
        if (stackAt > 0 && stackAt < lines.size) {
            message = lines.subList(0, stackAt).joinToString("\n")
            stack = lines.subList(stackAt, lines.size).joinToString("\n")
        } else {
            message = lines.joinToString("\n"); stack = null
        }
        if (dropped > 0) {
            emit(Entry(p.ts, "warn", "ReplayIQ", "$dropped log lines not recorded (more than $RATE per second)", null))
            dropped = 0
        }
        emit(Entry(p.ts, levelOf(p.priority, p.tag), p.tag, message, stack))
    }

    private fun allow(ts: Long): Boolean {
        if (lastRefill == 0L) lastRefill = ts
        tokens = (tokens + (ts - lastRefill).coerceAtLeast(0) / 1000.0 * RATE).coerceAtMost(BURST.toDouble())
        lastRefill = ts
        if (tokens < 1.0) { dropped++; return false }
        tokens -= 1.0
        return true
    }

    companion object {
        const val RATE = 50
        const val BURST = 200
        private const val MAX_LINES = 200
        private const val QUIET_MS = 30L
        private const val MERGE_MS = 20L

        // `      1795170000.123  1234  1250 D Tag     : message`
        private val LINE = Regex("""^\s*(\d+)\.(\d{3})\s+(\d+)\s+(\d+)\s+([VDIWEFA])\s+(.*?)\s*: ?(.*)$""")

        fun parse(line: String): Line? {
            if (line.startsWith("---------")) return null // "--------- beginning of main"
            val m = LINE.matchEntire(line) ?: return null
            val g = m.groupValues
            val ts = g[1].toLong() * 1000 + g[2].toLong()
            return Line(ts, g[3].toInt(), g[4].toInt(), g[5][0], g[6].trim(), g[7])
        }

        /** Logcat priority → console level; `System.out` is `log`, `System.err` is `error`. */
        fun levelOf(priority: Char, tag: String): String = when {
            tag == "System.out" -> "log"
            tag == "System.err" -> "error"
            else -> when (priority) {
                'V', 'D' -> "debug"
                'I' -> "info"
                'W' -> "warn"
                else -> "error"
            }
        }

        private fun isStackLine(s: String): Boolean {
            val t = s.trimStart()
            return t.startsWith("at ") || t.startsWith("Caused by:") || t.startsWith("Suppressed:") ||
                (t.startsWith("...") && t.endsWith("more"))
        }
    }
}
