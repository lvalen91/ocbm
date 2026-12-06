package com.carlink.aa

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.media.MediaCodecList
import android.media.MediaFormat
import android.view.Surface
import com.carlink.audio.MicrophoneCaptureManager
import com.carlink.av.VideoRenderer
import com.carlink.ocbm.OcbmClient
import com.carlink.ocbm.seam.SeamPipe
import com.carlink.protocol.MessageSerializer
import com.carlink.protocol.MultiTouchAction
import com.carlink.util.PanelGeometry
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.concurrent.atomic.AtomicInteger

/**
 * Android Auto on the OCBM link: owns one [AaSession] at a time plus the parts of the head unit it drives —
 * the video epoch (its own pipe + [VideoRenderer] on the shared surface), one [AudioTrack] per audio sink, and
 * the mic pump. CarlinkManager starts it on the box's `PM_WIRED_AA` / `PM_WIRELESS_AA` mode event and stops it
 * on any other mode (macOS AppDelegate `startAAOverOCBM` / `stopAAOverOCBM`).
 *
 * Threads: the session runs on `aa-session`; video decodes on `aa-video`; audio writes are NON-BLOCKING so a
 * stalled AAOS sink can never hold the session thread (the CarPlay head-of-line lesson, SeamPipe drop-oldest).
 */
@Suppress("TooManyFunctions") // the head unit's video, audio, mic and input sides in one owner
class AaController(
    private val context: Context,
    private val log: (String) -> Unit,
    /** The app's mic manager (shared with CarPlay; only one projection owns the box at a time). */
    private val micProvider: () -> MicrophoneCaptureManager?,
    /** Called on the session thread when a session ends on its own (not via [stop]), with its run time. */
    private val onEnded: (OcbmClient, ranForMs: Long) -> Unit,
    private val onReady: (AaSession) -> Unit,
) : AaSink {
    /** Panel facts for the capability (the same geometry the CarPlay config is rendered from). */
    data class Panel(
        val width: Int,
        val height: Int,
        val geometry: PanelGeometry,
        val name: String,
        val night: Boolean,
        val driver: AaCapability.DriverSeat,
    )

    private val nativeUi = MutableStateFlow(false)
    val showingNativeUi = nativeUi.asStateFlow()

    private val selectedVideo = MutableStateFlow<AaCapability.VideoMode?>(null)
    val videoMode = selectedVideo.asStateFlow()

    /**
     * True while a ready session has received no CH_IP bytes for [AaLinkWatchdog.STALE_AFTER_MS]. The UI stops
     * showing the last decoded frame while set; cleared when bytes resume and on every session end.
     */
    private val linkStaleFlow = MutableStateFlow(false)
    val linkStale = linkStaleFlow.asStateFlow()

    private val generation = AtomicInteger(0)

    @Volatile private var session: AaSession? = null

    @Volatile private var transport: AaOcbmTransport? = null

    @Volatile private var cap: AaCapability? = null

    @Volatile private var client: OcbmClient? = null

    val active: Boolean get() = session != null || transport != null

    // ---- lifecycle ----------------------------------------------------------------------------------

    fun owns(candidate: AaSession): Boolean = session === candidate

    /** Start a session over [client]'s CH_IP relay to the box's aa-bridge. No-op while one is live. */
    @Synchronized
    fun start(
        client: OcbmClient,
        panel: Panel,
        wireless: Boolean,
    ) {
        if (active) {
            log("AA start ignored — a session is already live")
            return
        }
        val tls = AaTls.create(context, log) ?: return
        val video = selectVideo(panel)
        if (video == null) {
            log("AA unavailable: no decoder supports an Android Auto tier for ${panel.width}x${panel.height}")
            return
        }
        val g = panel.geometry
        val insets = video.contentInsets(g.width, g.height, g.safe)
        val c = AaCapability(video, insets, g.dpi, panel.name, panel.night, panel.driver)
        log(
            "AA panel ${panel.width}x${panel.height} -> ${c.resolution.w}x${c.resolution.h}@${c.frameRate.fps}, " +
                "visible ${c.visibleWidth}x${c.visibleHeight}, margins ${c.marginWidth}x${c.marginHeight}, decoder ${video.decoder}, content insets $insets",
        )
        val gen = generation.incrementAndGet()
        // A distinct conn id per attempt: a superseded session's late IP_CLOSE must not close a newer stream.
        val watchdog = AaLinkWatchdog()
        val t = AaOcbmTransport(client, 0x00AA + (gen and 0x3F), AA_BRIDGE_TARGET, log, onRx = watchdog::onRx)
        val s = AaSession(t, tls, c, this, log)
        this.client = client
        cap = c
        selectedVideo.value = video
        transport = t
        session = s
        rebuildVideo()
        log("AA session start (${if (wireless) "wireless" else "wired"}) over CH_IP $AA_BRIDGE_TARGET")
        val startedAt = System.currentTimeMillis()
        Thread({
            try {
                s.runSession {
                    // Armed at ready, not at start: the handshake has gaps longer than the threshold.
                    watchdog.arm()
                    watchLink(s, watchdog)
                    onReady(s)
                }
            } finally {
                synchronized(this) {
                    if (generation.get() == gen) {
                        log("AA link at session end: ${client.statsLine()}")
                        teardown("session ended on its own")
                        onEnded(client, System.currentTimeMillis() - startedAt)
                    }
                }
            }
        }, "aa-session").apply { isDaemon = true }.start()
    }

    /** Stop the live session (box mode left AA, app teardown). Sends BYEBYE and drains it to the wire. */
    @Synchronized
    fun stop(reason: String) {
        if (!active) return
        generation.incrementAndGet() // the session thread's own end-handler must not run onEnded
        log("AA stop: $reason")
        session?.shutdown()
        client?.drainIpWrites(500)
        teardown(reason)
    }

    /**
     * Poll [watchdog] until [s] is no longer the live session. Publishes under this controller's monitor, the
     * one [teardown] runs under, so a transition observed here cannot land after the session-end clear.
     */
    private fun watchLink(
        s: AaSession,
        watchdog: AaLinkWatchdog,
    ) {
        Thread({
            try {
                while (session === s) {
                    Thread.sleep(AaLinkWatchdog.POLL_MS)
                    val stale = watchdog.poll() ?: continue
                    synchronized(this) {
                        if (session === s) {
                            linkStaleFlow.value = stale
                            log(
                                if (stale) {
                                    "AA link stale: no box data for ${AaLinkWatchdog.STALE_AFTER_MS} ms — hiding the last frame"
                                } else {
                                    "AA link data resumed — showing video again"
                                },
                            )
                        }
                    }
                }
            } catch (_: InterruptedException) {
                // process shutdown
            }
        }, "aa-link-watch").apply { isDaemon = true }.start()
    }

    private fun teardown(why: String) {
        session = null
        client = null
        nativeUi.value = false
        linkStaleFlow.value = false
        transport = null
        micClose()
        synchronized(audio) {
            audio.values.forEach { it.release() }
            audio.clear()
            abandonAllFocus()
        }
        synchronized(videoLock) {
            closeVideoLocked(why)
            lastConfig = null
            cap = null
            selectedVideo.value = null
        }
    }

    // ---- video --------------------------------------------------------------------------------------

    private val videoLock = Any()
    private var surface: Surface? = null
    private var videoPipe: SeamPipe? = null
    private var videoThread: Thread? = null

    @Volatile private var renderer: VideoRenderer? = null
    val framesRendered: Long get() = renderer?.framesRendered?.get() ?: 0L
    private var lastConfig: ByteArray? = null

    /** The surface the AA video draws on (null = gone). A change rebuilds the renderer epoch. */
    fun attachSurface(s: Surface?) {
        synchronized(videoLock) {
            if (surface === s && (renderer != null || s == null)) return
            surface = s
            if (active) rebuildVideo()
        }
    }

    fun rebuildVideo() {
        synchronized(videoLock) {
            closeVideoLocked("surface/session change")
            val s = surface ?: return
            val c = cap ?: return
            if (!s.isValid) return
            val pipe = SeamPipe(VIDEO_PIPE_BYTES, VIDEO_PIPE_DEPTH)
            val r = VideoRenderer(c.resolution.w, c.resolution.h, s, decoderName = c.video.decoder)
            r.start()
            val th =
                Thread({
                    try {
                        r.consume(pipe)
                    } finally {
                        pipe.close()
                    }
                }, "aa-video")
            th.isDaemon = true
            th.start()
            videoPipe = pipe
            videoThread = th
            renderer = r
            // A new renderer has an empty parameter-set cache; AA re-sends CODEC_CONFIG only on a new START, so
            // replay the last one. Frames before the next IDR (every 2 s at protocol 6.1) are skipped by the renderer.
            lastConfig?.let { pipe.write(frame(it)) }
            log("AA video epoch at ${c.resolution.w}x${c.resolution.h}${if (c.hasMargins) " (crop to visible ${c.visibleWidth}x${c.visibleHeight})" else ""}")
        }
    }

    private fun closeVideoLocked(why: String) {
        renderer?.stop()
        videoPipe?.close()
        if (renderer != null) log("AA video epoch closed: $why")
        videoThread?.join(1500)
        videoThread = null
        renderer = null
        videoPipe = null
    }

    private fun frame(annexB: ByteArray): ByteArray {
        val out = ByteArray(4 + annexB.size)
        out[0] = (annexB.size ushr 24).toByte()
        out[1] = (annexB.size ushr 16).toByte()
        out[2] = (annexB.size ushr 8).toByte()
        out[3] = annexB.size.toByte()
        System.arraycopy(annexB, 0, out, 4, annexB.size)
        return out
    }

    override fun onVideoConfig(annexB: ByteArray) {
        val pipe =
            synchronized(videoLock) {
                lastConfig = annexB
                videoPipe
            }
        pipe?.write(frame(annexB))
    }

    override fun onVideoFrame(annexB: ByteArray) {
        synchronized(videoLock) { videoPipe }?.write(frame(annexB))
    }

    @Synchronized
    override fun onVideoFocus(
        session: AaSession,
        mode: Long?,
        unsolicited: Boolean,
    ) {
        if (!owns(session)) return
        // Exit selects the dashboard. Screen-off and other phone focus hints leave the host in control.
        val showDashboard = mode == AaWire.VIDEO_FOCUS_NATIVE || nativeUi.value
        publishVideoFocus(session, showDashboard, unsolicited)
    }

    @Synchronized
    fun returnToProjection() {
        session?.let { publishVideoFocus(it, showDashboard = false, unsolicited = true) }
    }

    private fun publishVideoFocus(
        session: AaSession,
        showDashboard: Boolean,
        unsolicited: Boolean,
    ) {
        val mode = if (showDashboard) AaWire.VIDEO_FOCUS_NATIVE else AaWire.VIDEO_FOCUS_PROJECTED
        if (session.notifyVideoFocus(mode, unsolicited)) {
            nativeUi.value = showDashboard
            log("-> VIDEO_FOCUS mode=$mode unsolicited=$unsolicited")
        }
    }

    override fun onVideoReset(why: String) {
        // A new encoder lifetime: drop the old parameter sets and give the next CODEC_CONFIG a fresh renderer.
        synchronized(videoLock) {
            lastConfig = null
            rebuildVideo()
        }
    }

    // ---- audio --------------------------------------------------------------------------------------

    private val audio = HashMap<Int, AaTrack>()
    private val focus = HashMap<Int, AudioFocusRequest>()
    private val am: AudioManager get() = context.getSystemService(AudioManager::class.java)

    override fun onAudio(
        sink: AaCapability.AudioSink,
        pcm: ByteArray,
    ) {
        val t = synchronized(audio) { audio.getOrPut(sink.channel) { AaTrack(sink, log).also { requestFocus(sink) } } }
        t.write(pcm)
    }

    override fun onAudioStop(sink: AaCapability.AudioSink) {
        synchronized(audio) {
            audio.remove(sink.channel)?.release()
            // Media keeps its focus for the session (the phone's music resumes after a prompt); transient sinks give it back.
            if (sink.channel != AaWire.CH_MEDIA_AUDIO) abandonFocus(sink.channel)
        }
    }

    private fun requestFocus(sink: AaCapability.AudioSink) {
        if (focus.containsKey(sink.channel)) return
        val gain =
            when (sink.channel) {
                AaWire.CH_MEDIA_AUDIO -> AudioManager.AUDIOFOCUS_GAIN
                AaWire.CH_GUIDANCE_AUDIO -> AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK
                else -> AudioManager.AUDIOFOCUS_GAIN_TRANSIENT
            }
        val req =
            AudioFocusRequest
                .Builder(gain)
                .setAudioAttributes(AudioAttributes.Builder().setUsage(sink.usage).build())
                .setOnAudioFocusChangeListener { }
                .build()
        val r = am.requestAudioFocus(req)
        focus[sink.channel] = req
        log("AA ${sink.label} audio focus ${if (r == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) "granted" else "result=$r"}")
    }

    private fun abandonFocus(ch: Int) {
        focus.remove(ch)?.let { am.abandonAudioFocusRequest(it) }
    }

    private fun abandonAllFocus() {
        focus.keys.toList().forEach { abandonFocus(it) }
    }

    /** One AA sink → one AudioTrack on its AAOS usage. PCM is 16-bit LE (Android-native). Never blocks. */
    private class AaTrack(
        private val sink: AaCapability.AudioSink,
        private val log: (String) -> Unit,
    ) {
        private val track: AudioTrack
        private var dropped = 0L

        init {
            val mask = if (sink.channels == 2) AudioFormat.CHANNEL_OUT_STEREO else AudioFormat.CHANNEL_OUT_MONO
            val min = AudioTrack.getMinBufferSize(sink.rate, mask, AudioFormat.ENCODING_PCM_16BIT)
            // ~250 ms: absorbs relay jitter; the phone paces itself (no acks at protocol >= 6.0).
            val size = maxOf(min * 2, sink.rate * sink.channels * 2 / 4)
            track =
                AudioTrack
                    .Builder()
                    .setAudioAttributes(AudioAttributes.Builder().setUsage(sink.usage).build())
                    .setAudioFormat(
                        AudioFormat
                            .Builder()
                            .setSampleRate(sink.rate)
                            .setChannelMask(mask)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .build(),
                    ).setBufferSizeInBytes(size)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
            track.play()
            log("AA ${sink.label} track: ${sink.rate} Hz ${sink.channels}ch, buffer $size B")
        }

        fun write(pcm: ByteArray) {
            val n = track.write(pcm, 0, pcm.size, AudioTrack.WRITE_NON_BLOCKING)
            if (n in 0 until pcm.size) {
                val before = dropped
                dropped += pcm.size - n
                // First drop, then once per MiB: a stalled sink costs audio, never the session.
                if (before == 0L || before / DROP_LOG_BYTES != dropped / DROP_LOG_BYTES) {
                    log("AA ${sink.label}: AAOS not draining — dropped $dropped B so far")
                }
            }
        }

        fun release() {
            runCatching { track.stop() }
            runCatching { track.release() }
        }
    }

    // ---- mic ----------------------------------------------------------------------------------------

    @Volatile private var micThread: Thread? = null

    override fun onMicOpen(): Boolean {
        val mic = micProvider() ?: return false
        if (!mic.start(5)) return false // decode type 5 = 16 kHz mono, AA's declared mic source
        val s = session ?: return false
        val th =
            Thread({
                // 20 ms of 16 kHz mono S16 = 640 B per tick. Interrupt = mic closed.
                try {
                    while (!Thread.currentThread().isInterrupted) {
                        val chunk = mic.readChunk(MIC_CHUNK)
                        if (chunk != null) s.sendMicPcm(chunk.copyOf()) else Thread.sleep(MIC_TICK_MS)
                    }
                } catch (_: InterruptedException) {
                    // closed
                }
            }, "aa-mic")
        th.isDaemon = true
        micThread = th
        th.start()
        return true
    }

    override fun onMicClose() = micClose()

    private fun micClose() {
        micThread?.interrupt()
        micThread = null
        micProvider()?.stop()
    }

    // ---- input --------------------------------------------------------------------------------------

    /** Normalized (0..1) touches from the screen → AA's visible-rect space. Single pointer, like the macOS host. */
    fun touch(points: List<MessageSerializer.TouchPoint>) {
        val s = session ?: return
        val c = cap ?: return
        val p = points.minByOrNull { it.id } ?: return
        val action =
            when (p.action) {
                MultiTouchAction.DOWN -> AaWire.INPUT_ACTION_DOWN
                MultiTouchAction.MOVE -> AaWire.INPUT_ACTION_MOVED
                MultiTouchAction.UP -> AaWire.INPUT_ACTION_UP
                else -> return
            }
        s.sendTouch((p.x * c.touchWidth).toInt(), (p.y * c.touchHeight).toInt(), action)
    }

    /** Press and release ~90 ms apart: a zero-length press is noise to Android's input pipeline. */
    fun tapKey(key: AaCapability.Key) {
        val s = session ?: return
        Thread({
            s.sendKey(key, true)
            try {
                Thread.sleep(KEY_HOLD_MS)
            } catch (_: InterruptedException) {
                // release now
            }
            s.sendKey(key, false)
        }, "aa-key").apply { isDaemon = true }.start()
    }

    fun setDrivingRestricted(on: Boolean) = session?.setDrivingRestricted(on)

    fun setNightMode(on: Boolean) = session?.setNightMode(on)

    /** Keep the selected decoder with the negotiated tier so rendering opens the same component. */
    private fun selectVideo(panel: Panel): AaCapability.VideoMode? {
        val decoders = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filterNot { it.isEncoder }
        return AaCapability.selectVideo(panel.width, panel.height, panel.geometry.maxFps) { tier, rate ->
            val mime = if (tier.needsHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
            val format = MediaFormat.createVideoFormat(mime, tier.w, tier.h)
            format.setInteger(MediaFormat.KEY_FRAME_RATE, rate.fps)
            decoders
                .firstOrNull { info ->
                    (!tier.needsHevc || info.isHardwareAccelerated) &&
                        mime in info.supportedTypes &&
                        runCatching { info.getCapabilitiesForType(mime).isFormatSupported(format) }.getOrDefault(false)
                }?.name
        }
    }

    companion object {
        /** aa-bridge's single acceptor on the box (box/aa-bridge/src/appport.rs), wired and wireless alike. */
        const val AA_BRIDGE_TARGET = "127.0.0.1:5277"
        private const val VIDEO_PIPE_BYTES = 8 * 1024 * 1024
        private const val VIDEO_PIPE_DEPTH = 64
        private const val MIC_CHUNK = 640
        private const val MIC_TICK_MS = 10L
        private const val KEY_HOLD_MS = 90L
        private const val DROP_LOG_BYTES = 1L shl 20
    }
}
