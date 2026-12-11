package com.offlinepdftoolbox.rust

/**
 * Direct Kotlin-to-Rust JNI bridge wrapping `pdf_oxide` (`libpdf_poc_rust.so`)
 * for Wave-1 benchmarking and Phase-2 production operations (ADR-003, ADR-005).
 */
object PdfOxideJniBridge {
    init {
        System.loadLibrary("pdf_poc_rust")
    }

    /**
     * Compresses [inputPath] to [outputPath] via `pdf_oxide::reduce_images` and
     * full non-incremental GC rewrite. Returns output byte count, or < 0 on error.
     */
    fun nativeCompressPdf(
        inputPath: String,
        outputPath: String,
        targetPpi: Int,
        jpegQuality: Int,
        allowLossy: Boolean,
    ): Long = nativeCompressPdfEx(
        inputPath = inputPath,
        outputPath = outputPath,
        targetPpi = targetPpi,
        jpegQuality = jpegQuality,
        allowLossy = allowLossy,
        stripMetadata = false,
    )

    /**
     * Compresses [inputPath] to [outputPath] with optional full non-incremental
     * metadata GC scrub ([stripMetadata]). Returns output byte count, or < 0 on error.
     */
    external fun nativeCompressPdfEx(
        inputPath: String,
        outputPath: String,
        targetPpi: Int,
        jpegQuality: Int,
        allowLossy: Boolean,
        stripMetadata: Boolean,
    ): Long

    /**
     * Allocates a native cooperative cancellation token handle for `WithCancel` JNI calls.
     * Caller MUST destroy the returned handle via [nativeDestroyCancelToken].
     */
    external fun nativeCreateCancelToken(): Long

    /**
     * Signals an active native cancellation token created by [nativeCreateCancelToken].
     */
    external fun nativeCancelToken(tokenHandle: Long)

    /**
     * Releases a native cancellation token previously created by [nativeCreateCancelToken].
     */
    external fun nativeDestroyCancelToken(tokenHandle: Long)

    /**
     * Compresses [inputPath] to [outputPath] with cooperative cancellation via [cancelHandle].
     * Returns output byte count, `-5L` when cancelled, or `< 0L` on error.
     */
    external fun nativeCompressPdfWithCancel(
        inputPath: String,
        outputPath: String,
        targetPpi: Int,
        jpegQuality: Int,
        allowLossy: Boolean,
        stripMetadata: Boolean,
        cancelHandle: Long,
    ): Long

    /**
     * Converts [imagePaths] (JPEG/PNG/WebP verified by magic bytes) into a multi-page
     * PDF at [outputPath].
     *
     * @param targetDpi Fit Image target DPI (`72..=600`, default `150`).
     * @param jpegQuality Re-encoded JPEG quality (`10..=100`).
     * @param stripMetadata When true, omits `/Info` and `/Metadata` from output PDF.
     * @return Output byte count on success, or negative error code:
     *   `-1` = invalid arguments,
     *   `-2` = unsupported or spoofed image format (e.g. TIFF/BMP),
     *   `-3` = pixel-bomb or 8,192 px edge / 50 MP limit exceeded,
     *   `-4` = I/O or PDF write error,
     *   `-5` = cancelled.
     */
    external fun nativeImagesToPdf(
        imagePaths: Array<String>,
        outputPath: String,
        targetDpi: Int,
        jpegQuality: Int,
        stripMetadata: Boolean,
    ): Long

    /**
     * Converts [imagePaths] into a multi-page PDF at [outputPath] with cooperative cancellation
     * via [cancelHandle]. Returns output byte count, `-5L` when cancelled, or `< 0L` on error.
     */
    external fun nativeImagesToPdfWithCancel(
        imagePaths: Array<String>,
        outputPath: String,
        targetDpi: Int,
        jpegQuality: Int,
        stripMetadata: Boolean,
        cancelHandle: Long,
    ): Long
}
