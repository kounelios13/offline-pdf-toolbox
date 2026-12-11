package com.offlinepdftoolbox.storage

import android.content.Context
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.util.Properties
import javax.crypto.Cipher
import javax.crypto.CipherInputStream
import javax.crypto.CipherOutputStream
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Secret-free staging retention metadata persisted inside each job's staging
 * directory to drive ADR-004 risk-tiered cleanup.
 */
data class StagingJobMetadata(
    val jobId: String,
    val originatedFromEncryptedInput: Boolean,
    val remainsPdfEncrypted: Boolean,
    val isSavedToUserDestination: Boolean = false,
    val createdAtMs: Long = System.currentTimeMillis(),
) {
    /**
     * Unencrypted outputs derived from encrypted PDFs must never survive a
     * cold restart / session end (ADR-004 Section 4.2).
     */
    val shouldPurgeOnSessionEnd: Boolean
        get() = originatedFromEncryptedInput && !remainsPdfEncrypted
}

/**
 * Owns `filesDir/job_staging/<jobId>/`, ephemeral per-session AES-256-GCM temp
 * encryption for decrypted passworded intermediates, and risk-tiered retention
 * cleanup (ADR-004).
 */
class TemporaryFileManager(private val context: Context) {

    companion object {
        private const val STAGING_DIR_NAME = "job_staging"
        private const val SHARE_TMP_DIR_NAME = "share_tmp"
        private const val EPHEMERAL_WORK_DIR_NAME = "ephemeral_work"
        const val RETENTION_MS = 24L * 60L * 60L * 1000L
        private const val GCM_IV_BYTES = 12
        private const val GCM_TAG_BITS = 128
        private const val SESSION_MARKER_FILE = ".purge_on_session_end"
        private const val MANIFEST_FILE = ".job_manifest"

        private const val KEY_JOB_ID = "jobId"
        private const val KEY_ORIGINATED_FROM_ENCRYPTED = "originatedFromEncryptedInput"
        private const val KEY_REMAINS_ENCRYPTED = "remainsPdfEncrypted"
        private const val KEY_SAVED = "isSavedToUserDestination"
        private const val KEY_CREATED_AT_MS = "createdAtMs"

        internal fun sanitizeJobId(jobId: String): String {
            val safe = jobId.replace(Regex("[^a-zA-Z0-9_-]"), "_")
            require(safe.isNotEmpty() && safe != "." && safe != "..") {
                "Invalid staging job id."
            }
            return safe
        }

        internal fun directorySizeBytes(root: File): Long {
            if (!root.exists()) return 0L
            if (root.isFile) return root.length()
            var total = 0L
            root.walkTopDown().forEach { file ->
                if (file.isFile) {
                    total += file.length()
                }
            }
            return total
        }
    }

    private val ephemeralTempKey: SecretKey by lazy {
        KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    }

    val stagingRoot: File
        get() = File(context.filesDir, STAGING_DIR_NAME).apply { mkdirs() }

    val shareTmpDir: File
        get() = File(context.cacheDir, SHARE_TMP_DIR_NAME).apply { mkdirs() }

    val ephemeralWorkDir: File
        get() = File(context.filesDir, EPHEMERAL_WORK_DIR_NAME)

    fun jobDir(jobId: String): File = resolveJobDir(jobId, createIfMissing = true)

    fun markPurgeOnSessionEnd(jobId: String) {
        File(jobDir(jobId), SESSION_MARKER_FILE).writeText("1")
    }

    /**
     * Persists secret-free [StagingJobMetadata] for [StagingJobMetadata.jobId] and
     * synchronizes the `.purge_on_session_end` marker for unencrypted outputs
     * derived from encrypted inputs.
     */
    fun writeJobManifest(metadata: StagingJobMetadata) {
        val dir = jobDir(metadata.jobId)
        val props = Properties().apply {
            setProperty(KEY_JOB_ID, metadata.jobId)
            setProperty(
                KEY_ORIGINATED_FROM_ENCRYPTED,
                metadata.originatedFromEncryptedInput.toString(),
            )
            setProperty(KEY_REMAINS_ENCRYPTED, metadata.remainsPdfEncrypted.toString())
            setProperty(KEY_SAVED, metadata.isSavedToUserDestination.toString())
            setProperty(KEY_CREATED_AT_MS, metadata.createdAtMs.toString())
        }
        FileOutputStream(File(dir, MANIFEST_FILE)).use { out ->
            props.store(out, null)
            out.flush()
        }
        val markerFile = File(dir, SESSION_MARKER_FILE)
        if (metadata.shouldPurgeOnSessionEnd) {
            markerFile.writeText("1")
        } else if (markerFile.exists()) {
            markerFile.delete()
        }
        dir.setLastModified(metadata.createdAtMs)
    }

    /**
     * Reads persisted [StagingJobMetadata] for [jobId], or `null` if no manifest exists.
     */
    fun readJobMetadata(jobId: String): StagingJobMetadata? {
        val dir = resolveJobDir(jobId, createIfMissing = false)
        if (!dir.exists()) return null
        return readJobMetadataFromDir(dir)
    }

    /**
     * Marks a staged job as saved to the user's SAF destination, optionally
     * deleting its staging directory immediately.
     */
    fun markSavedToUserDestination(jobId: String, deleteImmediately: Boolean = false) {
        if (deleteImmediately) {
            deleteJobStaging(jobId)
            return
        }
        val existing = readJobMetadata(jobId)
        val updated = existing?.copy(isSavedToUserDestination = true)
            ?: StagingJobMetadata(
                jobId = jobId,
                originatedFromEncryptedInput = false,
                remainsPdfEncrypted = false,
                isSavedToUserDestination = true,
            )
        writeJobManifest(updated)
    }

    fun openEncryptedTempOutput(target: File): OutputStream {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, ephemeralTempKey)
        val iv = cipher.iv
        val rawOut = target.outputStream()
        return try {
            rawOut.write(iv.size)
            rawOut.write(iv)
            CipherOutputStream(rawOut, cipher)
        } catch (t: Throwable) {
            runCatching { rawOut.close() }
            throw t
        }
    }

    fun openEncryptedTempInput(source: File): InputStream {
        val rawIn = source.inputStream()
        return try {
            val ivLen = rawIn.read()
            require(ivLen == GCM_IV_BYTES) { "Invalid ephemeral AES-GCM IV header." }
            val iv = ByteArray(ivLen)
            var offset = 0
            while (offset < ivLen) {
                val read = rawIn.read(iv, offset, ivLen - offset)
                if (read <= 0) break
                offset += read
            }
            require(offset == ivLen) { "Truncated ephemeral AES-GCM IV." }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, ephemeralTempKey, GCMParameterSpec(GCM_TAG_BITS, iv))
            CipherInputStream(rawIn, cipher)
        } catch (t: Throwable) {
            runCatching { rawIn.close() }
            throw t
        }
    }

    fun deleteJobStaging(jobId: String) {
        val dir = resolveJobDir(jobId, createIfMissing = false)
        if (dir.exists()) {
            dir.deleteRecursively()
        }
    }

    /**
     * Purges expired (> 24h), saved, or un-manifested staging directories, any staging
     * marked `.purge_on_session_end` (unencrypted outputs derived from encrypted PDFs),
     * leftover `.staged_inputs`, and `cacheDir/share_tmp/`, while preserving [protectedJobIds].
     */
    fun runCleanup(
        protectedJobIds: Set<String> = emptySet(),
        purgeSessionEndOutputs: Boolean = true,
        nowMs: Long = System.currentTimeMillis(),
    ) {
        val safeProtected = protectedJobIds.mapNotNullTo(mutableSetOf()) { id ->
            runCatching { sanitizeJobId(id) }.getOrNull()
        }
        val dirs = stagingRoot.listFiles() ?: emptyArray()
        for (dir in dirs) {
            if (dir.isDirectory && (dir.name in protectedJobIds || dir.name in safeProtected)) {
                continue
            }
            if (!dir.isDirectory) {
                if (purgeSessionEndOutputs || (nowMs - dir.lastModified()) > RETENTION_MS) {
                    dir.delete()
                }
                continue
            }

            if (purgeSessionEndOutputs) {
                val stagedInputs = File(dir, ".staged_inputs")
                if (stagedInputs.exists()) {
                    stagedInputs.deleteRecursively()
                }
            }

            val metadata = readJobMetadataFromDir(dir)
            if (metadata == null) {
                if (purgeSessionEndOutputs || (nowMs - dir.lastModified()) > RETENTION_MS) {
                    dir.deleteRecursively()
                }
                continue
            }

            val hasSessionEndMarker =
                File(dir, SESSION_MARKER_FILE).exists() || metadata.shouldPurgeOnSessionEnd
            val isExpired = (nowMs - metadata.createdAtMs) > RETENTION_MS
            val isAlreadySaved = metadata.isSavedToUserDestination

            if ((purgeSessionEndOutputs && hasSessionEndMarker) || isExpired || isAlreadySaved) {
                dir.deleteRecursively()
            }
        }

        val shareEntries = shareTmpDir.listFiles() ?: emptyArray()
        for (entry in shareEntries) {
            if (purgeSessionEndOutputs || (nowMs - entry.lastModified()) > RETENTION_MS) {
                entry.deleteRecursively()
            }
        }

        if (ephemeralWorkDir.exists()) {
            val ephemeralEntries = ephemeralWorkDir.listFiles() ?: emptyArray()
            for (entry in ephemeralEntries) {
                if (isProtectedEphemeralEntry(entry.name, protectedJobIds, safeProtected)) {
                    continue
                }
                if (purgeSessionEndOutputs || (nowMs - entry.lastModified()) > RETENTION_MS) {
                    entry.deleteRecursively()
                }
            }
        }
    }

    /**
     * Total bytes currently occupied under `filesDir/job_staging/` for Settings telemetry.
     */
    fun totalStagingBytes(): Long = directorySizeBytes(stagingRoot)

    /**
     * Deletes all non-protected completed staging outputs under `filesDir/job_staging/`,
     * `cacheDir/share_tmp/`, and idle `filesDir/ephemeral_work/` (never deleting
     * active/queued/interrupted [protectedJobIds]) and returns staging bytes freed.
     */
    fun clearManualCompletedOutputs(protectedJobIds: Set<String> = emptySet()): Long {
        val safeProtected = protectedJobIds.mapNotNullTo(mutableSetOf()) { id ->
            runCatching { sanitizeJobId(id) }.getOrNull()
        }
        val beforeBytes = totalStagingBytes()
        val entries = stagingRoot.listFiles() ?: emptyArray()
        for (entry in entries) {
            if (entry.isDirectory && (entry.name in protectedJobIds || entry.name in safeProtected)) {
                continue
            }
            entry.deleteRecursively()
        }
        val shareEntries = shareTmpDir.listFiles() ?: emptyArray()
        for (entry in shareEntries) {
            entry.deleteRecursively()
        }
        if (ephemeralWorkDir.exists()) {
            val ephemeralEntries = ephemeralWorkDir.listFiles() ?: emptyArray()
            for (entry in ephemeralEntries) {
                if (isProtectedEphemeralEntry(entry.name, protectedJobIds, safeProtected)) {
                    continue
                }
                entry.deleteRecursively()
            }
        }
        return (beforeBytes - totalStagingBytes()).coerceAtLeast(0L)
    }

    private fun isProtectedEphemeralEntry(
        entryName: String,
        protectedJobIds: Set<String>,
        safeProtected: Set<String>,
    ): Boolean {
        if (entryName in protectedJobIds || entryName in safeProtected) return true
        for (id in protectedJobIds) {
            if (entryName.startsWith("${id}_attempt_")) return true
        }
        for (safeId in safeProtected) {
            if (entryName.startsWith("${safeId}_attempt_")) return true
        }
        return false
    }

    private fun resolveJobDir(jobId: String, createIfMissing: Boolean): File {
        val safeId = sanitizeJobId(jobId)
        val rootCanon = stagingRoot.canonicalFile
        val dirCanon = File(rootCanon, safeId).canonicalFile
        require(StorageProvider.isWithinRoot(rootCanon, dirCanon)) {
            "Invalid staging job path."
        }
        if (createIfMissing) {
            dirCanon.mkdirs()
        }
        return dirCanon
    }

    private fun readJobMetadataFromDir(dir: File): StagingJobMetadata? {
        val manifestFile = File(dir, MANIFEST_FILE)
        if (!manifestFile.isFile) return null
        val props = Properties()
        return try {
            FileInputStream(manifestFile).use { input ->
                props.load(input)
            }
            val jobId = props.getProperty(KEY_JOB_ID) ?: dir.name
            val originatedFromEncrypted =
                props.getProperty(KEY_ORIGINATED_FROM_ENCRYPTED)?.toBooleanStrictOrNull() ?: false
            val remainsEncrypted =
                props.getProperty(KEY_REMAINS_ENCRYPTED)?.toBooleanStrictOrNull() ?: false
            val isSaved =
                props.getProperty(KEY_SAVED)?.toBooleanStrictOrNull() ?: false
            val createdAt =
                props.getProperty(KEY_CREATED_AT_MS)?.toLongOrNull() ?: dir.lastModified()
            StagingJobMetadata(
                jobId = jobId,
                originatedFromEncryptedInput = originatedFromEncrypted,
                remainsPdfEncrypted = remainsEncrypted,
                isSavedToUserDestination = isSaved,
                createdAtMs = createdAt,
            )
        } catch (_: Exception) {
            null
        }
    }
}
