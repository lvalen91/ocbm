package com.carlink.aa

import java.io.ByteArrayOutputStream

/**
 * Android Auto (GAL) wire layer: transport framing, a hand-rolled protobuf codec, channel and message
 * ids, and the message builders the head unit sends.
 *
 * Port of the macOS host's `AA/AAWire.swift` (itself a port of the device-proven Rust reference,
 * `host/aa-headunit`). Byte-for-byte the same messages: every field number and value here was proven
 * against a Pixel / gearhead (docs/androidauto/00_ARCHITECTURE.md, 01_SESSION_AND_AV.md), so a change
 * belongs in that reference first.
 *
 * Transport frame = `[channel u8][flags u8][size u16 BE][payload]`, a FIRST-only frame carrying an extra
 * u32 total. flags = frameType (FIRST 1, LAST 2, BULK 3) | ENCRYPTED 8 | CONTROL 4.
 * Message payload = `[messageId u16 BE][protobuf body]`; for an encrypted frame both live inside TLS.
 */
@Suppress("TooManyFunctions") // one builder per AA message; mirrors AAWire.swift 1:1
object AaWire {
    // ---- frame flags ----
    const val FT_FIRST = 1
    const val FT_LAST = 2
    const val FT_BULK = 3
    const val ENC_ENCRYPTED = 8
    const val MT_CONTROL = 4

    // ---- channel ids (the head unit chooses them; these are the macOS host's) ----
    const val CH_CONTROL = 0
    const val CH_SENSOR = 1
    const val CH_VIDEO = 3
    const val CH_MEDIA_AUDIO = 4
    const val CH_GUIDANCE_AUDIO = 5
    const val CH_SYSTEM_AUDIO = 6
    const val CH_INPUT = 8
    const val CH_MICROPHONE = 9

    fun channelName(ch: Int): String =
        when (ch) {
            CH_CONTROL -> "control"
            CH_SENSOR -> "sensor"
            CH_VIDEO -> "video"
            CH_MEDIA_AUDIO -> "media_audio"
            CH_GUIDANCE_AUDIO -> "guidance_audio"
            CH_SYSTEM_AUDIO -> "system_audio"
            CH_INPUT -> "input"
            CH_MICROPHONE -> "mic"
            else -> "ch$ch"
        }

    // ---- control message ids ----
    const val MSG_VERSION_REQUEST = 1
    const val MSG_VERSION_RESPONSE = 2
    const val MSG_ENCAPSULATED_SSL = 3
    const val MSG_AUTH_COMPLETE = 4
    const val MSG_SERVICE_DISCOVERY_REQUEST = 5
    const val MSG_SERVICE_DISCOVERY_RESPONSE = 6
    const val MSG_CHANNEL_OPEN_REQUEST = 7
    const val MSG_CHANNEL_OPEN_RESPONSE = 8
    const val MSG_PING_REQUEST = 11
    const val MSG_PING_RESPONSE = 12
    const val MSG_NAV_FOCUS_REQUEST = 13
    const val MSG_NAV_FOCUS_NOTIFICATION = 14
    const val MSG_BYEBYE_REQUEST = 15
    const val MSG_BYEBYE_RESPONSE = 16
    const val MSG_AUDIO_FOCUS_REQUEST = 18
    const val MSG_AUDIO_FOCUS_NOTIFICATION = 19

    // ---- media / AV channel message ids ----

    /** `[timestamp u64 BE][payload]`. */
    const val MEDIA_DATA = 0

    /** Media without the timestamp (audio sinks use both), and the video CODEC_CONFIG (same id). */
    const val MEDIA_DATA_NO_TS = 1
    const val MEDIA_CODEC_CONFIG = 1
    const val MEDIA_SETUP = 32768
    const val MEDIA_START = 32769
    const val MEDIA_STOP = 32770
    const val MEDIA_CONFIG = 32771
    const val MEDIA_ACK = 32772

    /** The mic is opened by its own MicrophoneRequest{open}, answered with MicrophoneResponse. */
    const val MIC_REQUEST = 32773
    const val MIC_RESPONSE = 32774
    const val MEDIA_VIDEO_FOCUS_REQUEST = 32775
    const val MEDIA_VIDEO_FOCUS_NOTIFICATION = 32776

    // ---- sensor ----
    const val SENSOR_REQUEST = 32769
    const val SENSOR_RESPONSE = 32770
    const val SENSOR_BATCH = 32771
    const val SENSOR_TYPE_DRIVING_STATUS = 13L
    const val SENSOR_TYPE_NIGHT_MODE = 10L

    // ---- input ----
    const val INPUT_REPORT = 32769
    const val INPUT_KEY_BINDING_REQUEST = 32770
    const val INPUT_KEY_BINDING_RESPONSE = 32771
    const val INPUT_ACTION_DOWN = 0L
    const val INPUT_ACTION_UP = 1L
    const val INPUT_ACTION_MOVED = 2L

    const val AUDIO_FOCUS_TYPE_RELEASE = 4L
    const val AUDIO_FOCUS_STATE_GAIN = 1L
    const val AUDIO_FOCUS_STATE_LOSS = 3L

    /**
     * Protocol version we REQUEST. Not cosmetic: gearhead stores the requested pair and gates on
     * `>= 6.0`, which moves the phone's I-frame interval from 60 s to 2 s and disables media acks
     * (AAWire.swift `versionMajor`, device-proven 2026-08-25). 1.7 is what the phone REPORTS.
     */
    const val VERSION_MAJOR = 6
    const val VERSION_MINOR = 1

    // ---- protobuf primitives ----

    class Proto {
        private val out = ByteArrayOutputStream(64)

        fun varint(v0: Long): Proto {
            var v = v0
            do {
                var b = (v and 0x7F).toInt()
                v = v ushr 7
                if (v != 0L) b = b or 0x80
                out.write(b)
            } while (v != 0L)
            return this
        }

        fun field(
            n: Int,
            v: Long,
        ): Proto = varint(n.toLong() shl 3).varint(v)

        fun field(
            n: Int,
            b: ByteArray,
        ): Proto {
            varint((n.toLong() shl 3) or 2L)
            varint(b.size.toLong())
            out.write(b)
            return this
        }

        fun field(
            n: Int,
            p: Proto,
        ): Proto = field(n, p.bytes())

        fun field(
            n: Int,
            s: String,
        ): Proto = field(n, s.toByteArray(Charsets.UTF_8))

        fun bytes(): ByteArray = out.toByteArray()
    }

    private fun readVarint(
        buf: ByteArray,
        off0: Int,
    ): Pair<Long, Int>? {
        var v = 0L
        var shift = 0
        var off = off0
        while (true) {
            if (off >= buf.size) return null
            val b = buf[off].toInt() and 0xFF
            off++
            v = v or ((b and 0x7F).toLong() shl shift)
            if (b and 0x80 == 0) return v to off
            shift += 7
            if (shift >= 64) return null
        }
    }

    /**
     * First varint value of a top-level field (wire type 0), or null. Peer-supplied bytes: a malformed
     * body is null, never a crash (AAWire.swift `getFieldVarint`).
     */
    @Suppress("ReturnCount") // a malformed peer body is null at whichever field breaks
    fun fieldVarint(
        buf: ByteArray,
        field: Int,
    ): Long? {
        var off = 0
        while (off < buf.size) {
            val (tag, o1) = readVarint(buf, off) ?: return null
            off = o1
            val f = (tag ushr 3).toInt()
            when ((tag and 7).toInt()) {
                0 -> {
                    val (v, o2) = readVarint(buf, off) ?: return null
                    off = o2
                    if (f == field) return v
                }
                2 -> {
                    val (len, o2) = readVarint(buf, off) ?: return null
                    if (len < 0 || len > (buf.size - o2).toLong()) return null
                    off = o2 + len.toInt()
                }
                5 -> off += 4
                1 -> off += 8
                else -> return null
            }
        }
        return null
    }

    // ---- message builders (AAWire.swift, same fields and values) ----

    fun statusOk(): ByteArray = Proto().field(1, 0).bytes()

    /**
     * Config { status=READY(2), max_unacked=64, configuration_indices=[0] }. Audio sinks read only
     * max_unacked; video also needs a non-empty configuration_indices. 64 hides the ack RTT over the
     * box relay (a window of 1 wedged video ~2 min in, AAWire.swift `mediaConfigReady`).
     */
    fun mediaConfigReady(): ByteArray =
        Proto()
            .field(1, 2)
            .field(2, 64)
            .field(3, 0)
            .bytes()

    const val VIDEO_FOCUS_PROJECTED = 1L
    const val VIDEO_FOCUS_NATIVE = 2L

    fun videoFocus(
        mode: Long,
        unsolicited: Boolean,
    ): ByteArray = Proto().field(1, mode).field(2, if (unsolicited) 1 else 0).bytes()

    fun navFocusProjected(): ByteArray = Proto().field(1, 2).bytes()

    fun audioFocusNotification(state: Long): ByteArray = Proto().field(1, state).field(2, 0).bytes()

    fun pingResponse(ts: Long): ByteArray = Proto().field(1, ts).bytes()

    /** ByeByeRequest { reason = USER_SELECTION(1) }. */
    fun byebyeRequest(): ByteArray = Proto().field(1, 1).bytes()

    fun mediaAck(sessionId: Long): ByteArray = Proto().field(1, sessionId).field(2, 1).bytes()

    /** MicrophoneResponse { status, session_id }: non-zero status declines, which the phone surfaces. */
    fun micResponse(
        status: Long,
        sessionId: Long,
    ): ByteArray = Proto().field(1, status).field(2, sessionId).bytes()

    /** SensorBatch { driving_status_data(13): [{ status }] } — status is a BITMASK (see AaCapability). */
    fun sensorBatchDriving(mask: Long): ByteArray = Proto().field(13, Proto().field(1, mask)).bytes()

    fun sensorBatchNight(night: Boolean): ByteArray = Proto().field(10, Proto().field(1, if (night) 1 else 0)).bytes()

    /**
     * InputReport { timestamp(1), button_event(4){ keys:[{ keycode, is_pressed, meta, long }] } }. Field 4
     * follows from touch being field 3 (device-proven); field 2 was silently ignored (AAWire.swift).
     */
    fun inputReportKey(
        timestamp: Long,
        keycode: Int,
        down: Boolean,
        longPress: Boolean = false,
    ): ByteArray {
        val key =
            Proto()
                .field(1, keycode.toLong())
                .field(2, if (down) 1 else 0)
                .field(3, 0)
                .field(4, if (longPress) 1 else 0)
        return Proto().field(1, timestamp).field(4, Proto().field(1, key)).bytes()
    }

    /** InputReport { timestamp, touch_event{ pointer{x,y,id}, action_index, action } }. */
    fun inputReportTouch(
        timestamp: Long,
        x: Int,
        y: Int,
        action: Long,
        pointerId: Int = 0,
    ): ByteArray {
        val ptr = Proto().field(1, x.toLong()).field(2, y.toLong()).field(3, pointerId.toLong())
        val te = Proto().field(1, ptr).field(2, 0).field(3, action)
        return Proto().field(1, timestamp).field(3, te).bytes()
    }

    /** One audio-playback MediaSinkService ServiceConfiguration (16-bit PCM). */
    private fun audioSink(sink: AaCapability.AudioSink): ByteArray {
        val ac = Proto().field(1, sink.rate.toLong()).field(2, 16).field(3, sink.channels.toLong())
        val mss = Proto().field(1, 1).field(2, sink.streamType.toLong()).field(3, ac)
        return Proto().field(1, sink.channel.toLong()).field(3, mss).bytes()
    }

    internal fun videoConfiguration(cap: AaCapability): Proto {
        val vc =
            Proto()
                .field(1, cap.resolution.wire.toLong())
                .field(2, cap.frameRate.wire.toLong())
                .field(3, cap.marginWidth.toLong())
                .field(4, cap.marginHeight.toLong())
                .field(5, cap.density.toLong())
        if (cap.videoCodecHevc) vc.field(10, 7)
        val edges = cap.contentInsets
        if (!edges.isZero) {
            fun edgesProto(
                top: Int,
                bottom: Int,
                left: Int,
                right: Int,
            ) = Proto()
                .field(1, top.toLong())
                .field(2, bottom.toLong())
                .field(3, left.toLong())
                .field(4, right.toLong())
            val ui = Proto()
            if (cap.hasMargins) {
                // With a UiConfig present, the phone takes the crop from this message.
                // The negotiated tier and visible axes are even, so each split is exact.
                val vertical = cap.marginHeight / 2
                val horizontal = cap.marginWidth / 2
                ui.field(1, edgesProto(vertical, vertical, horizontal, horizontal))
            }
            vc.field(11, ui.field(2, edgesProto(edges.top, edges.bottom, edges.left, edges.right)))
        }
        return vc
    }

    /**
     * The ServiceDiscoveryResponse: video(3) + input(8) + sensor(1) + the audio sinks + mic(9) +
     * headunit_info. The service set is accepted or rejected WHOLE by the phone, which is why this keeps
     * the macOS host's device-accepted shape and order (AAWire.swift `serviceDiscoveryResponseFull`).
     */
    fun serviceDiscoveryResponse(cap: AaCapability): ByteArray {
        val codec = if (cap.videoCodecHevc) 7L else 3L // MEDIA_CODEC_VIDEO_H265 / H264_BP
        val vc = videoConfiguration(cap)
        val scVideo = Proto().field(1, CH_VIDEO.toLong()).field(3, Proto().field(1, codec).field(4, vc))

        val iss = Proto()
        for (k in AaCapability.Key.entries) iss.field(1, k.code.toLong())
        iss.field(2, Proto().field(1, cap.touchWidth.toLong()).field(2, cap.touchHeight.toLong()))
        val scInput = Proto().field(1, CH_INPUT.toLong()).field(4, iss)

        val sss =
            Proto()
                .field(1, Proto().field(1, SENSOR_TYPE_DRIVING_STATUS))
                .field(1, Proto().field(1, SENSOR_TYPE_NIGHT_MODE))
        val scSensor = Proto().field(1, CH_SENSOR.toLong()).field(2, sss)

        val mic = AaCapability.MIC
        val micAc = Proto().field(1, mic.rate.toLong()).field(2, 16).field(3, mic.channels.toLong())
        val scMic = Proto().field(1, CH_MICROPHONE.toLong()).field(5, Proto().field(1, 1).field(2, micAc))

        val hui =
            Proto()
                .field(1, cap.name)
                .field(2, "OCBM")
                .field(5, cap.name)
                .field(6, "carlink-android")

        val out = Proto().field(1, scVideo).field(1, scInput).field(1, scSensor)
        for (s in cap.audioSinks) out.field(1, audioSink(s))
        out.field(1, scMic)
        out.field(6, cap.driverPosition)
        out.field(14, "${cap.name} OCBM")
        out.field(15, 0) // probe_for_support = false
        out.field(17, hui)
        return out.bytes()
    }

    // ---- frames ----

    /** One BULK frame; [payload] is already TLS ciphertext iff [encrypted]. */
    fun encodeFrame(
        channel: Int,
        encrypted: Boolean,
        control: Boolean,
        payload: ByteArray,
    ): ByteArray {
        var flags = FT_BULK
        if (encrypted) flags = flags or ENC_ENCRYPTED
        if (control) flags = flags or MT_CONTROL
        val f = ByteArray(4 + payload.size)
        f[0] = channel.toByte()
        f[1] = flags.toByte()
        f[2] = (payload.size ushr 8).toByte()
        f[3] = payload.size.toByte()
        System.arraycopy(payload, 0, f, 4, payload.size)
        return f
    }

    fun withMessageId(
        id: Int,
        body: ByteArray,
    ): ByteArray {
        val p = ByteArray(2 + body.size)
        p[0] = (id ushr 8).toByte()
        p[1] = id.toByte()
        System.arraycopy(body, 0, p, 2, body.size)
        return p
    }
}
