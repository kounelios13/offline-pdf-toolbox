package com.offlinepdftoolbox.isolated

import android.app.Service
import android.content.Intent
import android.graphics.Bitmap
import android.os.IBinder
import android.os.ParcelFileDescriptor
import java.io.FileOutputStream

/**
 * `android:isolatedProcess="true"` service hosting native PDFium rendering
 * (V8/JS and XFA disabled) over FD-in / FD-out Binder AIDL (ADR-003).
 *
 * This process has zero filesystem, SAF, or network access. All FDs passed via
 * AIDL MUST be closed inside `.use {}` blocks to ensure 0 leaked FDs across
 * cancellation cycles.
 */
class PdfiumIsolatedRenderService : Service() {

    companion object {
        init {
            System.loadLibrary("pdfium")
            System.loadLibrary("pdfium_isolated_jni")
        }
    }

    private external fun nativeGetPageCount(inFd: Int): Int
    private external fun nativeRenderPageArgb(inFd: Int, pageIndex: Int, maxEdgePx: Int): IntArray?

    private val binder = object : IPdfiumRenderService.Stub() {
        override fun renderPageToFd(
            inputPdfFd: ParcelFileDescriptor,
            outputImageFd: ParcelFileDescriptor,
            pageIndex: Int,
            maxEdgePx: Int,
            outputFormatCode: Int,
            quality: Int,
        ): Int {
            inputPdfFd.use { inFd ->
                outputImageFd.use { outFd ->
                    if (inFd.fd < 0 || outFd.fd < 0 || pageIndex < 0 || maxEdgePx <= 0) {
                        return -1
                    }
                    val rendered = nativeRenderPageArgb(inFd.fd, pageIndex, maxEdgePx) ?: return -2
                    if (rendered.size < 3) return -3
                    val width = rendered[0]
                    val height = rendered[1]
                    if (width <= 0 || height <= 0 || rendered.size != 2 + width * height) {
                        return -4
                    }
                    val bitmap = Bitmap.createBitmap(
                        rendered,
                        2,
                        width,
                        width,
                        height,
                        Bitmap.Config.ARGB_8888,
                    )
                    try {
                        val format = when (outputFormatCode) {
                            1 -> Bitmap.CompressFormat.PNG
                            2 -> Bitmap.CompressFormat.WEBP_LOSSY
                            else -> Bitmap.CompressFormat.JPEG
                        }
                        val clampedQ = quality.coerceIn(10, 100)
                        FileOutputStream(outFd.fileDescriptor).use { stream ->
                            if (!bitmap.compress(format, clampedQ, stream)) {
                                return -5
                            }
                            stream.flush()
                        }
                    } finally {
                        bitmap.recycle()
                    }
                    return 0
                }
            }
        }

        override fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int {
            inputPdfFd.use { inFd ->
                if (inFd.fd < 0) return -1
                return nativeGetPageCount(inFd.fd)
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder = binder
}
