package com.offlinepdftoolbox.rust

/**
 * Direct Kotlin-to-Rust JNI bridge wrapping `pdf_oxide` (`libpdf_poc_rust.so`)
 * for Wave-1 benchmarking against headless `FlutterEngineGroup` (ADR-003).
 */
object PdfOxideJniBridge {
    init {
        System.loadLibrary("pdf_poc_rust")
    }

    /**
     * Compresses [inputPath] to [outputPath] via `pdf_oxide::reduce_images` and
     * full non-incremental GC rewrite. Returns output byte count, or < 0 on error.
     */
    external fun nativeCompressPdf(
        inputPath: String,
        outputPath: String,
        targetPpi: Int,
        jpegQuality: Int,
        allowLossy: Boolean,
    ): Long
}
