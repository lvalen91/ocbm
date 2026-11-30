package zeno.gmccpa.bt

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.Arrays
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Accessory-side iAP2 link + identify driver for Mode B (the app driving the GM radio's own
 * Bluetooth). Faithful Kotlin port of btprobe's `Iap2Driver.java`, which was independently
 * cross-checked byte-for-byte against the OCBM Rust source
 * (`crates/vendor/iap2-core/src/{link,state,message}.rs`, `crates/vendor/wireless/src/bt_driver.rs`)
 * and proven live on the real GM radio against a real iPhone (it reached the radio's native
 * "Enable Wireless CarPlay" prompt).
 *
 * Wire invariants preserved exactly from the reference (do not alter):
 *  - SOP bytes 0xFF 0x5A; header checksum = `(0x100 - (sum & 0xff)) & 0xff` over the first 8 bytes.
 *  - Control-message body: `40 40`, big-endian 2-byte declared length, 2-byte message id, payload.
 *  - AuthV3 cert/sign bodies (0xAA01/0xAA03): a single TLV, param id 0x0000, raw bytes, big-endian
 *    2-byte length prefix = `4 + payload.length`.
 *  - State transitions: (0xAA00, Init)->(CertSent, SEND_CERT);
 *    (0xAA02, CertSent) extracts a 32-byte challenge from a fixed-format TLV (reject/hold on malformed
 *    structure) ->(SignSent, SIGN_CHALLENGE); (0xAA05, s>=SignSent)->Authenticated.
 *
 * The ONE substantive difference from btprobe: this sends the REAL vehicle hotspot credentials in the
 * 0x5703 reply (btprobe sent DUMMY placeholders — it only proved the reply path). Everything else,
 * including the identification-information TLV layout, is the faithful accessory behaviour.
 */
internal class Iap2Driver(
    private val input: InputStream,
    private val output: OutputStream,
    private val closer: Runnable,
    private val tag: String,
    private val log: (String) -> Unit,
    private val budgetMs: Long,
    skipAuth: Boolean,
    private val btMac: ByteArray,
    private val name: String,
    private val wifi: WifiConfig,
    private val signer: AuthV3Signer?,
    /** Progress hook for the caller (status + receiver dial-out gate). Observes only; sends nothing. */
    private val onEvent: (Event) -> Unit = {},
) {
    /** The vehicle hotspot details the 0x5703 handoff hands the iPhone. */
    data class WifiConfig(val ssid: String, val pass: String?, val secType: Int?, val channel: Int?)

    /**
     * [IDENTIFIED]: the link reached `Identified` (MFi authenticated, then 0x1D02 IdentificationAccepted)
     * — Mode B's equivalent of Mode A's "OCBM link up". [WIFI_SENT]: the 0x5703 handoff was written.
     */
    enum class Event { IDENTIFIED, WIFI_SENT }

    // skipAuth is a bench-only shortcut (accept 0x1D00 without MFi); it never applies with a signer.
    private val skipAuth: Boolean = skipAuth && signer == null

    private val link = Link()
    private var st = State.Init
    // DEVIATION from bt_driver.rs (deliberate, bench-found 2026-11-29): bt_driver gates SYN resends on
    // `st == State.Init` only, and a SYN-ACK does not change State, so it keeps re-SYNing an already-up
    // link until the first auth/identify message moves st. Gate on linkUp too.
    private var linkUp = false
    private var identified = false
    private var start = 0L
    private var acc = ByteArray(0)

    private fun logm(m: String) = log("IAP2[$tag] $m")

    /** A throwing observer must never break the link. */
    private fun fire(e: Event) {
        try { onEvent(e) } catch (t: Throwable) { logm("event $e observer threw: ${t.javaClass.simpleName}: ${t.message}") }
    }

    private fun abortNow(): Boolean = !identified && System.currentTimeMillis() - start >= budgetMs

    private fun write(d: ByteArray, what: String): Boolean {
        if (abortNow()) { logm("write($what) refused: pre-Identify budget expired"); return false }
        return try {
            output.write(d); output.flush()
            var sent = "TX $what (${d.size} B)"
            if (signer == null) sent += ": " + hex(d, 0, minOf(d.size, 64)) + if (d.size > 64) "..." else ""
            logm(sent)
            true
        } catch (e: IOException) { logm("TX $what failed: ${e.message}"); false }
    }

    /** Runs the session to completion on the calling thread. */
    fun run() {
        start = System.currentTimeMillis()
        val q = LinkedBlockingQueue<ByteArray>()
        val reader = Thread({
            val buf = ByteArray(8192)
            try {
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    if (n > 0) q.offer(buf.copyOf(n))
                }
            } catch (e: IOException) { logm("reader: ${e.message}") }
            q.offer(EOF)
        }, "Iap2Reader-$tag").apply { isDaemon = true }
        reader.start()

        try {
            if (!write(DETECT, "DETECT prelude")) { logm("failed to write detect prelude -- aborting session start"); return }
            val syn = link.buildSyn(SYN_PARAMS)
            if (!write(syn, "SYN")) { logm("failed to write initial SYN -- aborting session start"); return }
            var lastSyn = System.currentTimeMillis()
            var synResends = 0
            while (true) {
                if (!identified && System.currentTimeMillis() - start >= budgetMs) {
                    logm("handshake budget (${budgetMs / 1000}s) expired before Identify"); break
                }
                val chunk: ByteArray? = try { q.poll(1000, TimeUnit.MILLISECONDS) }
                    catch (ie: InterruptedException) { logm("interrupted"); break }
                if (chunk == null) {
                    if (!linkUp && st == State.Init && synResends < SYN_RESEND_MAX && System.currentTimeMillis() - lastSyn >= 1000) {
                        synResends++
                        write(syn, "SYN resend $synResends/$SYN_RESEND_MAX")
                        lastSyn = System.currentTimeMillis()
                        if (synResends == SYN_RESEND_MAX)
                            logm("SYN resend budget exhausted (10 total, Apple NotifyConnectionFail at 11) -- waiting passively")
                    }
                    continue
                }
                if (chunk === EOF) { logm("peer closed the RFCOMM connection"); break }
                if (signer == null) logm("RX raw (${chunk.size} B): " + hex(chunk, 0, minOf(chunk.size, 96)) + if (chunk.size > 96) "..." else "")
                acc = acc + chunk
                if (process()) break
            }
        } finally {
            logm("exit state=$st identified=$identified elapsed=${System.currentTimeMillis() - start}ms")
            closer.run()
        }
    }

    /** bt_driver::process -- drain all complete frames, resync past junk / corrupt-length heads, retain partial tail. */
    private fun process(): Boolean {
        var off = 0
        var skipped = 0
        while (off < acc.size) {
            val plen = packetLen(acc, off, acc.size - off)
            if (plen > 0) {
                if (skipped > 0) { logm("resync: skipped $skipped non-frame byte(s)"); skipped = 0 }
                if (processOne(acc.copyOfRange(off, off + plen))) {
                    acc = acc.copyOfRange(off + plen, acc.size)
                    return true
                }
                off += plen
            } else {
                val partial = (acc[off].toInt() and 0xff) == SOP1 &&
                    (off + 1 >= acc.size || (acc[off + 1].toInt() and 0xff) == SOP2) &&
                    (off + 4 > acc.size || (((acc[off + 2].toInt() and 0xff) shl 8) or (acc[off + 3].toInt() and 0xff)) >= 9)
                if (partial) break
                off++; skipped++
            }
        }
        if (skipped > 0) logm("resync: skipped $skipped non-frame byte(s)")
        acc = acc.copyOfRange(off, acc.size)
        if (acc.isNotEmpty()) logm("reassembly: retaining ${acc.size} B partial frame for next read")
        if (acc.size > MAX_REASSEMBLY) {
            logm("RFCOMM reassembly: dropping ${acc.size} desynced bytes (no frame boundary)")
            acc = ByteArray(0)
        }
        return false
    }

    /** bt_driver::process_one. Returns true to abort. */
    private fun processOne(data: ByteArray): Boolean {
        val rx = link.parse(data, 0, data.size)
        if (rx == null) { logm("frame failed checksum/parse -- dropped: " + hex(data, 0, minOf(data.size, 32))); return false }
        if (rx.isSynAck()) {
            linkUp = true
            logm("SYN-ACK -- link up (peer seq=${rx.seq} ack=${rx.ack} params=" + hex(rx.payload, 0, rx.payload.size) + ")")
            return !write(link.buildAck(), "ACK (for SYN-ACK)")
        }
        if (rx.payload.isEmpty()) { logm("RX bare ACK seq=${rx.seq} ack=${rx.ack}"); return false }
        if (rx.sess == 2) return !write(link.buildAck(), "ACK (sess 2)")
        val msgId = parseMsgId(rx.payload)
        if (msgId < 0) { logm("RX sess=${rx.sess} payload without 40 40 control header -- ignored"); return false }
        if (!write(link.buildAck(), "ACK (for 0x%04X)".format(msgId))) return true

        if (msgId in MSG_REQUEST_AUTHENTICATION_CERTIFICATE..MSG_AUTHENTICATION_SUCCEEDED) {
            if (signer != null && (!linkUp || rx.sess != 1 || !validControlLength(rx.payload))) {
                logm("Authv3 ignored a message outside the active control session or with invalid length")
                return false
            }
            if (signer == null && (msgId == MSG_REQUEST_AUTHENTICATION_CERTIFICATE || msgId == MSG_REQUEST_AUTHENTICATION_CHALLENGE_RESPONSE))
                logm("RX 0x%04X MFi request ignored (Authv3 test disabled)".format(msgId))
        }

        if (msgId == MSG_REQUEST_ACCESSORY_WIFI_CONFIG) {
            logm("RX 0x5702 RequestAccessoryWiFiConfig -> replying 0x5703 with the vehicle hotspot (ssid=\"${wifi.ssid}\" pass=<hidden> sec=${wifi.secType} channel=${wifi.channel ?: "<omitted>"})")
            val body = buildAccessoryWifiConfig(wifi.ssid, wifi.pass, wifi.secType, wifi.channel)
            val sent = write(link.buildMsg(1, MSG_ACCESSORY_WIFI_CONFIG, body), "0x5703 AccessoryWiFiConfigurationInformation")
            logm("0x5703 reply sent=$sent")
            if (sent) fire(Event.WIFI_SENT)
            return !sent
        }
        if (msgId == MSG_DEVICE_TRANSPORT_IDENTIFIER_NOTIFICATION) {
            logm("RX 0x4E0E DeviceTransportIdentifier body=" + hex(rx.payload, 6, rx.payload.size - 7))
        } else if (st.ordinal >= State.Identified.ordinal &&
            msgId != 0x5001 && msgId != 0x5201 && msgId != 0x5202 && msgId != MSG_AUTHENTICATION_SUCCEEDED &&
            msgId != MSG_IDENTIFICATION_ACCEPTED && msgId != MSG_CAR_PLAY_AVAILABILITY) {
            logm("RX unrecognized 0x%04X (%d B): %s".format(msgId, rx.payload.size, hex(rx.payload, 0, rx.payload.size)))
        }
        if (msgId == MSG_IDENTIFICATION_REJECTED)
            logm("RX 0x1D03 IdentificationRejected raw payload: " + hex(rx.payload, 0, rx.payload.size))

        val step = onMessage(st, msgId, rx.payload)
        return when (execute(step.action)) {
            0 -> {
                st = step.next
                val wasIdentified = identified
                if (st.ordinal >= State.Identified.ordinal) identified = true
                logm("RX 0x%04X -> %s".format(msgId, st))
                if (identified && !wasIdentified) fire(Event.IDENTIFIED)
                false
            }
            1 -> { logm("RX 0x%04X: action failed, state held".format(msgId)); false }
            else -> { logm("RX 0x%04X -> ABORT".format(msgId)); true }
        }
    }

    /** 0 = commit, 1 = no-commit, 2 = abort. */
    private fun execute(a: Action): Int = when (a.kind) {
        Kind.SEND_CERT, Kind.SIGN_CHALLENGE -> {
            val cert = a.kind == Kind.SEND_CERT
            try {
                val s = signer!!
                val value = if (cert) s.certificate() else s.sign(a.challenge!!)
                val id = if (cert) MSG_AUTHENTICATION_CERTIFICATE else MSG_AUTHENTICATION_RESPONSE
                if (write(link.buildMsg(1, id, Tlv().bytes(0, value).get()), "Authv3 0x%04X (%d bytes)".format(id, value.size))) 0 else 2
            } catch (e: IOException) { logm("Authv3: ${e.message}"); 1 }
        }
        Kind.SEND_IDENTIFY -> {
            val ib = buildIdentInfo(name, btMac, emptyList())
            if (write(link.buildMsg(1, MSG_IDENTIFICATION_INFORMATION, ib), "0x1D01 IdentificationInformation (${ib.size} B body, wireless transport)")) 0 else 2
        }
        Kind.RETRY_IDENTIFY -> {
            val ib = buildIdentInfo(name, btMac, a.excl ?: emptyList())
            if (write(link.buildMsg(1, MSG_IDENTIFICATION_INFORMATION, ib), "0x1D01 retry, stripped ${a.excl} (${ib.size} B body)")) 0 else 2
        }
        Kind.NOTE -> { logm("NOTE ${a.note}"); 0 }
        Kind.IGNORE -> 0
        Kind.ABORT -> 2
    }

    private fun onMessage(s: State, id: Int, pl: ByteArray): Step {
        when (id) {
            MSG_REQUEST_AUTHENTICATION_CERTIFICATE ->
                if (signer != null && s == State.Init) return Step(State.CertSent, Action(Kind.SEND_CERT))
            MSG_REQUEST_AUTHENTICATION_CHALLENGE_RESPONSE ->
                // One parameter (ID 0, length 36) containing the already-hashed 32-byte digest.
                if (signer != null && s == State.CertSent) {
                    if (pl.size == 43 && pl[6].toInt() == 0 && pl[7].toInt() == 36 && pl[8].toInt() == 0 && pl[9].toInt() == 0) {
                        return Step(State.SignSent, Action(Kind.SIGN_CHALLENGE).also { it.challenge = pl.copyOfRange(10, 42) })
                    }
                    logm("Authv3 challenge has invalid control length or parameter")
                }
            MSG_AUTHENTICATION_SUCCEEDED ->
                if (s.ordinal >= State.SignSent.ordinal) {
                    val next = if (s.ordinal > State.Authenticated.ordinal) s else State.Authenticated
                    return Step(next, Action(Kind.NOTE).also { it.note = "AuthSuccess" })
                }
            MSG_AUTHENTICATION_FAILED -> return Step(s, Action(Kind.ABORT))
            MSG_START_IDENTIFICATION -> {
                val authed = s.ordinal >= State.Authenticated.ordinal
                val allowed = (authed || (skipAuth && s == State.Init)) && s.ordinal < State.IdentSent.ordinal
                if (allowed) {
                    if (!authed) logm("BENCH-ONLY skipauth: accepting 0x1D00 from Init (state.rs requires Authenticated first)")
                    return Step(State.IdentSent, Action(Kind.SEND_IDENTIFY))
                }
                if (!authed && s.ordinal < State.IdentSent.ordinal)
                    logm("RX 0x1D00 before Authenticated -- ignored (faithful state.rs guard)")
            }
            MSG_IDENTIFICATION_ACCEPTED ->
                if (s.ordinal >= State.IdentSent.ordinal)
                    return Step(State.Identified, Action(Kind.NOTE).also { it.note = "IdentifyAccept" })
            MSG_IDENTIFICATION_REJECTED -> {
                if (s == State.IdentSent)
                    return Step(State.IdentRetried, Action(Kind.RETRY_IDENTIFY).also { it.excl = parseRejectedParamIds(stripHeader(pl)) })
                if (s == State.IdentRetried) return Step(s, Action(Kind.ABORT))
            }
            MSG_CAR_PLAY_AVAILABILITY -> return Step(s, Action(Kind.NOTE).also { it.note = "CarPlayAvailability" })
        }
        return Step(s, Action(Kind.IGNORE))
    }

    // ---- link framing (link.rs) --------------------------------------------------------------------

    /** A parsed link packet; payload = b[9..declared_len] (still carries the trailing payload checksum). */
    private class Rx {
        var ctl = 0; var seq = 0; var ack = 0; var sess = 0; var payload = ByteArray(0)
        fun isSynAck(): Boolean = (ctl and 0xC0) == 0xC0
    }

    private class Link {
        var mySeq = 0
        var peerSeq = 0

        fun buildSyn(params: ByteArray): ByteArray {
            val total = 9 + 16 + 1
            val p = ByteArray(total)
            p[0] = SOP1.toByte(); p[1] = SOP2.toByte(); p[2] = (total shr 8).toByte(); p[3] = total.toByte()
            p[4] = CTL_SYN.toByte(); p[5] = mySeq.toByte(); p[6] = 0; p[7] = 0
            mySeq = (mySeq + 1) and 0xff
            p[8] = cks(p, 0, 8).toByte()
            System.arraycopy(params, 0, p, 9, 16)
            p[25] = cks(params, 0, 16).toByte()
            return p
        }

        fun buildMsg(sess: Int, msgId: Int, body: ByteArray): ByteArray {
            val pl = msgPayload(msgId, body)
            val total = 9 + pl.size + 1
            val p = ByteArray(total)
            p[0] = SOP1.toByte(); p[1] = SOP2.toByte(); p[2] = (total shr 8).toByte(); p[3] = total.toByte()
            p[4] = CTL_ACK.toByte(); p[5] = mySeq.toByte(); p[6] = peerSeq.toByte(); p[7] = sess.toByte()
            mySeq = (mySeq + 1) and 0xff
            p[8] = cks(p, 0, 8).toByte()
            System.arraycopy(pl, 0, p, 9, pl.size)
            p[total - 1] = cks(pl, 0, pl.size).toByte()
            return p
        }

        /** Bare ACK: header only, does NOT consume a seq (echoes my_seq-1). */
        fun buildAck(): ByteArray {
            val a = ByteArray(9)
            a[0] = SOP1.toByte(); a[1] = SOP2.toByte(); a[2] = 0; a[3] = 9; a[4] = CTL_ACK.toByte()
            a[5] = ((mySeq - 1) and 0xff).toByte(); a[6] = peerSeq.toByte(); a[7] = 0
            a[8] = cks(a, 0, 8).toByte()
            return a
        }

        /** Parse the FIRST link packet in b[off..off+len]; null if not a valid, checksum-correct frame. */
        fun parse(bb: ByteArray, off: Int, len: Int): Rx? {
            if (len < 9 || (bb[off].toInt() and 0xff) != SOP1 || (bb[off + 1].toInt() and 0xff) != SOP2) return null
            val dl = ((bb[off + 2].toInt() and 0xff) shl 8) or (bb[off + 3].toInt() and 0xff)
            if (dl < 9 || dl > len) return null
            if (cks(bb, off, 8) != (bb[off + 8].toInt() and 0xff)) return null
            val payload: ByteArray = if (dl > 9) {
                val dataLen = dl - 9 - 1
                if (cks(bb, off + 9, dataLen) != (bb[off + dl - 1].toInt() and 0xff)) return null
                Arrays.copyOfRange(bb, off + 9, off + dl)
            } else ByteArray(0)
            return Rx().also {
                it.ctl = bb[off + 4].toInt() and 0xff; it.seq = bb[off + 5].toInt() and 0xff
                it.ack = bb[off + 6].toInt() and 0xff; it.sess = bb[off + 7].toInt() and 0xff; it.payload = payload
                peerSeq = it.seq
            }
        }
    }

    // ---- state machine types -----------------------------------------------------------------------

    private enum class State { Init, CertSent, SignSent, Authenticated, IdentSent, IdentRetried, Identified }
    private enum class Kind { SEND_CERT, SIGN_CHALLENGE, SEND_IDENTIFY, RETRY_IDENTIFY, NOTE, ABORT, IGNORE }
    private class Action(val kind: Kind) { var note: String? = null; var excl: List<Int>? = null; var challenge: ByteArray? = null }
    private class Step(val next: State, val action: Action)

    // ---- TLV builder (message.rs) ------------------------------------------------------------------

    private class Tlv {
        private val o = ByteArrayOutputStream()
        private fun be16(v: Int) { o.write((v shr 8) and 0xff); o.write(v and 0xff) }
        fun str(pid: Int, s: String): Tlv { val d = s.toByteArray(Charsets.UTF_8); be16(4 + d.size + 1); be16(pid); o.write(d, 0, d.size); o.write(0); return this }
        fun bytes(pid: Int, d: ByteArray): Tlv { be16(4 + d.size); be16(pid); o.write(d, 0, d.size); return this }
        fun u8v(pid: Int, v: Int): Tlv { be16(5); be16(pid); o.write(v and 0xff); return this }
        fun u16v(pid: Int, v: Int): Tlv { be16(6); be16(pid); be16(v); return this }
        fun none(pid: Int): Tlv { be16(4); be16(pid); return this }
        fun get(): ByteArray = o.toByteArray()
    }

    companion object {
        // link.rs
        private const val SOP1 = 0xFF
        private const val SOP2 = 0x5A
        private const val CTL_SYN = 0x80
        private const val CTL_ACK = 0x40
        private val DETECT = byteArrayOf(0xFF.toByte(), 0x55, 0x02, 0x00, 0xEE.toByte(), 0x10)
        private val SYN_PARAMS = byteArrayOf(1, 32, 0x10, 0x00, 0x07, 0xD0.toByte(), 0x07, 0xD0.toByte(), 30, 6, 1, 0, 1, 2, 1, 1)

        // spec.rs message ids
        private const val MSG_START_IDENTIFICATION = 0x1D00
        private const val MSG_IDENTIFICATION_INFORMATION = 0x1D01
        private const val MSG_IDENTIFICATION_ACCEPTED = 0x1D02
        private const val MSG_IDENTIFICATION_REJECTED = 0x1D03
        private const val MSG_CAR_PLAY_AVAILABILITY = 0x4300
        private const val MSG_DEVICE_LANGUAGE_UPDATE = 0x4E0A
        private const val MSG_DEVICE_TIME_UPDATE = 0x4E0B
        private const val MSG_WIRELESS_CAR_PLAY_UPDATE = 0x4E0D
        private const val MSG_DEVICE_TRANSPORT_IDENTIFIER_NOTIFICATION = 0x4E0E
        private const val MSG_REQUEST_ACCESSORY_WIFI_CONFIG = 0x5702
        private const val MSG_ACCESSORY_WIFI_CONFIG = 0x5703
        private const val MSG_REQUEST_AUTHENTICATION_CERTIFICATE = 0xAA00
        private const val MSG_REQUEST_AUTHENTICATION_CHALLENGE_RESPONSE = 0xAA02
        private const val MSG_AUTHENTICATION_CERTIFICATE = 0xAA01
        private const val MSG_AUTHENTICATION_RESPONSE = 0xAA03
        private const val MSG_AUTHENTICATION_FAILED = 0xAA04
        private const val MSG_AUTHENTICATION_SUCCEEDED = 0xAA05

        private const val MAX_REASSEMBLY = 8192
        private const val SYN_RESEND_MAX = 9

        private val EOF = ByteArray(0)

        /** REQUIRED_IDENT_PARAMS from message.rs: never stripped on a 0x1D03 retry. */
        private val REQUIRED_IDENT_PARAMS = intArrayOf(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 13)

        private fun cks(a: ByteArray, off: Int, len: Int): Int {
            var s = 0
            for (i in off until off + len) s += a[i].toInt() and 0xff
            return (0x100 - (s and 0xff)) and 0xff
        }

        private fun msgPayload(msgId: Int, body: ByteArray): ByteArray {
            val total = 6 + body.size
            val pl = ByteArray(total)
            pl[0] = 0x40; pl[1] = 0x40; pl[2] = (total shr 8).toByte(); pl[3] = total.toByte()
            pl[4] = (msgId shr 8).toByte(); pl[5] = msgId.toByte()
            System.arraycopy(body, 0, pl, 6, body.size)
            return pl
        }

        /** link::packet_len: declared length of first frame, or -1. */
        private fun packetLen(bb: ByteArray, off: Int, len: Int): Int {
            if (len < 9 || (bb[off].toInt() and 0xff) != SOP1 || (bb[off + 1].toInt() and 0xff) != SOP2) return -1
            val dl = ((bb[off + 2].toInt() and 0xff) shl 8) or (bb[off + 3].toInt() and 0xff)
            if (dl < 9 || dl > len) return -1
            return dl
        }

        private fun parseMsgId(pl: ByteArray): Int {
            if (pl.size < 6 || pl[0].toInt() != 0x40 || pl[1].toInt() != 0x40) return -1
            return ((pl[4].toInt() and 0xff) shl 8) or (pl[5].toInt() and 0xff)
        }

        private fun stripHeader(pl: ByteArray): ByteArray = if (pl.size > 6) pl.copyOfRange(6, pl.size) else ByteArray(0)

        // Rx.payload includes the link checksum after the declared control message.
        private fun validControlLength(pl: ByteArray): Boolean =
            pl.size >= 7 && (((pl[2].toInt() and 0xff) shl 8) or (pl[3].toInt() and 0xff)) == pl.size - 1

        private fun be16List(vararg ids: Int): ByteArray {
            val o = ByteArray(ids.size * 2)
            for (i in ids.indices) { o[2 * i] = (ids[i] shr 8).toByte(); o[2 * i + 1] = ids[i].toByte() }
            return o
        }

        /**
         * Wireless-arm IdentificationInformation (0x1D01) body, mirroring build_ident_info_excluding's
         * Wireless branch (params 0-9, 12, 13, 17, 20 baseline, 24). The accessory name is gm_ccpa's own
         * (passed in); the remaining strings are the faithful accessory labels.
         */
        private fun buildIdentInfo(name: String, btMac: ByteArray, excludeIn: List<Int>): ByteArray {
            val ex = ArrayList<Int>()
            for (i in excludeIn) if (i !in REQUIRED_IDENT_PARAMS) ex.add(i)
            val out = ByteArrayOutputStream()
            val groups = arrayOfNulls<Tlv>(25)
            groups[0] = Tlv().str(0, name)
            groups[1] = Tlv().str(1, "gmccpa-iap2-1.0")
            groups[2] = Tlv().str(2, "gm_ccpa CarPlay receiver")
            groups[3] = Tlv().str(3, "GMCCPA-0000")
            groups[4] = Tlv().str(4, "1.0.0")
            groups[5] = Tlv().str(5, "1.0.0")
            groups[6] = Tlv().bytes(6, be16List(MSG_ACCESSORY_WIFI_CONFIG))
            groups[7] = Tlv().bytes(7, be16List(MSG_DEVICE_LANGUAGE_UPDATE, MSG_DEVICE_TIME_UPDATE,
                MSG_REQUEST_ACCESSORY_WIFI_CONFIG, MSG_WIRELESS_CAR_PLAY_UPDATE, MSG_DEVICE_TRANSPORT_IDENTIFIER_NOTIFICATION))
            groups[8] = Tlv().u8v(8, 2)
            groups[9] = Tlv().u16v(9, 0)
            groups[12] = Tlv().str(12, "en")
            groups[13] = Tlv().str(13, "en")
            val g17 = Tlv().u16v(0, 1).str(1, "IAP2-Bluetooth").none(2).bytes(3, btMac).get()
            groups[17] = Tlv().bytes(17, g17)
            val g20 = Tlv().u16v(0, 1).str(1, name).u8v(2, 0 /* gasoline */).str(6, name).get()
            groups[20] = Tlv().bytes(20, g20)
            val g24 = Tlv().u16v(0, 2).str(1, "IAP2-Wireless").none(2).none(4).get()
            groups[24] = Tlv().bytes(24, g24)
            for (pid in groups.indices) {
                val g = groups[pid] ?: continue
                if (ex.contains(pid)) continue
                val b = g.get(); out.write(b, 0, b.size)
            }
            return out.toByteArray()
        }

        /** message::parse_rejected_param_ids: top-level param ids of the 0x1D03 body. */
        private fun parseRejectedParamIds(body: ByteArray): List<Int> {
            val ids = ArrayList<Int>()
            var i = 0
            while (i + 4 <= body.size) {
                val len = ((body[i].toInt() and 0xff) shl 8) or (body[i + 1].toInt() and 0xff)
                val pid = ((body[i + 2].toInt() and 0xff) shl 8) or (body[i + 3].toInt() and 0xff)
                if (len < 4 || i + len > body.size) break
                ids.add(pid); i += len
            }
            return ids
        }

        /** wifi_handoff::build_accessory_wifi_configuration_information: params 1..=4 ascending, NO param 0. */
        private fun buildAccessoryWifiConfig(ssid: String, pass: String?, secType: Int?, channel: Int?): ByteArray {
            val t = Tlv().str(1, ssid)
            if (pass != null) t.str(2, pass)
            if (secType != null) t.u8v(3, secType)
            if (channel != null) t.u8v(4, channel)
            return t.get()
        }

        private fun hex(a: ByteArray, off: Int, n: Int): String {
            val sb = StringBuilder()
            var i = off
            while (i < off + n && i < a.size) { sb.append("%02x".format(a[i].toInt() and 0xff)); i++ }
            return sb.toString()
        }
    }
}
