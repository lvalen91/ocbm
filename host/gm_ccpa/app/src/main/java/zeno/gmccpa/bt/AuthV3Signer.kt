package zeno.gmccpa.bt

import java.io.File
import java.io.IOException
import java.util.concurrent.TimeUnit

/**
 * Invokes the bundled AuthV3 test signer executable for one cert/sign operation, mirroring OCBM's
 * `cert` / `sign <64 hex>` subprocess contract. Faithful Kotlin port of btprobe's
 * `AuthV3TestSigner.java` (which was itself proven live against a real iPhone on the GM radio).
 *
 * The executable is the x86_64 Android PIE at `nativeLibraryDir/libauthv3_sign.so` — packaged under
 * `app/src/main/jniLibs/x86_64/` so the installer extracts it to a directory an `untrusted_app` may
 * execute ([BtDirectController.signerBinary]). It carries the developer's own self-generated, non-Apple
 * test certificate/key: a test/debug signer, not real Apple MFi cryptography.
 *
 * `cert` returns raw PKCS#7 certificate bytes; `sign` returns a 64-byte P-256 signature over the
 * phone's 32-byte challenge.
 *
 * It signs whatever well-formed 32-byte challenge the iPhone sends (a real phone's challenge is
 * unpredictable, so there is no fixed-challenge pin).
 */
internal class AuthV3Signer(private val binary: File) {

    @Throws(IOException::class)
    fun certificate(): ByteArray = invoke(2048, "cert")

    @Throws(IOException::class)
    fun sign(challenge: ByteArray): ByteArray {
        // Protocol-level guard: an iAP2 AuthV3 digest is 32 bytes.
        if (challenge.size != 32) throw IOException("Authv3 challenge must be exactly 32 bytes")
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
