package com.offlinepdftoolbox.isolated

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.graphics.BitmapFactory
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.RemoteException
import com.offlinepdftoolbox.bridge.ThumbnailResultDto
import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.util.Collections
import java.util.IdentityHashMap
import java.util.UUID
import java.util.WeakHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Typed localization keys emitted by the isolated PDFium client and image exporter.
 * Callers map these keys + [IsolatedRenderException.errorArgs] to `.arb` / `strings.xml`.
 */
enum class IsolatedRenderErrorKey(val key: String) {
    BIND_FAILED("isolatedRenderBindFailed"),
    BIND_TIMEOUT("isolatedRenderBindTimeout"),
    SERVICE_DISCONNECTED("isolatedRenderServiceDisconnected"),
    INVALID_INPUT_FILE("isolatedRenderInvalidInputFile"),
    INVALID_PAGE_INDEX("isolatedRenderInvalidPageIndex"),
    INVALID_MAX_EDGE("isolatedRenderInvalidMaxEdge"),
    INVALID_CUSTOM_DPI("isolatedRenderInvalidCustomDpi"),
    INVALID_CUSTOM_QUALITY("isolatedRenderInvalidCustomQuality"),
    RENDER_FAILED("isolatedRenderPageFailed"),
    INVALID_OR_EMPTY_PDF("isolatedRenderInvalidOrEmptyPdf"),
    PATH_CONTAINMENT_VIOLATION("isolatedRenderPathContainmentViolation"),
}

/**
 * Typed, secret-free exception emitted by [PdfiumIsolatedClient] and [PdfToImagesProcessor].
 * Never carries raw filenames, URIs, or hardcoded English user-facing prose.
 */
class IsolatedRenderException(
    val errorKey: IsolatedRenderErrorKey,
    val errorArgs: Map<String, String> = emptyMap(),
    cause: Throwable? = null,
) : Exception(errorKey.key, cause)

/**
 * Abstraction over [PdfiumIsolatedRenderService] Binder IPC so unit tests can exercise
 * cancellation, watchdog teardown, FD lifecycle, and thumbnail caching without Android Binder.
 */
interface RenderBackend : Closeable {
    suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int

    suspend fun renderPageToFd(
        inputPdfFd: ParcelFileDescriptor,
        outputImageFd: ParcelFileDescriptor,
        pageIndex: Int,
        maxEdgePx: Int,
        outputFormatCode: Int,
        quality: Int,
    ): Int

    /**
     * Immediately unbinds the isolated process on cancellation so Android kills
     * any wedged native PDFium parse within the <= 5 s watchdog window (ADR-003).
     */
    fun forceUnbindAndKillOnCancel()

    override fun close()
}

/**
 * Opens [ParcelFileDescriptor] handles for local staged/cache files.
 */
fun interface ParcelFdOpener {
    fun open(file: File, mode: Int): ParcelFileDescriptor
}

/**
 * Default Android implementation delegating to [ParcelFileDescriptor.open].
 */
object AndroidParcelFdOpener : ParcelFdOpener {
    override fun open(file: File, mode: Int): ParcelFileDescriptor =
        ParcelFileDescriptor.open(file, mode)
}

/**
 * Binder-backed [RenderBackend] managing `Context.bindService` against
 * [PdfiumIsolatedRenderService] (`android:isolatedProcess="true"`).
 */
class BinderRenderBackend(
    context: Context,
    private val bindTimeoutMs: Long = DEFAULT_BIND_TIMEOUT_MS,
) : RenderBackend {

    private class SharedServicePool(val appContext: Context) {
        val connectMutex = Mutex()
        val stateLock = Any()
        val generation = AtomicLong(0L)

        var activeService: IPdfiumRenderService? = null
        var activeConnection: ServiceConnection? = null
        val activeClients: MutableSet<BinderRenderBackend> =
            Collections.newSetFromMap(IdentityHashMap())
        val pendingBindCancels = IdentityHashMap<BinderRenderBackend, (Throwable) -> Unit>()
    }

    private val appContext: Context = context.applicationContext
    private val pool: SharedServicePool = getOrCreatePool(appContext)
    private val closed = AtomicBoolean(false)

    override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int {
        val opGen = pool.generation.get()
        val service = ensureConnected(opGen)
        return withContext(Dispatchers.IO) {
            try {
                service.getPageCount(inputPdfFd)
            } catch (e: RemoteException) {
                invalidateConnectionIfGenerationMatches(opGen)
                if (pool.generation.get() != opGen) {
                    throw CancellationException("Isolated render cancelled")
                }
                throw IsolatedRenderException(IsolatedRenderErrorKey.SERVICE_DISCONNECTED, cause = e)
            }
        }
    }

    override suspend fun renderPageToFd(
        inputPdfFd: ParcelFileDescriptor,
        outputImageFd: ParcelFileDescriptor,
        pageIndex: Int,
        maxEdgePx: Int,
        outputFormatCode: Int,
        quality: Int,
    ): Int {
        val opGen = pool.generation.get()
        val service = ensureConnected(opGen)
        return withContext(Dispatchers.IO) {
            try {
                service.renderPageToFd(
                    inputPdfFd,
                    outputImageFd,
                    pageIndex,
                    maxEdgePx,
                    outputFormatCode,
                    quality,
                )
            } catch (e: RemoteException) {
                invalidateConnectionIfGenerationMatches(opGen)
                if (pool.generation.get() != opGen) {
                    throw CancellationException("Isolated render cancelled")
                }
                throw IsolatedRenderException(IsolatedRenderErrorKey.SERVICE_DISCONNECTED, cause = e)
            }
        }
    }

    override fun forceUnbindAndKillOnCancel() {
        pool.generation.incrementAndGet()
        val connToUnbind: ServiceConnection?
        val cancelCallbacks: List<(Throwable) -> Unit>
        synchronized(pool.stateLock) {
            pool.activeClients.remove(this)
            connToUnbind = pool.activeConnection
            pool.activeConnection = null
            pool.activeService = null
            cancelCallbacks = pool.pendingBindCancels.values.toList()
            pool.pendingBindCancels.clear()
        }
        if (connToUnbind != null) {
            safeUnbind(connToUnbind)
        }
        val cause = CancellationException("Isolated service bind cancelled")
        cancelCallbacks.forEach { it(cause) }
    }

    override fun close() {
        closed.set(true)
        val connToUnbind: ServiceConnection?
        val ownCancelCallback: ((Throwable) -> Unit)?
        synchronized(pool.stateLock) {
            pool.activeClients.remove(this)
            ownCancelCallback = pool.pendingBindCancels.remove(this)
            if (pool.activeClients.isEmpty()) {
                connToUnbind = pool.activeConnection
                pool.activeConnection = null
                pool.activeService = null
            } else {
                connToUnbind = null
            }
        }
        ownCancelCallback?.invoke(CancellationException("Isolated render client closed"))
        if (connToUnbind != null) {
            safeUnbind(connToUnbind)
        }
    }

    private suspend fun ensureConnected(expectedGen: Long): IPdfiumRenderService {
        checkNotClosedOrCancelled(expectedGen)
        return pool.connectMutex.withLock {
            checkNotClosedOrCancelled(expectedGen)
            val existing = synchronized(pool.stateLock) {
                pool.activeClients.add(this)
                pool.activeService?.takeIf { it.asBinder().isBinderAlive }
            }
            if (existing != null) {
                return@withLock existing
            }
            unbindIfIdleOrStale()

            val intent = Intent(appContext, PdfiumIsolatedRenderService::class.java)
            val boundService = withTimeoutOrNull(bindTimeoutMs) {
                suspendCancellableCoroutine<IPdfiumRenderService> { cont ->
                    val conn = object : ServiceConnection {
                        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                            clearOwnPendingBind()
                            if (!cont.isActive || closed.get() || pool.generation.get() != expectedGen) {
                                clearIfNoOtherActiveClients(this)
                                if (cont.isActive) {
                                    cont.cancel(CancellationException("Isolated service bind cancelled"))
                                }
                                return
                            }
                            val iface = IPdfiumRenderService.Stub.asInterface(binder)
                            if (iface == null) {
                                clearAndUnbind(this)
                                if (cont.isActive) {
                                    cont.resumeWithException(
                                        IsolatedRenderException(IsolatedRenderErrorKey.BIND_FAILED),
                                    )
                                }
                                return
                            }
                            var cancelledAfterBind = false
                            synchronized(pool.stateLock) {
                                if (closed.get() || pool.generation.get() != expectedGen) {
                                    if (pool.activeConnection === this && pool.activeClients.isEmpty()) {
                                        pool.activeConnection = null
                                        pool.activeService = null
                                    }
                                    cancelledAfterBind = pool.activeClients.isEmpty()
                                } else {
                                    pool.activeService = iface
                                    pool.activeConnection = this
                                }
                            }
                            if (cancelledAfterBind) {
                                safeUnbind(this)
                                if (cont.isActive) {
                                    cont.cancel(CancellationException("Isolated service bind cancelled"))
                                }
                                return
                            }
                            if (cont.isActive) {
                                cont.resume(iface)
                            }
                        }

                        override fun onServiceDisconnected(name: ComponentName?) {
                            synchronized(pool.stateLock) {
                                if (pool.activeConnection === this) {
                                    pool.activeService = null
                                }
                            }
                        }

                        override fun onBindingDied(name: ComponentName?) {
                            clearOwnPendingBind()
                            clearAndUnbind(this)
                            if (cont.isActive) {
                                if (closed.get() || pool.generation.get() != expectedGen) {
                                    cont.cancel(CancellationException("Isolated service bind cancelled"))
                                } else {
                                    cont.resumeWithException(
                                        IsolatedRenderException(IsolatedRenderErrorKey.SERVICE_DISCONNECTED),
                                    )
                                }
                            }
                        }

                        override fun onNullBinding(name: ComponentName?) {
                            clearOwnPendingBind()
                            clearAndUnbind(this)
                            if (cont.isActive) {
                                cont.resumeWithException(
                                    IsolatedRenderException(IsolatedRenderErrorKey.BIND_FAILED),
                                )
                            }
                        }
                    }

                    val cancelledBeforeBind = synchronized(pool.stateLock) {
                        if (closed.get() || pool.generation.get() != expectedGen) {
                            pool.activeClients.remove(this@BinderRenderBackend)
                            true
                        } else {
                            pool.activeClients.add(this@BinderRenderBackend)
                            pool.activeConnection = conn
                            pool.pendingBindCancels[this@BinderRenderBackend] = { cause ->
                                if (cont.isActive) {
                                    cont.cancel(
                                        cause as? CancellationException
                                            ?: CancellationException(cause.message),
                                    )
                                }
                            }
                            false
                        }
                    }
                    if (cancelledBeforeBind) {
                        if (cont.isActive) {
                            cont.cancel(CancellationException("Isolated service bind cancelled"))
                        }
                        return@suspendCancellableCoroutine
                    }

                    cont.invokeOnCancellation {
                        clearOwnPendingBind()
                        clearIfNoOtherActiveClients(conn)
                    }

                    val ok = appContext.bindService(intent, conn, Context.BIND_AUTO_CREATE)
                    if (!ok) {
                        clearOwnPendingBind()
                        clearAndUnbind(conn)
                        if (cont.isActive) {
                            cont.resumeWithException(
                                IsolatedRenderException(IsolatedRenderErrorKey.BIND_FAILED),
                            )
                        }
                    }
                }
            }

            if (boundService == null) {
                clearOwnPendingBind()
                unbindIfIdleOrStale()
                checkNotClosedOrCancelled(expectedGen)
                throw IsolatedRenderException(
                    IsolatedRenderErrorKey.BIND_TIMEOUT,
                    mapOf("timeoutMs" to bindTimeoutMs.toString()),
                )
            }
            boundService
        }
    }

    private fun checkNotClosedOrCancelled(expectedGen: Long) {
        if (closed.get() || pool.generation.get() != expectedGen) {
            throw CancellationException("Isolated render client closed or cancelled")
        }
    }

    private fun invalidateConnectionIfGenerationMatches(expectedGen: Long) {
        if (pool.generation.get() == expectedGen) {
            unbindQuietly()
        }
    }

    private fun clearOwnPendingBind() {
        synchronized(pool.stateLock) {
            pool.pendingBindCancels.remove(this)
        }
    }

    private fun clearIfNoOtherActiveClients(conn: ServiceConnection) {
        val shouldUnbind = synchronized(pool.stateLock) {
            pool.activeClients.remove(this)
            if (pool.activeConnection === conn && pool.activeClients.isEmpty()) {
                pool.activeConnection = null
                pool.activeService = null
                true
            } else {
                false
            }
        }
        if (shouldUnbind) {
            safeUnbind(conn)
        }
    }

    private fun clearAndUnbind(conn: ServiceConnection) {
        synchronized(pool.stateLock) {
            pool.activeClients.remove(this)
            if (pool.activeConnection === conn) {
                pool.activeConnection = null
                pool.activeService = null
            }
        }
        safeUnbind(conn)
    }

    private fun unbindIfIdleOrStale() {
        val connToUnbind = synchronized(pool.stateLock) {
            val existing = pool.activeService
            if (existing != null && existing.asBinder().isBinderAlive) {
                null
            } else {
                val conn = pool.activeConnection
                pool.activeConnection = null
                pool.activeService = null
                conn
            }
        }
        if (connToUnbind != null) {
            safeUnbind(connToUnbind)
        }
    }

    private fun unbindQuietly() {
        val connToUnbind = synchronized(pool.stateLock) {
            val conn = pool.activeConnection
            pool.activeConnection = null
            pool.activeService = null
            conn
        }
        if (connToUnbind != null) {
            safeUnbind(connToUnbind)
        }
    }

    private fun safeUnbind(conn: ServiceConnection) {
        try {
            appContext.unbindService(conn)
        } catch (_: IllegalArgumentException) {
            // Connection may not have finished registering or was already unbound.
        }
    }

    companion object {
        const val DEFAULT_BIND_TIMEOUT_MS = 10_000L
        private val poolsLock = Any()
        private val poolsByContext = WeakHashMap<Context, SharedServicePool>()

        private fun getOrCreatePool(appContext: Context): SharedServicePool =
            synchronized(poolsLock) {
                poolsByContext.getOrPut(appContext) { SharedServicePool(appContext) }
            }
    }
}

/**
 * Client facade over [PdfiumIsolatedRenderService] providing FD-safe page counting,
 * bounded disk-cached thumbnail rendering (zero bitmaps over Binder/Pigeon), and
 * immediate unbind-on-cancel watchdog support (ADR-001, ADR-003).
 */
class PdfiumIsolatedClient(
    private val backend: RenderBackend,
    private val fdOpener: ParcelFdOpener = AndroidParcelFdOpener,
    private val maxCacheBytes: Long = DEFAULT_MAX_CACHE_BYTES,
    private val imageBoundsReader: (File) -> Pair<Int, Int> = ::readImageBounds,
    private val clock: () -> Long = System::currentTimeMillis,
) : RenderBackend {

    constructor(
        context: Context,
        maxCacheBytes: Long = DEFAULT_MAX_CACHE_BYTES,
        bindTimeoutMs: Long = BinderRenderBackend.DEFAULT_BIND_TIMEOUT_MS,
    ) : this(
        backend = BinderRenderBackend(context.applicationContext, bindTimeoutMs),
        maxCacheBytes = maxCacheBytes,
    )

    private val cacheLock = Any()

    /**
     * Queries the page count of [pdfFile] using a read-only [ParcelFileDescriptor]
     * closed in `.use {}`.
     */
    suspend fun getPageCount(pdfFile: File): Int {
        if (!pdfFile.exists() || !pdfFile.isFile) {
            throw IsolatedRenderException(IsolatedRenderErrorKey.INVALID_INPUT_FILE)
        }
        return fdOpener.open(pdfFile, ParcelFileDescriptor.MODE_READ_ONLY).use { inFd ->
            backend.getPageCount(inFd)
        }
    }

    /**
     * Renders [pageIndex] of [pdfFile] into a bounded disk cache at
     * `<cacheDir>/thumbs/<sessionId>/p_<idx>_<maxEdgePx>.jpg`, returning [ThumbnailResultDto]
     * with zero raw bitmaps crossing Pigeon/MethodChannel.
     */
    suspend fun renderThumbnailToFile(
        pdfFile: File,
        cacheDir: File,
        sessionId: String,
        pageIndex: Int,
        maxEdgePx: Int,
        quality: Int = DEFAULT_THUMBNAIL_QUALITY,
    ): ThumbnailResultDto {
        if (!pdfFile.exists() || !pdfFile.isFile) {
            throw IsolatedRenderException(IsolatedRenderErrorKey.INVALID_INPUT_FILE)
        }
        if (pageIndex < 0) {
            throw IsolatedRenderException(
                IsolatedRenderErrorKey.INVALID_PAGE_INDEX,
                mapOf("pageIndex" to pageIndex.toString()),
            )
        }
        if (maxEdgePx !in 1..MAX_EDGE_PX) {
            throw IsolatedRenderException(
                IsolatedRenderErrorKey.INVALID_MAX_EDGE,
                mapOf("maxEdgePx" to maxEdgePx.toString(), "max" to MAX_EDGE_PX.toString()),
            )
        }

        val thumbsRoot = File(cacheDir, THUMBS_DIR_NAME).apply { mkdirs() }
        val safeSession = sanitizeSessionSegment(sessionId)
        val sessionDir = File(thumbsRoot, safeSession)
        assertContained(thumbsRoot, sessionDir)
        sessionDir.mkdirs()

        val targetFile = File(sessionDir, "p_${pageIndex}_${maxEdgePx}.jpg")
        assertContained(sessionDir, targetFile)

        // Fast path: bounded cache hit.
        synchronized(cacheLock) {
            if (targetFile.exists() && targetFile.isFile && targetFile.length() > 0L) {
                val (w, h) = imageBoundsReader(targetFile)
                if (w > 0 && h > 0) {
                    touchLru(targetFile)
                    return ThumbnailResultDto(
                        filePath = targetFile.absolutePath,
                        widthPx = w.toLong(),
                        heightPx = h.toLong(),
                    )
                }
                targetFile.delete()
            }
        }

        val tempFile = File(sessionDir, ".p_${pageIndex}_${maxEdgePx}_${UUID.randomUUID()}.tmp")
        try {
            val clampedQuality = quality.coerceIn(MIN_QUALITY, MAX_QUALITY)
            val rc = fdOpener.open(pdfFile, ParcelFileDescriptor.MODE_READ_ONLY).use { inFd ->
                fdOpener.open(
                    tempFile,
                    ParcelFileDescriptor.MODE_CREATE or
                        ParcelFileDescriptor.MODE_TRUNCATE or
                        ParcelFileDescriptor.MODE_READ_WRITE,
                ).use { outFd ->
                    backend.renderPageToFd(
                        inputPdfFd = inFd,
                        outputImageFd = outFd,
                        pageIndex = pageIndex,
                        maxEdgePx = maxEdgePx,
                        outputFormatCode = FORMAT_CODE_JPEG,
                        quality = clampedQuality,
                    )
                }
            }
            if (rc != 0 || !tempFile.exists() || tempFile.length() <= 0L) {
                throw IsolatedRenderException(
                    IsolatedRenderErrorKey.RENDER_FAILED,
                    mapOf("code" to rc.toString(), "pageIndex" to pageIndex.toString()),
                )
            }

            val (w, h) = imageBoundsReader(tempFile)
            if (w <= 0 || h <= 0) {
                throw IsolatedRenderException(
                    IsolatedRenderErrorKey.RENDER_FAILED,
                    mapOf("code" to rc.toString(), "pageIndex" to pageIndex.toString()),
                )
            }

            synchronized(cacheLock) {
                if (targetFile.exists()) {
                    targetFile.delete()
                }
                if (!tempFile.renameTo(targetFile)) {
                    tempFile.copyTo(targetFile, overwrite = true)
                    tempFile.delete()
                }
                touchLru(targetFile)
                evictCacheOverBudget(thumbsRoot, protectedFile = targetFile)
            }

            return ThumbnailResultDto(
                filePath = targetFile.absolutePath,
                widthPx = w.toLong(),
                heightPx = h.toLong(),
            )
        } finally {
            if (tempFile.exists()) {
                tempFile.delete()
            }
        }
    }

    override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int =
        backend.getPageCount(inputPdfFd)

    override suspend fun renderPageToFd(
        inputPdfFd: ParcelFileDescriptor,
        outputImageFd: ParcelFileDescriptor,
        pageIndex: Int,
        maxEdgePx: Int,
        outputFormatCode: Int,
        quality: Int,
    ): Int = backend.renderPageToFd(
        inputPdfFd = inputPdfFd,
        outputImageFd = outputImageFd,
        pageIndex = pageIndex,
        maxEdgePx = maxEdgePx,
        outputFormatCode = outputFormatCode,
        quality = quality,
    )

    override fun forceUnbindAndKillOnCancel() {
        backend.forceUnbindAndKillOnCancel()
    }

    override fun close() {
        backend.close()
    }

    private fun touchLru(file: File) {
        file.setLastModified(clock())
    }

    private fun evictCacheOverBudget(thumbsRoot: File, protectedFile: File) {
        val entries = thumbsRoot.walkTopDown()
            .filter { it.isFile && !it.name.endsWith(".tmp") }
            .toList()
        var totalBytes = entries.sumOf { it.length() }
        if (totalBytes <= maxCacheBytes) return

        val protectedCanon = protectedFile.canonicalPath
        val candidates = entries
            .filter { it.canonicalPath != protectedCanon }
            .sortedWith(compareBy<File> { it.lastModified() }.thenBy { it.name })

        for (candidate in candidates) {
            if (totalBytes <= maxCacheBytes) break
            val size = candidate.length()
            if (candidate.delete()) {
                totalBytes -= size
            }
        }

        // Remove any emptied session directories left behind by eviction.
        thumbsRoot.listFiles()?.forEach { child ->
            if (child.isDirectory && (child.listFiles()?.isEmpty() == true)) {
                child.delete()
            }
        }
    }

    private fun sanitizeSessionSegment(raw: String): String {
        val cleaned = raw.replace(Regex("[^a-zA-Z0-9_-]"), "_").trim('_')
        return if (cleaned.isEmpty()) "session" else cleaned.take(64)
    }

    private fun assertContained(parent: File, child: File) {
        val parentCanon = parent.canonicalFile.path
        val childCanon = child.canonicalFile.path
        if (!childCanon.startsWith(parentCanon + File.separator)) {
            throw IsolatedRenderException(IsolatedRenderErrorKey.PATH_CONTAINMENT_VIOLATION)
        }
    }

    companion object {
        const val THUMBS_DIR_NAME = "thumbs"
        const val DEFAULT_MAX_CACHE_BYTES = 64L * 1024L * 1024L // 64 MB
        const val DEFAULT_THUMBNAIL_QUALITY = 80
        const val MAX_EDGE_PX = 8_192
        const val MIN_QUALITY = 10
        const val MAX_QUALITY = 100
        private const val FORMAT_CODE_JPEG = 0

        /**
         * Reads image dimensions without decoding full pixel buffers. Falls back to
         * lightweight JPEG/PNG/WebP header parsing when Android `BitmapFactory` is
         * stubbed in JVM unit tests.
         */
        fun readImageBounds(file: File): Pair<Int, Int> {
            val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.absolutePath, opts)
            if (opts.outWidth > 0 && opts.outHeight > 0) {
                return opts.outWidth to opts.outHeight
            }
            return parseImageHeaderBounds(file)
        }

        private fun parseImageHeaderBounds(file: File): Pair<Int, Int> {
            if (!file.exists() || file.length() < 12L) return 0 to 0
            return try {
                RandomAccessFile(file, "r").use { raf ->
                    val sig = ByteArray(12)
                    if (raf.read(sig) < 12) return 0 to 0

                    // PNG IHDR at offset 16..23
                    if (sig[0] == 0x89.toByte() && sig[1] == 0x50.toByte() &&
                        sig[2] == 0x4E.toByte() && sig[3] == 0x47.toByte() &&
                        file.length() >= 24L
                    ) {
                        raf.seek(16L)
                        val w = raf.readInt()
                        val h = raf.readInt()
                        return if (w > 0 && h > 0) w to h else 0 to 0
                    }

                    // JPEG SOF0..SOF3 / SOF5..SOF7 / SOF9..SOF11 / SOF13..SOF15
                    if (sig[0] == 0xFF.toByte() && sig[1] == 0xD8.toByte()) {
                        raf.seek(2L)
                        while (raf.filePointer + 4L < raf.length()) {
                            val b0 = raf.read()
                            if (b0 != 0xFF) break
                            var marker = raf.read()
                            while (marker == 0xFF) marker = raf.read()
                            if (marker == -1 || marker == 0xD9 || marker == 0xDA) break
                            if (marker == 0x01 || marker in 0xD0..0xD7) continue
                            val segLen = raf.readUnsignedShort()
                            if (segLen < 2) break
                            if (marker in 0xC0..0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC) {
                                if (segLen >= 7) {
                                    raf.readUnsignedByte() // precision
                                    val h = raf.readUnsignedShort()
                                    val w = raf.readUnsignedShort()
                                    return if (w > 0 && h > 0) w to h else 0 to 0
                                }
                                break
                            }
                            raf.seek(raf.filePointer + (segLen - 2))
                        }
                    }

                    // WEBP RIFF container: "RIFF" + 4-byte size + "WEBP" + VP8/VP8L/VP8X chunk
                    if (sig[0] == 0x52.toByte() && sig[1] == 0x49.toByte() &&
                        sig[2] == 0x46.toByte() && sig[3] == 0x46.toByte() &&
                        sig[8] == 0x57.toByte() && sig[9] == 0x45.toByte() &&
                        sig[10] == 0x42.toByte() && sig[11] == 0x50.toByte()
                    ) {
                        return parseWebpBounds(raf, file.length())
                    }

                    0 to 0
                }
            } catch (_: Exception) {
                0 to 0
            }
        }

        private fun parseWebpBounds(raf: RandomAccessFile, fileLength: Long): Pair<Int, Int> {
            val chunkHeader = ByteArray(8)
            var offset = 12L
            var chunksSeen = 0
            while (offset + 8L <= fileLength && chunksSeen < 16) {
                chunksSeen++
                raf.seek(offset)
                if (raf.read(chunkHeader) < 8) return 0 to 0
                val chunkSize = readLeUInt32(chunkHeader, 4)
                val payloadOffset = offset + 8L
                if (chunkSize < 0L || payloadOffset + chunkSize > fileLength) {
                    return 0 to 0
                }

                // VP8X (Extended WebP)
                if (chunkHeader[0] == 'V'.code.toByte() && chunkHeader[1] == 'P'.code.toByte() &&
                    chunkHeader[2] == '8'.code.toByte() && chunkHeader[3] == 'X'.code.toByte()
                ) {
                    if (chunkSize < 10L) return 0 to 0
                    val payload = ByteArray(10)
                    if (raf.read(payload) < 10) return 0 to 0
                    val w = ((payload[4].toInt() and 0xFF) or
                        ((payload[5].toInt() and 0xFF) shl 8) or
                        ((payload[6].toInt() and 0xFF) shl 16)) + 1
                    val h = ((payload[7].toInt() and 0xFF) or
                        ((payload[8].toInt() and 0xFF) shl 8) or
                        ((payload[9].toInt() and 0xFF) shl 16)) + 1
                    return if (w > 0 && h > 0) w to h else 0 to 0
                }

                // VP8  (Lossy WebP)
                if (chunkHeader[0] == 'V'.code.toByte() && chunkHeader[1] == 'P'.code.toByte() &&
                    chunkHeader[2] == '8'.code.toByte() && chunkHeader[3] == ' '.code.toByte()
                ) {
                    if (chunkSize < 10L) return 0 to 0
                    val payload = ByteArray(10)
                    if (raf.read(payload) < 10) return 0 to 0
                    val isKeyFrame = (payload[0].toInt() and 0x01) == 0
                    val hasStartCode = payload[3] == 0x9D.toByte() &&
                        payload[4] == 0x01.toByte() &&
                        payload[5] == 0x2A.toByte()
                    if (!isKeyFrame || !hasStartCode) return 0 to 0
                    val w = ((payload[6].toInt() and 0xFF) or ((payload[7].toInt() and 0xFF) shl 8)) and 0x3FFF
                    val h = ((payload[8].toInt() and 0xFF) or ((payload[9].toInt() and 0xFF) shl 8)) and 0x3FFF
                    return if (w > 0 && h > 0) w to h else 0 to 0
                }

                // VP8L (Lossless WebP)
                if (chunkHeader[0] == 'V'.code.toByte() && chunkHeader[1] == 'P'.code.toByte() &&
                    chunkHeader[2] == '8'.code.toByte() && chunkHeader[3] == 'L'.code.toByte()
                ) {
                    if (chunkSize < 5L) return 0 to 0
                    val payload = ByteArray(5)
                    if (raf.read(payload) < 5) return 0 to 0
                    if (payload[0] != 0x2F.toByte()) return 0 to 0
                    val bits = (payload[1].toInt() and 0xFF) or
                        ((payload[2].toInt() and 0xFF) shl 8) or
                        ((payload[3].toInt() and 0xFF) shl 16) or
                        ((payload[4].toInt() and 0xFF) shl 24)
                    val w = (bits and 0x3FFF) + 1
                    val h = ((bits ushr 14) and 0x3FFF) + 1
                    return if (w > 0 && h > 0) w to h else 0 to 0
                }

                // RIFF chunks are padded to even byte boundaries.
                val paddedSize = chunkSize + (chunkSize and 1L)
                offset = payloadOffset + paddedSize
            }
            return 0 to 0
        }

        private fun readLeUInt32(bytes: ByteArray, offset: Int): Long =
            (bytes[offset].toLong() and 0xFFL) or
                ((bytes[offset + 1].toLong() and 0xFFL) shl 8) or
                ((bytes[offset + 2].toLong() and 0xFFL) shl 16) or
                ((bytes[offset + 3].toLong() and 0xFFL) shl 24)
    }
}
