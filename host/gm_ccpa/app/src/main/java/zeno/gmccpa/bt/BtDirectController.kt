package zeno.gmccpa.bt

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import zeno.gmccpa.ModePrefs
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Mode B: drive the GM radio's OWN Bluetooth to terminate the phone side of a wireless CarPlay session,
 * with no CCPA adapter and no OCBM (bench-proven on the Y175 radio; `docs/14_GM_BT_OPEN_TEST.md`):
 *
 *  - opens two RFCOMM/SDP listeners under the real iAP2 service name `iAP2` — the CarPlay EIR marker
 *    UUID first, then the accessory iAP2 UUID (the order GM's own BtRfcommServer uses, doc 14 §2.1);
 *  - accepts inbound connections on both, and can dial the phone's own iAP2 service once
 *    ([dialOutOnce]), running the ported [Iap2Driver] on each link;
 *  - the driver performs MFi with the bundled [AuthV3Signer] (cert/sign) and, on the phone's 0x5702
 *    request, hands it the vehicle hotspot credentials via 0x5703;
 *  - follows the radio's Bluetooth power: the listeners close when it turns off and reopen when it is
 *    back on, then dial the paired iPhone once (a radio Bluetooth restart otherwise left them dead
 *    while [isRunning] still read true).
 *
 * After the handoff the iPhone joins the vehicle hotspot and gm_ccpa's CarPlay receiver
 * ([zeno.gmccpa.CarPlayRx]) renders the session, identical to Mode A from that point on. The signer is
 * the AuthV3 test/debug signer (self-generated, non-Apple identity).
 */
internal class BtDirectController(
    private val app: Context,
    /** The hotspot the 0x5703 handoff hands the iPhone, read when it asks (credentials can change while open). */
    private val wifi: () -> Iap2Driver.WifiConfig,
    private val accessoryName: String,
    private val log: (String) -> Unit,
    /** Coarse phase callback for the launcher state word; see [Phase]. */
    private val onPhase: (Phase) -> Unit = {},
    /** The paired iPhone to dial after the radio's Bluetooth comes back on, or null for none. */
    private val dialTarget: () -> String? = { null },
) {
    /**
     * [LINKED]: an iAP2 link reached Identified (AuthV3 MFi authenticated + 0x1D02 accepted) — the Mode B
     * counterpart of Mode A's "OCBM link up"; the receiver may dial out from here. [WIFI_SENT]: the
     * 0x5703 hotspot handoff went out, so the phone is about to join the vehicle Wi-Fi.
     */
    enum class Phase { LISTENING, BT_OFF, LISTEN_FAILED, INCOMING, LINKED, WIFI_SENT, CLOSED }

    /** [start]'s outcome. */
    enum class StartResult { STARTED, NO_SIGNER, LISTEN_FAILED }

    private val connSeq = AtomicInteger()
    private val running = AtomicBoolean(false)
    private val linked = AtomicBoolean(false)
    /** One outbound dial at a time (start and the Bluetooth-on reopen can both ask). */
    private val dialing = AtomicBoolean(false)
    private val sockLock = Any()
    private var markerSock: BluetoothServerSocket? = null   // under sockLock
    private var iap2Sock: BluetoothServerSocket? = null     // under sockLock
    /** Every live iAP2 link (inbound and outbound); [stop] closes them all. Under sockLock. */
    private val links = HashSet<BluetoothSocket>()
    /** The outbound link while it has not reached Identified, and whom it dialled. Under sockLock. */
    private var outSock: BluetoothSocket? = null
    private var outPeer: String? = null
    @Volatile private var signer: AuthV3Signer? = null      // set by start(), before any link
    private var powerReceiver: BroadcastReceiver? = null

    /**
     * True once any iAP2 link of this controller reached Identified, until [stop]. Stays true after the
     * RFCOMM link idles or closes post-handoff: CarPlay then runs over Wi-Fi and never needs it again.
     */
    val isLinked: Boolean get() = running.get() && linked.get()

    /** Started and not stopped. The listeners themselves are down while the radio's Bluetooth is off. */
    val isRunning: Boolean get() = running.get()

    /** Both listeners are open now. */
    val isListening: Boolean get() = synchronized(sockLock) { markerSock != null }

    /** True once the runtime Bluetooth permissions Mode B needs are all granted (checked before [start]). */
    fun permissionsGranted(): Boolean = permissionsGranted(app)

    private fun signerBinary(): File = signerBinary(app)

    /** False on a build without the AuthV3 signer: no iPhone can authenticate, so do not ask for discoverable. */
    fun signerPresent(): Boolean = signerBinary().exists()

    /**
     * Ask the system to make the radio discoverable (inquiry-scan) for [seconds]. This shows a system
     * confirmation dialog that a human must tap, so it needs an Activity context. Needed only for a
     * first-time pairing; a bonded iPhone reconnects RFCOMM without it. Best-effort.
     */
    fun requestDiscoverable(activity: Context, seconds: Int = 300) {
        try {
            activity.startActivity(Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE)
                .putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, seconds)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            log("Mode B: requested Bluetooth discoverable $seconds s (system dialog — needs a tap on the radio)")
        } catch (t: Throwable) {
            log("Mode B: discoverable request failed: ${t.javaClass.simpleName}: ${t.message}")
        }
    }

    /**
     * Open both listeners (now, or when the radio's Bluetooth turns on) and follow its power from here
     * on. Nothing stays started unless the result is [StartResult.STARTED]: the signer must be present
     * (no iPhone can authenticate without it) and, with the radio's Bluetooth on, both listeners must open.
     */
    fun start(): StartResult {
        val bin = signerBinary()
        if (!bin.exists()) {
            log("Mode B: AuthV3 signer binary missing at ${bin.absolutePath} — this build cannot authenticate an iPhone; not starting")
            return StartResult.NO_SIGNER
        }
        if (!running.compareAndSet(false, true)) { log("Mode B: BT controller already running"); return StartResult.STARTED }
        signer = AuthV3Signer(bin)
        registerPowerReceiver()
        val adapter = adapter()
        when {
            adapter == null -> log("Mode B: no Bluetooth adapter available yet — the listeners open when it turns on")
            !adapter.isEnabled -> log("Mode B: the radio's Bluetooth is off — the listeners open when it turns on")
            !openListeners(adapter) -> {
                unregisterPowerReceiver()
                running.set(false)
                return StartResult.LISTEN_FAILED
            }
        }
        return StartResult.STARTED
    }

    /**
     * Close both listeners and every live iAP2 link, and stop following the radio's Bluetooth. [running]
     * goes false FIRST, so a Bluetooth-on reopen racing this cannot reopen the listeners, and a driver
     * still finishing its last frame reports nothing and hands out no credentials.
     */
    fun stop() {
        val was = running.getAndSet(false)
        unregisterPowerReceiver()
        val open = synchronized(sockLock) {
            closeListenersLocked()
            links.toList().also { links.clear(); outSock = null; outPeer = null }
        }
        open.forEach { closeQuiet(it) }
        linked.set(false)
        if (was) {
            log("Mode B: BT listeners closed" + if (open.isNotEmpty()) " (and ${open.size} iAP2 link(s))" else "")
            onPhase(Phase.CLOSED)
        }
    }

    /** True when both listeners are open (or already were); false when opening failed or the controller is stopped. */
    private fun openListeners(adapter: BluetoothAdapter): Boolean {
        val s = signer ?: return false
        synchronized(sockLock) {
            if (!running.get()) return false
            if (markerSock != null) return true
            try { log("Mode B: adapter scanMode=${adapter.scanMode}") } catch (_: Throwable) {}
            try {
                // GM opens the marker listener first, then the accepting ...caff listener (doc 14 §2.1).
                markerSock = adapter.listenUsingRfcommWithServiceRecord(IAP2_SERVICE_NAME, IAP2_MARKER_UUID)
                log("Mode B: marker listener open uuid=$IAP2_MARKER_UUID name=$IAP2_SERVICE_NAME")
                startAccept(markerSock!!, "MARKER", adapter, s)
                iap2Sock = adapter.listenUsingRfcommWithServiceRecord(IAP2_SERVICE_NAME, IAP2_ACCESSORY_UUID)
                log("Mode B: accessory listener open uuid=$IAP2_ACCESSORY_UUID name=$IAP2_SERVICE_NAME")
                startAccept(iap2Sock!!, "CAFF", adapter, s)
            } catch (t: Throwable) {
                log("Mode B: opening listeners FAILED: ${t.javaClass.simpleName}: ${t.message}")
                closeListenersLocked()
                return false
            }
        }
        onPhase(Phase.LISTENING)
        log("Mode B: both iAP2 listeners open — waiting for the iPhone (pair via the radio's own Add Phone flow, or reconnect a bonded phone)")
        return true
    }

    /** True if a listener was open. */
    private fun closeListenersLocked(): Boolean {
        val wasOpen = markerSock != null || iap2Sock != null
        closeQuiet(markerSock); markerSock = null
        closeQuiet(iap2Sock); iap2Sock = null
        return wasOpen
    }

    /**
     * Admit one iAP2 link, or refuse it (false: the caller closes it). Refused once stopped, and for an
     * outbound dial while any link is up (one iAP2 link). An inbound link from the iPhone being dialled
     * replaces that still-unidentified outbound one (the phone's own link wins); another peer does not.
     */
    private fun claimLink(s: BluetoothSocket, peer: String, outbound: Boolean): Boolean {
        val replaced: BluetoothSocket?
        synchronized(sockLock) {
            if (!running.get()) return false
            if (outbound) {
                if (links.isNotEmpty()) return false
                outSock = s; outPeer = peer
                replaced = null
            } else {
                replaced = outSock?.takeIf { !linked.get() && outPeer.equals(peer, ignoreCase = true) }
                if (replaced != null) { links.remove(replaced); outSock = null; outPeer = null }
            }
            links.add(s)
        }
        replaced?.let {
            log("Mode B: the iPhone connected in — closing the outbound iAP2 link")
            closeQuiet(it)
        }
        return true
    }

    private fun releaseLink(s: BluetoothSocket) = synchronized(sockLock) {
        links.remove(s)
        if (outSock === s) { outSock = null; outPeer = null }
    }

    private fun hasLink(): Boolean = synchronized(sockLock) { links.isNotEmpty() }

    private fun registerPowerReceiver() {
        val r = object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                if (!running.get()) return
                when (i.getIntExtra(BluetoothAdapter.EXTRA_STATE, -1)) {
                    BluetoothAdapter.STATE_TURNING_OFF, BluetoothAdapter.STATE_OFF -> {
                        // Both states arrive; act on the first.
                        if (synchronized(sockLock) { closeListenersLocked() }) {
                            log("Mode B: the radio's Bluetooth is turning off — listeners closed until it is back")
                            linked.set(false)
                            onPhase(Phase.BT_OFF)
                        }
                    }
                    BluetoothAdapter.STATE_ON -> {
                        log("Mode B: the radio's Bluetooth is back on — reopening the listeners")
                        val adapter = adapter() ?: return
                        // Off the main thread: listen + SDP registration are binder calls.
                        Thread({
                            if (openListeners(adapter)) dialTarget()?.let { dialOutOnce(it) }
                            else if (running.get()) onPhase(Phase.LISTEN_FAILED)
                        }, "BtDirectReopen").apply { isDaemon = true }.start()
                    }
                }
            }
        }
        try {
            app.registerReceiver(r, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED))
            powerReceiver = r
        } catch (t: Throwable) {
            log("Mode B: cannot follow the radio's Bluetooth power: ${t.javaClass.simpleName}: ${t.message}")
        }
    }

    private fun unregisterPowerReceiver() {
        powerReceiver?.let { r -> try { app.unregisterReceiver(r) } catch (_: Throwable) {} }
        powerReceiver = null
    }

    private fun adapter(): BluetoothAdapter? = adapterOf(app)

    private fun startAccept(ss: BluetoothServerSocket, label: String, adapter: BluetoothAdapter, signer: AuthV3Signer) {
        Thread({
            log("Mode B: $label accept thread waiting")
            while (true) {
                val s: BluetoothSocket = try { ss.accept() }
                    catch (e: Throwable) { log("Mode B: $label accept ended: ${e.message}"); return@Thread }
                val id = connSeq.incrementAndGet()
                val peer = try { s.remoteDevice.address } catch (_: Throwable) { "?" }
                log("Mode B: $label#$id incoming from ${ModePrefs.shortAddr(peer)} connType=${s.connectionType}")
                if (!claimLink(s, peer, outbound = false)) {
                    log("Mode B: $label#$id refused — the controller is stopped"); closeQuiet(s); return@Thread
                }
                onPhase(Phase.INCOMING)
                Thread({ runDriver(s, "$label#$id", adapter, signer, peer) }, "BtDirect-$label$id").apply { isDaemon = true }.start()
            }
        }, "BtDirectAccept-$label").apply { isDaemon = true }.start()
    }

    /**
     * Dial the phone's own iAP2 service (`…cafe`) once, as GM's BtRfcommServer does, as soon as the
     * listeners are open. Covers a phone whose Bluetooth link came up before these listeners existed
     * (cold launch from the reconnect receiver, the app opened after the phone connected, or the radio's
     * Bluetooth coming back): it tried iAP2 against nothing and will not retry until its next reconnect.
     * Skipped if an iAP2 link is already up or a dial is in progress; closed if it connects after an
     * inbound one, or if this iPhone connects in before it is Identified (one link only, the phone's
     * preferred).
     */
    fun dialOutOnce(address: String) {
        val signer = signer ?: return
        if (!running.get()) return
        if (!dialing.compareAndSet(false, true)) { log("Mode B: outbound iAP2 dial already in progress"); return }
        Thread({
            val tag = "OUT#${connSeq.incrementAndGet()}"
            val adapter = adapter()
            val s: BluetoothSocket? = try {
                dial(adapter, address, tag)
            } finally { dialing.set(false) }
            if (s == null || adapter == null) return@Thread
            onPhase(Phase.INCOMING)
            runDriver(s, tag, adapter, signer, address)
        }, "BtDirectDial").apply { isDaemon = true }.start()
    }

    /** The connect half of [dialOutOnce]: a claimed outbound socket, or null (nothing left open). */
    private fun dial(adapter: BluetoothAdapter?, address: String, tag: String): BluetoothSocket? {
        if (adapter == null || !running.get()) return null
        if (hasLink()) { log("Mode B: outbound iAP2 dial skipped — the iPhone already connected in"); return null }
        val dev = try { adapter.getRemoteDevice(address) } catch (t: Throwable) {
            log("Mode B: outbound iAP2 dial: bad address: ${t.message}"); return null
        }
        log("Mode B: $tag dialing the iPhone's iAP2 service ($IAP2_DEVICE_UUID) at ${ModePrefs.shortAddr(address)}")
        val s = try {
            dev.createRfcommSocketToServiceRecord(IAP2_DEVICE_UUID).also { it.connect() }
        } catch (t: Throwable) {
            log("Mode B: $tag dial failed: ${t.javaClass.simpleName}: ${t.message}"); return null
        }
        if (!claimLink(s, address, outbound = true)) {
            log("Mode B: $tag connected but an iAP2 link is already up (or stopped) — closing the outbound one")
            closeQuiet(s); return null
        }
        log("Mode B: $tag connected to the iPhone")
        return s
    }

    /** Runs one claimed link to its end; events from a stopped controller are dropped. */
    private fun runDriver(s: BluetoothSocket, tag: String, adapter: BluetoothAdapter, signer: AuthV3Signer, peer: String) {
        try {
            Iap2Driver(
                s.inputStream, s.outputStream, { closeQuiet(s) }, tag, log,
                adapterMac(adapter), accessoryName,
                // Read at the iPhone's 0x5702 request; none once stopped.
                wifi = { if (running.get()) wifi() else null },
                signer = signer,
                onEvent = ev@{ e ->
                    if (!running.get()) { log("Mode B: $tag $e ignored — the controller is stopped"); return@ev }
                    when (e) {
                        Iap2Driver.Event.IDENTIFIED -> {
                            linked.set(true)
                            synchronized(sockLock) { if (outSock === s) { outSock = null; outPeer = null } }   // identified: this link stays
                            log("Mode B: $tag iAP2 link Identified (AuthV3 authenticated) — receiver dial-out allowed")
                            // Remember THIS phone as the CarPlay iPhone, for the reconnect auto-launch.
                            if (peer != "?") {
                                ModePrefs.saveCarPlayPhone(app, peer)
                                log("Mode B: remembered ${ModePrefs.shortAddr(peer)} as the CarPlay iPhone (reconnect auto-launch)")
                            }
                            onPhase(Phase.LINKED)
                        }
                        Iap2Driver.Event.WIFI_SENT -> onPhase(Phase.WIFI_SENT)
                    }
                },
            ).run()
        } catch (t: Throwable) {
            log("Mode B: $tag driver threw: ${t.javaClass.simpleName}: ${t.message}")
            closeQuiet(s)
        } finally {
            releaseLink(s)
        }
    }

    companion object {
        /** EIR CarPlay marker UUID (doc 05 §1 / doc 14 §2.1). */
        val IAP2_MARKER_UUID: UUID = UUID.fromString("d31fbf50-5d57-2797-a240-41cd484388ec")
        /** Accessory iAP2 UUID (the accepting listener). */
        val IAP2_ACCESSORY_UUID: UUID = UUID.fromString("00000000-deca-fade-deca-deafdecacaff")
        /** The phone's own iAP2 service, which GM's BtRfcommServer dials outbound (doc 14 §2.1). */
        val IAP2_DEVICE_UUID: UUID = UUID.fromString("00000000-deca-fade-deca-deafdecacafe")
        const val IAP2_SERVICE_NAME = "iAP2"

        /** Minimal runtime permissions (no privileged/signature permission). */
        val PERMS = arrayOf(
            Manifest.permission.BLUETOOTH_CONNECT,
            Manifest.permission.BLUETOOTH_SCAN,
            Manifest.permission.BLUETOOTH_ADVERTISE,
        )

        /** [BtDirectController.permissionsGranted] without a controller (the boot-start gate). */
        fun permissionsGranted(ctx: Context): Boolean = PERMS.all {
            ctx.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
        }

        /** The bundled AuthV3 test signer, located where the installer extracts packaged native libs. */
        fun signerBinary(ctx: Context): File = File(ctx.applicationInfo.nativeLibraryDir, "libauthv3_sign.so")

        fun adapterOf(ctx: Context): BluetoothAdapter? =
            try { (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter } catch (_: Throwable) { null }

        /** False when [address] is not in the radio's bonded set (GM/AAOS's pairing list), or it cannot be read. */
        fun isBonded(ctx: Context, address: String): Boolean = runCatching {
            adapterOf(ctx)?.bondedDevices?.any { it.address.equals(address, ignoreCase = true) } == true
        }.getOrDefault(false)

        /** `BluetoothProfile.HEADSET_CLIENT` / `A2DP_SINK` (hidden constants on API 32; stable AOSP values). */
        private const val PROFILE_HEADSET_CLIENT = 16
        private const val PROFILE_A2DP_SINK = 11

        /**
         * Which of the radio's own phone profiles are connected now (BTD-1): its HFP client takes calls
         * into GM's in-call UI and its A2DP sink takes media, both away from CarPlay. Empty when neither is
         * connected (released, e.g. `bluetooth_disabled_profiles`), or when the state cannot be read.
         */
        fun radioPhoneProfilesConnected(ctx: Context): List<String> {
            val a = adapterOf(ctx) ?: return emptyList()
            return listOf(PROFILE_HEADSET_CLIENT to "calls (HFP)", PROFILE_A2DP_SINK to "media (A2DP)")
                .filter { (p, _) -> runCatching { a.getProfileConnectionState(p) == BluetoothAdapter.STATE_CONNECTED }.getOrDefault(false) }
                .map { it.second }
        }

        /** The radio's own Bluetooth address for the Identify TLV; a locally-administered placeholder if unreadable. */
        private fun adapterMac(adapter: BluetoothAdapter): ByteArray {
            val mac = byteArrayOf(0x02, 0, 0, 0, 0, 0)   // bt_driver PLACEHOLDER_BT_MAC
            try {
                val a = adapter.address
                if (a != null && !a.startsWith("02:00:00")) {
                    val p = a.split(":")
                    for (i in 0 until 6) mac[i] = p[i].toInt(16).toByte()
                }
            } catch (_: Throwable) {}
            return mac
        }

        private fun closeQuiet(s: BluetoothServerSocket?) { try { s?.close() } catch (_: Throwable) {} }
        private fun closeQuiet(s: BluetoothSocket?) { try { s?.close() } catch (_: Throwable) {} }
    }
}
