package zeno.gmccpa

/**
 * Process-wide record of the app's ports, discovery services and startup steps, so the state of a
 * failed start can be written to the log before Restart Session or Stop tears it down.
 *
 * Observation only: nothing reads this to make a decision. The receiver's Rust-side ports are kept by
 * `receiver::portstat` and appended by the caller. "open" means this process holds the socket; it
 * does not show that the phone can reach it.
 *
 * Ages come from a monotonic clock, so a wall-clock step on the head unit cannot distort them.
 */
object PortStatus {
    const val CONTROL = "control tcp"
    const val NUDGE = "connect-out to phone"
    const val ADVERT_NSD = "advert (NsdManager)"
    const val ADVERT_SELF = "advert (self-hosted)"
    const val BROWSE = "browse _carplay-ctrl"

    private const val TIMELINE_MAX = 80

    private class Entry {
        var state = "not opened"
        var stateAt = 0L
        var connections = 0
        var lastConnection: String? = null
        var lastConnectionAt = 0L
        var lastError: String? = null
        var lastErrorAt = 0L
    }

    private val lock = Any()
    private val entries = LinkedHashMap<String, Entry>()
    private val timeline = ArrayDeque<Pair<Long, String>>()

    /** Monotonic milliseconds. Replaced only by tests. */
    @Volatile internal var clock: () -> Long = { System.nanoTime() / 1_000_000 }

    private fun entry(name: String) = entries.getOrPut(name) { Entry() }

    /** The current state of [name] ("open :7011", "closed: receiver stopped"). */
    fun state(name: String, state: String) = synchronized(lock) {
        val e = entry(name)
        e.state = state
        e.stateAt = clock()
    }

    /** A connection or request on [name]: inbound for a listener, outbound for [NUDGE]. */
    fun connection(name: String, what: String) = synchronized(lock) {
        val e = entry(name)
        e.connections++
        e.lastConnection = what
        e.lastConnectionAt = clock()
    }

    /** Kept until a newer error replaces it: a later success does not erase what went wrong. */
    fun error(name: String, what: String) = synchronized(lock) {
        val e = entry(name)
        e.lastError = what
        e.lastErrorAt = clock()
    }

    /** One startup step. The newest [TIMELINE_MAX] are kept, across receiver restarts. */
    fun step(what: String) = synchronized(lock) {
        if (timeline.size >= TIMELINE_MAX) timeline.removeFirst()
        timeline.addLast(clock() to what)
    }

    private fun ago(now: Long, at: Long): String {
        val ms = (now - at).coerceAtLeast(0L)
        return "${ms / 1000}.${(ms % 1000) / 100}s ago"
    }

    /** The report, one log line per element. Counts are since this app process started. */
    fun report(why: String): List<String> = synchronized(lock) {
        val now = clock()
        val out = ArrayList<String>(entries.size + timeline.size + 3)
        out += "==== PORT STATUS ($why) ===="
        for ((name, e) in entries) {
            val sb = StringBuilder("  $name: ${e.state}")
            if (e.stateAt != 0L) sb.append(" (${ago(now, e.stateAt)})")
            sb.append(" | count=${e.connections}")
            e.lastConnection?.let { sb.append(" last=$it (${ago(now, e.lastConnectionAt)})") }
            e.lastError?.let { sb.append(" | last error=$it (${ago(now, e.lastErrorAt)})") }
            out += sb.toString()
        }
        out += "  ---- startup steps, oldest first ----"
        if (timeline.isEmpty()) out += "  (none)"
        for ((at, what) in timeline) out += "  ${ago(now, at)}  $what"
        out
    }

    internal fun resetForTest() = synchronized(lock) {
        entries.clear()
        timeline.clear()
    }
}
