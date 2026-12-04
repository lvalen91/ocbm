package zeno.gmccpa.assist

/**
 * Which CarPlay calls are ringing in, from the iPhone's `0x4155 CallStateUpdate` records (the `:9004`
 * metadata seam's `{"kind":"callState",…}` JSON, `iap2-core` `metadata::call_state`).
 *
 * Read by the steering-wheel Voice tap ([Assistant.onWheelPress]): a ringing incoming call is answered
 * (telephony HID Hook Switch), anything else opens Siri. Spec values (`tools/i2mspec_dump.py --message
 * 0x4155`): Status 2 = Ringing, Direction 1 = Incoming. Each record is one call, keyed by CallUUID; a
 * record without one (the idle `Status=0` snapshot) clears everything. A ringing entry older than
 * [STALE_MS] is ignored, so a lost "no longer ringing" update cannot turn every later press into an
 * answer.
 *
 * Every field of a record is optional on the wire: a record without a status is not acted on (the
 * caller skips it), and one without a direction keeps the direction last seen for that call
 * ([resolveDirection]).
 *
 * After an answer is sent ([markAnswered]) the tracker holds for [ANSWER_LATCH_MS], or until the iPhone
 * reports that call in another state: a second press in that window sends nothing (a second Hook Switch
 * could hang the answered call up), and a late "still ringing" record for it is not taken as a new ring.
 *
 * Pure state (clock injected) so it is host-JVM testable; all calls are thread-safe.
 */
class CarPlayCalls(private val clock: () -> Long = System::currentTimeMillis) {
    private val ringing = HashMap<String, Long>()     // CallUUID (or "?") -> when it started ringing
    private val answered = HashMap<String, Long>()    // CallUUID (or "?") -> when an answer was sent
    private val directions = HashMap<String, Int>()   // CallUUID -> last direction seen
    private var answeredAt: Long? = null

    @Synchronized
    fun onCallState(status: Int, direction: Int, uuid: String?) {
        if (uuid.isNullOrEmpty() && status == STATUS_DISCONNECTED) { clearAll(); return }
        val key = uuid?.takeIf { it.isNotEmpty() } ?: "?"
        if (status == STATUS_RINGING && direction == DIRECTION_INCOMING) {
            if (!wasAnsweredLocked(key)) ringing.putIfAbsent(key, clock())
        } else {
            ringing.remove(key)
            answered.remove(key)
            if (status == STATUS_DISCONNECTED) directions.remove(key)
        }
    }

    /** [given] when the record carried a direction (remembered for [uuid]), else the one last seen, else 0. */
    @Synchronized
    fun resolveDirection(uuid: String?, given: Int?): Int {
        val key = uuid?.takeIf { it.isNotEmpty() } ?: return given ?: 0
        if (given != null) { directions[key] = given; return given }
        return directions[key] ?: 0
    }

    @Synchronized
    fun incomingRinging(): Boolean {
        val now = clock()
        ringing.values.removeIf { now - it > STALE_MS }
        return ringing.isNotEmpty()
    }

    /** An answer (or decline) was just sent for whatever is ringing: hold, see the class doc. */
    @Synchronized
    fun markAnswered() {
        val now = clock()
        for (k in ringing.keys) answered[k] = now
        ringing.clear()
        answeredAt = now
    }

    /** True within [ANSWER_LATCH_MS] of [markAnswered]: a wheel press then sends nothing. */
    @Synchronized
    fun answerLatched(): Boolean = answeredAt?.let { clock() - it < ANSWER_LATCH_MS } == true

    /** True when an answer was sent for [uuid] within [ANSWER_LATCH_MS] and the iPhone has not moved it on. */
    @Synchronized
    fun wasAnswered(uuid: String?): Boolean = wasAnsweredLocked(uuid?.takeIf { it.isNotEmpty() } ?: "?")

    private fun wasAnsweredLocked(key: String): Boolean {
        val at = answered[key] ?: return false
        if (clock() - at < ANSWER_LATCH_MS) return true
        answered.remove(key)
        return false
    }

    /** Session end: nothing rings, nothing is held. */
    @Synchronized
    fun reset() = clearAll()

    private fun clearAll() {
        ringing.clear(); answered.clear(); directions.clear()
        answeredAt = null
    }

    companion object {
        const val STATUS_DISCONNECTED = 0
        const val STATUS_RINGING = 2
        const val DIRECTION_INCOMING = 1
        /** Longer than any carrier ring-out (~60 s) with margin. */
        const val STALE_MS = 90_000L
        /** How long a sent answer holds off a second one (the iPhone reports the change well within it). */
        const val ANSWER_LATCH_MS = 3_000L

        /** The process-wide tracker the metadata seam feeds and the assistant session reads. */
        val live = CarPlayCalls()
    }
}
