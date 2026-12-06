package com.carlink.aa

import com.carlink.ocbm.OcbmClient
import java.io.ByteArrayOutputStream
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/** A blocking byte stream for the AA session (the OCBM CH_IP relay to the box's aa-bridge). */
interface AaTransport {
    /** Exactly [n] bytes, or null on EOF / stall / error. */
    fun readExact(n: Int): ByteArray?

    fun write(data: ByteArray): Boolean

    fun close()

    /** Writes queued but not yet on the wire, for droppable traffic to back off on. */
    val writeBacklog: Int
}

/**
 * Where the session hands decoded A/V. Implemented by [AaController], which owns the renderer, the audio
 * tracks and the mic so this class stays a protocol engine (macOS: AASession + VideoDecoder + AudioPlayer).
 */
interface AaSink {
    /** Null mode asks the host to report its current display ownership. */
    fun onVideoFocus(
        session: AaSession,
        mode: Long?,
        unsolicited: Boolean,
    )

    /** Annex-B parameter sets (CODEC_CONFIG). */
    fun onVideoConfig(annexB: ByteArray)

    /** One Annex-B access unit (timestamp already stripped). */
    fun onVideoFrame(annexB: ByteArray)

    /** MEDIA_START / MEDIA_STOP on video: a new encoder lifetime begins or ends. */
    fun onVideoReset(why: String)

    fun onAudio(
        sink: AaCapability.AudioSink,
        pcm: ByteArray,
    )

    fun onAudioStop(sink: AaCapability.AudioSink)

    /** The phone opened the mic; return false when it cannot be captured (the phone is then told so). */
    fun onMicOpen(): Boolean

    fun onMicClose()
}

/**
 * The Android Auto head-unit session, port of the macOS host's `AA/AASession.swift` (itself a port of the
 * device-proven `host/aa-headunit`): VERSION → encapsulated TLS → AUTH_COMPLETE → SERVICE_DISCOVERY → event
 * loop (channel opens, focus, ping, sensors, video Setup/Start/CodecConfig/Data, the audio sinks, the mic)
 * → BYEBYE. [run] blocks on the calling thread; input, sensors and mic are sent from any thread.
 *
 * Locking (AASession.swift): `sendLock` → `tlsLock`, and nothing is acquired under `tlsLock`. Encrypt and
 * write are one critical section under `sendLock`, because two senders encrypting under the TLS lock and
 * writing in the other order would put records on the wire out of sequence — fatal for the phone.
 */
@Suppress("TooManyFunctions") // mirrors AASession.swift message by message
class AaSession(
    private val transport: AaTransport,
    private val tls: AaTls,
    private val cap: AaCapability,
    private val sink: AaSink,
    private val log: (String) -> Unit,
) {
    private val tlsLock = ReentrantLock()
    private val sendLock = ReentrantLock()
    private val stateLock = Any()

    @Volatile private var tlsReady = false
    private var byebyeSent = false

    @Volatile private var shutdownRequested = false
    private var remoteByebye = false
    private var mediaAcksEnabled = true
    private var videoSessionId = 0L
    private val audioSessions = HashMap<Int, Long>()
    private val audioFrames = HashMap<Int, Int>()

    @Volatile private var micActive = false
    private var micFrames = 0
    private var micDropped = 0
    private var videoFrames = 0
    private var pingRequests = 0
    private var rxBytes = 0L
    private var txBytes = 0L
    private var lastStats = 0L
    private val startNs = System.nanoTime()

    @Volatile private var liveNight: Boolean? = null

    @Volatile private var liveDriving: Boolean? = null

    // Per-channel reassembly holds PLAINTEXT: one TLS stream spans all channels and the phone interleaves
    // fragments, so ciphertext must be decrypted strictly in arrival order (AASession.swift recvMsg).
    private val partial = HashMap<Int, ByteArrayOutputStream>()

    // ---- outbound -----------------------------------------------------------------------------------

    private fun sendMsg(
        ch: Int,
        id: Int,
        encrypted: Boolean,
        control: Boolean,
        body: ByteArray,
    ): Boolean =
        sendLock.withLock {
            val payload = AaWire.withMessageId(id, body)
            // u16 frame length, BULK only: check the PLAINTEXT before encrypting — dropping after the cipher
            // advanced would leave a hole in the TLS stream the phone can never recover from.
            if (payload.size > MAX_MESSAGE) {
                log("send DROPPED ch=$ch id=$id: ${payload.size} B exceeds the frame limit")
                return@withLock false
            }
            val framePayload =
                if (encrypted) {
                    tlsLock.withLock { if (tlsReady) tls.encrypt(payload) else null } ?: return@withLock false
                } else {
                    payload
                }
            if (framePayload.size > 0xFFFF) return@withLock false
            txBytes += framePayload.size
            transport.write(AaWire.encodeFrame(ch, encrypted, control, framePayload))
        }

    private fun sendEnc(
        ch: Int,
        id: Int,
        body: ByteArray,
        control: Boolean = false,
    ) = sendMsg(ch, id, true, control, body)

    private fun sendPlain(
        ch: Int,
        id: Int,
        body: ByteArray,
    ) = sendMsg(ch, id, false, false, body)

    private fun claimByebye(): Boolean =
        synchronized(stateLock) {
            if (byebyeSent) false else true.also { byebyeSent = true }
        }

    // ---- inbound ------------------------------------------------------------------------------------

    private class Msg(
        val ch: Int,
        val encrypted: Boolean,
        val id: Int,
        val body: ByteArray,
    )

    @Suppress("CyclomaticComplexMethod", "LoopWithTooManyJumpStatements", "ReturnCount") // frame types x encryption x reassembly
    private fun recvMsg(): Msg? {
        while (true) {
            val hdr = transport.readExact(4) ?: return null
            val ch = hdr[0].toInt() and 0xFF
            val flags = hdr[1].toInt() and 0xFF
            val frameType = flags and AaWire.FT_BULK
            val encrypted = flags and AaWire.ENC_ENCRYPTED != 0
            val len = ((hdr[2].toInt() and 0xFF) shl 8) or (hdr[3].toInt() and 0xFF)
            if (frameType == AaWire.FT_FIRST) transport.readExact(4) ?: return null // u32 total (ignored)
            val payload = if (len == 0) ByteArray(0) else transport.readExact(len) ?: return null
            rxBytes += len
            val clear =
                if (encrypted) {
                    tlsLock.withLock { tls.decrypt(payload) } ?: run {
                        log("decrypt FAILED on ch=$ch ($len B frame) — ending the session")
                        return null
                    }
                } else {
                    payload
                }
            val whole: ByteArray =
                when (frameType) {
                    AaWire.FT_BULK -> if (clear.isEmpty()) continue else clear
                    AaWire.FT_FIRST -> {
                        partial[ch] = ByteArrayOutputStream(maxOf(clear.size * 2, 4096)).apply { write(clear) }
                        continue
                    }
                    else -> {
                        val acc = partial[ch] ?: continue // stray continuation
                        acc.write(clear)
                        if (acc.size() > MAX_REASSEMBLED) {
                            log("reassembled message on ch=$ch exceeded $MAX_REASSEMBLED B — ending the session")
                            return null
                        }
                        if (flags and AaWire.FT_LAST == 0) continue
                        partial.remove(ch)
                        acc.toByteArray().takeIf { it.isNotEmpty() } ?: continue
                    }
                }
            if (whole.size < 2) continue
            val id = ((whole[0].toInt() and 0xFF) shl 8) or (whole[1].toInt() and 0xFF)
            return Msg(ch, encrypted, id, whole.copyOfRange(2, whole.size))
        }
    }

    // ---- the session --------------------------------------------------------------------------------

    /** Run the whole session on the calling thread; returns when it ends. */
    fun runSession(onReady: () -> Unit) {
        try {
            if (handshake()) {
                onReady()
                eventLoop()
            }
        } finally {
            if (tlsReady && claimByebye()) sendEnc(AaWire.CH_CONTROL, AaWire.MSG_BYEBYE_REQUEST, AaWire.byebyeRequest())
            if (micActive) {
                micActive = false
                sink.onMicClose()
            }
            transport.close()
            val reason =
                when {
                    remoteByebye -> "remote BYEBYE"
                    shutdownRequested -> "local shutdown"
                    else -> "transport closed (stream ended / stall)"
                }
            log("session ended: $reason")
        }
    }

    @Suppress("CyclomaticComplexMethod", "ReturnCount") // every handshake step can fail the session
    private fun handshake(): Boolean {
        val v = byteArrayOf(0, AaWire.VERSION_MAJOR.toByte(), 0, AaWire.VERSION_MINOR.toByte())
        log("-> VERSION_REQUEST ${AaWire.VERSION_MAJOR}.${AaWire.VERSION_MINOR}")
        if (!sendPlain(AaWire.CH_CONTROL, AaWire.MSG_VERSION_REQUEST, v)) return false
        val vr = recvMsg()
        if (vr == null || vr.id != AaWire.MSG_VERSION_RESPONSE) {
            log("expected VERSION_RESPONSE")
            return false
        }
        if (vr.body.size >= 6) {
            val b = vr.body
            val major = ((b[0].toInt() and 0xFF) shl 8) or (b[1].toInt() and 0xFF)
            val minor = ((b[2].toInt() and 0xFF) shl 8) or (b[3].toInt() and 0xFF)
            val status = ((b[4].toInt() and 0xFF) shl 8) or (b[5].toInt() and 0xFF)
            log("<- VERSION_RESPONSE $major.$minor status=$status")
            // gearhead disables media acks at >= 6.0 and logs every one we send as an invalid header.
            mediaAcksEnabled = major < 6
            if (status == 0xFFFF) {
                log("version mismatch — abort")
                return false
            }
        }
        log("starting encapsulated TLS handshake")
        while (true) {
            val st = tlsLock.withLock { tls.handshakeStep() } ?: return false.also { log("TLS handshake failed") }
            while (true) {
                val out = tlsLock.withLock { tls.takeOutbound() } ?: break
                if (!sendPlain(AaWire.CH_CONTROL, AaWire.MSG_ENCAPSULATED_SSL, out)) return false
            }
            if (st == AaTls.Step.DONE) break
            val m = recvMsg()
            if (m == null || m.id != AaWire.MSG_ENCAPSULATED_SSL) {
                log("expected ENCAPSULATED_SSL")
                return false
            }
            tlsLock.withLock { tls.feed(m.body) }
        }
        val desc =
            tlsLock.withLock {
                tls.logPeerIssuer()
                tlsReady = true
                tls.describe()
            }
        log("TLS handshake COMPLETE: $desc")
        log("-> AUTH_COMPLETE")
        if (!sendPlain(AaWire.CH_CONTROL, AaWire.MSG_AUTH_COMPLETE, AaWire.statusOk())) return false

        val sd = recvMsg()
        if (sd == null || sd.id != AaWire.MSG_SERVICE_DISCOVERY_REQUEST) {
            log("expected SERVICE_DISCOVERY_REQUEST")
            return false
        }
        log(
            "-> SERVICE_DISCOVERY_RESPONSE: ${cap.resolution.w}x${cap.resolution.h}" +
                (if (cap.hasMargins) " margins ${cap.marginWidth}x${cap.marginHeight} (visible ${cap.visibleWidth}x${cap.visibleHeight})" else "") +
                " @${cap.frameRate.fps} ${if (cap.videoCodecHevc) "H.265" else "H.264"} density ${cap.density} " +
                "driver=${cap.driverSeat} night=${cap.nightMode} as \"${cap.name}\"",
        )
        return sendEnc(AaWire.CH_CONTROL, AaWire.MSG_SERVICE_DISCOVERY_RESPONSE, AaWire.serviceDiscoveryResponse(cap))
    }

    private fun eventLoop() {
        log("waiting for the phone to open channels...")
        while (true) {
            maybeLogStats()
            val m = recvMsg() ?: return log("stream ended")
            if (!handleControl(m) && !handleMedia(m)) handleOther(m)
            if (remoteByebye) return
        }
    }

    /** Control-channel messages and channel opens. True if handled. */
    private fun handleControl(m: Msg): Boolean {
        if (m.id == AaWire.MSG_CHANNEL_OPEN_REQUEST) {
            log("<- CHANNEL_OPEN ch=${m.ch} (${AaWire.channelName(m.ch)})")
            sendEnc(m.ch, AaWire.MSG_CHANNEL_OPEN_RESPONSE, AaWire.statusOk(), control = true)
            return true
        }
        if (m.ch != AaWire.CH_CONTROL) return false
        when (m.id) {
            AaWire.MSG_PING_REQUEST -> {
                pingRequests++
                sendMsg(AaWire.CH_CONTROL, AaWire.MSG_PING_RESPONSE, m.encrypted, false, AaWire.pingResponse(AaWire.fieldVarint(m.body, 1) ?: 0))
            }
            AaWire.MSG_NAV_FOCUS_REQUEST -> {
                log("<- NAV_FOCUS_REQUEST -> PROJECTED")
                sendEnc(AaWire.CH_CONTROL, AaWire.MSG_NAV_FOCUS_NOTIFICATION, AaWire.navFocusProjected())
            }
            AaWire.MSG_AUDIO_FOCUS_REQUEST -> {
                val t = AaWire.fieldVarint(m.body, 1) ?: (AaWire.AUDIO_FOCUS_TYPE_RELEASE + 1)
                val state = if (t == AaWire.AUDIO_FOCUS_TYPE_RELEASE) AaWire.AUDIO_FOCUS_STATE_LOSS else AaWire.AUDIO_FOCUS_STATE_GAIN
                sendEnc(AaWire.CH_CONTROL, AaWire.MSG_AUDIO_FOCUS_NOTIFICATION, AaWire.audioFocusNotification(state))
            }
            AaWire.MSG_BYEBYE_REQUEST -> {
                remoteByebye = true
                sendEnc(AaWire.CH_CONTROL, AaWire.MSG_BYEBYE_RESPONSE, ByteArray(0))
                claimByebye() // the phone said goodbye first: do not send one back
            }
            else -> return false
        }
        return true
    }

    /** Media SETUP, the audio sinks and the mic. True if handled. */
    @Suppress("CyclomaticComplexMethod")
    private fun handleMedia(m: Msg): Boolean {
        if (m.id == AaWire.MEDIA_SETUP) {
            sendEnc(m.ch, AaWire.MEDIA_CONFIG, AaWire.mediaConfigReady())
            if (m.ch == AaWire.CH_VIDEO) {
                sink.onVideoFocus(this, null, unsolicited = true)
            } else {
                cap.audioSink(m.ch)?.let { log("-> AUDIO CONFIG ready ch=${m.ch} (${it.label}) ${it.rate}Hz ${it.channels}ch") }
            }
            return true
        }
        if (m.ch == AaWire.CH_MICROPHONE) {
            handleMic(m)
            return true
        }
        val s = cap.audioSink(m.ch) ?: return false
        when (m.id) {
            AaWire.MEDIA_START -> {
                audioSessions[m.ch] = AaWire.fieldVarint(m.body, 1) ?: 0
                log("<- AUDIO START ch=${m.ch} (${s.label})")
            }
            AaWire.MEDIA_DATA, AaWire.MEDIA_DATA_NO_TS -> {
                // Ack first (our ack RTT is the phone's window) — only below protocol 6.0, see handshake().
                if (mediaAcksEnabled) sendEnc(m.ch, AaWire.MEDIA_ACK, AaWire.mediaAck(audioSessions[m.ch] ?: 0))
                val pcm = if (m.id == AaWire.MEDIA_DATA) (if (m.body.size > 8) m.body.copyOfRange(8, m.body.size) else ByteArray(0)) else m.body
                if (pcm.isNotEmpty()) sink.onAudio(s, pcm)
                val n = (audioFrames[m.ch] ?: 0) + 1
                audioFrames[m.ch] = n
                if (n == 1) log("audio ch=${m.ch} (${s.label}) first frame ${pcm.size} B")
            }
            AaWire.MEDIA_STOP -> {
                log("<- AUDIO STOP ch=${m.ch} (${s.label})")
                audioSessions.remove(m.ch)
                sink.onAudioStop(s)
            }
            else -> Unit
        }
        return true
    }

    private fun handleMic(m: Msg) {
        when (m.id) {
            AaWire.MIC_REQUEST -> {
                val open = (AaWire.fieldVarint(m.body, 1) ?: 0L) != 0L
                if (open) {
                    // Decline explicitly when capture is impossible: the phone would otherwise wait on an open mic.
                    val ok = sink.onMicOpen()
                    sendEnc(AaWire.CH_MICROPHONE, AaWire.MIC_RESPONSE, AaWire.micResponse(if (ok) 0 else 1, 1))
                    synchronized(stateLock) {
                        micFrames = 0
                    }
                    micActive = ok
                    log(if (ok) "<- MIC OPEN — capturing ${AaCapability.MIC.rate / 1000} kHz mono" else "<- MIC OPEN but no mic — DECLINED (status=1)")
                } else {
                    micActive = false
                    log("<- MIC CLOSE (sent $micFrames frames)")
                    sink.onMicClose()
                }
            }
            AaWire.MEDIA_STOP -> {
                micActive = false
                sink.onMicClose()
            }
            else -> Unit
        }
    }

    private fun handleOther(m: Msg) {
        when {
            m.ch == AaWire.CH_SENSOR && m.id == AaWire.SENSOR_REQUEST -> {
                val type = AaWire.fieldVarint(m.body, 1) ?: 0
                sendEnc(AaWire.CH_SENSOR, AaWire.SENSOR_RESPONSE, AaWire.statusOk())
                when (type) {
                    AaWire.SENSOR_TYPE_DRIVING_STATUS ->
                        sendEnc(AaWire.CH_SENSOR, AaWire.SENSOR_BATCH, AaWire.sensorBatchDriving(if (liveDriving == true) cap.drivingMask else 0))
                    AaWire.SENSOR_TYPE_NIGHT_MODE ->
                        sendEnc(AaWire.CH_SENSOR, AaWire.SENSOR_BATCH, AaWire.sensorBatchNight(liveNight ?: cap.nightMode))
                }
            }
            m.ch == AaWire.CH_INPUT && m.id == AaWire.INPUT_KEY_BINDING_REQUEST -> {
                log("<- KEY BINDING REQUEST (${m.body.size} B)")
                sendEnc(AaWire.CH_INPUT, AaWire.INPUT_KEY_BINDING_RESPONSE, AaWire.statusOk())
            }
            m.ch == AaWire.CH_VIDEO -> handleVideo(m)
            else -> Unit // unmodeled (metadata services are not declared yet)
        }
    }

    private fun handleVideo(m: Msg) {
        when (m.id) {
            AaWire.MEDIA_VIDEO_FOCUS_REQUEST -> {
                val mode = AaWire.fieldVarint(m.body, 2)
                log("<- VIDEO_FOCUS_REQUEST mode=$mode reason=${AaWire.fieldVarint(m.body, 3)}")
                sink.onVideoFocus(this, mode, unsolicited = false)
            }
            AaWire.MEDIA_START -> {
                videoSessionId = AaWire.fieldVarint(m.body, 1) ?: 0
                log("<- VIDEO START (session $videoSessionId)")
                // A new encoder lifetime: a CODEC_CONFIG and an IDR follow. Never decode it against the old one.
                sink.onVideoReset("video start")
            }
            AaWire.MEDIA_CODEC_CONFIG -> {
                log("<- CODEC_CONFIG (${m.body.size} B)")
                sink.onVideoConfig(m.body)
                if (mediaAcksEnabled) sendEnc(AaWire.CH_VIDEO, AaWire.MEDIA_ACK, AaWire.mediaAck(videoSessionId))
            }
            AaWire.MEDIA_DATA -> {
                if (mediaAcksEnabled) sendEnc(AaWire.CH_VIDEO, AaWire.MEDIA_ACK, AaWire.mediaAck(videoSessionId))
                if (m.body.size > 8) {
                    if (videoFrames == 0) log("first video frame (${m.body.size - 8} B)")
                    videoFrames++
                    sink.onVideoFrame(m.body.copyOfRange(8, m.body.size))
                }
            }
            // STOP ends the video session, not the connection: the phone sends it on every focus loss and
            // a START follows. Tearing the session down here was a latent killer (AASession.swift).
            AaWire.MEDIA_STOP -> {
                log("<- VIDEO STOP — waiting for the next START")
                sink.onVideoReset("video stop")
            }
            else -> Unit
        }
    }

    private fun maybeLogStats() {
        val now = System.nanoTime()
        if (now - lastStats < TimeUnit.SECONDS.toNanos(STATS_EVERY_S)) return
        lastStats = now
        log(
            "AA stats video=$videoFrames audio media=${audioFrames[AaWire.CH_MEDIA_AUDIO] ?: 0} " +
                "guidance=${audioFrames[AaWire.CH_GUIDANCE_AUDIO] ?: 0} system=${audioFrames[AaWire.CH_SYSTEM_AUDIO] ?: 0} " +
                "mic=$micFrames ping=$pingRequests | bytes rx=$rxBytes tx=$txBytes | backlog=${transport.writeBacklog}",
        )
    }

    // ---- input, sensors, mic (any thread) ------------------------------------------------------------

    /** One touch in VISIBLE coordinates ([AaCapability.touchWidth] x [AaCapability.touchHeight]). */
    fun sendTouch(
        x: Int,
        y: Int,
        action: Long,
        pointerId: Int = 0,
    ) {
        val ts = (System.nanoTime() - startNs)
        sendEnc(AaWire.CH_INPUT, AaWire.INPUT_REPORT, AaWire.inputReportTouch(ts, x.coerceIn(0, cap.touchWidth - 1), y.coerceIn(0, cap.touchHeight - 1), action, pointerId))
    }

    /** Key edge. Timestamp in MICROSECONDS since the epoch (openauto's working head unit; AASession.swift). */
    fun sendKey(
        key: AaCapability.Key,
        down: Boolean,
    ) {
        sendEnc(AaWire.CH_INPUT, AaWire.INPUT_REPORT, AaWire.inputReportKey(System.currentTimeMillis() * 1000, key.code, down))
        log("-> key $key ${if (down) "DOWN" else "UP"}")
    }

    fun notifyVideoFocus(
        mode: Long,
        unsolicited: Boolean,
    ): Boolean = sendEnc(AaWire.CH_VIDEO, AaWire.MEDIA_VIDEO_FOCUS_NOTIFICATION, AaWire.videoFocus(mode, unsolicited))

    fun setNightMode(on: Boolean) {
        liveNight = on
        if (sendEnc(AaWire.CH_SENSOR, AaWire.SENSOR_BATCH, AaWire.sensorBatchNight(on))) log("-> sensor night=$on")
    }

    fun setDrivingRestricted(restricted: Boolean) {
        liveDriving = restricted
        sendEnc(AaWire.CH_SENSOR, AaWire.SENSOR_BATCH, AaWire.sensorBatchDriving(if (restricted) cap.drivingMask else 0))
    }

    /** One captured mic buffer (16-bit LE PCM at [AaCapability.MIC]). Droppable under write backlog. */
    fun sendMicPcm(pcm: ByteArray) {
        if (!micActive || pcm.isEmpty()) return
        if (transport.writeBacklog > MIC_BACKLOG_DROP) {
            micDropped++
            if (micDropped % 50 == 1) log("mic backpressure — dropped $micDropped buffers")
            return
        }
        val ts = System.nanoTime() - startNs
        val frame = ByteArray(8 + pcm.size)
        for (i in 0 until 8) frame[i] = (ts ushr (8 * (7 - i))).toByte()
        System.arraycopy(pcm, 0, frame, 8, pcm.size)
        sendEnc(AaWire.CH_MICROPHONE, AaWire.MEDIA_DATA, frame)
        synchronized(stateLock) { micFrames++ }
    }

    /** Best-effort clean teardown from any thread: BYEBYE (if the session is up), then close the stream. */
    fun shutdown() {
        shutdownRequested = true
        if (tlsReady && claimByebye()) sendEnc(AaWire.CH_CONTROL, AaWire.MSG_BYEBYE_REQUEST, AaWire.byebyeRequest())
        transport.close()
    }

    private companion object {
        const val MAX_MESSAGE = 60 * 1024
        const val MAX_REASSEMBLED = 64 * 1024 * 1024
        const val MIC_BACKLOG_DROP = 8
        const val STATS_EVERY_S = 10L
    }
}

/**
 * AA byte transport over the OCBM CH_IP relay to the box's aa-bridge (macOS `AAOCBMTransport`). Inbound
 * bytes arrive on the OCBM read thread and are buffered for the blocking session reader.
 */
class AaOcbmTransport(
    private val client: OcbmClient,
    private val connId: Int,
    target: String,
    private val log: (String) -> Unit,
    /** Called on the OCBM read thread for every non-empty CH_IP payload accepted into the buffer. */
    private val onRx: () -> Unit = {},
) : AaTransport {
    private val lock = Object()
    private var buf = ByteArray(256 * 1024)
    private var head = 0
    private var tail = 0
    private var closed = false
    private var eof = false
    private var rxTotal = 0L

    init {
        client.onIpWriteFailed = { id ->
            if (id == connId) {
                log("CH_IP conn $connId: write failed — closing")
                synchronized(lock) {
                    eof = true
                    lock.notifyAll()
                }
            }
        }
        client.onIpData = { id, bytes -> if (id == connId) onData(bytes) }
        client.ipOpen(connId, target)
        log("CH_IP conn $connId -> $target")
    }

    private fun onData(bytes: ByteArray) {
        synchronized(lock) {
            if (eof) return
            if (bytes.isEmpty()) {
                log("CH_IP conn $connId: box sent IP_CLOSE")
                eof = true
            } else {
                val unread = tail - head
                // The box pushes on its own schedule: a reader that has truly stopped must not grow this forever.
                if (unread + bytes.size > MAX_UNREAD) {
                    log("CH_IP conn $connId: ${unread + bytes.size} B unread over the cap — failing the stream")
                    eof = true
                } else {
                    if (tail + bytes.size > buf.size) {
                        val next = if (unread + bytes.size > buf.size) ByteArray(maxOf(buf.size * 2, unread + bytes.size)) else buf
                        System.arraycopy(buf, head, next, 0, unread)
                        buf = next
                        head = 0
                        tail = unread
                    }
                    System.arraycopy(bytes, 0, buf, tail, bytes.size)
                    tail += bytes.size
                    rxTotal += bytes.size
                    onRx()
                }
            }
            lock.notifyAll()
        }
    }

    override fun readExact(n: Int): ByteArray? {
        if (n <= 0) return ByteArray(0)
        synchronized(lock) {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(READ_STALL_S)
            while (tail - head < n && !eof) {
                val left = deadline - System.nanoTime()
                if (left <= 0) {
                    log("CH_IP conn $connId: read stall — no box data for ${READ_STALL_S}s, giving up")
                    eof = true
                    return null
                }
                lock.wait(TimeUnit.NANOSECONDS.toMillis(left).coerceAtLeast(1))
            }
            if (closed || tail - head < n) return null
            val out = buf.copyOfRange(head, head + n)
            head += n
            if (head == tail) {
                head = 0
                tail = 0
            }
            return out
        }
    }

    override fun write(data: ByteArray): Boolean {
        if (synchronized(lock) { eof }) return false
        client.ipWrite(connId, data)
        return true
    }

    override fun close() {
        synchronized(lock) {
            if (closed) return
            closed = true
            eof = true
            lock.notifyAll()
        }
        client.ipClose(connId)
        // onIpData is left in place: it filters on connId, and a newer session may already own the hook.
        log("CH_IP conn $connId closed (box->host total $rxTotal B)")
    }

    override val writeBacklog: Int get() = client.ipWriteBacklog

    private companion object {
        /**
         * 15 s, matching the proven Rust reference; a live AA stream is never quiet that long. This is the
         * hard session end. The UI stops showing the last frame earlier, at [AaLinkWatchdog.STALE_AFTER_MS].
         */
        const val READ_STALL_S = 15L
        const val MAX_UNREAD = 32 * 1024 * 1024
    }
}
