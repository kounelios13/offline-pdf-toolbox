package com.offlinepdftoolbox.storage

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.StatFs
import android.provider.OpenableColumns
import java.io.File
import java.io.FileOutputStream
import java.io.IOException

/**
 * Owns Android SAF (`content://`) boundary validation, persistable URI grants,
 * `StatFs` headroom checks, and bounded non-seekable pipe staging (ADR-004).
 */
class StorageProvider(private val context: Context) {

    companion object {
        private const val COPY_BUFFER_BYTES = 64 * 1024
        private const val HEADROOM_MULTIPLIER = 2.5
        private const val DEFAULT_MAX_INPUT_BYTES = 1024L * 1024L * 1024L // 1 GiB guard
        private val CONTROL_AND_BIDI_REGEX =
            Regex("[\\x00-\\x1F\\x7F\\u200E\\u200F\\u202A-\\u202E\\u2066-\\u2069]")
    }

    private val ownAuthority: String = "${context.packageName}.fileprovider"

    fun validateIncomingUri(uri: Uri): Boolean {
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme != "content") return false
        val authority = uri.authority?.lowercase() ?: return false
        return authority != ownAuthority.lowercase()
    }

    fun tryTakePersistableReadPermission(uri: Uri): Boolean {
        return try {
            context.contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION,
            )
            true
        } catch (_: SecurityException) {
            false
        }
    }

    fun releasePersistableReadPermission(uri: Uri) {
        try {
            context.contentResolver.releasePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION,
            )
        } catch (_: SecurityException) {
            // Grant may already be released or non-persistable.
        }
    }

    fun querySanitizedDisplayName(uri: Uri, fallback: String = "document.pdf"): String {
        var rawName = fallback
        context.contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0 && !cursor.isNull(idx)) {
                    rawName = cursor.getString(idx)
                }
            }
        }
        return sanitizeFilenameSegment(rawName, fallback)
    }

    fun sanitizeFilenameSegment(raw: String, fallback: String = "document"): String {
        var cleaned = raw.replace(CONTROL_AND_BIDI_REGEX, "")
            .replace('/', '_')
            .replace('\\', '_')
        while (cleaned.contains("..")) {
            cleaned = cleaned.replace("..", "_")
        }
        cleaned = cleaned.trim().trimStart('.')
        if (cleaned.isEmpty()) return fallback
        if (cleaned.length > 120) cleaned = cleaned.substring(0, 120).trim()
        return if (cleaned.isEmpty()) fallback else cleaned
    }

    fun hasSufficientHeadroom(targetDir: File, estimatedInputBytes: Long): Boolean {
        val stat = StatFs(targetDir.absolutePath)
        val required = (estimatedInputBytes.coerceAtLeast(1L) * HEADROOM_MULTIPLIER).toLong()
        return stat.availableBytes >= required
    }

    /**
     * Opens a read-only [ParcelFileDescriptor] or stages non-seekable pipes to
     * [stagedFallbackFile] using bounded 64 KB buffers and [maxInputBytes] guard.
     */
    fun stageInputToFile(
        uri: Uri,
        stagedFallbackFile: File,
        stagingRoot: File,
        maxInputBytes: Long = DEFAULT_MAX_INPUT_BYTES,
    ): Long {
        require(validateIncomingUri(uri)) { "Rejected non-SAF or self FileProvider URI." }
        val canonicalRoot = stagingRoot.canonicalFile
        val canonicalTarget = stagedFallbackFile.canonicalFile
        require(canonicalTarget.path.startsWith(canonicalRoot.path + File.separator)) {
            "Canonical containment violation."
        }

        context.contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(canonicalTarget).use { output ->
                val buffer = ByteArray(COPY_BUFFER_BYTES)
                var totalRead = 0L
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    totalRead += read
                    if (totalRead > maxInputBytes) {
                        throw IOException("Input stream exceeded maxInputBytes guard.")
                    }
                    output.write(buffer, 0, read)
                }
                output.fd.sync()
                return totalRead
            }
        } ?: throw IOException("Unable to open SAF input stream.")
    }
}
