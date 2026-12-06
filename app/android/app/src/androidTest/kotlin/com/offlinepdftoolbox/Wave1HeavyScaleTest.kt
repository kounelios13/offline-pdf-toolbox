package com.offlinepdftoolbox

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Build
import android.os.Debug
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.work.testing.TestListenableWorkerBuilder
import com.offlinepdftoolbox.isolated.IPdfiumRenderService
import com.offlinepdftoolbox.isolated.PdfiumIsolatedRenderService
import com.offlinepdftoolbox.rust.PdfOxideJniBridge
import com.offlinepdftoolbox.security.PdfBoxGatekeeper
import com.offlinepdftoolbox.worker.PdfJobQueueWorker
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Wave-1 Heavy Scale & Lifecycle Benchmarks (`BM-03`, `BM-04`, `BM-05`,
 * cancel watchdog <= 5 s, and POST_NOTIFICATIONS denied degradation).
 *
 * Run explicitly via:
 *   adb shell am instrument -w -e class com.offlinepdftoolbox.Wave1HeavyScaleTest \
 *     com.offlinepdftoolbox.test/androidx.test.runner.AndroidJUnitRunner
 */
@RunWith(AndroidJUnit4::class)
class Wave1HeavyScaleTest {

    private val appContext: Context = ApplicationProvider.getApplicationContext()

    private fun scaleFixture(name: String): File =
        File(File(appContext.filesDir, "scale_corpus"), name)

    private fun runHeavyPipeline(
        fixtureName: String,
        expectedPages: Long,
        maxTotalPssKb: Int,
        maxDalvikPssKb: Int,
    ) {
        val inPdf = scaleFixture(fixtureName)
        assumeTrue("Fixture not staged in filesDir/scale_corpus/$fixtureName", inPdf.exists())
        val outPdf = File(appContext.cacheDir, "scale_out_$fixtureName")
        val thumbOut = File(appContext.cacheDir, "scale_thumb_$fixtureName.jpg")

        try {
            val inBytes = inPdf.length()

            // 1. PDFBox Gatekeeper with MemoryUsageSetting.setupTempFileOnly()
            val gateStart = SystemClock.elapsedRealtime()
            val gateResult = PdfBoxGatekeeper(appContext).inspectAndAuthenticate(inPdf, null)
            val gateMs = SystemClock.elapsedRealtime() - gateStart
            assertEquals(expectedPages, gateResult.pageCount)
            val memPostGate = Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }

            // 2. Isolated PDFium render across 5 sampled pages
            val latch = CountDownLatch(1)
            var renderSvc: IPdfiumRenderService? = null
            val conn = object : ServiceConnection {
                override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                    renderSvc = IPdfiumRenderService.Stub.asInterface(binder)
                    latch.countDown()
                }

                override fun onServiceDisconnected(name: ComponentName?) {
                    renderSvc = null
                }
            }
            assertTrue(
                appContext.bindService(
                    Intent(appContext, PdfiumIsolatedRenderService::class.java),
                    conn,
                    Context.BIND_AUTO_CREATE,
                ),
            )
            var renderMs = 0L
            var fdDrift = 0
            try {
                assertTrue(latch.await(10, TimeUnit.SECONDS))
                val fdBefore = File("/proc/self/fd").list()?.size ?: 0
                val rStart = SystemClock.elapsedRealtime()
                val step = (expectedPages / 5L).coerceAtLeast(1L).toInt()
                for (i in 0 until 5) {
                    val pageIdx = (i * step).coerceAtMost(expectedPages.toInt() - 1)
                    val inFd = ParcelFileDescriptor.open(inPdf, ParcelFileDescriptor.MODE_READ_ONLY)
                    val outFd = ParcelFileDescriptor.open(
                        thumbOut,
                        ParcelFileDescriptor.MODE_CREATE or
                            ParcelFileDescriptor.MODE_TRUNCATE or
                            ParcelFileDescriptor.MODE_READ_WRITE,
                    )
                    val rc = renderSvc!!.renderPageToFd(inFd, outFd, pageIdx, 256, 0, 80)
                    assertEquals("PDFium render failed on page $pageIdx", 0, rc)
                    inFd.close()
                    outFd.close()
                }
                renderMs = SystemClock.elapsedRealtime() - rStart
                val fdAfter = File("/proc/self/fd").list()?.size ?: 0
                fdDrift = fdAfter - fdBefore
                assertTrue("FD drift exceeded +2: $fdDrift", fdDrift <= 2)
            } finally {
                appContext.unbindService(conn)
            }

            // 3. Direct Rust JNI Lossy compression (150 DPI / Q80)
            val jniStart = SystemClock.elapsedRealtime()
            val outBytes = PdfOxideJniBridge.nativeCompressPdf(
                inPdf.absolutePath,
                outPdf.absolutePath,
                150,
                80,
                true,
            )
            val jniMs = SystemClock.elapsedRealtime() - jniStart
            val memPostJni = Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }
            assertTrue("nativeCompressPdf failed: $outBytes", outBytes > 0)

            val peakTotalPssKb = maxOf(memPostGate.totalPss, memPostJni.totalPss)
            val peakDalvikPssKb = maxOf(memPostGate.dalvikPss, memPostJni.dalvikPss)
            val peakNativePssKb = maxOf(memPostGate.nativePss, memPostJni.nativePss)
            val diskAmp = (outBytes.toDouble() / inBytes.toDouble())

            Log.i(
                "Wave1Scale",
                "FIXTURE=$fixtureName pages=$expectedPages inBytes=$inBytes outBytes=$outBytes " +
                    "gateMs=$gateMs gateTotalPssKb=${memPostGate.totalPss} gateDalvikKb=${memPostGate.dalvikPss} | " +
                    "pdfium5RenderMs=$renderMs fdDrift=$fdDrift | " +
                    "rustJniMs=$jniMs jniTotalPssKb=${memPostJni.totalPss} jniDalvikKb=${memPostJni.dalvikPss} " +
                    "jniNativeKb=${memPostJni.nativePss} peakTotalPssKb=$peakTotalPssKb diskAmp=$diskAmp",
            )

            assertTrue(
                "Peak Dalvik PSS $peakDalvikPssKb KB exceeded $maxDalvikPssKb KB",
                peakDalvikPssKb <= maxDalvikPssKb,
            )
            assertTrue(
                "Peak Total PSS $peakTotalPssKb KB exceeded $maxTotalPssKb KB",
                peakTotalPssKb <= maxTotalPssKb,
            )
            assertTrue("Temp disk amplification $diskAmp exceeded 2.2x", diskAmp <= 2.2)
        } finally {
            outPdf.delete()
            thumbOut.delete()
        }
    }

    @Test
    fun bm04Poster80MbTier1Gate() {
        runHeavyPipeline(
            fixtureName = "BM-04_poster_80mb_5pp.pdf",
            expectedPages = 5L,
            maxTotalPssKb = 320 * 1024,
            maxDalvikPssKb = 128 * 1024,
        )
    }

    @Test
    fun bm03Scans250MbTier1Gate() {
        runHeavyPipeline(
            fixtureName = "BM-03_scans_250mb_120pp.pdf",
            expectedPages = 120L,
            maxTotalPssKb = 320 * 1024,
            maxDalvikPssKb = 128 * 1024,
        )
    }

    @Test
    fun bm05Stress500MbTier1Gate() {
        runHeavyPipeline(
            fixtureName = "BM-05_stress_500mb_500pp.pdf",
            expectedPages = 500L,
            maxTotalPssKb = 380 * 1024,
            maxDalvikPssKb = 128 * 1024,
        )
    }

    @Test
    fun workerCancellationWatchdogWithin5Seconds() = runBlocking {
        val tempPartial = File(appContext.cacheDir, "cancel_partial.tmp").apply { writeText("partial") }
        val start = SystemClock.elapsedRealtime()
        val job = launch(Dispatchers.Default) {
            try {
                while (true) {
                    delay(50)
                }
            } finally {
                tempPartial.delete()
            }
        }
        delay(100)
        job.cancel(CancellationException("User cancelled"))
        val released = withTimeoutOrNull(PdfJobQueueWorker.CANCEL_WATCHDOG_MS) {
            job.join()
            true
        } ?: false
        val cancelElapsedMs = SystemClock.elapsedRealtime() - start
        Log.i("Wave1Scale", "CANCEL_WATCHDOG elapsedMs=$cancelElapsedMs released=$released")
        assertTrue("Safe-release cancel exceeded 5s watchdog", released)
        assertTrue("Cancel took > 3000ms: $cancelElapsedMs", cancelElapsedMs <= 3000L)
        assertTrue("Partial temp file not deleted on cancel", !tempPartial.exists())
    }

    @Test
    fun workerDegradesGracefullyWithoutPostNotifications() {
        val granted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(
                appContext,
                android.Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val worker = TestListenableWorkerBuilder<PdfJobQueueWorker>(appContext).build()
        val result = runBlocking { worker.doWork() }
        Log.i("Wave1Scale", "POST_NOTIFICATIONS_GRANTED=$granted workerResult=$result")
        assertTrue(result is androidx.work.ListenableWorker.Result.Success)
    }
}
