package zeno.gmccpa

/**
 * Radio mode (Mode B): may the process-start prime ([SessionCore.primeReceiverForRadioMode]) also bring
 * the Bluetooth side up in the background (iAP2 listeners + a dial of the remembered iPhone)? Only
 * when it is safe and silent: nothing here may need a dialog (credentials prompt, discoverable
 * request, permission request), so every case that would is a refusal and the existing paths
 * (BtReconnectReceiver, opening the app) stay the way in. Pure (no android.*), host-JVM tested.
 */
internal object RadioBootStart {
    enum class Verdict(val reason: String) {
        START("all conditions hold"),
        STOPPED("Stop is in force"),
        SESSION_LIVE("a CarPlay session is live"),
        ALREADY_RUNNING("the Bluetooth controller is already running"),
        NO_CREDS("no hotspot credentials saved (the prompt needs the app open)"),
        NO_PERMISSION("Bluetooth runtime permissions not granted"),
        NO_SIGNER("the AuthV3 signer is missing from this build"),
        PAIRING_REQUESTED("a new-iPhone pairing is pending (needs the discoverable dialog)"),
        NO_PHONE("no CarPlay iPhone remembered yet (first pairing needs the discoverable dialog)"),
        BT_OFF("the radio's Bluetooth is not on yet (the bond cannot be read)"),
        NOT_BONDED("the remembered iPhone is no longer paired with the radio (needs the discoverable dialog)"),
    }

    /** First failing condition wins, in this order; [Verdict.START] only when all hold. */
    fun decide(
        stopped: Boolean,
        sessionLive: Boolean,
        controllerRunning: Boolean,
        credsSaved: Boolean,
        permissionsGranted: Boolean,
        signerPresent: Boolean,
        pairingRequested: Boolean,
        phoneRemembered: Boolean,
        btOn: Boolean,
        phoneBonded: Boolean,
    ): Verdict = when {
        stopped -> Verdict.STOPPED
        sessionLive -> Verdict.SESSION_LIVE
        controllerRunning -> Verdict.ALREADY_RUNNING
        !credsSaved -> Verdict.NO_CREDS
        !permissionsGranted -> Verdict.NO_PERMISSION
        !signerPresent -> Verdict.NO_SIGNER
        pairingRequested -> Verdict.PAIRING_REQUESTED
        !phoneRemembered -> Verdict.NO_PHONE
        !btOn -> Verdict.BT_OFF
        !phoneBonded -> Verdict.NOT_BONDED
        else -> Verdict.START
    }
}
