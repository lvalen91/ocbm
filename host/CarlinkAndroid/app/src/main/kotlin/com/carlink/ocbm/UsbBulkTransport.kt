package com.carlink.ocbm

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import android.hardware.usb.UsbRequest
import android.os.Build
import java.nio.ByteBuffer
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * The OCBM accessory over Android USB host mode.
 *
 * The box enumerates as VID 0x1314 / PID 0x2d00 with bDeviceClass 0, interface 0 class 0xFF, bulk
 * IN 0x81 / OUT 0x01 at 512-byte max packet (hardware-verified 2026-08-12; older docs said
 * 0x83/0x02 — the code is immune either way because it walks the interface). It is a RAW BYTE PIPE: there is no AOA control
 * handshake (51/52/53) to perform — claim interface 0 and start moving bytes. All framing is OCBM's.
 *
 * The C2Air (Allwinner V821) OCBM product enumerates as 0x1f3a / 0xace2 with the same raw bulk pipe.
 * Its MUSB gadget used to flush OUT packets that arrived while no read was queued, so frames above
 * [C2AIR_OUT_CHUNK] went out as 511-byte packets with a [C2AIR_OUT_PACE_MS] gap. The baseline kernel fixes
 * it (baseline/riscv-v821b/kernel/patches-ours/0016); pacing stays available but is off.
 */
class UsbBulkTransport(
    private val ctx: Context,
    private val log: com.carlink.logging.ProbeLog.Logger,
) : RawBulkTransport {
    companion object {
        const val VID_CARLINKIT = 0x1314
        const val PID_OCBM = 0x2d00
        const val VID_C2AIR = 0x1f3a
        const val PID_C2AIR_OCBM = 0xace2

        /** Short packets (< 512-byte max packet) so each one is its own MUSB transfer. */
        const val C2AIR_OUT_CHUNK = 511
        const val C2AIR_OUT_PACE_MS = 20L
        const val C2AIR_PACE_ENABLED = false

        /** The OCBM accessory identities this transport claims. */
        fun isOcbmAccessory(
            vendorId: Int,
            productId: Int,
        ): Boolean =
            (vendorId == VID_CARLINKIT && productId == PID_OCBM) ||
                isC2Air(vendorId, productId)

        fun isC2Air(
            vendorId: Int,
            productId: Int,
        ): Boolean = vendorId == VID_C2AIR && productId == PID_C2AIR_OCBM

        /** Off since the C2Air baseline kernel's musb fix (baseline/riscv-v821b/kernel/patches-ours/0016). */
        fun shouldPaceC2Air(
            vendorId: Int,
            productId: Int,
        ): Boolean = C2AIR_PACE_ENABLED && isC2Air(vendorId, productId)

        /** Length of the next OUT transfer. Paced only when the whole frame exceeds one short packet. */
        fun outChunkLen(
            paceC2Air: Boolean,
            frameSize: Int,
            remaining: Int,
        ): Int =
            if (paceC2Air && frameSize > C2AIR_OUT_CHUNK) {
                minOf(C2AIR_OUT_CHUNK, remaining)
            } else {
                minOf(WRITE_CHUNK, remaining)
            }

        private const val ACTION_USB_PERMISSION = "com.carlink.ocbm.USB_PERMISSION"

        /** Android's bulkTransfer is unreliable above 16 KiB on some platforms; frames reassemble anyway. */
        private const val READ_BUF = 16384
        private const val AA_READ_BUF = 65536 // MacHost bulk IN request size for the CH_IP byte stream
        private const val READ_TIMEOUT_MS = 250
        private const val WRITE_TIMEOUT_MS = 2000
        private const val WRITE_CHUNK = 16384
    }

    // Application context, never the Activity: the read/heartbeat threads outlive an Activity and
    // holding one here leaks it for the whole session.
    private val appCtx = ctx.applicationContext
    private val usb = appCtx.getSystemService(Context.USB_SERVICE) as UsbManager

    @Volatile private var device: UsbDevice? = null

    @Volatile private var conn: UsbDeviceConnection? = null

    @Volatile private var iface: UsbInterface? = null

    @Volatile private var epIn: UsbEndpoint? = null

    @Volatile private var epOut: UsbEndpoint? = null

    @Volatile private var paceC2Air = false

    @Volatile private var readThread: Thread? = null
    private val running = AtomicBoolean(false)

    @Volatile private var handler: ((ByteArray, Int) -> Unit)? = null
    private val writeLock = Object()

    @Volatile
    var lastError: String? = null
        private set

    /** Consecutive write failures. The write path is the unambiguous liveness signal, not reads. */
    @Volatile
    var writeFailures = 0
        private set

    /**
     * Same selection as [find] with no logging — for poll loops. [find] dumps the entire device list
     * on every call, which at a 2 s poll would bury the log in minutes.
     */
    fun findQuiet(): UsbDevice? {
        val all = usb.deviceList.values
        return all.firstOrNull { isOcbmAccessory(it.vendorId, it.productId) }
    }

    /** Cheap, authoritative check. The grant lives in system_server keyed by (device, uid). */
    fun hasPermission(dev: UsbDevice): Boolean = usb.hasPermission(dev)

    /**
     * Fire the permission request WITHOUT blocking on a broadcast.
     *
     * The dialog on this head unit frequently never appears, and when it does the result broadcast is
     * often lost — so a BLOCKING request is the wrong shape for a retry loop. The caller polls
     * [hasPermission] instead, which is authoritative regardless of whether the broadcast
     * arrives. Call this sparingly: each invocation can raise a system dialog.
     */
    fun requestPermissionAsync(dev: UsbDevice) {
        try {
            val flags = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
            val pi =
                PendingIntent.getBroadcast(
                    appCtx,
                    0,
                    Intent(ACTION_USB_PERMISSION).setPackage(appCtx.packageName),
                    flags,
                )
            usb.requestPermission(dev, pi)
        } catch (t: Throwable) {
            log.w("requestPermission threw ${t.javaClass.simpleName}: ${t.message}")
        }
    }

    /**
     * Claim interface 0 and locate the bulk pair. Rather than hardcoding endpoint addresses we pick
     * the interface that actually carries a bulk IN + bulk OUT pair — some units differ.
     */
    fun open(dev: UsbDevice): Boolean {
        val c = usb.openDevice(dev)
        if (c == null) {
            lastError = "openDevice returned null (permission?)"
            log.w("claim FAILED: $lastError")
            return false
        }
        for (i in 0 until dev.interfaceCount) {
            val itf = dev.getInterface(i)
            var inEp: UsbEndpoint? = null
            var outEp: UsbEndpoint? = null
            for (e in 0 until itf.endpointCount) {
                val ep = itf.getEndpoint(e)
                if (ep.type != UsbConstants.USB_ENDPOINT_XFER_BULK) continue
                if (ep.direction == UsbConstants.USB_DIR_IN && inEp == null) inEp = ep
                if (ep.direction == UsbConstants.USB_DIR_OUT && outEp == null) outEp = ep
            }
            if (inEp != null && outEp != null) {
                if (!c.claimInterface(itf, true)) {
                    log.w("claimInterface(${itf.id}) FAILED — another process may hold it")
                    continue
                }
                conn = c
                iface = itf
                epIn = inEp
                epOut = outEp
                device = dev
                paceC2Air = shouldPaceC2Air(dev.vendorId, dev.productId)
                log.i(
                    "claimed interface ${itf.id} (class 0x%02x) IN=0x%02x OUT=0x%02x mps=%d"
                        .format(itf.interfaceClass, inEp.address, outEp.address, inEp.maxPacketSize),
                )
                log.i("no AOA control handshake performed — OCBM is a raw byte pipe")
                return true
            }
        }
        lastError = "no interface with a bulk IN+OUT pair"
        log.w("claim FAILED: $lastError")
        c.close()
        return false
    }

    override fun setReadHandler(handler: (ByteArray, Int) -> Unit) {
        this.handler = handler
    }

    override fun start() {
        if (!running.compareAndSet(false, true)) return
        val t = Thread({ readLoop() }, "ocbm-read")
        t.isDaemon = true
        readThread = t
        t.start()
    }

    @Volatile var aaReads = false

    /** Keep a second IN transfer outstanding while we dispatch the first. A requestWait timeout
     * only polls for shutdown; it never cancels a partially received TLS stream fragment.
     */
    @Suppress("TooGenericExceptionCaught") // A driver or dispatch failure invalidates this ordered byte stream.
    private fun readAaStream(
        c: UsbDeviceConnection,
        ep: UsbEndpoint,
        scratch: ByteArray,
    ): Boolean {
        val requests = ArrayList<UsbRequest>(2)
        val pending = ArrayDeque<UsbRequest>()
        val completed = mutableSetOf<UsbRequest>()

        fun submitIfReading(request: UsbRequest) {
            if (!aaReads || !running.get()) return
            val buffer = request.clientData as ByteBuffer
            buffer.clear()
            check(request.queue(buffer)) { "bulk IN queue failed" }
            pending.addLast(request)
        }
        try {
            repeat(2) {
                val request = UsbRequest()
                requests.add(request)
                check(request.initialize(c, ep)) { "bulk IN initialize failed" }
                request.clientData = ByteBuffer.allocateDirect(scratch.size)
                submitIfReading(request)
            }
            while (running.get() && pending.isNotEmpty()) {
                val done =
                    try {
                        c.requestWait(READ_TIMEOUT_MS.toLong()) ?: return false
                    } catch (_: TimeoutException) {
                        continue
                    }
                completed.add(done)
                while (pending.isNotEmpty() && completed.remove(pending.first())) {
                    val request = pending.removeFirst()
                    val buffer = request.clientData as ByteBuffer
                    val n = buffer.position()
                    buffer.flip()
                    buffer.get(scratch, 0, n)
                    submitIfReading(request)
                    dispatchRead(scratch, n, scratch.size)
                }
            }
            return true
        } catch (e: RuntimeException) {
            log.w("AA bulk IN ended: ${e.message}")
            return false
        } finally {
            closeReadRequests(c, requests, pending.filterNot { it in completed }.toMutableSet())
        }
    }

    private fun closeReadRequests(
        connection: UsbDeviceConnection,
        requests: List<UsbRequest>,
        active: MutableSet<UsbRequest>,
    ) {
        active.forEach { it.cancel() }
        while (active.isNotEmpty()) {
            val done = runCatching { connection.requestWait(READ_TIMEOUT_MS.toLong()) }.getOrNull() ?: break
            active.remove(done)
        }
        requests.forEach { it.close() }
    }

    private fun dispatchRead(
        buffer: ByteArray,
        count: Int,
        capacity: Int,
    ) {
        if (count == 0) return
        bytesRead += count
        reads++
        if (count == capacity) saturatedReads++
        handler?.invoke(buffer, count)
    }

    private fun readLoop() {
        val buf = ByteArray(AA_READ_BUF)
        while (running.get()) {
            // Any throw here would otherwise propagate out of the thread and Android's default
            // handler would kill the PROCESS — one malformed frame taking down the instrument
            // mid-session and leaving the box subscribed until its watchdog fires.
            try {
                val c = conn ?: break
                val ep = epIn ?: break
                if (aaReads) {
                    if (!readAaStream(c, ep, buf)) break
                    continue
                }
                val readSize = READ_BUF
                val t0 = System.nanoTime()
                val n =
                    try {
                        c.bulkTransfer(ep, buf, readSize, READ_TIMEOUT_MS)
                    } catch (t: Throwable) {
                        // Do not silently coerce to "idle" — a real failure must be visible.
                        log.w("read: bulkTransfer threw ${t.javaClass.simpleName}: ${t.message}")
                        -1
                    }
                // bulkTransfer returns -1 for BOTH a timeout and a hard failure. A timeout takes ~the
                // full READ_TIMEOUT_MS; a device-gone failure (ENODEV) returns almost immediately. An
                // immediate -1 spun this loop at ~1000/s; detect it by elapsed time, back off, and
                // after a sustained run declare the transport dead so the session can tear down.
                if (n > 0) {
                    readFailures = 0
                    rapidMinusOne = 0
                    dispatchRead(buf, n, readSize)
                } else {
                    val elapsedMs = (System.nanoTime() - t0) / 1_000_000
                    if (elapsedMs < 10) {
                        if (++rapidMinusOne >= 50) {
                            // A halted endpoint presents exactly like a dead device. Try to clear it
                            // once before giving up — a stall is recoverable, an unplug is not.
                            if (!triedClearHaltIn) {
                                triedClearHaltIn = true
                                if (clearHalt(ep)) {
                                    rapidMinusOne = 0
                                    log.w("read: cleared IN halt, continuing")
                                    continue
                                }
                            }
                            log.e("read: rapid -1 x$rapidMinusOne — device gone, stopping")
                            break
                        }
                        Thread.sleep(20)
                    } else {
                        rapidMinusOne = 0
                        Thread.sleep(1)
                    }
                }
            } catch (t: Throwable) {
                log.e("read loop error (continuing): ${t.javaClass.simpleName}: ${t.message}")
                readFailures++
                if (readFailures >= 20) {
                    log.e("read: too many consecutive errors — stopping")
                    break
                }
            }
        }
        log.i("read loop ended — $reads reads, $bytesRead B, $saturatedReads saturated")
        // Clear `running` BEFORE announcing death: otherwise every subsequent writeBulk keeps trying
        // against a pipe we already know is gone, burning a 2 s timeout each.
        val wasRunning = running.getAndSet(false)
        if (wasRunning) {
            val h = onTransportDead
            // NOT on this thread. The handler's natural reaction is to tear the session down, and
            // stop() joins the read thread — running it inline makes that join wait on itself for its
            // full 1500 ms and then take the leak-the-fd branch.
            if (h != null && deadAnnounced.compareAndSet(false, true)) {
                Thread({ runCatching { h() } }, "ocbm-dead").apply { isDaemon = true }.start()
            }
        }
    }

    private var readFailures = 0
    private var rapidMinusOne = 0
    private var triedClearHaltIn = false
    private var triedClearHaltOut = false
    private val deadAnnounced = AtomicBoolean(false)

    /** Read-path counters, for the session's periodic stat line. */
    @Volatile var bytesRead: Long = 0
        private set

    @Volatile var reads: Long = 0
        private set

    /** Reads that filled the whole buffer — the evidence for or against a bigger read. */
    @Volatile var saturatedReads: Long = 0
        private set

    /** Invoked if the read loop dies while still nominally running, so the session can tear down. */
    @Volatile
    var onTransportDead: (() -> Unit)? = null

    override fun setDeadHandler(handler: () -> Unit) {
        onTransportDead = handler
    }

    /**
     * Best-effort USB CLEAR_FEATURE(ENDPOINT_HALT) on [ep].
     *
     * Android's USB host API exposes no `clearHalt`, so this is the standard control transfer spelled
     * out: bmRequestType 0x02 (host-to-device, standard, endpoint recipient), bRequest 0x01
     * (CLEAR_FEATURE), wValue 0x00 (ENDPOINT_HALT), wIndex = the endpoint address.
     *
     * UNVERIFIED against this gadget. Deliberately never changes control flow on failure — it either
     * rescues a stalled endpoint or the caller proceeds to declare the link dead exactly as before.
     */
    private fun clearHalt(ep: UsbEndpoint): Boolean {
        val c = conn ?: return false
        return try {
            val r = c.controlTransfer(0x02, 0x01, 0x00, ep.address, null, 0, 1000)
            log.w("clearHalt(ep=0x%02x) -> %d".format(ep.address, r))
            r >= 0
        } catch (t: Throwable) {
            log.w("clearHalt threw ${t.javaClass.simpleName}: ${t.message}")
            false
        }
    }

    override fun writeBulk(data: ByteArray): Boolean {
        val c = conn ?: return false
        val ep = epOut ?: return false
        synchronized(writeLock) {
            if (!running.get()) return false
            var off = 0
            while (off < data.size) {
                val len = outChunkLen(paceC2Air, data.size, data.size - off)
                val chunk = if (off == 0 && len == data.size) data else data.copyOfRange(off, off + len)
                val n =
                    try {
                        c.bulkTransfer(ep, chunk, len, WRITE_TIMEOUT_MS)
                    } catch (t: Throwable) {
                        -1
                    }
                // A stalled OUT endpoint fails identically to a dead one, so try to clear it once —
                // but do NOT re-send this chunk. `bulkTransfer` returns a bare -1 for both a stall and
                // a timeout and DISCARDS the partial-progress count either way, so some 512-byte
                // packets of this chunk may already have been accepted by the box. Re-sending would
                // duplicate them mid-frame and tear the OCBM stream. Report the failure instead: every
                // caller already tolerates a failed write (hello() retransmits, the heartbeat
                // escalates), so the retry would only have saved one of them.
                if (n < 0 && !triedClearHaltOut) {
                    triedClearHaltOut = true
                    if (clearHalt(ep)) log.w("write: cleared OUT halt — this frame is still lost")
                }
                if (n < 0) {
                    writeFailures++
                    lastError = "bulkTransfer OUT failed at offset $off"
                    log.w("write FAILED: $lastError (consecutive=$writeFailures)")
                    return false
                }
                off += n
                if (n == 0) {
                    lastError = "bulkTransfer OUT wrote 0 bytes"
                    return false
                }
                paceAfterChunk(data.size)
            }
        }
        writeFailures = 0
        return true
    }

    /**
     * C2Air only: gap after each fragment of a frame above one short packet, the final one too
     * (MacHost). Called under writeLock so no other frame interleaves these fragments.
     */
    private fun paceAfterChunk(frameSize: Int) {
        if (paceC2Air && frameSize > C2AIR_OUT_CHUNK) Thread.sleep(C2AIR_OUT_PACE_MS)
    }

    override fun stop() {
        // Deliberately NOT gated on the running CAS: if open() succeeded but start() was never
        // reached, the interface would otherwise stay claimed for the life of the process — a
        // claimed-but-unusable device that nothing can recover.
        running.set(false)
        val rt = readThread
        try {
            rt?.join(1500)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        readThread = null
        val readAlive = rt?.isAlive == true
        // Take the write lock before releasing: bulkTransfer is not interruptible, so without this
        // the connection can be closed with native bulk I/O still in flight on it. On this gadget
        // that is exactly the stall that needs a power cycle.
        synchronized(writeLock) {
            if (readAlive) {
                // The read thread is still parked in a bulkTransfer (gadget stall). Closing the
                // connection under a live native transfer is the exact power-cycle stall — defer the
                // release and just drop our refs. Leaks one fd until process exit; far better than a
                // wedged USB gadget.
                log.w("read thread did not exit in 1500ms — deferring interface release to avoid closing under a live transfer")
            } else {
                try {
                    iface?.let { conn?.releaseInterface(it) }
                } catch (_: Throwable) {
                }
                try {
                    conn?.close()
                } catch (_: Throwable) {
                }
            }
            conn = null
            iface = null
            epIn = null
            epOut = null
        }
        log.i("usb transport closed")
    }
}
