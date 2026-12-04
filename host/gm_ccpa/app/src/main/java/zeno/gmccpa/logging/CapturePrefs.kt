package zeno.gmccpa.logging

import android.content.Context

/**
 * The one persisted knob the capture engine needs: which scope to run at.
 *
 * Kept out of [LogCapture] on purpose — the engine takes a [LogCapture.Config] and has no opinion on
 * where it came from, which is what let it be unit-checked in isolation. This is the boot receiver's
 * and the UI's shared view of the operator's choice, and nothing else.
 *
 * Whole-OS capture is compiled OFF ([WHOLE_OS_ENABLED], owner 2026-12-03): with the radio's own
 * processes logging ~1000 lines/s (ethctrlmgr, mdnsd), recording every process costs storage writes and
 * CPU for nothing in normal use, so the scope is always [LogCapture.Scope.OWN_PROCESS] (our tag plus
 * the Rust core). The stored choice is kept, not overwritten: set [WHOLE_OS_ENABLED] = true and rebuild
 * to bring back the old behaviour — the stored scope (default WHOLE_OS, which degrades on its own
 * without READ_LOGS) and the `capture_whole_os` / `capture_own` verbs then apply again.
 */
object CapturePrefs {
    /** Compile-time switch: false = own-process capture only, whatever is stored. */
    const val WHOLE_OS_ENABLED = false

    private const val FILE = "capture"
    private const val KEY_SCOPE = "scope"

    fun scope(ctx: Context): LogCapture.Scope {
        if (!WHOLE_OS_ENABLED) return LogCapture.Scope.OWN_PROCESS
        return runCatching {
            LogCapture.Scope.valueOf(
                prefs(ctx).getString(KEY_SCOPE, LogCapture.Scope.WHOLE_OS.name)!!
            )
        }.getOrDefault(LogCapture.Scope.WHOLE_OS)
    }

    fun setScope(ctx: Context, scope: LogCapture.Scope) {
        prefs(ctx).edit().putString(KEY_SCOPE, scope.name).apply()
    }

    /** The config the boot receiver, the USB trampoline and the UI all start from. */
    fun config(ctx: Context): LogCapture.Config =
        LogCapture.Config(scope = scope(ctx), appVersion = appVersion(ctx))

    /** versionName from the installed package, so the capture header cannot drift from the manifest. */
    private fun appVersion(ctx: Context): String =
        runCatching { ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionName }
            .getOrNull() ?: "?"

    private fun prefs(ctx: Context) =
        ctx.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)
}
