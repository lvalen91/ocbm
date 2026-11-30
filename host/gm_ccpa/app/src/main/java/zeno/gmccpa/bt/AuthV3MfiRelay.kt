package zeno.gmccpa.bt

import android.content.Context
import zeno.gmccpa.pair.MfiRelay
import java.io.File
import java.io.IOException

/**
 * Mode B (experimental): the receiver's MFi source, backed by the bundled AuthV3 test signer instead of
 * the CCPA's `CH_MFI` relay.
 *
 * The receiver hands ONE [MfiRelay] to `NativeCore.nativeInit`; `native/carplay-jni` wraps it twice as
 * `RemoteMfiSigner` — once for the ControlServer (`/auth-setup` MFi-SAP, doc 05 §10 calls #3/#4) and
 * once, through `iap_tunnel::set_remote_signer`, for the AirPlay-tunnel iAP2 handshake (calls #5/#6).
 * Both already support AuthV3 natively: MFi-SAP signs SHA-256(ourPK || peerPK) (32 bytes) when the
 * certificate is compact (`sap.rs` `AUTH_V3_CERT_MAX_LEN` = 0x280) and requires a 64-byte signature;
 * the tunnel forwards the phone's 32-byte challenge; `RemoteMfiSigner::create_signature` accepts a
 * 32-byte digest with a 64-byte result. So no native change is needed: this class only answers the
 * four calls with the same `cert` / `sign <64 hex>` executable the Bluetooth driver uses, so all six
 * chip calls of a session present one identity (01_ROLES "set the same signer for btd and carplayd").
 *
 * The certificate is a constant of the signer, so it is read once and cached (the CH_MFI relay does
 * the same with the chip's). Calls are serialised: one signer subprocess at a time. The executable's
 * own 3 s timeout sits inside both the 4 s tunnel ("fast") budget and the 12/15 s `/auth-setup` one,
 * so the fast variants are the same calls.
 *
 * Testing identity only: self-generated, not an Apple-issued certificate; no cryptography here.
 */
internal class AuthV3MfiRelay(
    private val binary: File,
    private val log: (String) -> Unit,
) : MfiRelay {

    private val signer = AuthV3Signer(binary, null)   // live path: sign whatever 32-byte digest arrives
    private val lock = Any()
    @Volatile private var cert: ByteArray? = null

    override fun copyCertificate(): ByteArray = synchronized(lock) {
        cert?.let { return it }
        val c = guarded("cert") { signer.certificate() }
        if (c.size > COMPACT_CERT_MAX)
            log("Mode B MFi: AuthV3 certificate is ${c.size} B (> $COMPACT_CERT_MAX) — MFi-SAP will take the legacy SHA-1 path and the 32-byte signer will refuse it")
        log("Mode B MFi: AuthV3 certificate read (${c.size} B), cached for this receiver")
        cert = c
        c
    }

    override fun createSignature(digest: ByteArray): ByteArray = synchronized(lock) {
        if (digest.size != 32) {
            log("Mode B MFi: sign refused — AuthV3 needs a 32-byte SHA-256 digest, got ${digest.size} B")
            throw IOException("AuthV3 sign: digest must be 32 bytes, got ${digest.size}")
        }
        val s = guarded("sign") { signer.sign(digest) }
        log("Mode B MFi: AuthV3 signature (${s.size} B)")
        s
    }

    override fun copyCertificateFast(): ByteArray = copyCertificate()
    override fun createSignatureFast(digest: ByteArray): ByteArray = createSignature(digest)

    /** Receiver self-test detail line. */
    fun describe(): String =
        if (binary.exists()) "Mode B: bundled AuthV3 test signer (${binary.name})"
        else "Mode B: AuthV3 signer MISSING at ${binary.absolutePath} — auth-setup will fail"

    private inline fun guarded(what: String, op: () -> ByteArray): ByteArray =
        try { op() } catch (e: IOException) {
            log("Mode B MFi: AuthV3 $what FAILED: ${e.message} — the phone's auth-setup / tunnel auth fails on this")
            throw e
        }

    companion object {
        /** `sap.rs` AUTH_V3_CERT_MAX_LEN: the compact-certificate bound that selects the SHA-256 digest. */
        const val COMPACT_CERT_MAX = 0x280

        /** The signer executable the installer extracted from `lib/<abi>/libauthv3_sign.so`. */
        fun signerBinary(ctx: Context): File = File(ctx.applicationInfo.nativeLibraryDir, "libauthv3_sign.so")

        fun forApp(ctx: Context, log: (String) -> Unit) = AuthV3MfiRelay(signerBinary(ctx), log)
    }
}
