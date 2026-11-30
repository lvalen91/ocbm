package com.carlink.aa

import android.content.Context
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.KeyStore
import java.security.PrivateKey
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.PKCS8EncodedKeySpec
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLEngineResult
import javax.net.ssl.X509TrustManager

/**
 * Encapsulated TLS 1.2 for the Android Auto session, port of the macOS host's `AA/AATLS.swift`.
 *
 * The head unit is the TLS CLIENT presenting the GAL head-unit certificate; the phone's certificate is
 * not verified (the reference `aasdk` stack and both OCBM hosts do the same — no GAL root is on hand,
 * docs/androidauto/00_ARCHITECTURE.md §3). Its issuer is LOGGED against ours instead. The records ride
 * INSIDE Android Auto frames (ENCAPSULATED_SSL during the handshake, ENCRYPTED frames after), so the
 * engine works on in-memory buffers: [feed] what came in, [takeOutbound] what must go out.
 *
 * Not thread-safe: [AaSession] serializes every call under its TLS lock.
 */
class AaTls private constructor(
    private val engine: SSLEngine,
    private val ourIssuer: String,
    private val log: (String) -> Unit,
) {
    enum class Step { DONE, WANT_READ }

    private var inbound: ByteBuffer = ByteBuffer.allocate(64 * 1024).apply { flip() }
    private val outbound = ByteArrayOutputStream(16 * 1024)
    private val netBuf: ByteBuffer = ByteBuffer.allocate(engine.session.packetBufferSize)
    private val appBuf: ByteBuffer = ByteBuffer.allocate(engine.session.applicationBufferSize + 64)
    private var poisoned = false
    private var fedBytes = 0L

    /** Feed inbound ciphertext (an ENCAPSULATED_SSL body or an encrypted frame payload). */
    fun feed(data: ByteArray) {
        fedBytes += data.size
        // `inbound` is kept in read mode (position..limit = unconsumed). compact() below reclaims the
        // consumed prefix, so the space that matters is capacity − remaining.
        if (inbound.capacity() - inbound.remaining() < data.size) {
            val bigger = ByteBuffer.allocate(maxOf(inbound.capacity() * 2, inbound.remaining() + data.size + 4096))
            bigger.put(inbound)
            bigger.flip()
            inbound = bigger
        }
        inbound.compact()
        inbound.put(data)
        inbound.flip()
    }

    fun takeOutbound(): ByteArray? {
        if (outbound.size() == 0) return null
        val b = outbound.toByteArray()
        outbound.reset()
        return b
    }

    private fun wrapPending(src: ByteBuffer): SSLEngineResult {
        netBuf.clear()
        val r = engine.wrap(src, netBuf)
        netBuf.flip()
        if (netBuf.hasRemaining()) {
            val b = ByteArray(netBuf.remaining())
            netBuf.get(b)
            outbound.write(b)
        }
        return r
    }

    /**
     * Advance the handshake as far as the buffered inbound bytes allow. DONE when complete; WANT_READ
     * when the caller must drain [takeOutbound], feed the next ENCAPSULATED_SSL body and call again.
     * Null on a handshake failure.
     */
    @Suppress("NestedBlockDepth", "TooGenericExceptionCaught") // any failure ends the session (AATLS.swift)
    fun handshakeStep(): Step? =
        try {
            var result: Step? = null
            while (result == null) {
                val hs = engine.handshakeStatus
                // NEED_UNWRAP_AGAIN (DTLS) is matched by name: the constant is not in every Android API level.
                when {
                    hs == SSLEngineResult.HandshakeStatus.NEED_WRAP -> wrapPending(EMPTY)
                    hs == SSLEngineResult.HandshakeStatus.NEED_TASK -> engine.delegatedTask?.run()
                    hs == SSLEngineResult.HandshakeStatus.NEED_UNWRAP || hs.name == "NEED_UNWRAP_AGAIN" -> {
                        appBuf.clear()
                        val r = engine.unwrap(inbound, appBuf)
                        if (r.status == SSLEngineResult.Status.BUFFER_UNDERFLOW) result = Step.WANT_READ
                        if (r.status == SSLEngineResult.Status.CLOSED) error("engine closed during handshake")
                    }
                    else -> result = Step.DONE // FINISHED / NOT_HANDSHAKING
                }
            }
            result
        } catch (e: Exception) {
            log("TLS handshake error: ${e.javaClass.simpleName}: ${e.message}")
            null
        }

    /** Plaintext message → TLS record bytes for one ENCRYPTED frame. Null on failure. */
    @Suppress("TooGenericExceptionCaught")
    fun encrypt(plain: ByteArray): ByteArray? =
        try {
            val src = ByteBuffer.wrap(plain)
            while (src.hasRemaining()) {
                val r = wrapPending(src)
                if (r.status != SSLEngineResult.Status.OK) error("wrap ${r.status}")
            }
            takeOutbound()
        } catch (e: Exception) {
            log("TLS encrypt error: ${e.message}")
            null
        }

    /**
     * Decrypt one ENCRYPTED frame payload. Returns whatever plaintext the fed records completed — possibly
     * EMPTY (a record split across frames), which is normal. Null means the context failed: a TLS stream
     * never recovers from a record error, so the session must end (AATLS.swift `poisoned`).
     */
    @Suppress("NestedBlockDepth", "TooGenericExceptionCaught", "LoopWithTooManyJumpStatements")
    fun decrypt(ct: ByteArray): ByteArray? {
        if (poisoned) return null
        feed(ct)
        val out = ByteArrayOutputStream(ct.size)
        try {
            while (inbound.hasRemaining()) {
                appBuf.clear()
                val r = engine.unwrap(inbound, appBuf)
                appBuf.flip()
                if (appBuf.hasRemaining()) {
                    val b = ByteArray(appBuf.remaining())
                    appBuf.get(b)
                    out.write(b)
                }
                when (r.status) {
                    SSLEngineResult.Status.OK -> if (r.bytesConsumed() == 0 && r.bytesProduced() == 0) break
                    SSLEngineResult.Status.BUFFER_UNDERFLOW -> break
                    else -> error("unwrap ${r.status}")
                }
            }
        } catch (e: Exception) {
            poisoned = true
            log("TLS decrypt FATAL ${e.javaClass.simpleName}: ${e.message} (fed $fedBytes B, ${inbound.remaining()} B unconsumed)")
            return null
        }
        return out.toByteArray()
    }

    fun describe(): String = "${engine.session.protocol} / ${engine.session.cipherSuite}"

    /** LOG-ONLY: the phone's leaf subject, and whether its issuer matches our GAL head-unit cert's issuer. */
    @Suppress("TooGenericExceptionCaught")
    fun logPeerIssuer() {
        try {
            val leaf = engine.session.peerCertificates.firstOrNull() as? X509Certificate ?: return log("peer cert: none presented")
            val issuer = leaf.issuerX500Principal.name
            if (issuer == ourIssuer) {
                log("peer cert subject=\"${leaf.subjectX500Principal.name}\" issuer=GAL-issued (matches the head-unit cert)")
            } else {
                log("WARNING peer cert subject=\"${leaf.subjectX500Principal.name}\" issuer=\"$issuer\" does NOT match ours (expected Google Automotive Link)")
            }
        } catch (e: Exception) {
            log("peer cert: unavailable (${e.message})")
        }
    }

    companion object {
        private val EMPTY: ByteBuffer = ByteBuffer.allocate(0)
        const val CERT_ASSET = "aa/headunit.crt"
        const val KEY_ASSET = "aa/headunit.key"

        /** True when this build carries the head-unit credential, i.e. the AA engine can run (box opt-in). */
        fun credentialPresent(context: Context): Boolean =
            runCatching { context.assets.open(CERT_ASSET).close() }.isSuccess &&
                runCatching { context.assets.open(KEY_ASSET).close() }.isSuccess

        /**
         * Build a client engine from the head-unit credential in the APK's assets, copied there at build time
         * from the gitignored `host/aa-headunit/certs` (app/build.gradle.kts) — never committed. Null when
         * the build had no credential: Android Auto is then unavailable and the caller says so.
         */
        @Suppress("TooGenericExceptionCaught")
        fun create(
            context: Context,
            log: (String) -> Unit,
        ): AaTls? {
            val am = context.assets
            val certPem = runCatching { am.open(CERT_ASSET).use { it.readBytes() } }.getOrNull()
            val keyPem = runCatching { am.open(KEY_ASSET).use { it.readBytes() } }.getOrNull()
            if (certPem == null || keyPem == null) {
                log("no head-unit credential in this build ($CERT_ASSET / $KEY_ASSET) — Android Auto unavailable")
                return null
            }
            return try {
                val cert = CertificateFactory.getInstance("X.509").generateCertificate(certPem.inputStream()) as X509Certificate
                val key = parsePrivateKey(String(keyPem, Charsets.US_ASCII))
                val pw = CharArray(0)
                val ks = KeyStore.getInstance(KeyStore.getDefaultType()).apply { load(null, null) }
                ks.setKeyEntry("headunit", key, pw, arrayOf(cert))
                val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(ks, pw) }
                val ctx = SSLContext.getInstance("TLSv1.2")
                ctx.init(kmf.keyManagers, arrayOf(TrustAllPeer), null)
                val engine = ctx.createSSLEngine()
                engine.useClientMode = true
                engine.enabledProtocols = arrayOf("TLSv1.2")
                engine.beginHandshake()
                AaTls(engine, cert.issuerX500Principal.name, log)
            } catch (e: Exception) {
                log("head-unit credential unusable: ${e.javaClass.simpleName}: ${e.message}")
                null
            }
        }

        /** PEM private key: PKCS#8 ("PRIVATE KEY") as-is, PKCS#1 ("RSA PRIVATE KEY") wrapped into PKCS#8. */
        private fun parsePrivateKey(pem: String): PrivateKey {
            val pkcs1 = pem.contains("BEGIN RSA PRIVATE KEY")
            val b64 = pem.lines().filter { it.isNotBlank() && !it.startsWith("-----") }.joinToString("")
            val der = Base64.decode(b64, Base64.DEFAULT)
            val pkcs8 = if (pkcs1) wrapPkcs1(der) else der
            return KeyFactory.getInstance("RSA").generatePrivate(PKCS8EncodedKeySpec(pkcs8))
        }

        /** PrivateKeyInfo ::= SEQUENCE { INTEGER 0, AlgorithmIdentifier { rsaEncryption, NULL }, OCTET STRING pkcs1 }. */
        private fun wrapPkcs1(pkcs1: ByteArray): ByteArray {
            val algId = byteArrayOf(0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86.toByte(), 0x48, 0x86.toByte(), 0xF7.toByte(), 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00)
            val version = byteArrayOf(0x02, 0x01, 0x00)
            val octet = der(0x04, pkcs1)
            return der(0x30, version + algId + octet)
        }

        private fun der(
            tag: Int,
            body: ByteArray,
        ): ByteArray {
            val n = body.size
            val len =
                when {
                    n < 0x80 -> byteArrayOf(n.toByte())
                    n < 0x100 -> byteArrayOf(0x81.toByte(), n.toByte())
                    n < 0x10000 -> byteArrayOf(0x82.toByte(), (n ushr 8).toByte(), n.toByte())
                    else -> byteArrayOf(0x83.toByte(), (n ushr 16).toByte(), (n ushr 8).toByte(), n.toByte())
                }
            return byteArrayOf(tag.toByte()) + len + body
        }
    }

    /** Peer verification disabled, matching aasdk and both OCBM hosts; the issuer is logged by [logPeerIssuer]. */
    @Suppress("CustomX509TrustManager", "TrustAllX509TrustManager")
    private object TrustAllPeer : X509TrustManager {
        override fun checkClientTrusted(
            chain: Array<out X509Certificate>?,
            authType: String?,
        ) = Unit

        override fun checkServerTrusted(
            chain: Array<out X509Certificate>?,
            authType: String?,
        ) = Unit

        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }
}
