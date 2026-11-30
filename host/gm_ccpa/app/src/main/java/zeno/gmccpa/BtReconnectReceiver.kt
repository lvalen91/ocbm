package zeno.gmccpa

import android.bluetooth.BluetoothDevice
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Mode B (experimental): bring gm_ccpa up when THE CarPlay iPhone reconnects over the radio's own
 * Bluetooth while the app is closed.
 *
 * In Mode B nothing answers a bonded iPhone's reconnect unless the app already has its iAP2 listeners
 * open. Bench workaround before this: phone radios off, open the app, radios back on. This receiver
 * does the "open the app" step itself: on `ACTION_ACL_CONNECTED` it starts [MainActivity] exactly as a
 * launcher tap would, and that cold launch's normal dispatch/auto-start brings the listeners up.
 *
 * Manifest-declared on purpose: it must fire with no process running. `ACL_CONNECTED` is on Android's
 * implicit-broadcast exemption list, so a manifest receiver still gets it; delivery needs
 * BLUETOOTH_CONNECT, which Mode B already requests.
 *
 * It reacts ONLY when all of these hold:
 *  - the saved mode is Mode B (Mode A never auto-launches from Bluetooth; it has its USB auto-claim);
 *  - the device is the remembered CarPlay iPhone ([ModePrefs.carPlayPhone], saved when a Mode B iAP2
 *    link first reached Identified) — any other bonded device (headsets, the radio's other phones) is
 *    ignored;
 *  - there was no Stop this head-unit boot ([AutoClaimPrefs.suppressed], the same rule as the USB
 *    auto-claim) and no Stop is pending;
 *  - this process does not already have the Mode B listeners open (then nothing needs launching).
 *
 * UNVERIFIED on the GM unit: Android 10+ restricts starting an activity from a background receiver.
 * The app normally holds SYSTEM_ALERT_WINDOW (granted by `install -g`), which is one of the documented
 * exemptions and is what already lets CarPlayActivity launch in the background; whether this build
 * honours it for this start needs a live bench test. The start is logged either way.
 */
class BtReconnectReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != BluetoothDevice.ACTION_ACL_CONNECTED) return
        val app = context.applicationContext
        if (!ModePrefs.isBtDirect(app)) return   // silent: Mode A
        val log = ProbeLog.sub("btwake")
        @Suppress("DEPRECATION")
        val dev = intent.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE)
        val addr = runCatching { dev?.address?.uppercase() }.getOrNull()
        val want = ModePrefs.carPlayPhone(app)
        when {
            want == null -> { log.i("ACL connected (${ModePrefs.shortAddr(addr)}) — no CarPlay iPhone remembered yet; not launching"); return }
            addr != want -> return   // another bonded device: never react (and do not log its address)
            AutoClaimPrefs.suppressed(app) || SessionHolder.stopRequested -> {
                log.i("CarPlay iPhone ${ModePrefs.shortAddr(addr)} reconnected — Stop is in force this boot; not launching"); return
            }
            SessionHolder.core?.btDirectListening() == true -> {
                log.i("CarPlay iPhone ${ModePrefs.shortAddr(addr)} reconnected — Mode B listeners already open; nothing to launch"); return
            }
        }
        log.i("CarPlay iPhone ${ModePrefs.shortAddr(addr)} reconnected over Bluetooth — launching gm_ccpa to bring the Mode B listeners up")
        runCatching {
            app.startActivity(Intent(app, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                .putExtra(MainActivity.EXTRA_FROM_BT_RECONNECT, true))
        }.onSuccess { log.i("MainActivity start requested (background-launch rules decide whether it actually appears)") }
         .onFailure { log.e("MainActivity start FAILED: ${it.javaClass.simpleName}: ${it.message}") }
    }
}
