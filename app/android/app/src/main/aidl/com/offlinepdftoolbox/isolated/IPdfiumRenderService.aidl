// FD-in / FD-out AIDL contract for PdfiumIsolatedRenderService (ADR-003).
package com.offlinepdftoolbox.isolated;

import android.os.ParcelFileDescriptor;

interface IPdfiumRenderService {
    /**
     * Renders a single page from read-only [inputPdfFd] into [outputImageFd].
     * Returns 0 on success, or a negative error code.
     */
    int renderPageToFd(
        in ParcelFileDescriptor inputPdfFd,
        in ParcelFileDescriptor outputImageFd,
        int pageIndex,
        int maxEdgePx,
        int outputFormatCode,
        int quality
    );

    /**
     * Queries page count for an already-authorized read-only PDF descriptor.
     */
    int getPageCount(in ParcelFileDescriptor inputPdfFd);
}
