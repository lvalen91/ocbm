package zeno.gmccpa.bt

import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

/**
 * Invokes the bundled AuthV3 test signer executable for one cert/sign operation, mirroring OCBM's
 * `cert` / `sign <64 hex>` subprocess contract. Faithful Kotlin port of btprobe's
 * `AuthV3TestSigner.java` (which was itself proven live against a real iPhone on the GM radio).
 *
 * The executable is the x86_64 Android PIE at `nativeLibraryDir/libauthv3_sign.so` — packaged under
 * `app/src/main/jniLibs/x86_64/` so the installer extracts it to a directory an `untrusted_app` may
 * execute (see [BtDirectController.signerBinary]). It carries the owner's own self-generated, NON-Apple
 * test certificate/key; it is expected to eventually fail Apple's real trust validation. This is a
 * TESTING signer only — never real Apple MFi cryptography.
 *
 * `cert` returns raw PKCS#7 certificate bytes; `sign` returns a 64-byte P-256 signature over the
 * phone's 32-byte challenge.
 *
 * [fingerprint] is the SHA-256 (64 hex) of the single challenge this signer is pinned to, or null for
 * the LIVE Bluetooth path where a real phone's challenge is unpredictable and no pre-known hash can be
 * configured. Mode B always uses the live path (null): the signer must sign whatever well-formed
 * 32-byte challenge the iPhone sends. Keep this behaviour — do not reintroduce a fixed-challenge gate.
 */
internal class AuthV3Signer(private val binary: File, fingerprint: String?) {

    private val expectedHash: ByteArray? = fingerprint?.let {
        require(it.matches(Regex("[0-9a-fA-F]{64}"))) { "authv3_sha256 must contain 64 hex digits" }
        ByteArray(32) { i -> it.substring(2 * i, 2 * i + 2).toInt(16).toByte() }
    }

    @Throws(IOException::class)
    fun certificate(): ByteArray = invoke(2048, "cert")

    @Throws(IOException::class)
    fun sign(challenge: ByteArray): ByteArray {
        // Protocol-level guard, always enforced on both paths: an iAP2 AuthV3 digest is 32 bytes.
        if (challenge.size != 32) throw IOException("Authv3 challenge must be exactly 32 bytes")
        // Fixture-only pin: when a fingerprint was configured, assert the driver threaded the exact
        // expected challenge through unmodified. The live path supplies no fingerprint and must sign
        // whatever well-formed challenge a real phone sends.
        expectedHash?.let { exp ->
            val got = MessageDigest.getInstance("SHA-256").digest(challenge)
            if (!MessageDigest.isEqual(exp, got)) throw IOException("challenge differs from the configured test")
        }
        val signature = invoke(64, "sign", hex(challenge))
        if (signature.size != 64) throw IOException("expected a 64-byte Authv3 signature")
        return signature
    }

    @Throws(IOException::class)
    private fun invoke(maxBytes: Int, vararg arguments: String): ByteArray {
        val command = ArrayList<String>(arguments.size + 1).apply {
            add(binary.absolutePath); addAll(arguments)
        }
        val child = ProcessBuilder(command).redirectError(File("/dev/null")).start()
        try {
            child.inputStream.use { stdout ->
                child.outputStream.close()
                // Both valid outputs fit in a pipe. A blocked or oversized writer times out.
                if (!child.waitFor(3, TimeUnit.SECONDS)) throw IOException("Authv3 signer timed out")
                if (child.exitValue() != 0) throw IOException("Authv3 signer exit ${child.exitValue()}")
                val result = ByteArray(maxBytes + 1)
                var count = 0
                while (count < result.size) {
                    val n = stdout.read(result, count, result.size - count)
                    if (n < 0) break
                    count += n
                }
                if (count == 0 || count > maxBytes) throw IOException("invalid Authv3 output length")
                return result.copyOf(count)
            }
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            throw IOException("Authv3 signer interrupted", e)
        } finally {
            child.destroyForcibly()
        }
    }

    companion object {
        fun hex(a: ByteArray, off: Int = 0, n: Int = a.size): String {
            val sb = StringBuilder()
            var i = off
            while (i < off + n && i < a.size) { sb.append("%02x".format(a[i].toInt() and 0xff)); i++ }
            return sb.toString()
        }
    }
}
