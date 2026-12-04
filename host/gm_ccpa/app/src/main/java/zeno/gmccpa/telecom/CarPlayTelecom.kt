package zeno.gmccpa.telecom

import android.content.ComponentName
import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.telecom.Connection
import android.telecom.ConnectionRequest
import android.telecom.ConnectionService
import android.telecom.DisconnectCause
import android.telecom.PhoneAccount
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import zeno.gmccpa.ProbeLog
import zeno.gmccpa.assist.CarPlayCalls
import zeno.gmccpa.av.CarPlayEventTx
import zeno.gmccpa.pair.NativeCore

/**
 * Ringing CarPlay calls in Android Telecom, so the radio's own keys answer them (owner, 2026-12-03; the
 * radio is CarPlay-only).
 *
 * While the iPhone reports an incoming call ringing (`0x4155` Status 2 + Direction 1, [onCarPlayCallState])
 * the app reports a ringing call on its MANAGED call-provider account. Both radio key paths check Telecom
 * for a ringing call first — GM's Voice tap (`GMCarInputService` "isCallRinging … BT call is ringing") and
 * the stock Call key, tap or hold (`CarInputService` "call key while ringing. Answer the call!") — and
 * answer it through Telecom, which lands in [CarPlayCallConnection.onAnswer]. That presses the CarPlay
 * telephony Hook Switch (HID uid 5) for the iPhone and ends the Telecom call at once: the real call
 * lives on the iPhone, and a Telecom call that never goes ACTIVE never switches the radio's audio into
 * call mode. When the iPhone reports the call answered on screen, declined or ended, the Telecom call ends.
 *
 * Bench-proven path (docs/06 §4, "Telecom probe round 2"): a self-managed (VoIP-style) account does NOT
 * work — Telecom refuses another app's accept ("self-mgd accept ignored"). The managed account needs two
 * adb grants, both lost on a full uninstall: `telecom set-phone-account-enabled … carplay-call 10` and
 * android.app.role.DIALER (so the call reaches [CarPlayInCallService], not GM's call screen). Without them
 * [report] fails quietly and the wheel Voice tap's own answer path ([zeno.gmccpa.assist.Assistant]) remains.
 *
 * Every local end uses [DisconnectCause.CANCELED], which Telecom keeps out of the call log and the
 * missed-call notification: the call's record lives on the iPhone. A call that stops ringing before
 * Telecom has created its connection ([pending]) is ended the moment it is created.
 *
 * With the DIALER role, Telecom binds [CarPlayInCallService] (no UI, ringer silent) for EVERY call,
 * including a radio HFP call if the radio's HFP is connected — acceptable only because the radio is
 * CarPlay-only with HFP disabled (docs/06 §4).
 *
 * Bench verbs: `telecom_ring` reports a FAKE ringing call (answering it sends nothing to the iPhone),
 * `telecom_end` ends it. All lines are `[tcom ]`; no caller number or name is ever logged.
 */
object CarPlayTelecom {
    val log = ProbeLog.sub("tcom")
    private const val ACCOUNT_ID = "carplay-call"
    /** Round 1's self-managed id; Telecom cannot convert it, so it is removed on registration. */
    private const val ROUND1_ID = "carplay"
    /** Extra on the incoming-call request: the iPhone's CallUUID, or [FAKE] for the bench verb. */
    private const val EXTRA_UUID = "zeno.gmccpa.telecom.CALL_UUID"
    private const val FAKE = "fake"
    /** Telephony HID indexes (`nativeTelephonyKey`). */
    private const val HID_HOOK_SWITCH = 1
    private const val HID_DROP = 3
    /** A ring longer than this is ended locally (a lost CarPlay "no longer ringing" update). */
    private const val RING_MAX_MS = 90_000L
    private val main = Handler(Looper.getMainLooper())

    @Volatile private var appCtx: Context? = null
    /** Set only once registration succeeded; a failed one is retried at the next [ensureRegistered]/[report]. */
    @Volatile private var registered = false
    /** Live Telecom calls by CallUUID; main thread only. */
    private val calls = HashMap<String, CarPlayCallConnection>()
    /** Reported to Telecom, connection not created yet; main thread only. */
    private val pending = HashSet<String>()
    private const val ENDED = DisconnectCause.CANCELED

    fun handle(ctx: Context) = PhoneAccountHandle(ComponentName(ctx, CarPlayConnectionService::class.java), ACCOUNT_ID)

    private fun telecom(ctx: Context) = ctx.getSystemService(TelecomManager::class.java)

    /**
     * At startup (idempotent): register the account so the adb enable can find it, and log once whether it
     * is enabled and whether the app is the dialer — the two grants this path needs.
     */
    @Synchronized
    fun ensureRegistered(ctx: Context) {
        val app = ctx.applicationContext
        appCtx = app
        if (registered) return
        runCatching {
            runCatching { telecom(app).unregisterPhoneAccount(PhoneAccountHandle(ComponentName(app, CarPlayConnectionService::class.java), ROUND1_ID)) }
            telecom(app).registerPhoneAccount(PhoneAccount.builder(handle(app), "CarPlay")
                .setCapabilities(PhoneAccount.CAPABILITY_CALL_PROVIDER)
                .setSupportedUriSchemes(listOf(PhoneAccount.SCHEME_TEL))
                .build())
            // getPhoneAccount returns null to the owner on this build; the call-capable list holds only
            // ENABLED accounts (it needs READ_PHONE_STATE, which the dialer role grants).
            val enabled = runCatching { telecom(app).callCapablePhoneAccounts.contains(handle(app)) }.getOrNull()
            val dialer = runCatching {
                app.getSystemService(android.app.role.RoleManager::class.java)?.isRoleHeld(android.app.role.RoleManager.ROLE_DIALER)
            }.getOrNull()
            registered = true
            val line = "CarPlay call account registered: enabled=${enabled ?: "unknown (not readable)"} dialerRole=$dialer"
            if (enabled != false && dialer == true) log.i("$line — radio keys answer ringing CarPlay calls (if enabled)")
            else log.w("$line — radio keys cannot answer CarPlay calls until both are granted over adb (docs/06 §4)")
        }.onFailure { log.e("CarPlay call account registration FAILED: ${it.javaClass.simpleName}: ${it.message}") }
    }

    /** From the metadata seam (`callState` JSON). Never blocks the caller: the work runs on main. */
    fun onCarPlayCallState(status: Int, direction: Int, uuid: String?) = main.post {
        if (uuid.isNullOrEmpty()) {
            // The idle snapshot: no calls at all.
            if (status == CarPlayCalls.STATUS_DISCONNECTED) endAll("the iPhone reports no calls")
            return@post
        }
        val ringingIn = status == CarPlayCalls.STATUS_RINGING && direction == CarPlayCalls.DIRECTION_INCOMING
        val have = calls[uuid]
        when {
            // Not again while Telecom is still creating it, nor after a key just answered it.
            ringingIn -> if (have == null && uuid !in pending && !CarPlayCalls.live.wasAnswered(uuid)) report(uuid)
            else -> {
                pending.remove(uuid)   // created() then ends it on arrival
                have?.finish(DisconnectCause(ENDED), "the iPhone reports status $status")
            }
        }
    }

    /** The CarPlay session ended: no call of it can still ring. */
    fun onSessionDown() = main.post { endAll("the CarPlay session ended") }

    /** Report one ringing incoming call to Telecom for [uuid]. Main thread. */
    private fun report(uuid: String) {
        val app = appCtx ?: run { log.w("no context yet — ringing CarPlay call not reported to Telecom"); return }
        if (!registered) ensureRegistered(app)
        log.i("CarPlay call ringing in — reporting it to Telecom so the radio keys can answer")
        runCatching {
            telecom(app).addNewIncomingCall(handle(app), Bundle().apply {
                putString(EXTRA_UUID, uuid)
                putParcelable(TelecomManager.EXTRA_INCOMING_CALL_ADDRESS, Uri.fromParts(PhoneAccount.SCHEME_TEL, "", null))
            })
        }.onSuccess { pending.add(uuid) }
            .onFailure { log.w("addNewIncomingCall refused (${it.javaClass.simpleName}: ${it.message}) — the wheel Voice tap still answers") }
    }

    /** Bench verb: a fake ringing call; answering it sends nothing to the iPhone. */
    fun ringFake(ctx: Context) {
        ensureRegistered(ctx)
        main.post { if (calls[FAKE] == null && FAKE !in pending) report(FAKE) else log.i("fake call already ringing") }
    }

    fun endFake(why: String) = main.post {
        pending.remove(FAKE)
        calls[FAKE]?.finish(DisconnectCause(ENDED), why) ?: log.i("no fake call to end ($why)")
    }

    /** Every REAL call, created or pending; the bench fake ignores the iPhone's updates (it sends idle snapshots any time). Main thread. */
    private fun endAll(why: String) {
        pending.removeAll { !isFake(it) }
        for (c in calls.values.toList()) if (!isFake(c.uuid)) c.finish(DisconnectCause(ENDED), why)
    }

    internal fun created(c: CarPlayCallConnection) = main.post {
        if (!pending.remove(c.uuid)) {
            c.finish(DisconnectCause(ENDED), "no longer ringing by the time Telecom created it")
            return@post
        }
        calls[c.uuid]?.finish(DisconnectCause(ENDED), "replaced by a new report")
        calls[c.uuid] = c
        main.postDelayed({ if (calls[c.uuid] === c) c.finish(DisconnectCause(ENDED), "still ringing after ${RING_MAX_MS / 1000}s") }, RING_MAX_MS)
    }

    /** Telecom refused to create the call: it is no longer pending (a later ring may report it again). */
    internal fun createFailed(uuid: String) = main.post { pending.remove(uuid) }

    internal fun removed(c: CarPlayCallConnection) = main.post { if (calls[c.uuid] === c) calls.remove(c.uuid) }

    /** Press a telephony key for the iPhone (off the binder/main thread; it blocks on the native mutex). */
    internal fun sendKey(index: Int, what: String, fake: Boolean) {
        if (fake) { log.i("$what (fake call: nothing sent to the iPhone)"); return }
        CarPlayEventTx.execute {
            val ok = NativeCore.telephonyKey(index)
            if (ok) log.i("$what: telephony key $index sent to the iPhone") else log.w("$what: telephony key $index NOT sent (no session?)")
        }
    }

    internal const val KEY_ANSWER = HID_HOOK_SWITCH
    internal const val KEY_DECLINE = HID_DROP
    internal fun uuidOf(request: ConnectionRequest?): String = request?.extras?.getString(EXTRA_UUID) ?: FAKE
    internal fun isFake(uuid: String) = uuid == FAKE
}

/** One ringing CarPlay call in Telecom. Ends as soon as a key answers or declines it (see [CarPlayTelecom]). */
class CarPlayCallConnection(val uuid: String) : Connection() {
    private val fake = CarPlayTelecom.isFake(uuid)
    @Volatile private var done = false

    init {
        setAddress(Uri.fromParts(PhoneAccount.SCHEME_TEL, "", null), TelecomManager.PRESENTATION_UNKNOWN)
        setCallerDisplayName("CarPlay", TelecomManager.PRESENTATION_ALLOWED)
    }

    fun finish(cause: DisconnectCause, why: String) {
        if (done) return
        done = true
        CarPlayTelecom.log.i("Telecom call ended: $why${if (fake) " (fake)" else ""}")
        setDisconnected(cause)
        destroy()
        CarPlayTelecom.removed(this)
    }

    override fun onAnswer() = onAnswer(0)

    override fun onAnswer(videoState: Int) {
        CarPlayTelecom.log.i(">>> radio key answered the ringing call")
        if (!fake) CarPlayCalls.live.markAnswered()   // no second Hook Switch from the Voice tap meanwhile
        CarPlayTelecom.sendKey(CarPlayTelecom.KEY_ANSWER, "answer", fake)
        finish(DisconnectCause(DisconnectCause.CANCELED), "answered — the call continues on the iPhone")
    }

    override fun onReject() {
        CarPlayTelecom.log.i(">>> Telecom rejected the ringing call")
        if (!fake) CarPlayCalls.live.markAnswered()
        CarPlayTelecom.sendKey(CarPlayTelecom.KEY_DECLINE, "decline", fake)
        finish(DisconnectCause(DisconnectCause.CANCELED), "declined")
    }

    override fun onDisconnect() = finish(DisconnectCause(DisconnectCause.CANCELED), "disconnect requested by Telecom")
    override fun onSilence() = CarPlayTelecom.log.i("ringer silence requested (CarPlay plays the ringtone; nothing to do)")
}

class CarPlayConnectionService : ConnectionService() {
    override fun onCreateIncomingConnection(account: PhoneAccountHandle?, request: ConnectionRequest?): Connection {
        val c = CarPlayCallConnection(CarPlayTelecom.uuidOf(request))
        c.setRinging()
        CarPlayTelecom.created(c)
        CarPlayTelecom.log.i("Telecom call RINGING${if (CarPlayTelecom.isFake(c.uuid)) " (fake)" else ""}")
        return c
    }

    override fun onCreateIncomingConnectionFailed(account: PhoneAccountHandle?, request: ConnectionRequest?) {
        CarPlayTelecom.log.e("Telecom refused the incoming call (onCreateIncomingConnectionFailed)")
        CarPlayTelecom.createFailed(CarPlayTelecom.uuidOf(request))
    }

    override fun onCreateOutgoingConnection(account: PhoneAccountHandle?, request: ConnectionRequest?): Connection {
        CarPlayTelecom.log.i("an outgoing call was routed to the CarPlay account — refused (dial on the CarPlay screen)")
        return Connection.createFailedConnection(DisconnectCause(DisconnectCause.ERROR, "CarPlay"))
    }
}
