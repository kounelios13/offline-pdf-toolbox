package com.offlinepdftoolbox.storage

import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException

/**
 * Copies pre-save staged outputs into the strictly scoped `cacheDir/share_tmp/`
 * directory (`res/xml/file_paths.xml`) and constructs `FileProvider` `ACTION_VIEW`
 * and `ACTION_SEND` intents with `FLAG_GRANT_READ_URI_PERMISSION` and `ClipData`
 * grants (ADR-004).
 */
class ShareProvider internal constructor(
    private val context: Context,
    private val temporaryFileManager: TemporaryFileManager,
    private val uriForFile: (Context, String, File) -> Uri,
) {

    constructor(
        context: Context,
        temporaryFileManager: TemporaryFileManager = TemporaryFileManager(context),
    ) : this(context, temporaryFileManager, FileProvider::getUriForFile)

    internal val authority: String
        get() = "${context.packageName}.fileprovider"

    /**
     * Copies [stagedFile] into `cacheDir/share_tmp/` using a sanitized,
     * collision-safe filename verified to stay within `shareTmpDir`.
     */
    fun prepareShareFile(
        stagedFile: File,
        desiredFilename: String = stagedFile.name,
    ): File {
        require(stagedFile.exists() && stagedFile.isFile) {
            "Staged artifact does not exist."
        }
        val stagingRoot = temporaryFileManager.stagingRoot.canonicalFile
        val canonicalStaged = stagedFile.canonicalFile
        require(StorageProvider.isWithinRoot(stagingRoot, canonicalStaged)) {
            "Canonical containment violation for staged source file."
        }
        require(!isForbiddenStagingArtifact(canonicalStaged, stagingRoot)) {
            "Internal staging metadata cannot be shared."
        }
        val shareDir = temporaryFileManager.shareTmpDir.canonicalFile
        val existingNames = (shareDir.list() ?: emptyArray()).toMutableSet()
        val (baseStem, extWithDot) =
            StorageProvider.splitSanitizedNameAndExt(desiredFilename, stagedFile, fallback = "document")
        val safeFilename = StorageProvider.resolveUniqueFilename(
            pattern = "{name}",
            baseName = baseStem,
            extensionWithDot = extWithDot,
            existingNames = existingNames,
        )
        val targetFile = File(shareDir, safeFilename).canonicalFile
        require(StorageProvider.isWithinRoot(shareDir, targetFile)) {
            "Canonical containment violation for share file."
        }

        try {
            FileInputStream(stagedFile).use { input ->
                FileOutputStream(targetFile).use { output ->
                    StorageProvider.copyBounded(input, output)
                    output.flush()
                }
            }
            return targetFile
        } catch (e: IOException) {
            targetFile.delete()
            throw e
        }
    }

    /**
     * Copies [stagedFile] into `share_tmp/` and returns its `FileProvider` `content://` URI.
     */
    fun getShareUri(
        stagedFile: File,
        desiredFilename: String = stagedFile.name,
    ): Uri {
        val shareFile = prepareShareFile(stagedFile, desiredFilename)
        return uriForFile(context, authority, shareFile)
    }

    /**
     * Builds an `ACTION_VIEW` (`Open`) intent with `FLAG_GRANT_READ_URI_PERMISSION`
     * and `ClipData.newRawUri` for reliable pre-save viewing across Android versions.
     */
    fun createOpenIntent(
        stagedFile: File,
        mimeType: String,
        desiredFilename: String = stagedFile.name,
    ): Intent {
        val contentUri = getShareUri(stagedFile, desiredFilename)
        return Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(contentUri, mimeType)
            clipData = ClipData.newRawUri("", contentUri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    /**
     * Builds an `ACTION_SEND` (`Share`) intent with `FLAG_GRANT_READ_URI_PERMISSION`
     * and `ClipData.newRawUri` for single-file sharing.
     */
    fun createShareIntent(
        stagedFile: File,
        mimeType: String,
        desiredFilename: String = stagedFile.name,
    ): Intent {
        val contentUri = getShareUri(stagedFile, desiredFilename)
        return Intent(Intent.ACTION_SEND).apply {
            type = mimeType
            putExtra(Intent.EXTRA_STREAM, contentUri)
            clipData = ClipData.newRawUri("", contentUri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    /**
     * Builds an `ACTION_SEND_MULTIPLE` (`Share`) intent for multi-image outputs
     * with `FLAG_GRANT_READ_URI_PERMISSION` and multi-item `ClipData`.
     */
    fun createShareMultipleIntent(
        stagedFiles: List<Pair<File, String>>,
        mimeType: String,
    ): Intent {
        require(stagedFiles.isNotEmpty()) { "At least one staged file is required." }
        val uris = ArrayList<Uri>(stagedFiles.size)
        for ((file, desiredName) in stagedFiles) {
            uris.add(getShareUri(file, desiredName))
        }
        val clip = ClipData.newRawUri("", uris.first()).apply {
            for (index in 1 until uris.size) {
                addItem(ClipData.Item(uris[index]))
            }
        }
        return Intent(Intent.ACTION_SEND_MULTIPLE).apply {
            type = mimeType
            putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
            clipData = clip
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    /**
     * Purges temporary shared copies in `cacheDir/share_tmp/` and returns bytes freed.
     */
    fun cleanupShareTmp(): Long {
        val shareDir = temporaryFileManager.shareTmpDir
        val beforeBytes = TemporaryFileManager.directorySizeBytes(shareDir)
        val entries = shareDir.listFiles() ?: return 0L
        for (entry in entries) {
            entry.deleteRecursively()
        }
        val afterBytes = TemporaryFileManager.directorySizeBytes(shareDir)
        return (beforeBytes - afterBytes).coerceAtLeast(0L)
    }

    private fun isForbiddenStagingArtifact(
        canonicalStaged: File,
        canonicalStagingRoot: File,
    ): Boolean {
        var current: File? = canonicalStaged
        while (current != null && current != canonicalStagingRoot) {
            val name = current.name
            if (name == ".job_manifest" ||
                name == ".purge_on_session_end" ||
                name == ".staged_inputs" ||
                name == ".active_attempt" ||
                name == ".pre_staged" ||
                name.startsWith("ephemeral_work_")) {
                return true
            }
            current = current.parentFile
        }
        return false
    }
}
