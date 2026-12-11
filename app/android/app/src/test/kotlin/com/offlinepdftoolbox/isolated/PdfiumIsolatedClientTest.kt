package com.offlinepdftoolbox.isolated

import android.content.ComponentName
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.ServiceConnection
import android.os.Binder
import android.os.IBinder
import android.os.ParcelFileDescriptor
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.ZipFile
import kotlin.math.ceil
import kotlin.math.roundToInt
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * JVM unit tests for [PdfiumIsolatedClient] and [PdfToImagesProcessor] exercising
 * FD open/close lifecycle, bounded LRU thumbnail caching, ZIP/directory export,
 * flat ZipEntry sanitization, cooperative cancellation, and DPI/maxEdgePx bounds
 * without requiring Android Binder.
 */
class PdfiumIsolatedClientTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private class TrackingParcelFileDescriptor(
        val backingFile: File,
        val mode: Int,
    ) : ParcelFileDescriptor(null) {
        var isClosed: Boolean = false
            private set

        override fun close() {
            isClosed = true
        }
    }

    private class TrackingFdOpener : ParcelFdOpener {
        val opened = mutableListOf<TrackingParcelFileDescriptor>()

        override fun open(file: File, mode: Int): ParcelFileDescriptor {
            val fd = TrackingParcelFileDescriptor(file, mode)
            opened.add(fd)
            return fd
        }

        fun assertAllClosed() {
            assertTrue("Expected at least one opened FD", opened.isNotEmpty())
            opened.forEachIndexed { idx, fd ->
                assertTrue("FD #$idx (${fd.backingFile.name}) leaked open", fd.isClosed)
            }
        }
    }

    private class FakeRenderBackend(
        private val pageCount: Int = 5,
        private val failOnPage: Int? = null,
        private val onRender: ((pageIndex: Int, maxEdgePx: Int, formatCode: Int, quality: Int) -> ByteArray)? = null,
    ) : RenderBackend {
        var getPageCountCalls = 0
        var renderCalls = 0
        var forceKillCalls = 0
        var closeCalls = 0
        val recordedCalls = mutableListOf<RenderCall>()

        data class RenderCall(
            val pageIndex: Int,
            val maxEdgePx: Int,
            val formatCode: Int,
            val quality: Int,
        )

        override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int {
            getPageCountCalls++
            val tracked = inputPdfFd as TrackingParcelFileDescriptor
            assertFalse("Input FD must be open during getPageCount", tracked.isClosed)
            assertEquals(ParcelFileDescriptor.MODE_READ_ONLY, tracked.mode)
            return pageCount
        }

        override suspend fun renderPageToFd(
            inputPdfFd: ParcelFileDescriptor,
            outputImageFd: ParcelFileDescriptor,
            pageIndex: Int,
            maxEdgePx: Int,
            outputFormatCode: Int,
            quality: Int,
        ): Int {
            renderCalls++
            recordedCalls.add(RenderCall(pageIndex, maxEdgePx, outputFormatCode, quality))
            val inTracked = inputPdfFd as TrackingParcelFileDescriptor
            val outTracked = outputImageFd as TrackingParcelFileDescriptor
            assertFalse("Input FD must be open during render", inTracked.isClosed)
            assertFalse("Output FD must be open during render", outTracked.isClosed)

            if (failOnPage == pageIndex) {
                return -2
            }
            val payload = onRender?.invoke(pageIndex, maxEdgePx, outputFormatCode, quality)
                ?: minimalPngBytes(width = 120, height = 160, extraPadBytes = 0)
            outTracked.backingFile.writeBytes(payload)
            return 0
        }

        override fun forceUnbindAndKillOnCancel() {
            forceKillCalls++
        }

        override fun close() {
            closeCalls++
        }
    }

    @Test
    fun getPageCountOpensAndClosesReadOnlyFd() = runBlocking {
        val pdfFile = tempFolder.newFile("sample.pdf").apply { writeText("%PDF-1.7\n") }
        val fdOpener = TrackingFdOpener()
        val backend = FakeRenderBackend(pageCount = 7)
        val client = PdfiumIsolatedClient(backend = backend, fdOpener = fdOpener)

        val count = client.getPageCount(pdfFile)
        assertEquals(7, count)
        assertEquals(1, backend.getPageCountCalls)
        fdOpener.assertAllClosed()

        client.close()
        assertEquals(1, backend.closeCalls)
    }

    @Test
    fun thumbnailCacheHitAndLruEvictionRespectBudget() = runBlocking {
        val pdfFile = tempFolder.newFile("doc.pdf").apply { writeText("%PDF-1.7\n") }
        val cacheDir = tempFolder.newFolder("cache")
        val fdOpener = TrackingFdOpener()
        var nowMs = 1_000L
        // Each minimal PNG with 40 pad bytes is ~73 bytes; cap at 160 bytes holds 2 entries.
        val payload = minimalPngBytes(width = 96, height = 128, extraPadBytes = 40)
        val backend = FakeRenderBackend(onRender = { _, _, _, _ -> payload })
        val client = PdfiumIsolatedClient(
            backend = backend,
            fdOpener = fdOpener,
            maxCacheBytes = (payload.size * 2L) + 10L,
            clock = {
                nowMs += 1_000L
                nowMs
            },
        )

        val res0 = client.renderThumbnailToFile(pdfFile, cacheDir, "sess-1", pageIndex = 0, maxEdgePx = 256)
        assertEquals(96L, res0.widthPx)
        assertEquals(128L, res0.heightPx)
        assertTrue(res0.filePath.endsWith("/thumbs/sess-1/p_0_256.jpg") ||
            res0.filePath.endsWith("${File.separator}thumbs${File.separator}sess-1${File.separator}p_0_256.jpg"))
        assertTrue(File(res0.filePath).exists())
        assertEquals(1, backend.renderCalls)

        val res1 = client.renderThumbnailToFile(pdfFile, cacheDir, "sess-1", pageIndex = 1, maxEdgePx = 256)
        assertEquals(2, backend.renderCalls)

        // Cache hit on page 0 refreshes its LRU timestamp and skips backend rendering.
        val res0Hit = client.renderThumbnailToFile(pdfFile, cacheDir, "sess-1", pageIndex = 0, maxEdgePx = 256)
        assertEquals(res0.filePath, res0Hit.filePath)
        assertEquals(2, backend.renderCalls)

        // Rendering page 2 exceeds budget; page 1 (oldest LRU) must be evicted, keeping 0 and 2.
        val res2 = client.renderThumbnailToFile(pdfFile, cacheDir, "sess-1", pageIndex = 2, maxEdgePx = 256)
        assertEquals(3, backend.renderCalls)

        assertTrue("Most recently hit page 0 should remain cached", File(res0.filePath).exists())
        assertFalse("Least recently used page 1 should be evicted", File(res1.filePath).exists())
        assertTrue("Newly rendered page 2 should be cached", File(res2.filePath).exists())

        val totalCachedBytes = File(cacheDir, PdfiumIsolatedClient.THUMBS_DIR_NAME)
            .walkTopDown()
            .filter { it.isFile }
            .sumOf { it.length() }
        assertTrue("Cache exceeded budget: $totalCachedBytes", totalCachedBytes <= (payload.size * 2L) + 10L)
        fdOpener.assertAllClosed()
    }

    @Test
    fun thumbnailRenderFailureCleansTempAndClosesAllFds() = runBlocking {
        val pdfFile = tempFolder.newFile("broken.pdf").apply { writeText("%PDF-1.7\n") }
        val cacheDir = tempFolder.newFolder("cache_fail")
        val fdOpener = TrackingFdOpener()
        val backend = FakeRenderBackend(failOnPage = 0)
        val client = PdfiumIsolatedClient(backend = backend, fdOpener = fdOpener)

        try {
            client.renderThumbnailToFile(pdfFile, cacheDir, "sess", pageIndex = 0, maxEdgePx = 256)
            fail("Expected IsolatedRenderException")
        } catch (ex: IsolatedRenderException) {
            assertEquals(IsolatedRenderErrorKey.RENDER_FAILED, ex.errorKey)
        }

        fdOpener.assertAllClosed()
        val leftoverFiles = File(cacheDir, PdfiumIsolatedClient.THUMBS_DIR_NAME)
            .walkTopDown()
            .filter { it.isFile }
            .toList()
        assertTrue("Expected zero cached/temp files on failure", leftoverFiles.isEmpty())
    }

    @Test
    fun zipArchiveModeStreamsSanitizedFlatEntriesAndDeletesTemps() = runBlocking {
        val pdfFile = tempFolder.newFile("input.pdf").apply { writeText("%PDF-1.7\n") }
        val stagingDir = tempFolder.newFolder("staging")
        val tempDir = tempFolder.newFolder("page_tmp")
        val outZip = File(stagingDir, "export.zip")
        val fdOpener = TrackingFdOpener()
        val backend = FakeRenderBackend(pageCount = 3)
        val processor = PdfToImagesProcessor(backend = backend, fdOpener = fdOpener)

        val progress = mutableListOf<Pair<Int, Int>>()
        val result = processor.export(
            inputPdfFile = pdfFile,
            outputTarget = outZip,
            options = PdfToImagesOptions(
                format = ImageOutputFormat.PNG,
                preset = ImageQualityPreset.HIGH,
                packaging = ImagePackagingMode.ZIP_ARCHIVE,
            ),
            tempDir = tempDir,
            filenameForPage = { page1Based, _ ->
                if (page1Based == 1) "../../evil\u202E/slide.png" else "slide.png"
            },
            onProgress = { done, total -> progress.add(done to total) },
        )

        assertEquals(listOf(outZip), result.outputFiles)
        assertTrue(outZip.exists())
        assertEquals(3, result.totalPages)
        assertEquals(300, result.effectiveDpi)
        assertEquals(92, result.effectiveQuality)
        assertEquals(listOf(1 to 3, 2 to 3, 3 to 3), progress)
        assertTrue("Single-page temp files must be deleted immediately", tempDir.listFiles()?.isEmpty() == true)
        fdOpener.assertAllClosed()

        backend.recordedCalls.forEach { call ->
            assertEquals(ImageOutputFormat.PNG.formatCode, call.formatCode)
            assertEquals(92, call.quality)
        }

        ZipFile(outZip).use { zip ->
            val names = zip.entries().toList().map { it.name }
            assertEquals(3, names.size)
            names.forEach { entryName ->
                assertFalse("ZipEntry must not contain '/': $entryName", entryName.contains('/'))
                assertFalse("ZipEntry must not contain '\\': $entryName", entryName.contains('\\'))
                assertFalse("ZipEntry must not contain '..': $entryName", entryName.contains(".."))
                assertFalse("ZipEntry must not contain BiDi override", entryName.contains('\u202E'))
            }
            assertEquals(listOf("____evil_slide.png", "slide.png", "slide_1.png"), names)
        }
    }

    @Test
    fun stagedDirectoryModeHandlesCollisionsAndFormatCodes() = runBlocking {
        val pdfFile = tempFolder.newFile("multi.pdf").apply { writeText("%PDF-1.7\n") }
        val outDir = tempFolder.newFolder("staged_out")
        File(outDir, "page.webp").writeText("preexisting")
        val fdOpener = TrackingFdOpener()
        val backend = FakeRenderBackend(pageCount = 3)
        val processor = PdfToImagesProcessor(backend = backend, fdOpener = fdOpener)

        val result = processor.export(
            inputPdfFile = pdfFile,
            outputTarget = outDir,
            options = PdfToImagesOptions(
                format = ImageOutputFormat.WEBP,
                preset = ImageQualityPreset.LOW,
                packaging = ImagePackagingMode.STAGED_DIRECTORY,
            ),
            filenameForPage = { _, _ -> "page.webp" },
        )

        assertEquals(96, result.effectiveDpi)
        assertEquals(60, result.effectiveQuality)
        assertEquals(listOf("page_1.webp", "page_2.webp", "page_3.webp"), result.outputFiles.map { it.name })
        result.outputFiles.forEach { file -> assertTrue(file.exists() && file.length() > 0L) }
        assertTrue("Preexisting file must not be overwritten", File(outDir, "page.webp").readText() == "preexisting")
        backend.recordedCalls.forEach { call ->
            assertEquals(ImageOutputFormat.WEBP.formatCode, call.formatCode)
            assertEquals(60, call.quality)
        }
        fdOpener.assertAllClosed()
    }

    @Test
    fun cancelLoopPreservesZeroFdDriftAndWatchdogLatencySla() = runBlocking {
        val pdfFile = tempFolder.newFile("cancel_loop.pdf").apply { writeText("%PDF-1.7\n") }
        val iterations = 20
        val fdOpener = TrackingFdOpener()
        val latenciesMs = ArrayList<Long>(iterations)
        val beforeProcFds = countOpenProcessFds()

        for (i in 0 until iterations) {
            val iterDir = tempFolder.newFolder("cancel_iter_$i")
            val isZip = (i % 2 == 0)
            val target = if (isZip) File(iterDir, "aborted_$i.zip") else iterDir
            val wedgeSignal = CompletableDeferred<Unit>()
            val renderStarted = CountDownLatch(1)

            val wedgedBackend = object : RenderBackend {
                var renderCalls = 0
                var forceKillCalls = 0

                override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int = 5

                override suspend fun renderPageToFd(
                    inputPdfFd: ParcelFileDescriptor,
                    outputImageFd: ParcelFileDescriptor,
                    pageIndex: Int,
                    maxEdgePx: Int,
                    outputFormatCode: Int,
                    quality: Int,
                ): Int {
                    renderCalls++
                    if (pageIndex == 0) {
                        val outTracked = outputImageFd as TrackingParcelFileDescriptor
                        outTracked.backingFile.writeBytes(minimalPngBytes(120, 160, 0))
                        return 0
                    }
                    renderStarted.countDown()
                    wedgeSignal.await()
                    return -1
                }

                override fun forceUnbindAndKillOnCancel() {
                    forceKillCalls++
                    wedgeSignal.complete(Unit)
                }

                override fun close() = Unit
            }

            val processor = PdfToImagesProcessor(backend = wedgedBackend, fdOpener = fdOpener)
            val cancelled = AtomicBoolean(false)
            var cancelRequestedAtNs = 0L

            val job = launch(Dispatchers.Default) {
                try {
                    processor.export(
                        inputPdfFile = pdfFile,
                        outputTarget = target,
                        options = PdfToImagesOptions(
                            packaging = if (isZip) {
                                ImagePackagingMode.ZIP_ARCHIVE
                            } else {
                                ImagePackagingMode.STAGED_DIRECTORY
                            },
                        ),
                        isCancelled = { cancelled.get() },
                    )
                    fail("Expected CancellationException on iteration $i")
                } catch (_: CancellationException) {
                    // expected
                }
            }

            assertTrue("Wedged render did not start on iter $i", renderStarted.await(2, TimeUnit.SECONDS))
            cancelRequestedAtNs = System.nanoTime()
            cancelled.set(true)
            job.cancel()
            job.join()
            val elapsedMs = (System.nanoTime() - cancelRequestedAtNs) / 1_000_000L
            latenciesMs.add(elapsedMs)

            assertTrue("Expected forceUnbindAndKillOnCancel on iter $i", wedgedBackend.forceKillCalls >= 1)
            assertTrue("Leftover files on iter $i", iterDir.listFiles()?.isEmpty() == true)
        }

        fdOpener.assertAllClosed()
        val afterProcFds = countOpenProcessFds()
        if (beforeProcFds >= 0 && afterProcFds >= 0) {
            val drift = afterProcFds - beforeProcFds
            assertTrue("Process FD drift exceeded +2: before=$beforeProcFds after=$afterProcFds", drift <= 2)
        }

        val sorted = latenciesMs.sorted()
        val p95Index = (ceil(sorted.size * 0.95).toInt() - 1).coerceIn(0, sorted.lastIndex)
        val p95Ms = sorted[p95Index]
        val maxMs = sorted.last()
        assertTrue("Cancel p95 latency ${p95Ms}ms exceeded 3000ms SLA", p95Ms <= 3_000L)
        assertTrue("Cancel max latency ${maxMs}ms exceeded 5000ms SLA", maxMs <= 5_000L)
    }

    @Test
    fun binderRenderBackendUnbindsOnDeathAndUnblocksBindCancellation() = runBlocking {
        // 1. onBindingDied must unbind the dead connection and fail pending bind with SERVICE_DISCONNECTED.
        val capturedConnections = CopyOnWriteArrayList<ServiceConnection>()
        val unboundConnections = CopyOnWriteArrayList<ServiceConnection>()
        val fakeCtx = object : ContextWrapper(null) {
            override fun getApplicationContext(): Context = this

            override fun bindService(service: Intent, conn: ServiceConnection, flags: Int): Boolean {
                capturedConnections.add(conn)
                return true
            }

            override fun unbindService(conn: ServiceConnection) {
                unboundConnections.add(conn)
            }
        }

        val deathBackend = BinderRenderBackend(fakeCtx, bindTimeoutMs = 5_000L)
        val dummyPdf = tempFolder.newFile("death.pdf").apply { writeText("%PDF-1.7\n") }
        val dummyFd = TrackingParcelFileDescriptor(dummyPdf, ParcelFileDescriptor.MODE_READ_ONLY)

        val deathResult = CompletableDeferred<Throwable?>()
        val deathJob = launch(Dispatchers.Default) {
            try {
                deathBackend.getPageCount(dummyFd)
                deathResult.complete(null)
            } catch (t: Throwable) {
                deathResult.complete(t)
            }
        }

        val deadline = System.currentTimeMillis() + 2_000L
        while (capturedConnections.isEmpty() && System.currentTimeMillis() < deadline) {
            Thread.sleep(10L)
        }
        assertEquals(1, capturedConnections.size)
        val deadConn = capturedConnections.single()
        deadConn.onBindingDied(ComponentName("com.offlinepdftoolbox", "PdfiumIsolatedRenderService"))
        deathJob.join()

        val thrownOnDeath = deathResult.await()
        assertTrue(thrownOnDeath is IsolatedRenderException)
        assertEquals(
            IsolatedRenderErrorKey.SERVICE_DISCONNECTED,
            (thrownOnDeath as IsolatedRenderException).errorKey,
        )
        assertTrue("onBindingDied must call unbindService", unboundConnections.contains(deadConn))

        // 2. forceUnbindAndKillOnCancel while bindService is pending must unblock immediately (no 10s stall).
        capturedConnections.clear()
        unboundConnections.clear()
        val cancelBackend = BinderRenderBackend(fakeCtx, bindTimeoutMs = 10_000L)
        val cancelResult = CompletableDeferred<Throwable?>()
        val cancelJob = launch(Dispatchers.Default) {
            try {
                cancelBackend.getPageCount(dummyFd)
                cancelResult.complete(null)
            } catch (t: Throwable) {
                cancelResult.complete(t)
            }
        }

        val bindDeadline = System.currentTimeMillis() + 2_000L
        while (capturedConnections.isEmpty() && System.currentTimeMillis() < bindDeadline) {
            Thread.sleep(10L)
        }
        assertEquals(1, capturedConnections.size)
        val startNs = System.nanoTime()
        cancelBackend.forceUnbindAndKillOnCancel()
        cancelJob.join()
        val cancelElapsedMs = (System.nanoTime() - startNs) / 1_000_000L

        val thrownOnCancel = cancelResult.await()
        assertTrue("Expected CancellationException, got $thrownOnCancel", thrownOnCancel is CancellationException)
        assertTrue("Bind cancellation stalled: ${cancelElapsedMs}ms", cancelElapsedMs < 2_000L)
        assertTrue("Pending bind must be unbound on cancel", unboundConnections.contains(capturedConnections.single()))
    }

    @Test
    fun readImageBoundsParsesWebpVp8Vp8lAndVp8xHeaders() {
        val vp8File = tempFolder.newFile("lossy.webp").apply {
            writeBytes(minimalWebpVp8Bytes(width = 640, height = 480))
        }
        assertEquals(640 to 480, PdfiumIsolatedClient.readImageBounds(vp8File))

        val vp8lFile = tempFolder.newFile("lossless.webp").apply {
            writeBytes(minimalWebpVp8lBytes(width = 1920, height = 1080))
        }
        assertEquals(1920 to 1080, PdfiumIsolatedClient.readImageBounds(vp8lFile))

        val vp8xFile = tempFolder.newFile("extended.webp").apply {
            writeBytes(minimalWebpVp8xBytes(width = 4096, height = 2160))
        }
        assertEquals(4096 to 2160, PdfiumIsolatedClient.readImageBounds(vp8xFile))

        val truncatedWebp = tempFolder.newFile("bad.webp").apply {
            writeBytes("RIFF\u0004\u0000\u0000\u0000WEBP".toByteArray(Charsets.US_ASCII))
        }
        assertEquals(0 to 0, PdfiumIsolatedClient.readImageBounds(truncatedWebp))
    }

    @Test
    fun dpiAndMaxEdgePxRespect8192And50MpBounds() = runBlocking {
        // Giant rectangular page (2000 x 1000 pt) at 600 DPI -> unclamped 16,667 px, clamped to 8,192 px.
        val rectEdge = PdfToImagesProcessor.computeMaxEdgePx(
            dpi = 600,
            pageWidthPt = 2000.0,
            pageHeightPt = 1000.0,
        )
        assertEquals(8_192, rectEdge)

        // Giant square page (1200 x 1200 pt) at 600 DPI -> 8,192 x 8,192 = 67.1 MP > 50 MP,
        // so edge must scale down to <= 7,071 px so total pixels <= 50,000,000.
        val squareEdge = PdfToImagesProcessor.computeMaxEdgePx(
            dpi = 600,
            pageWidthPt = 1200.0,
            pageHeightPt = 1200.0,
        )
        assertTrue("Square edge must be <= 7071 for 50 MP cap: $squareEdge", squareEdge <= 7071)
        assertTrue(squareEdge.toLong() * squareEdge.toLong() <= PdfToImagesProcessor.MAX_TOTAL_PIXELS)

        // Standard A4 @ 150 DPI = round(841.89 * 150 / 72) = 1754 px.
        val a4MedEdge = PdfToImagesProcessor.computeMaxEdgePx(dpi = 150)
        assertEquals((841.89 * 150.0 / 72.0).roundToInt(), a4MedEdge)

        // Out-of-range Custom DPI & Quality reject with typed localization keys (no English prose).
        val pdfFile = tempFolder.newFile("bounds.pdf").apply { writeText("%PDF-1.7\n") }
        val outDir = tempFolder.newFolder("bounds_out")
        val processor = PdfToImagesProcessor(FakeRenderBackend(pageCount = 1), TrackingFdOpener())

        try {
            processor.export(
                inputPdfFile = pdfFile,
                outputTarget = outDir,
                options = PdfToImagesOptions(
                    preset = ImageQualityPreset.CUSTOM,
                    customDpi = 601,
                    customQuality = 80,
                    packaging = ImagePackagingMode.STAGED_DIRECTORY,
                ),
            )
            fail("Expected INVALID_CUSTOM_DPI")
        } catch (ex: IsolatedRenderException) {
            assertEquals(IsolatedRenderErrorKey.INVALID_CUSTOM_DPI, ex.errorKey)
        }

        try {
            processor.export(
                inputPdfFile = pdfFile,
                outputTarget = outDir,
                options = PdfToImagesOptions(
                    preset = ImageQualityPreset.CUSTOM,
                    customDpi = 300,
                    customQuality = 5,
                    packaging = ImagePackagingMode.STAGED_DIRECTORY,
                ),
            )
            fail("Expected INVALID_CUSTOM_QUALITY")
        } catch (ex: IsolatedRenderException) {
            assertEquals(IsolatedRenderErrorKey.INVALID_CUSTOM_QUALITY, ex.errorKey)
        }

        // Non-finite page dimensions fall back safely instead of propagating NaN/Infinity.
        assertEquals(
            (PdfToImagesProcessor.DEFAULT_A4_HEIGHT_PT * 150.0 / 72.0).roundToInt(),
            PdfToImagesProcessor.computeMaxEdgePx(150, Double.NaN, Double.POSITIVE_INFINITY),
        )
    }

    @Test
    fun thumbnailRenderRejectsCorruptZeroBoundsWithoutCaching() = runBlocking {
        val pdfFile = tempFolder.newFile("corrupt_thumb.pdf").apply { writeText("%PDF-1.7\n") }
        val cacheDir = tempFolder.newFolder("cache_corrupt")
        val fdOpener = TrackingFdOpener()
        val backend = FakeRenderBackend(onRender = { _, _, _, _ -> byteArrayOf(1, 2, 3, 4) })
        val client = PdfiumIsolatedClient(
            backend = backend,
            fdOpener = fdOpener,
            imageBoundsReader = { 0 to 0 },
        )

        try {
            client.renderThumbnailToFile(pdfFile, cacheDir, "sess", pageIndex = 0, maxEdgePx = 256)
            fail("Expected RENDER_FAILED on corrupt 0x0 thumbnail")
        } catch (ex: IsolatedRenderException) {
            assertEquals(IsolatedRenderErrorKey.RENDER_FAILED, ex.errorKey)
        }

        fdOpener.assertAllClosed()
        val cachedFiles = File(cacheDir, PdfiumIsolatedClient.THUMBS_DIR_NAME)
            .walkTopDown()
            .filter { it.isFile }
            .toList()
        assertTrue("Corrupt thumbnail must not remain cached", cachedFiles.isEmpty())
    }

    @Test
    fun binderRenderBackendRefCountsCloseAcrossMultipleClients() = runBlocking {
        val boundConnections = CopyOnWriteArrayList<ServiceConnection>()
        val unboundConnections = CopyOnWriteArrayList<ServiceConnection>()
        val sharedCtx = object : ContextWrapper(null) {
            override fun getApplicationContext(): Context = this

            override fun bindService(service: Intent, conn: ServiceConnection, flags: Int): Boolean {
                boundConnections.add(conn)
                return true
            }

            override fun unbindService(conn: ServiceConnection) {
                unboundConnections.add(conn)
            }
        }

        val stubBinder: IBinder = object : IPdfiumRenderService.Stub() {
            // JVM unit tests use a stubbed android.jar where Binder.attachInterface is a
            // no-op, so asInterface() would wrap this in a non-functional Proxy. Return
            // ourselves directly so the in-process stub is used.
            override fun queryLocalInterface(descriptor: String): android.os.IInterface = this
            override fun isBinderAlive(): Boolean = true

            override fun renderPageToFd(
                inputPdfFd: ParcelFileDescriptor,
                outputImageFd: ParcelFileDescriptor,
                pageIndex: Int,
                maxEdgePx: Int,
                outputFormatCode: Int,
                quality: Int,
            ): Int = 0

            override fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int = 4
        }

        val client1 = BinderRenderBackend(sharedCtx, bindTimeoutMs = 5_000L)
        val client2 = BinderRenderBackend(sharedCtx, bindTimeoutMs = 5_000L)
        val dummyPdf = tempFolder.newFile("shared_bind.pdf").apply { writeText("%PDF-1.7\n") }
        val dummyFd = TrackingParcelFileDescriptor(dummyPdf, ParcelFileDescriptor.MODE_READ_ONLY)

        val job1 = launch(Dispatchers.Default) {
            assertEquals(4, client1.getPageCount(dummyFd))
        }
        val deadline = System.currentTimeMillis() + 2_000L
        while (boundConnections.isEmpty() && System.currentTimeMillis() < deadline) {
            Thread.sleep(10L)
        }
        assertEquals(1, boundConnections.size)
        val conn = boundConnections.single()
        conn.onServiceConnected(
            ComponentName("com.offlinepdftoolbox", "PdfiumIsolatedRenderService"),
            stubBinder,
        )
        job1.join()

        // Second client reuses the live shared binding.
        assertEquals(4, client2.getPageCount(dummyFd))
        assertEquals(1, boundConnections.size)

        // Closing client1 must NOT unbind while client2 is active.
        client1.close()
        assertTrue("Closing client1 must not unbind active client2", unboundConnections.isEmpty())
        assertEquals(4, client2.getPageCount(dummyFd))

        // Closing the final active client unbinds the shared connection.
        client2.close()
        assertEquals(listOf(conn), unboundConnections)
    }

    private companion object {
        fun minimalPngBytes(width: Int, height: Int, extraPadBytes: Int): ByteArray {
            val out = ByteArrayOutputStream()
            // 8-byte PNG signature
            out.write(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A))
            // IHDR length (13) + type ("IHDR") + 13-byte payload
            out.write(ByteBuffer.allocate(4).putInt(13).array())
            out.write("IHDR".toByteArray(Charsets.US_ASCII))
            out.write(ByteBuffer.allocate(4).putInt(width).array())
            out.write(ByteBuffer.allocate(4).putInt(height).array())
            out.write(byteArrayOf(8, 2, 0, 0, 0))
            out.write(ByteArray(4)) // placeholder CRC
            if (extraPadBytes > 0) {
                out.write(ByteArray(extraPadBytes))
            }
            return out.toByteArray()
        }

        fun countOpenProcessFds(): Int {
            val fdDir = File("/proc/self/fd")
            return if (fdDir.isDirectory) fdDir.listFiles()?.size ?: -1 else -1
        }

        fun wrapRiffWebp(chunkFourCc: String, payload: ByteArray): ByteArray {
            val out = ByteArrayOutputStream()
            val riffPayloadSize = 4 + 8 + payload.size + (payload.size and 1)
            out.write("RIFF".toByteArray(Charsets.US_ASCII))
            out.write(leInt32(riffPayloadSize))
            out.write("WEBP".toByteArray(Charsets.US_ASCII))
            out.write(chunkFourCc.toByteArray(Charsets.US_ASCII))
            out.write(leInt32(payload.size))
            out.write(payload)
            if ((payload.size and 1) != 0) {
                out.write(0)
            }
            return out.toByteArray()
        }

        fun minimalWebpVp8Bytes(width: Int, height: Int): ByteArray {
            val payload = ByteArray(10)
            // Keyframe tag (bit 0 == 0), start code 0x9D 0x01 0x2A
            payload[0] = 0x10
            payload[3] = 0x9D.toByte()
            payload[4] = 0x01
            payload[5] = 0x2A
            payload[6] = (width and 0xFF).toByte()
            payload[7] = ((width ushr 8) and 0x3F).toByte()
            payload[8] = (height and 0xFF).toByte()
            payload[9] = ((height ushr 8) and 0x3F).toByte()
            return wrapRiffWebp("VP8 ", payload)
        }

        fun minimalWebpVp8lBytes(width: Int, height: Int): ByteArray {
            val wMinus1 = width - 1
            val hMinus1 = height - 1
            val bits = (wMinus1 and 0x3FFF) or ((hMinus1 and 0x3FFF) shl 14)
            val payload = ByteArray(5)
            payload[0] = 0x2F
            payload[1] = (bits and 0xFF).toByte()
            payload[2] = ((bits ushr 8) and 0xFF).toByte()
            payload[3] = ((bits ushr 16) and 0xFF).toByte()
            payload[4] = ((bits ushr 24) and 0xFF).toByte()
            return wrapRiffWebp("VP8L", payload)
        }

        fun minimalWebpVp8xBytes(width: Int, height: Int): ByteArray {
            val wMinus1 = width - 1
            val hMinus1 = height - 1
            val payload = ByteArray(10)
            payload[4] = (wMinus1 and 0xFF).toByte()
            payload[5] = ((wMinus1 ushr 8) and 0xFF).toByte()
            payload[6] = ((wMinus1 ushr 16) and 0xFF).toByte()
            payload[7] = (hMinus1 and 0xFF).toByte()
            payload[8] = ((hMinus1 ushr 8) and 0xFF).toByte()
            payload[9] = ((hMinus1 ushr 16) and 0xFF).toByte()
            return wrapRiffWebp("VP8X", payload)
        }

        private fun leInt32(value: Int): ByteArray = byteArrayOf(
            (value and 0xFF).toByte(),
            ((value ushr 8) and 0xFF).toByte(),
            ((value ushr 16) and 0xFF).toByte(),
            ((value ushr 24) and 0xFF).toByte(),
        )
    }
}
