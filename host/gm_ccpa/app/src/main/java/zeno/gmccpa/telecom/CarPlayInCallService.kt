package zeno.gmccpa.telecom

import android.app.Activity
import android.os.Bundle
import android.telecom.Call
import android.telecom.InCallService

/**
 * The in-call half of android.app.role.DIALER. With the app as default dialer (granted over adb; the
 * radio is CarPlay-only), Telecom binds this for every call — the managed CarPlay call
 * ([CarPlayTelecom]) and any radio HFP call. It shows nothing (the CarPlay screen is the call UI); it
 * logs each call's state. `IN_CALL_SERVICE_RINGING` is declared, so Telecom's own ringer stays silent
 * (CarPlay plays the iPhone's ringtone).
 */
class CarPlayInCallService : InCallService() {
    private val cb = object : Call.Callback() {
        override fun onStateChanged(call: Call, state: Int) =
            CarPlayTelecom.log.i("incall: ${describe(call)} state -> ${stateName(state)}")
    }

    override fun onCallAdded(call: Call) {
        CarPlayTelecom.log.i("incall: >>> onCallAdded ${describe(call)} state=${stateName(call.details.state)}")
        call.registerCallback(cb)
    }

    override fun onCallRemoved(call: Call) {
        call.unregisterCallback(cb)
        CarPlayTelecom.log.i("incall: onCallRemoved ${describe(call)}")
    }

    @Suppress("DEPRECATION")
    private fun stateName(state: Int): String = when (state) {
        Call.STATE_NEW -> "NEW"; Call.STATE_DIALING -> "DIALING"; Call.STATE_RINGING -> "RINGING"
        Call.STATE_HOLDING -> "HOLDING"; Call.STATE_ACTIVE -> "ACTIVE"; Call.STATE_DISCONNECTED -> "DISCONNECTED"
        Call.STATE_CONNECTING -> "CONNECTING"; Call.STATE_DISCONNECTING -> "DISCONNECTING"
        Call.STATE_SELECT_PHONE_ACCOUNT -> "SELECT_PHONE_ACCOUNT"; Call.STATE_PULLING_CALL -> "PULLING"
        Call.STATE_AUDIO_PROCESSING -> "AUDIO_PROCESSING"; Call.STATE_SIMULATED_RINGING -> "SIMULATED_RINGING"
        else -> "state$state"
    }

    /** The owning ConnectionService only (ours vs HFP); never the number. */
    private fun describe(call: Call): String =
        call.details.accountHandle?.componentName?.shortClassName ?: "?"
}

/**
 * The DIAL activity android.app.role.DIALER requires. The stock Call key's "launch dialer
 * intent" lands here; it logs and brings the CarPlay screen forward when a session is live.
 */
class DialActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        CarPlayTelecom.log.i("dial: >>> ${intent?.action} (scheme=${intent?.data?.scheme ?: "none"}) — the app is the dialer")
        runCatching {
            if (zeno.gmccpa.SessionHolder.cpRx?.sessionLive == true) zeno.gmccpa.SessionHolder.core?.showCarPlayScreen()
        }.onFailure { CarPlayTelecom.log.w("dial: CarPlay screen start failed: ${it.message}") }
        finish()
    }
}
