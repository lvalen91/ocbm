package zeno.gmccpa.bt

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Mode B (experimental): drive the GM radio's OWN Bluetooth to terminate the phone side of a wireless
 * CarPlay session, with NO CCPA adapter and NO OCBM. Ports the Bluetooth-driving half of btprobe's
 * `MainActivity.java` (bench-proven on the real Y175 radio; `docs/14_GM_BT_OPEN_TEST.md`):
 *
 *  - opens two RFCOMM/SDP listeners under the real iAP2 service name `iAP2` — the CarPlay EIR marker
 *    UUID first, then the accessory iAP2 UUID (the order GM's own BtRfcommServer uses, doc 14 §2.1);
 *  - accepts inbound connections on both and runs the ported [Iap2Driver] on each;
 *  - the driver performs MFi with the bundled [AuthV3Signer] (cert/sign) and, on the phone's 0x5702
 *    request, hands it the vehicle hotspot credentials via 0x5703.
 *
 * After the handoff the iPhone joins the vehicle hotspot and gm_ccpa's existing, unchanged CarPlay
 * receiver ([zeno.gmccpa.CarPlayRx]) renders the session — identical to Mode A from that point on.
 *
 * This is a testing capability: the AuthV3 signer is a self-generated, non-Apple test identity. It is
 * expected to eventually fail Apple's real trust validation; the proven point is that the path works.
 */
internal class BtDirectController(
    private val app: Context,
    private val wifi: Iap2Driver.WifiConfig,
    private val accessoryName: String,
    private val log: (String) -> Unit,
    /** Coarse phase callback for the launcher state word; see [Phase]. */
    private val onPhase: (Phase) -> Unit = {},
    /** Pre-Identify handshake budget. btprobe's default is 90 s. */
    private val budgetMs: Long = 90_000L,
    /** Secure (bonded) RFCOMM, as GM's own BtRfcommServer and a real iPhone's CarPlay pairing use. */
    private val secure: Boolean = true,
) {
    /**
     * [LINKED]: an iAP2 link reached Identified (AuthV3 MFi authenticated + 0x1D02 accepted) — the Mode B
     * counterpart of Mode A's "OCBM link up"; the receiver may dial out from here. [WIFI_SENT]: the
     * 0x5703 hotspot handoff went out, so the phone is about to join the vehicle Wi-Fi.
     */
    enum class Phase { LISTENING, INCOMING, LINKED, WIFI_SENT, CLOSED }

    private val connSeq = AtomicInteger()
    private val running = AtomicBoolean(false)
    private val linked = AtomicBoolean(false)

    /**
     * True once any iAP2 link of this controller reached Identified, until [stop]. Stays true after the
     * RFCOMM link idles or closes post-handoff: CarPlay then runs over Wi-Fi and never needs it again.
     */
    val isLinked: Boolean get() = running.get() && linked.get()

    @Volatile private var markerSock: BluetoothServerSocket? = null
    @Volatile private var iap2Sock: BluetoothServerSocket? = null

    val isRunning: Boolean get() = running.get()

    /**
     * True once the runtime Bluetooth permissions Mode B needs are all granted. Checked by the caller
     * before [start]; the UI requests them (btprobe's minimal set: no privileged permission).
     */
    fun permissionsGranted(): Boolean = PERMS.all {
        app.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
    }

    /** The bundled AuthV3 test signer, located where the installer extracts packaged native libs. */
    private fun signerBinary(): File =
        File(app.applicationInfo.nativeLibraryDir, "libauthv3_sign.so")

    /**
     * Ask the system to make the radio discoverable (inquiry-scan) for [seconds]. This shows a system
     * confirmation dialog that a human must tap, so it needs an Activity context. Needed only for a
     * first-time pairing; a bonded iPhone reconnects RFCOMM without it. Best-effort.
     */
    fun requestDiscoverable(activity: Context, seconds: Int = 300) {
        try {
            val d = Intent(BluetoothAdapter.ACTION_REQUEST_DISCOVERABLE)
                .putExtra(BluetoothAdapter.EXTRA_DISCOVERABLE_DURATION, seconds)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            activity.startActivity(d)
            log("Mode B: requested Bluetooth discoverable $seconds s (system dialog — needs a tap on the radio)")
        } catch (t: Throwable) {
            log("Mode B: discoverable request failed: ${t.javaClass.simpleName}: ${t.message}")
        }
    }

    /** Open both listeners and start their accept loops. Idempotent; safe to call once per session. */
    fun start() {
        if (!running.compareAndSet(false, true)) { log("Mode B: BT controller already running"); return }
        val adapter = adapter()
        if (adapter == null) { log("Mode B: no Bluetooth adapter available"); running.set(false); return }
        val signer = if (signerBinary().exists()) AuthV3Signer(signerBinary(), null) else null
        if (signer == null)
            log("Mode B: AuthV3 signer binary missing at ${signerBinary().absolutePath} — MFi cannot run; a real iPhone will not authenticate")
        try { log("Mode B: adapter scanMode=${adapter.scanMode} name=${adapter.name}") } catch (_: Throwable) {}
        try {
            // GM opens the marker listener first, then the accepting ...caff listener (doc 14 §2.1).
            markerSock = openListener(adapter, IAP2_MARKER_UUID)
            log("Mode B: marker listener open uuid=$IAP2_MARKER_UUID name=$IAP2_SERVICE_NAME secure=$secure")
            startAccept(markerSock!!, "MARKER", adapter, signer)

            iap2Sock = openListener(adapter, IAP2_ACCESSORY_UUID)
            log("Mode B: accessory listener open uuid=$IAP2_ACCESSORY_UUID name=$IAP2_SERVICE_NAME secure=$secure")
            startAccept(iap2Sock!!, "CAFF", adapter, signer)

            onPhase(Phase.LISTENING)
            log("Mode B: both iAP2 listeners open — waiting for the iPhone (pair via the radio's own Add Phone flow, or reconnect a bonded phone)")
        } catch (t: Throwable) {
            log("Mode B: opening listeners FAILED: ${t.javaClass.simpleName}: ${t.message}")
            stop()
        }
    }

    /** Close both listeners; running accept threads end when their socket closes. */
    fun stop() {
        closeQuiet(markerSock); markerSock = null
        closeQuiet(iap2Sock); iap2Sock = null
        linked.set(false)
        if (running.compareAndSet(true, false)) {
            log("Mode B: BT listeners closed")
            onPhase(Phase.CLOSED)
        }
    }

    private fun adapter(): BluetoothAdapter? =
        try {
            (app.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
                ?: @Suppress("DEPRECATION") BluetoothAdapter.getDefaultAdapter()
        } catch (_: Throwable) { null }

    private fun openListener(adapter: BluetoothAdapter, uuid: UUID): BluetoothServerSocket =
        if (secure) adapter.listenUsingRfcommWithServiceRecord(IAP2_SERVICE_NAME, uuid)
        else adapter.listenUsingInsecureRfcommWithServiceRecord(IAP2_SERVICE_NAME, uuid)

    private fun startAccept(ss: BluetoothServerSocket, label: String, adapter: BluetoothAdapter, signer: AuthV3Signer?) {
        Thread({
            log("Mode B: $label accept thread waiting")
            while (true) {
                val s: BluetoothSocket = try { ss.accept() }
                    catch (e: Throwable) { log("Mode B: $label accept ended: ${e.message}"); return@Thread }
                val id = connSeq.incrementAndGet()
                val peer = try { s.remoteDevice.address } catch (_: Throwable) { "?" }
                log("Mode B: $label#$id incoming from $peer connType=${s.connectionType}")
                onPhase(Phase.INCOMING)
                Thread({ runDriver(s, "$label#$id", adapter, signer, peer) }, "BtDirect-$label$id").apply { isDaemon = true }.start()
            }
        }, "BtDirectAccept-$label").apply { isDaemon = true }.start()
    }

    private fun runDriver(s: BluetoothSocket, tag: String, adapter: BluetoothAdapter, signer: AuthV3Signer?, peer: String) {
        val mac = byteArrayOf(0x02, 0, 0, 0, 0, 0) // locally-administered placeholder (bt_driver PLACEHOLDER_BT_MAC)
        try {
            val a = adapter.address
            if (a != null && !a.startsWith("02:00:00")) {
                val p = a.split(":")
                for (i in 0 until 6) mac[i] = p[i].toInt(16).toByte()
            }
        } catch (_: Throwable) {}
        try {
            Iap2Driver(
                s.inputStream, s.outputStream, { closeQuiet(s) }, tag, log,
                budgetMs, /* skipAuth = */ false, mac, accessoryName, wifi, signer,
                onEvent = { e ->
                    when (e) {
                        Iap2Driver.Event.IDENTIFIED -> {
                            linked.set(true)
                            log("Mode B: $tag iAP2 link Identified (AuthV3 authenticated) — receiver dial-out allowed")
                            // Remember THIS phone as the CarPlay iPhone, for the reconnect auto-launch.
                            if (peer != "?") {
                                zeno.gmccpa.ModePrefs.saveCarPlayPhone(app, peer)
                                log("Mode B: remembered ${zeno.gmccpa.ModePrefs.shortAddr(peer)} as the CarPlay iPhone (reconnect auto-launch)")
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
        }
    }

    companion object {
        /** EIR CarPlay marker UUID (doc 05 §1 / doc 14 §2.1). */
        val IAP2_MARKER_UUID: UUID = UUID.fromString("d31fbf50-5d57-2797-a240-41cd484388ec")
        /** Accessory iAP2 UUID (the accepting listener). */
        val IAP2_ACCESSORY_UUID: UUID = UUID.fromString("00000000-deca-fade-deca-deafdecacaff")
        const val IAP2_SERVICE_NAME = "iAP2"

        /** Minimal runtime permissions, matching btprobe (no privileged/signature permission). */
        val PERMS = arrayOf(
            Manifest.permission.BLUETOOTH_CONNECT,
            Manifest.permission.BLUETOOTH_SCAN,
            Manifest.permission.BLUETOOTH_ADVERTISE,
        )

        private fun closeQuiet(s: BluetoothServerSocket?) { try { s?.close() } catch (_: Throwable) {} }
        private fun closeQuiet(s: BluetoothSocket?) { try { s?.close() } catch (_: Throwable) {} }
    }
}
