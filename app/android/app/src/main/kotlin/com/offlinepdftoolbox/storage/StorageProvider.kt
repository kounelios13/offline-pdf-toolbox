package com.offlinepdftoolbox.storage

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.os.StatFs
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import java.io.File
import java.io.FileDescriptor
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.io.SyncFailedException
import kotlinx.coroutines.CancellationException

/**
 * Owns Android SAF (`content://`) boundary validation, persistable URI grants,
 * `StatFs` headroom checks, bounded pipe staging, two-phase SAF commits, and
 * path-traversal / Zip-Slip filename sanitization (ADR-004, ADR-005).
 */
class StorageProvider internal constructor(
    private val context: Context,
    private val safGateway: SafGateway,
) {

    constructor(context: Context) : this(context, AndroidSafGateway(context))

    internal interface SafGateway {
        fun isTreeUri(uri: Uri): Boolean
        fun openOutputStreamAndFd(uri: Uri): Pair<OutputStream, FileDescriptor?>
        fun listTreeChildDisplayNames(treeUri: Uri): Set<String>
        fun createTreeDocument(treeUri: Uri, mimeType: String, displayName: String): Uri?
        fun deleteDocument(uri: Uri): Boolean
    }

    private class AndroidSafGateway(private val context: Context) : SafGateway {
        override fun isTreeUri(uri: Uri): Boolean = DocumentsContract.isTreeUri(uri)

        override fun openOutputStreamAndFd(uri: Uri): Pair<OutputStream, FileDescriptor?> {
            val pfd = try {
                context.contentResolver.openFileDescriptor(uri, "wt")
            } catch (_: IllegalArgumentException) {
                context.contentResolver.openFileDescriptor(uri, "w")
            } catch (_: UnsupportedOperationException) {
                context.contentResolver.openFileDescriptor(uri, "w")
            } ?: throw IOException("Unable to open SAF output descriptor.")
            return ParcelFileDescriptor.AutoCloseOutputStream(pfd) to pfd.fileDescriptor
        }

        override fun listTreeChildDisplayNames(treeUri: Uri): Set<String> {
            val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, treeDocId)
            val names = mutableSetOf<String>()
            try {
                context.contentResolver.query(
                    childrenUri,
                    arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                    null,
                    null,
                    null,
                )?.use { cursor ->
                    val idx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                    while (cursor.moveToNext()) {
                        if (idx >= 0 && !cursor.isNull(idx)) {
                            names.add(cursor.getString(idx))
                        }
                    }
                }
            } catch (_: SecurityException) {
                // Provider may disallow child enumeration; batch-local deduplication still applies.
            }
            return names
        }

        override fun createTreeDocument(
            treeUri: Uri,
            mimeType: String,
            displayName: String,
        ): Uri? {
            val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
            val parentDocUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, treeDocId)
            return DocumentsContract.createDocument(
                context.contentResolver,
                parentDocUri,
                mimeType,
                displayName,
            )
        }

        override fun deleteDocument(uri: Uri): Boolean {
            return try {
                DocumentsContract.deleteDocument(context.contentResolver, uri)
            } catch (_: Exception) {
                false
            }
        }
    }

    companion object {
        internal const val COPY_BUFFER_BYTES = 64 * 1024
        private const val HEADROOM_MULTIPLIER = 2.5
        private const val DEFAULT_MAX_INPUT_BYTES = 1024L * 1024L * 1024L // 1 GiB guard
        private const val MAX_SEGMENT_LENGTH = 120
        private val CONTROL_AND_BIDI_REGEX =
            Regex("[\\x00-\\x1F\\x7F\\u200E\\u200F\\u202A-\\u202E\\u2066-\\u2069]")

        private fun sanitizeSegmentCore(raw: String, fallback: String): String {
            var cleaned = raw.replace(CONTROL_AND_BIDI_REGEX, "")
                .replace('/', '_')
                .replace('\\', '_')
            while (cleaned.contains("..")) {
                cleaned = cleaned.replace("..", "_")
            }
            cleaned = cleaned.trim { it.isWhitespace() || it == '.' }
            return if (cleaned.isEmpty() || cleaned.all { it == '.' || it == '_' }) fallback else cleaned
        }

        private fun truncatePreservingExtension(
            cleaned: String,
            maxLength: Int,
            fallback: String,
        ): String {
            if (cleaned.length <= maxLength) return cleaned
            val lastDot = cleaned.lastIndexOf('.')
            if (lastDot in 1 until cleaned.length - 1) {
                val extPart = cleaned.substring(lastDot)
                if (extPart.length in 2..16 && extPart.none { it.isWhitespace() } && maxLength > extPart.length) {
                    val stemBudget = maxLength - extPart.length
                    val trimmedStem = cleaned.substring(0, stemBudget).trimEnd { it.isWhitespace() || it == '.' }
                    if (trimmedStem.isNotEmpty() && !trimmedStem.all { it == '.' || it == '_' }) {
                        return "$trimmedStem$extPart"
                    }
                }
            }
            val truncated = cleaned.substring(0, maxLength).trim { it.isWhitespace() || it == '.' }
            return if (truncated.isEmpty() || truncated.all { it == '.' || it == '_' }) fallback else truncated
        }

        /**
         * Sanitizes untrusted `{name}`, `{part}`, or SAF `DISPLAY_NAME` segments
         * against traversal (`..`), path separators, NUL/control bytes, and BiDi overrides,
         * preserving file extensions when truncating over [MAX_SEGMENT_LENGTH].
         */
        fun sanitizeSegment(raw: String, fallback: String = "document"): String {
            val cleaned = sanitizeSegmentCore(raw, fallback)
            return truncatePreservingExtension(cleaned, MAX_SEGMENT_LENGTH, fallback)
        }

        /**
         * Mirrors Dart `NamingPolicy.renderUniqueFilename` with zero-padded indices,
         * segment sanitization, suffix/extension preservation during truncation, and
         * deterministic `_1`/`_2` collision suffixes. Adds the resolved filename to [existingNames].
         */
        fun resolveUniqueFilename(
            pattern: String,
            baseName: String,
            extensionWithDot: String,
            page1Based: Int? = null,
            part1Based: Int? = null,
            existingNames: MutableSet<String>,
            padWidth: Int = 3,
        ): String {
            val ext = normalizeExtension(extensionWithDot)
            var safeBase = sanitizeSegmentCore(baseName, fallback = "document")
            if (ext.isNotEmpty() && safeBase.endsWith(ext, ignoreCase = true)) {
                val withoutExt = safeBase.substring(0, safeBase.length - ext.length)
                    .trim { it.isWhitespace() || it == '.' }
                if (withoutExt.isNotEmpty() && !withoutExt.all { it == '.' || it == '_' }) {
                    safeBase = withoutExt
                }
            }

            val paddedPage = (page1Based ?: 1).coerceAtLeast(0).toString().padStart(padWidth, '0')
            val paddedPart = (part1Based ?: 1).coerceAtLeast(0).toString().padStart(padWidth, '0')

            var substitutedPattern = pattern
                .replace("{page}", paddedPage)
                .replace("{part}", paddedPart)
            if (ext.isNotEmpty() && substitutedPattern.endsWith(ext, ignoreCase = true)) {
                substitutedPattern = substitutedPattern.substring(0, substitutedPattern.length - ext.length)
            }

            val patternWithoutName = if (substitutedPattern.contains("{name}")) {
                sanitizeSegmentCore(substitutedPattern.replace("{name}", ""), fallback = "")
            } else {
                ""
            }
            val maxStemLen = (MAX_SEGMENT_LENGTH - ext.length).coerceAtLeast(16)
            if (substitutedPattern.contains("{name}")) {
                val maxBaseLen = (maxStemLen - patternWithoutName.length).coerceAtLeast(8)
                if (safeBase.length > maxBaseLen) {
                    safeBase = safeBase.substring(0, maxBaseLen)
                        .trimEnd { it.isWhitespace() || it == '.' }
                        .ifEmpty { "doc" }
                }
            }

            var stem = sanitizeSegmentCore(
                substitutedPattern.replace("{name}", safeBase),
                fallback = safeBase,
            )
            if (ext.isNotEmpty() && stem.endsWith(ext, ignoreCase = true)) {
                stem = stem.substring(0, stem.length - ext.length)
            }
            if (stem.isEmpty()) {
                stem = safeBase
            }
            if (stem.length > maxStemLen) {
                stem = stem.substring(0, maxStemLen).trim { it.isWhitespace() || it == '.' }
                if (stem.isEmpty() || stem.all { it == '.' || it == '_' }) {
                    stem = safeBase.take(maxStemLen)
                }
            }

            var candidate = "$stem$ext"
            var suffix = 1
            while (existingNames.any { it.equals(candidate, ignoreCase = true) }) {
                val suffixTag = "_$suffix"
                val collisionStem = if (stem.length + suffixTag.length + ext.length > MAX_SEGMENT_LENGTH) {
                    if (patternWithoutName.isNotEmpty() && stem.endsWith(patternWithoutName)) {
                        val head = stem.removeSuffix(patternWithoutName)
                        val headBudget = (MAX_SEGMENT_LENGTH - ext.length - suffixTag.length - patternWithoutName.length)
                            .coerceAtLeast(1)
                        "${head.take(headBudget)}$patternWithoutName"
                    } else {
                        val budget = (MAX_SEGMENT_LENGTH - ext.length - suffixTag.length).coerceAtLeast(1)
                        stem.take(budget)
                    }
                } else {
                    stem
                }
                candidate = "$collisionStem$suffixTag$ext"
                suffix++
            }
            existingNames.add(candidate)
            return candidate
        }

        /**
         * Ensures a flat ZIP entry name contains no directory separators, traversal,
         * NUL/control characters, or Unicode BiDi override characters (ADR-004).
         */
        fun isValidFlatZipEntryName(entryName: String): Boolean {
            if (entryName.isEmpty() ||
                entryName.contains('/') ||
                entryName.contains('\\') ||
                entryName.contains("..") ||
                CONTROL_AND_BIDI_REGEX.containsMatchIn(entryName)
            ) {
                return false
            }
            return entryName != "." && entryName != ".."
        }

        /** Verifies canonical path containment strictly inside [stagingRoot]. */
        fun isWithinRoot(stagingRoot: File, candidateFile: File): Boolean {
            val rootPath = stagingRoot.canonicalFile.path
            if (rootPath.isEmpty() || rootPath == File.separator) return false
            val prefix = if (rootPath.endsWith(File.separator)) rootPath else rootPath + File.separator
            return candidateFile.canonicalFile.path.startsWith(prefix)
        }

        internal fun mimeTypeForExtension(extensionWithDot: String): String {
            return when (extensionWithDot.lowercase().removePrefix(".")) {
                "pdf" -> "application/pdf"
                "jpg", "jpeg" -> "image/jpeg"
                "png" -> "image/png"
                "webp" -> "image/webp"
                "zip" -> "application/zip"
                else -> "application/octet-stream"
            }
        }

        internal fun copyBounded(
            input: InputStream,
            output: OutputStream,
            maxBytes: Long = Long.MAX_VALUE,
        ): Long {
            val buffer = ByteArray(COPY_BUFFER_BYTES)
            var total = 0L
            while (true) {
                val read = input.read(buffer)
                if (read <= 0) break
                total += read
                if (total > maxBytes) {
                    throw IOException("Stream exceeded maximum allowed byte limit.")
                }
                output.write(buffer, 0, read)
            }
            return total
        }

        internal fun splitSanitizedNameAndExt(
            desiredName: String,
            stagedFile: File,
            fallback: String = "output",
        ): Pair<String, String> {
            val sanitized = sanitizeSegment(desiredName, fallback = fallback)
            val dotIndex = sanitized.lastIndexOf('.')
            return if (dotIndex > 0 && dotIndex < sanitized.length - 1) {
                sanitized.substring(0, dotIndex) to sanitized.substring(dotIndex)
            } else {
                val fallbackExt = stagedFile.extension.takeIf { it.isNotBlank() }?.let { ".$it" } ?: ""
                sanitized to fallbackExt
            }
        }

        private fun normalizeExtension(extensionWithDot: String): String {
            val raw = extensionWithDot.trim().removePrefix(".")
            if (raw.isEmpty()) return ""
            val clean = sanitizeSegment(raw, fallback = "")
            return if (clean.isEmpty()) "" else ".$clean"
        }
    }

    private val ownAuthority: String = "${context.packageName}.fileprovider"

    private val jobStagingRoot: File
        get() = File(context.filesDir, "job_staging").canonicalFile

    internal fun requireValidStagedArtifact(stagedFile: File): File {
        val canonicalFile = stagedFile.canonicalFile
        require(canonicalFile.exists() && canonicalFile.isFile) {
            "Staged artifact does not exist."
        }
        val root = jobStagingRoot
        require(isWithinRoot(root, canonicalFile)) {
            "Canonical containment violation for staged artifact."
        }
        require(!isForbiddenStagingArtifact(canonicalFile, root)) {
            "Internal staging metadata cannot be committed to SAF."
        }
        return canonicalFile
    }

    private fun isForbiddenStagingArtifact(
        canonicalFile: File,
        canonicalStagingRoot: File,
    ): Boolean {
        var current: File? = canonicalFile
        while (current != null && current != canonicalStagingRoot) {
            val name = current.name
            if (name == ".job_manifest" ||
                name == ".purge_on_session_end" ||
                name == ".staged_inputs" ||
                name == ".active_attempt" ||
                name == ".pre_staged" ||
                name.startsWith("ephemeral_work_")
            ) {
                return true
            }
            current = current.parentFile
        }
        return false
    }

    fun validateIncomingUri(uri: Uri): Boolean =
        validateUriComponents(uri.scheme, uri.authority)

    /**
     * Pure scheme + authority check used by [validateIncomingUri] (testable on JVM
     * without Robolectric). Rejects non-`content://` schemes and own FileProvider.
     */
    fun validateUriComponents(scheme: String?, authority: String?): Boolean {
        val normalizedScheme = scheme?.lowercase() ?: return false
        if (normalizedScheme != "content") return false
        val normalizedAuthority = authority?.lowercase() ?: return false
        return normalizedAuthority.isNotEmpty() && normalizedAuthority != ownAuthority.lowercase()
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

    fun sanitizeFilenameSegment(raw: String, fallback: String = "document"): String =
        sanitizeSegment(raw, fallback)

    fun resolveUniqueFilename(
        pattern: String,
        baseName: String,
        extensionWithDot: String,
        page1Based: Int? = null,
        part1Based: Int? = null,
        existingNames: MutableSet<String>,
        padWidth: Int = 3,
    ): String = Companion.resolveUniqueFilename(
        pattern = pattern,
        baseName = baseName,
        extensionWithDot = extensionWithDot,
        page1Based = page1Based,
        part1Based = part1Based,
        existingNames = existingNames,
        padWidth = padWidth,
    )

    fun isValidFlatZipEntryName(entryName: String): Boolean =
        Companion.isValidFlatZipEntryName(entryName)

    fun hasSufficientHeadroom(targetDir: File, estimatedInputBytes: Long): Boolean {
        val stat = StatFs(targetDir.absolutePath)
        val required = (estimatedInputBytes.coerceAtLeast(1L) * HEADROOM_MULTIPLIER).toLong()
        return stat.availableBytes >= required
    }

    /**
     * Stages a non-seekable SAF stream to [stagedFallbackFile] inside [stagingRoot]
     * using bounded 64 KB buffers and [maxInputBytes] guard.
     */
    fun stageInputToFile(
        uri: Uri,
        stagedFallbackFile: File,
        stagingRoot: File,
        maxInputBytes: Long = DEFAULT_MAX_INPUT_BYTES,
    ): Long {
        require(validateIncomingUri(uri)) { "Rejected non-SAF or self FileProvider URI." }
        require(isWithinRoot(stagingRoot, stagedFallbackFile)) {
            "Canonical containment violation."
        }

        val canonicalTarget = stagedFallbackFile.canonicalFile
        context.contentResolver.openInputStream(uri)?.use { input ->
            try {
                FileOutputStream(canonicalTarget).use { output ->
                    val totalRead = copyBounded(input, output, maxInputBytes)
                    output.flush()
                    output.fd.sync()
                    return totalRead
                }
            } catch (e: IOException) {
                canonicalTarget.delete()
                throw e
            }
        } ?: throw IOException("Unable to open SAF input stream.")
    }

    /**
     * Phase-2 single-file SAF commit (`ACTION_CREATE_DOCUMENT`). Validates `content://`
     * (rejecting self FileProvider), streams with a 64 KB buffer, flushes/syncs the
     * `FileDescriptor`, and cleans up partial destination documents on [IOException].
     */
    fun commitFileToSafDocument(stagedFile: File, destinationFileUri: Uri): Long {
        require(validateIncomingUri(destinationFileUri)) {
            "Rejected non-SAF or self FileProvider URI."
        }
        val canonicalStaged = requireValidStagedArtifact(stagedFile)

        try {
            return copyStagedFileToSafUri(canonicalStaged, destinationFileUri)
        } catch (e: IOException) {
            safGateway.deleteDocument(destinationFileUri)
            throw e
        }
    }

    /**
     * Phase-2 multi-file SAF commit (`ACTION_OPEN_DOCUMENT_TREE`). Creates sanitized,
     * collision-safe documents inside [destinationTreeUri], streaming each with bounded
     * buffers and rolling back created documents if any write fails (e.g., `ENOSPC`).
     */
    fun commitFilesToSafTree(
        stagedFiles: List<Pair<File, String>>,
        destinationTreeUri: Uri,
    ): List<Uri> {
        require(validateIncomingUri(destinationTreeUri)) {
            "Rejected non-SAF or self FileProvider URI."
        }
        require(safGateway.isTreeUri(destinationTreeUri)) {
            "Destination URI is not a SAF document tree."
        }
        val canonicalPairs = stagedFiles.map { (file, name) ->
            requireValidStagedArtifact(file) to name
        }
        if (canonicalPairs.isEmpty()) return emptyList()

        val existingNames = safGateway.listTreeChildDisplayNames(destinationTreeUri).toMutableSet()
        return commitBatch(
            stagedFiles = canonicalPairs,
            existingNames = existingNames,
            createEntry = { mimeType, displayName ->
                safGateway.createTreeDocument(destinationTreeUri, mimeType, displayName)
            },
            writeEntry = { stagedFile, createdUri ->
                copyStagedFileToSafUri(stagedFile, createdUri)
            },
            deleteEntry = safGateway::deleteDocument,
        )
    }

    internal fun <T> commitBatch(
        stagedFiles: List<Pair<File, String>>,
        existingNames: MutableSet<String>,
        createEntry: (mimeType: String, displayName: String) -> T?,
        writeEntry: (stagedFile: File, handle: T) -> Long,
        deleteEntry: (handle: T) -> Boolean,
    ): List<T> {
        val created = mutableListOf<T>()
        try {
            for ((stagedFile, desiredName) in stagedFiles) {
                val (baseStem, extWithDot) = splitSanitizedNameAndExt(desiredName, stagedFile, fallback = "output")
                val uniqueDisplayName = resolveUniqueFilename(
                    pattern = "{name}",
                    baseName = baseStem,
                    extensionWithDot = extWithDot,
                    existingNames = existingNames,
                )
                val mimeType = mimeTypeForExtension(extWithDot)
                val handle = createEntry(mimeType, uniqueDisplayName)
                    ?: throw IOException("Failed to create SAF document in destination tree.")
                created.add(handle)
                writeEntry(stagedFile, handle)
            }
            return created.toList()
        } catch (t: Throwable) {
            for (handle in created.asReversed()) {
                runCatching { deleteEntry(handle) }
            }
            if (t is CancellationException) throw t
            if (t is IOException) {
                throw IOException("SAF tree commit failed; partial outputs rolled back.", t)
            }
            throw t
        }
    }

    private fun copyStagedFileToSafUri(stagedFile: File, destinationUri: Uri): Long {
        val (outputStream, fd) = safGateway.openOutputStreamAndFd(destinationUri)
        outputStream.use { output ->
            FileInputStream(stagedFile).use { input ->
                val totalWritten = copyBounded(input, output)
                output.flush()
                if (fd != null) {
                    try {
                        fd.sync()
                    } catch (_: SyncFailedException) {
                        // Virtual or pipe-backed providers may not support fsync.
                    }
                }
                return totalWritten
            }
        }
    }

    /** Queries the reported byte size of a SAF [uri] via `OpenableColumns.SIZE`, or `0L`. */
    fun queryDocumentSize(uri: Uri): Long {
        return try {
            context.contentResolver.query(
                uri,
                arrayOf(OpenableColumns.SIZE),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (idx >= 0 && !cursor.isNull(idx)) {
                        cursor.getLong(idx).coerceAtLeast(0L)
                    } else {
                        0L
                    }
                } else {
                    0L
                }
            } ?: 0L
        } catch (_: Exception) {
            0L
        }
    }
}
