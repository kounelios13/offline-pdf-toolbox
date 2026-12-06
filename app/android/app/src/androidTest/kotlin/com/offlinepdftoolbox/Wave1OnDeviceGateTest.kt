package com.offlinepdftoolbox

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.pdf.PdfDocument
import android.net.Uri
import android.os.Debug
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.work.testing.TestListenableWorkerBuilder
import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import com.offlinepdftoolbox.isolated.IPdfiumRenderService
import com.offlinepdftoolbox.isolated.PdfiumIsolatedRenderService
import com.offlinepdftoolbox.rust.PdfOxideJniBridge
import com.offlinepdftoolbox.security.PdfBoxGatekeeper
import com.offlinepdftoolbox.storage.StorageProvider
import com.offlinepdftoolbox.storage.TemporaryFileManager
import com.offlinepdftoolbox.worker.PdfJobQueueWorker
import io.flutter.embedding.engine.FlutterEngineGroup
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class Wave1OnDeviceGateTest {

    private val appContext: Context = ApplicationProvider.getApplicationContext()

    private fun copyAssetToTemp(assetRelativePath: String): File {
        val testAssets = InstrumentationRegistry.getInstrumentation().context.assets
        val outFile = File(appContext.cacheDir, assetRelativePath.replace('/', '_'))
        testAssets.open("corpus/$assetRelativePath").use { input ->
            outFile.outputStream().use { output -> input.copyTo(output) }
        }
        return outFile
    }

    @Test
    fun bm07GatekeeperOnAndroidArt() {
        val gatekeeper = PdfBoxGatekeeper(appContext)
        val baseline = copyAssetToTemp("BM-01_baseline_10pp.pdf")
        try {
            val baseRes = gatekeeper.inspectAndAuthenticate(baseline, null)
            assertFalse(baseRes.isEncrypted)
            assertEquals(AuthRoleDto.UNENCRYPTED, baseRes.authRole)
            assertEquals(10L, baseRes.pageCount)
        } finally {
            baseline.delete()
        }

        val matrix = listOf(
            "BM-07_security/BM-07_rc4_40_restricted.pdf" to EncryptionSchemeDto.RC4_40,
            "BM-07_security/BM-07_rc4_128_restricted.pdf" to EncryptionSchemeDto.RC4_128,
            "BM-07_security/BM-07_aes128_restricted.pdf" to EncryptionSchemeDto.AES128,
            "BM-07_security/BM-07_aes256_restricted.pdf" to EncryptionSchemeDto.AES256R6,
        )
        for ((asset, scheme) in matrix) {
            val staged = copyAssetToTemp(asset)
            try {
                val userPw = "UserPass123!".toByteArray()
                val userRes = gatekeeper.inspectAndAuthenticate(staged, userPw)
                assertTrue(userPw.all { it == 0.toByte() })
                assertEquals(scheme, userRes.encryptionScheme)
                assertEquals(AuthRoleDto.USER, userRes.authRole)
                assertFalse(userRes.permissions!!.canCopyOrExtract)

                val ownerPw = "OwnerPass!999".toByteArray()
                val ownerRes = gatekeeper.inspectAndAuthenticate(staged, ownerPw)
                assertTrue(ownerPw.all { it == 0.toByte() })
                assertEquals(AuthRoleDto.OWNER, ownerRes.authRole)
            } finally {
                staged.delete()
            }
        }
    }

    @Test
    fun storageProviderUriAndTraversalGuards() {
        val provider = StorageProvider(appContext)
        assertFalse(provider.validateIncomingUri(Uri.parse("file:///sdcard/Download/test.pdf")))
        assertFalse(
            provider.validateIncomingUri(
                Uri.parse("content://${appContext.packageName}.fileprovider/share_tmp/a.pdf"),
            ),
        )
        assertTrue(
            provider.validateIncomingUri(
                Uri.parse("content://com.android.providers.downloads.documents/document/42"),
            ),
        )

        val cleaned = provider.sanitizeFilenameSegment("../../shared_prefs\\a\u202E.pdf")
        assertFalse(cleaned.contains(".."))
        assertFalse(cleaned.contains("/"))
        assertFalse(cleaned.contains("\\"))
        assertFalse(cleaned.contains("\u202E"))
    }

    @Test
    fun temporaryFileManagerAesGcmAndRetention() {
        val mgr = TemporaryFileManager(appContext)
        val encryptedJobDir = mgr.jobDir("job_enc_test")
        val normalJobDir = mgr.jobDir("job_plain_test")

        try {
            val secretPayload = "decrypted-intermediate-pdf-bytes".toByteArray()
            val cipherFile = File(encryptedJobDir, "temp.enc")
            mgr.openEncryptedTempOutput(cipherFile).use { it.write(secretPayload) }
            val decrypted = mgr.openEncryptedTempInput(cipherFile).use { it.readBytes() }
            assertEquals(String(secretPayload), String(decrypted))

            mgr.markPurgeOnSessionEnd("job_enc_test")
            mgr.runCleanup(purgeSessionEndOutputs = true)

            assertFalse(encryptedJobDir.exists())
            assertTrue(normalJobDir.exists())
        } finally {
            mgr.deleteJobStaging("job_enc_test")
            mgr.deleteJobStaging("job_plain_test")
        }
    }

    @Test
    fun isolatedPdfiumServiceBinderAndFdCycle() {
        val latch = CountDownLatch(1)
        var service: IPdfiumRenderService? = null
        val conn = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                service = IPdfiumRenderService.Stub.asInterface(binder)
                latch.countDown()
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                service = null
            }
        }

        val intent = Intent(appContext, PdfiumIsolatedRenderService::class.java)
        assertTrue(appContext.bindService(intent, conn, Context.BIND_AUTO_CREATE))
        try {
            assertTrue("Timed out binding isolated service", latch.await(10, TimeUnit.SECONDS))
            assertNotNull(service)

            val pdfFile = copyAssetToTemp("BM-01_baseline_10pp.pdf")
            val advFile = copyAssetToTemp("adversarial/ADV-01_malformed_xref.pdf")
            val outImg = File(appContext.cacheDir, "isolated_out.jpg")
            try {
                ParcelFileDescriptor.open(pdfFile, ParcelFileDescriptor.MODE_READ_ONLY).use { countFd ->
                    assertEquals(10, service!!.getPageCount(countFd))
                }
                ParcelFileDescriptor.open(advFile, ParcelFileDescriptor.MODE_READ_ONLY).use { advFd ->
                    assertEquals(-1, service!!.getPageCount(advFd))
                }

                val fdBefore = File("/proc/self/fd").list()?.size ?: 0
                val startMs = SystemClock.elapsedRealtime()
                // Verify 20 real PDFium render + FD open/close cycles across isolatedProcess Binder.
                repeat(20) { idx ->
                    val inFd = ParcelFileDescriptor.open(pdfFile, ParcelFileDescriptor.MODE_READ_ONLY)
                    val outFd = ParcelFileDescriptor.open(
                        outImg,
                        ParcelFileDescriptor.MODE_CREATE or
                            ParcelFileDescriptor.MODE_TRUNCATE or
                            ParcelFileDescriptor.MODE_READ_WRITE,
                    )
                    val rc = service!!.renderPageToFd(inFd, outFd, idx % 10, 256, 0, 80)
                    assertEquals(0, rc)
                    inFd.close()
                    outFd.close()
                }
                val totalMs = SystemClock.elapsedRealtime() - startMs
                val fdAfter = File("/proc/self/fd").list()?.size ?: 0
                val fdDrift = fdAfter - fdBefore
                Log.i("Wave1Bench", "ISOLATED_PDFIUM_20_CYCLES totalMs=$totalMs avgMs=${totalMs / 20.0} fdDrift=$fdDrift")
                assertTrue("FD drift exceeded +2: $fdDrift", fdDrift <= 2)

                val decoded = BitmapFactory.decodeFile(outImg.absolutePath)
                assertNotNull("Expected valid decoded JPEG from isolated PDFium", decoded)
                assertEquals(256, decoded.height)
                assertTrue(decoded.width > 0)
                decoded.recycle()
            } finally {
                pdfFile.delete()
                advFile.delete()
                outImg.delete()
            }
            assertTrue(Process.myPid() > 0)
        } finally {
            appContext.unbindService(conn)
        }
    }

    @Test
    fun workManagerQueueWorkerRunsOnApi36() {
        val worker = TestListenableWorkerBuilder<PdfJobQueueWorker>(appContext).build()
        val result = runBlocking { worker.doWork() }
        assertTrue(result is androidx.work.ListenableWorker.Result.Success)
    }

    @Test
    fun directRustJniVsFlutterEngineGroupTier1Benchmark() {
        val inPdf = File(appContext.cacheDir, "jni_bench_in.pdf")
        val outPdf = File(appContext.cacheDir, "jni_bench_out.pdf")
        try {
            // Create a 1600x1200 image-backed PDF page (384x288 pt @ 300 DPI)
            val bmp = Bitmap.createBitmap(1600, 1200, Bitmap.Config.ARGB_8888)
            val bmpCanvas = Canvas(bmp)
            bmpCanvas.drawColor(Color.rgb(220, 230, 245))
            val paint = Paint().apply {
                color = Color.rgb(30, 80, 170)
                textSize = 48f
                isAntiAlias = true
            }
            for (y in 120..1080 step 160) {
                bmpCanvas.drawRect(80f, y.toFloat(), 1520f, (y + 60).toFloat(), paint)
            }
            val pdfDoc = PdfDocument()
            val page = pdfDoc.startPage(PdfDocument.PageInfo.Builder(384, 288, 1).create())
            page.canvas.drawBitmap(
                bmp,
                android.graphics.Rect(0, 0, 1600, 1200),
                android.graphics.Rect(0, 0, 384, 288),
                null,
            )
            pdfDoc.finishPage(page)
            inPdf.outputStream().use { pdfDoc.writeTo(it) }
            pdfDoc.close()
            bmp.recycle()

            val memBeforeJni = Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }
            val jniStart = SystemClock.elapsedRealtime()
            val outBytes = PdfOxideJniBridge.nativeCompressPdf(
                inPdf.absolutePath,
                outPdf.absolutePath,
                150,
                80,
                true,
            )
            val jniMs = SystemClock.elapsedRealtime() - jniStart
            val memAfterJni = Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }
            assertTrue("nativeCompressPdf failed: $outBytes", outBytes > 0)

            val check = PdfBoxGatekeeper(appContext).inspectAndAuthenticate(outPdf, null)
            assertEquals(1L, check.pageCount)

            val inBytes = inPdf.length()
            val jniPssKb = memAfterJni.totalPss
            val jniDalvikKb = memAfterJni.dalvikPss
            val jniNativeKb = memAfterJni.nativePss

            // Measure headless FlutterEngineGroup child engine spawn cost
            var enginePssDeltaKb = 0
            var engineSpawnMs = 0L
            InstrumentationRegistry.getInstrumentation().runOnMainSync {
                val memPreEngine = Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }
                val engStart = SystemClock.elapsedRealtime()
                val group = FlutterEngineGroup(appContext)
                val engine = group.createAndRunDefaultEngine(appContext)
                engineSpawnMs = SystemClock.elapsedRealtime() - engStart
                val memPostEngine = Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }
                enginePssDeltaKb = memPostEngine.totalPss - memPreEngine.totalPss
                engine.destroy()
            }

            Log.i(
                "Wave1Bench",
                "DIRECT_RUST_JNI inBytes=$inBytes outBytes=$outBytes ms=$jniMs " +
                    "totalPssKb=$jniPssKb dalvikPssKb=$jniDalvikKb nativePssKb=$jniNativeKb " +
                    "jniDeltaKb=${memAfterJni.totalPss - memBeforeJni.totalPss} | " +
                    "FLUTTER_ENGINE_GROUP spawnMs=$engineSpawnMs deltaPssKb=$enginePssDeltaKb",
            )
            assertTrue("Tier-1 Total PSS exceeded 320 MB: $jniPssKb KB", jniPssKb <= 320 * 1024)
        } finally {
            inPdf.delete()
            outPdf.delete()
        }
    }
}
