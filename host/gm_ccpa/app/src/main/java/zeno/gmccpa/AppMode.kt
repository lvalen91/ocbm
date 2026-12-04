package zeno.gmccpa

import android.content.Context

/**
 * How gm_ccpa supplies the phone side of a wireless CarPlay session (Bluetooth + MFi).
 *
 * The decode/render half — the SoftAP handoff and the AirPlay/CarPlay receiver — is identical in both
 * modes and is the existing [CarPlayRx] pipeline; only the Bluetooth + MFi source differs.
 *
 * - [OCBM] is the shipping default and the only mode before 2026-11-29: a Carlinkit CPC200-CCPA
 *   adapter on USB supplies Bluetooth and MFi over OCBM (`OcbmClient` / `CH_MFI`), exactly as
 *   [docs/04_SYSTEM_MODEL.md] describes. Nothing about that path changed when this enum was added.
 * - [BT_DIRECT] (Mode B, labelled "testing" in the UI because MFi comes from the AuthV3 test signer;
 *   bench-proven end to end on 2026-12-03): the app drives the GM radio's own
 *   Bluetooth itself (dual RFCOMM/SDP listeners on the two iAP2 UUIDs, the ported iAP2 accessory
 *   driver) and performs MFi itself with the bundled AuthV3 test signer. No CCPA box, no OCBM, no
 *   `CH_MFI`. See [zeno.gmccpa.bt.BtDirectController] and `docs/14_GM_BT_OPEN_TEST.md`.
 */
enum class AppMode { OCBM, BT_DIRECT }

/**
 * The persisted mode choice (plan: first-launch mode picker). Same tiny-file shape as [HotspotPrefs]:
 * read once at launch, written only when the driver confirms the picker. Until a value is stored the
 * mode is unchosen ([mode] returns null) and [MainActivity] shows the picker before doing anything
 * else. The choice is kept across launches so the question is not repeated every boot; it can be
 * changed later from the "Adapter & logs" sheet (see `Ui.kt`).
 */
object ModePrefs {
    private const val FILE = "app_mode"
    private const val KEY_MODE = "mode"

    /** The stored mode, or null when the picker has not been answered yet. */
    fun mode(ctx: Context): AppMode? =
        when (prefs(ctx).getString(KEY_MODE, null)) {
            AppMode.OCBM.name -> AppMode.OCBM
            AppMode.BT_DIRECT.name -> AppMode.BT_DIRECT
            else -> null
        }

    /** The stored mode, defaulting to the shipping [AppMode.OCBM] when unset (for code that must pick one). */
    fun modeOrDefault(ctx: Context): AppMode = mode(ctx) ?: AppMode.OCBM

    fun isBtDirect(ctx: Context): Boolean = mode(ctx) == AppMode.BT_DIRECT

    fun save(ctx: Context, mode: AppMode) {
        prefs(ctx).edit().putString(KEY_MODE, mode.name).apply()
    }

    private const val KEY_CARPLAY_PHONE = "bt_direct_carplay_phone"

    /**
     * Mode B: the Bluetooth address of THE CarPlay iPhone — the device whose iAP2 link last reached
     * Identified (AuthV3 authenticated + identification accepted) on this radio. [BtReconnectReceiver]
     * auto-launches the app only for this address, never for any other bonded device. App-private, never
     * logged in full. Null until a Mode B session has identified a phone.
     */
    fun carPlayPhone(ctx: Context): String? =
        prefs(ctx).getString(KEY_CARPLAY_PHONE, null)?.takeIf { it.isNotBlank() }?.uppercase()

    fun saveCarPlayPhone(ctx: Context, address: String) {
        if (address.isBlank() || address.startsWith("02:00:00")) return   // unreadable/placeholder address
        prefs(ctx).edit().putString(KEY_CARPLAY_PHONE, address.uppercase()).apply()
    }

    /** Mode B: drop the remembered CarPlay iPhone (sheet "Forget paired iPhone"). Bonds are untouched. */
    fun clearCarPlayPhone(ctx: Context) {
        prefs(ctx).edit().remove(KEY_CARPLAY_PHONE).apply()
    }

    /** "…:AB:CD" — the last two octets only, for log lines. */
    fun shortAddr(address: String?): String = address?.takeLast(5)?.let { "…:$it" } ?: "none"

    private fun prefs(ctx: Context) =
        ctx.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)
}
