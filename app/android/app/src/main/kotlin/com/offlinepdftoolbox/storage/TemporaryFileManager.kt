package com.offlinepdftoolbox.storage

import android.content.Context
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import javax.crypto.Cipher
import javax.crypto.CipherInputStream
import javax.crypto.CipherOutputStream
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Owns `filesDir/job_staging/<jobId>/`, ephemeral per-session AES-256-GCM temp
 * encryption for decrypted passworded intermediates, and risk-tiered retention
 * cleanup (ADR-004).
 */
class TemporaryFileManager(private val context: Context) {

    companion object {
        private const val STAGING_DIR_NAME = "job_staging"
        private const val SHARE_TMP_DIR_NAME = "share_tmp"
        private const val RETENTION_MS = 24L * 60L * 60L * 1000L
        private const val GCM_IV_BYTES = 12
        private const val GCM_TAG_BITS = 128
        private const val SESSION_MARKER_FILE = ".purge_on_session_end"
    }

    private val ephemeralTempKey: SecretKey by lazy {
        KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    }

    val stagingRoot: File
        get() = File(context.filesDir, STAGING_DIR_NAME).apply { mkdirs() }

    val shareTmpDir: File
        get() = File(context.cacheDir, SHARE_TMP_DIR_NAME).apply { mkdirs() }

    fun jobDir(jobId: String): File {
        val safeId = jobId.replace(Regex("[^a-zA-Z0-9_-]"), "_")
        val dir = File(stagingRoot, safeId)
        val rootCanon = stagingRoot.canonicalFile
        val dirCanon = dir.canonicalFile
        require(dirCanon.path.startsWith(rootCanon.path + File.separator)) {
            "Invalid staging job path."
        }
        dirCanon.mkdirs()
        return dirCanon
    }

    fun markPurgeOnSessionEnd(jobId: String) {
        File(jobDir(jobId), SESSION_MARKER_FILE).writeText("1")
    }

    fun openEncryptedTempOutput(target: File): OutputStream {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, ephemeralTempKey)
        val iv = cipher.iv
        val rawOut = target.outputStream()
        rawOut.write(iv.size)
        rawOut.write(iv)
        return CipherOutputStream(rawOut, cipher)
    }

    fun openEncryptedTempInput(source: File): InputStream {
        val rawIn = source.inputStream()
        val ivLen = rawIn.read()
        require(ivLen == GCM_IV_BYTES) { "Invalid ephemeral AES-GCM IV header." }
        val iv = ByteArray(ivLen)
        val read = rawIn.read(iv)
        require(read == ivLen) { "Truncated ephemeral AES-GCM IV." }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, ephemeralTempKey, GCMParameterSpec(GCM_TAG_BITS, iv))
        return CipherInputStream(rawIn, cipher)
    }

    fun deleteJobStaging(jobId: String) {
        jobDir(jobId).deleteRecursively()
    }

    /**
     * Purges expired (> 24h) staging directories and any staging marked
     * `.purge_on_session_end` (unencrypted outputs derived from encrypted PDFs).
     */
    fun runCleanup(
        protectedJobIds: Set<String> = emptySet(),
        purgeSessionEndOutputs: Boolean = true,
        nowMs: Long = System.currentTimeMillis(),
    ) {
        val dirs = stagingRoot.listFiles() ?: return
        for (dir in dirs) {
            if (!dir.isDirectory) continue
            if (protectedJobIds.contains(dir.name)) continue

            val hasSessionEndMarker = File(dir, SESSION_MARKER_FILE).exists()
            val isExpired = (nowMs - dir.lastModified()) > RETENTION_MS
            if ((purgeSessionEndOutputs && hasSessionEndMarker) || isExpired) {
                dir.deleteRecursively()
            }
        }
    }
}
