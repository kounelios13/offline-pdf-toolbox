package com.offlinepdftoolbox.isolated

import android.os.ParcelFileDescriptor
import com.offlinepdftoolbox.storage.StorageProvider
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt
import kotlinx.coroutines.CancellationException

/**
 * Output image encodings supported by [PdfiumIsolatedRenderService] (ADR-005).
 */
enum class ImageOutputFormat(
    val formatCode: Int,
    val extensionWithDot: String,
    val mimeType: String,
) {
    JPEG(0, ".jpg", "image/jpeg"),
    PNG(1, ".png", "image/png"),
    WEBP(2, ".webp", "image/webp"),
}

/**
 * Resolution and quality presets defined in Specification Sec 6 / ADR-005.
 */
enum class ImageQualityPreset(
    val defaultDpi: Int,
    val defaultQuality: Int,
) {
    LOW(96, 60),
    MEDIUM(150, 80),
    HIGH(300, 92),
    CUSTOM(150, 80),
}

/**
 * Packaging modes for `PDF to Images` (ADR-004).
 */
enum class ImagePackagingMode {
    ZIP_ARCHIVE,
    STAGED_DIRECTORY,
}

/**
 * Configuration for [PdfToImagesProcessor].
 */
data class PdfToImagesOptions(
    val format: ImageOutputFormat = ImageOutputFormat.JPEG,
    val preset: ImageQualityPreset = ImageQualityPreset.MEDIUM,
    val packaging: ImagePackagingMode = ImagePackagingMode.ZIP_ARCHIVE,
    val customDpi: Int? = null,
    val customQuality: Int? = null,
    val pageWidthPt: Double = PdfToImagesProcessor.DEFAULT_A4_WIDTH_PT,
    val pageHeightPt: Double = PdfToImagesProcessor.DEFAULT_A4_HEIGHT_PT,
    val pageSizePtProvider: ((pageIndex: Int) -> Pair<Double, Double>?)? = null,
)

/**
 * Result produced by [PdfToImagesProcessor.export].
 */
data class PdfToImagesResult(
    val outputFiles: List<File>,
    val totalPages: Int,
    val format: ImageOutputFormat,
    val effectiveDpi: Int,
    val effectiveQuality: Int,
    val maxEdgePxUsed: Int,
)

/**
 * Exports all pages of a PDF to images using [RenderBackend] (`renderPageToFd`) in
 * `android:isolatedProcess="true"` (ADR-001, ADR-003, ADR-004, ADR-005).
 *
 * - Supports `JPEG`, `PNG`, `WEBP` (`0, 1, 2`) and `Low`/`Medium`/`High`/`Custom` presets.
 * - Clamps `maxEdgePx` to `<= 8,192 px` and enforces the `50 MP` hard cap.
 * - `ZIP_ARCHIVE` streams each rendered page file into `ZipOutputStream` with flat
 *   sanitized `ZipEntry` names and immediately deletes the single-page temp file.
 * - `STAGED_DIRECTORY` writes each page into `outputTarget` using `filenameForPage`
 *   with `_1`/`_2` collision safety and canonical containment checks.
 * - Checks cooperative cancellation at every page boundary and triggers
 *   [RenderBackend.forceUnbindAndKillOnCancel] when cancelled.
 */
class PdfToImagesProcessor(
    private val backend: RenderBackend,
    private val fdOpener: ParcelFdOpener = AndroidParcelFdOpener,
) {

    suspend fun export(
        inputPdfFile: File,
        outputTarget: File,
        options: PdfToImagesOptions = PdfToImagesOptions(),
        tempDir: File? = null,
        filenameForPage: (page1Based: Int, totalPages: Int) -> String = { page1Based, totalPages ->
            defaultPageFilename(page1Based, totalPages, options.format)
        },
        isCancelled: () -> Boolean = { false },
        onProgress: (completedPages: Int, totalPages: Int) -> Unit = { _, _ -> },
    ): PdfToImagesResult {
        if (!inputPdfFile.exists() || !inputPdfFile.isFile) {
            throw IsolatedRenderException(IsolatedRenderErrorKey.INVALID_INPUT_FILE)
        }
        val (effectiveDpi, effectiveQuality) = resolveDpiAndQuality(options)

        abortIfCancelled(isCancelled)
        val totalPages = try {
            fdOpener.open(inputPdfFile, ParcelFileDescriptor.MODE_READ_ONLY).use { inFd ->
                backend.getPageCount(inFd)
            }
        } catch (ce: CancellationException) {
            backend.forceUnbindAndKillOnCancel()
            throw ce
        } catch (e: IsolatedRenderException) {
            if (isCancelled()) {
                backend.forceUnbindAndKillOnCancel()
                throw CancellationException("PDF to Images export cancelled", e)
            }
            throw e
        }
        if (totalPages <= 0) {
            throw IsolatedRenderException(
                IsolatedRenderErrorKey.INVALID_OR_EMPTY_PDF,
                mapOf("pageCount" to totalPages.toString()),
            )
        }

        return when (options.packaging) {
            ImagePackagingMode.ZIP_ARCHIVE -> exportZipArchive(
                inputPdfFile = inputPdfFile,
                outputZipFile = outputTarget,
                options = options,
                effectiveDpi = effectiveDpi,
                effectiveQuality = effectiveQuality,
                totalPages = totalPages,
                tempDir = tempDir ?: outputTarget.absoluteFile.parentFile ?: inputPdfFile.absoluteFile.parentFile!!,
                filenameForPage = filenameForPage,
                isCancelled = isCancelled,
                onProgress = onProgress,
            )

            ImagePackagingMode.STAGED_DIRECTORY -> exportStagedDirectory(
                inputPdfFile = inputPdfFile,
                outputDir = outputTarget,
                options = options,
                effectiveDpi = effectiveDpi,
                effectiveQuality = effectiveQuality,
                totalPages = totalPages,
                tempDir = tempDir ?: outputTarget,
                filenameForPage = filenameForPage,
                isCancelled = isCancelled,
                onProgress = onProgress,
            )
        }
    }

    private suspend fun exportZipArchive(
        inputPdfFile: File,
        outputZipFile: File,
        options: PdfToImagesOptions,
        effectiveDpi: Int,
        effectiveQuality: Int,
        totalPages: Int,
        tempDir: File,
        filenameForPage: (page1Based: Int, totalPages: Int) -> String,
        isCancelled: () -> Boolean,
        onProgress: (completedPages: Int, totalPages: Int) -> Unit,
    ): PdfToImagesResult {
        val zipParentDir = outputZipFile.absoluteFile.parentFile
        zipParentDir?.mkdirs()
        tempDir.mkdirs()

        val tempZipFile = File(zipParentDir, ".${outputZipFile.name}.${UUID.randomUUID()}.tmp")
        val usedEntryNames = HashSet<String>()
        var maxEdgePxUsed = 0
        val copyBuffer = ByteArray(STREAM_BUFFER_BYTES)

        try {
            ZipOutputStream(BufferedOutputStream(FileOutputStream(tempZipFile))).use { zos ->
                for (pageIndex in 0 until totalPages) {
                    abortIfCancelled(isCancelled)
                    val maxEdgePx = computePageMaxEdgePx(options, effectiveDpi, pageIndex)
                    maxEdgePxUsed = max(maxEdgePxUsed, maxEdgePx)

                    val singlePageTemp = File(tempDir, ".pdf_img_page_${UUID.randomUUID()}.tmp")
                    try {
                        renderSinglePage(
                            inputPdfFile = inputPdfFile,
                            outputImageFile = singlePageTemp,
                            pageIndex = pageIndex,
                            maxEdgePx = maxEdgePx,
                            format = options.format,
                            quality = effectiveQuality,
                            isCancelled = isCancelled,
                        )
                        abortIfCancelled(isCancelled)

                        val rawName = filenameForPage(pageIndex + 1, totalPages)
                        val entryName = allocateUniqueFlatFilename(
                            rawName = rawName,
                            fallbackBase = "page_${padIndex(pageIndex + 1, totalPages)}",
                            extensionWithDot = options.format.extensionWithDot,
                            usedNames = usedEntryNames,
                        )
                        assertValidFlatZipEntryName(entryName)

                        zos.putNextEntry(ZipEntry(entryName))
                        FileInputStream(singlePageTemp).use { input ->
                            while (true) {
                                val read = input.read(copyBuffer)
                                if (read <= 0) break
                                zos.write(copyBuffer, 0, read)
                            }
                        }
                        zos.closeEntry()
                    } finally {
                        // Delete single-page temp immediately so disk amplification stays ~1x.
                        if (singlePageTemp.exists()) {
                            singlePageTemp.delete()
                        }
                    }
                    onProgress(pageIndex + 1, totalPages)
                }
            }

            abortIfCancelled(isCancelled)
            if (outputZipFile.exists()) {
                outputZipFile.delete()
            }
            if (!tempZipFile.renameTo(outputZipFile)) {
                tempZipFile.copyTo(outputZipFile, overwrite = true)
                tempZipFile.delete()
            }

            return PdfToImagesResult(
                outputFiles = listOf(outputZipFile),
                totalPages = totalPages,
                format = options.format,
                effectiveDpi = effectiveDpi,
                effectiveQuality = effectiveQuality,
                maxEdgePxUsed = maxEdgePxUsed,
            )
        } catch (t: Throwable) {
            if (tempZipFile.exists()) {
                tempZipFile.delete()
            }
            if (t is CancellationException && outputZipFile.exists()) {
                outputZipFile.delete()
            }
            throw t
        }
    }

    private suspend fun exportStagedDirectory(
        inputPdfFile: File,
        outputDir: File,
        options: PdfToImagesOptions,
        effectiveDpi: Int,
        effectiveQuality: Int,
        totalPages: Int,
        tempDir: File,
        filenameForPage: (page1Based: Int, totalPages: Int) -> String,
        isCancelled: () -> Boolean,
        onProgress: (completedPages: Int, totalPages: Int) -> Unit,
    ): PdfToImagesResult {
        outputDir.mkdirs()
        tempDir.mkdirs()
        val canonicalDir = outputDir.canonicalFile

        val usedNames = HashSet<String>().apply {
            outputDir.listFiles()?.forEach { existing ->
                if (existing.isFile) add(existing.name)
            }
        }
        val writtenFiles = ArrayList<File>(totalPages)
        var maxEdgePxUsed = 0

        try {
            for (pageIndex in 0 until totalPages) {
                abortIfCancelled(isCancelled)
                val maxEdgePx = computePageMaxEdgePx(options, effectiveDpi, pageIndex)
                maxEdgePxUsed = max(maxEdgePxUsed, maxEdgePx)

                val rawName = filenameForPage(pageIndex + 1, totalPages)
                val uniqueName = allocateUniqueFlatFilename(
                    rawName = rawName,
                    fallbackBase = "page_${padIndex(pageIndex + 1, totalPages)}",
                    extensionWithDot = options.format.extensionWithDot,
                    usedNames = usedNames,
                )
                val targetFile = File(canonicalDir, uniqueName)
                val canonicalTarget = targetFile.canonicalFile
                if (!StorageProvider.isWithinRoot(canonicalDir, canonicalTarget)) {
                    throw IsolatedRenderException(IsolatedRenderErrorKey.PATH_CONTAINMENT_VIOLATION)
                }

                val tempPageFile = File(tempDir, ".staged_page_${UUID.randomUUID()}.tmp")
                try {
                    renderSinglePage(
                        inputPdfFile = inputPdfFile,
                        outputImageFile = tempPageFile,
                        pageIndex = pageIndex,
                        maxEdgePx = maxEdgePx,
                        format = options.format,
                        quality = effectiveQuality,
                        isCancelled = isCancelled,
                    )
                    abortIfCancelled(isCancelled)

                    if (!tempPageFile.renameTo(canonicalTarget)) {
                        tempPageFile.copyTo(canonicalTarget, overwrite = true)
                        tempPageFile.delete()
                    }
                    writtenFiles.add(canonicalTarget)
                } finally {
                    if (tempPageFile.exists()) {
                        tempPageFile.delete()
                    }
                }
                onProgress(pageIndex + 1, totalPages)
            }

            return PdfToImagesResult(
                outputFiles = writtenFiles,
                totalPages = totalPages,
                format = options.format,
                effectiveDpi = effectiveDpi,
                effectiveQuality = effectiveQuality,
                maxEdgePxUsed = maxEdgePxUsed,
            )
        } catch (t: Throwable) {
            // Remove partial staged pages created in this aborted run.
            writtenFiles.forEach { file ->
                if (file.exists()) {
                    file.delete()
                }
            }
            throw t
        }
    }

    private suspend fun renderSinglePage(
        inputPdfFile: File,
        outputImageFile: File,
        pageIndex: Int,
        maxEdgePx: Int,
        format: ImageOutputFormat,
        quality: Int,
        isCancelled: () -> Boolean,
    ) {
        val rc = try {
            fdOpener.open(inputPdfFile, ParcelFileDescriptor.MODE_READ_ONLY).use { inFd ->
                fdOpener.open(
                    outputImageFile,
                    ParcelFileDescriptor.MODE_CREATE or
                        ParcelFileDescriptor.MODE_TRUNCATE or
                        ParcelFileDescriptor.MODE_READ_WRITE,
                ).use { outFd ->
                    backend.renderPageToFd(
                        inputPdfFd = inFd,
                        outputImageFd = outFd,
                        pageIndex = pageIndex,
                        maxEdgePx = maxEdgePx,
                        outputFormatCode = format.formatCode,
                        quality = quality,
                    )
                }
            }
        } catch (ce: CancellationException) {
            backend.forceUnbindAndKillOnCancel()
            throw ce
        } catch (e: IsolatedRenderException) {
            if (isCancelled()) {
                backend.forceUnbindAndKillOnCancel()
                throw CancellationException("PDF to Images export cancelled", e)
            }
            throw e
        }
        abortIfCancelled(isCancelled)
        if (rc != 0 || !outputImageFile.exists() || outputImageFile.length() <= 0L) {
            throw IsolatedRenderException(
                IsolatedRenderErrorKey.RENDER_FAILED,
                mapOf("code" to rc.toString(), "pageIndex" to pageIndex.toString()),
            )
        }
    }

    private fun computePageMaxEdgePx(
        options: PdfToImagesOptions,
        dpi: Int,
        pageIndex: Int,
    ): Int {
        val (wPt, hPt) = options.pageSizePtProvider?.invoke(pageIndex)
            ?: (options.pageWidthPt to options.pageHeightPt)
        return computeMaxEdgePx(dpi = dpi, pageWidthPt = wPt, pageHeightPt = hPt)
    }

    private fun abortIfCancelled(isCancelled: () -> Boolean) {
        if (isCancelled()) {
            backend.forceUnbindAndKillOnCancel()
            throw CancellationException("PDF to Images export cancelled")
        }
    }

    companion object {
        const val MIN_CUSTOM_DPI = 72
        const val MAX_CUSTOM_DPI = 600
        const val MIN_CUSTOM_QUALITY = 10
        const val MAX_CUSTOM_QUALITY = 100
        const val MAX_EDGE_PX = 8_192
        const val MAX_TOTAL_PIXELS = 50_000_000L
        const val DEFAULT_A4_WIDTH_PT = 595.28
        const val DEFAULT_A4_HEIGHT_PT = 841.89
        private const val STREAM_BUFFER_BYTES = 64 * 1024

        /**
         * Resolves `(dpi, quality)` from [options], validating `CUSTOM` bounds (`72..600` DPI,
         * `10..100` quality per ADR-005).
         */
        fun resolveDpiAndQuality(options: PdfToImagesOptions): Pair<Int, Int> {
            if (options.preset != ImageQualityPreset.CUSTOM) {
                return options.preset.defaultDpi to options.preset.defaultQuality
            }
            val dpi = options.customDpi ?: ImageQualityPreset.MEDIUM.defaultDpi
            if (dpi !in MIN_CUSTOM_DPI..MAX_CUSTOM_DPI) {
                throw IsolatedRenderException(
                    IsolatedRenderErrorKey.INVALID_CUSTOM_DPI,
                    mapOf(
                        "min" to MIN_CUSTOM_DPI.toString(),
                        "max" to MAX_CUSTOM_DPI.toString(),
                    ),
                )
            }
            val quality = options.customQuality ?: ImageQualityPreset.MEDIUM.defaultQuality
            if (quality !in MIN_CUSTOM_QUALITY..MAX_CUSTOM_QUALITY) {
                throw IsolatedRenderException(
                    IsolatedRenderErrorKey.INVALID_CUSTOM_QUALITY,
                    mapOf(
                        "min" to MIN_CUSTOM_QUALITY.toString(),
                        "max" to MAX_CUSTOM_QUALITY.toString(),
                    ),
                )
            }
            return dpi to quality
        }

        /**
         * Computes the target `maxEdgePx` for [dpi] and page dimensions in PDF points,
         * clamped to `<= 8,192 px` and `<= 50 MP` (`50,000,000` total pixels) per ADR-005.
         */
        fun computeMaxEdgePx(
            dpi: Int,
            pageWidthPt: Double = DEFAULT_A4_WIDTH_PT,
            pageHeightPt: Double = DEFAULT_A4_HEIGHT_PT,
        ): Int {
            val safeWidthPt = if (pageWidthPt.isFinite() && pageWidthPt > 0.0) {
                pageWidthPt
            } else {
                DEFAULT_A4_WIDTH_PT
            }
            val safeHeightPt = if (pageHeightPt.isFinite() && pageHeightPt > 0.0) {
                pageHeightPt
            } else {
                DEFAULT_A4_HEIGHT_PT
            }
            val longPt = max(safeWidthPt, safeHeightPt)
            val shortPt = min(safeWidthPt, safeHeightPt)

            val rawLongPx = Math.round(longPt * dpi / 72.0).coerceAtLeast(1L)
            var clampedLong = rawLongPx.coerceAtMost(MAX_EDGE_PX.toLong()).toInt()

            var estShort = ((shortPt * (clampedLong.toDouble() / longPt)).roundToInt())
                .coerceAtLeast(1)
            if (clampedLong.toLong() * estShort.toLong() > MAX_TOTAL_PIXELS) {
                val maxLongFor50Mp = floor(
                    sqrt(MAX_TOTAL_PIXELS.toDouble() * (longPt / shortPt)),
                ).toInt().coerceAtLeast(1)
                clampedLong = min(clampedLong, maxLongFor50Mp)
                estShort = ((shortPt * (clampedLong.toDouble() / longPt)).roundToInt())
                    .coerceAtLeast(1)
                while (clampedLong > 1 && clampedLong.toLong() * estShort.toLong() > MAX_TOTAL_PIXELS) {
                    clampedLong--
                    estShort = ((shortPt * (clampedLong.toDouble() / longPt)).roundToInt())
                        .coerceAtLeast(1)
                }
            }
            return clampedLong
        }

        fun defaultPageFilename(
            page1Based: Int,
            totalPages: Int,
            format: ImageOutputFormat,
        ): String = "page_${padIndex(page1Based, totalPages)}${format.extensionWithDot}"

        private fun padIndex(page1Based: Int, totalPages: Int): String {
            val width = totalPages.coerceAtLeast(1).toString().length.coerceAtLeast(3)
            return page1Based.toString().padStart(width, '0')
        }

        /**
         * Sanitizes an untrusted filename segment and enforces `_1`/`_2` collision safety
         * against [usedNames] (ADR-004).
         */
        fun allocateUniqueFlatFilename(
            rawName: String,
            fallbackBase: String,
            extensionWithDot: String,
            usedNames: MutableSet<String>,
        ): String {
            val ext = if (extensionWithDot.startsWith(".")) extensionWithDot else ".$extensionWithDot"
            var stem = sanitizeFlatSegment(rawName, fallbackBase)
            if (stem.lowercase().endsWith(ext.lowercase())) {
                stem = stem.substring(0, stem.length - ext.length)
            }
            stem = sanitizeFlatSegment(stem, fallbackBase)
            return StorageProvider.resolveUniqueFilename(
                pattern = "{name}",
                baseName = stem,
                extensionWithDot = ext,
                existingNames = usedNames,
            )
        }

        fun sanitizeFlatSegment(raw: String, fallback: String): String =
            StorageProvider.sanitizeSegment(raw, fallback)

        private fun assertValidFlatZipEntryName(entryName: String) {
            if (!StorageProvider.isValidFlatZipEntryName(entryName)) {
                throw IsolatedRenderException(IsolatedRenderErrorKey.PATH_CONTAINMENT_VIOLATION)
            }
        }
    }
}
