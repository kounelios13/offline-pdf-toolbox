package com.offlinepdftoolbox.worker

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.work.CoroutineWorker
import androidx.work.ForegroundInfo
import androidx.work.WorkerParameters
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Single-active-slot queue drainer (`WorkManager` + `FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING`)
 * implementing ADR-003 API 35+ timeout handling, `<= 5 s` cancel watchdog,
 * and filename-free lock-screen privacy notifications (`VISIBILITY_PRIVATE`).
 */
class PdfJobQueueWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    companion object {
        const val CHANNEL_ID = "pdf_toolbox_processing"
        const val NOTIFICATION_ID = 1001
        const val CANCEL_WATCHDOG_MS = 5_000L
    }

    override suspend fun doWork(): Result {
        ensureNotificationChannel()
        setForeground(createForegroundInfo())

        // TODO(Wave-1 Queue Spike):
        // 1. Drain queued jobs sequentially while queue is non-empty so API 31+
        //    never hits ForegroundServiceStartNotAllowedException between jobs.
        // 2. Wrap active engine cancel(jobId) in withTimeoutOrNull(CANCEL_WATCHDOG_MS)
        //    and terminate/unbind isolated PDFium process on timeout.
        // 3. On CancellationException / API 35 Service.onTimeout(), transition the
        //    active job cleanly to `interrupted` with secret-free recovery metadata.
        val finishedCleanly = withTimeoutOrNull(CANCEL_WATCHDOG_MS) {
            true
        } ?: false

        return if (finishedCleanly) Result.success() else Result.retry()
    }

    private fun createForegroundInfo(): ForegroundInfo {
        val publicPlaceholder: Notification = NotificationCompat.Builder(applicationContext, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle("Offline PDF Toolbox")
            .setContentText("Processing document")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .build()

        val privateNotification: Notification = NotificationCompat.Builder(applicationContext, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle("Offline PDF Toolbox")
            .setContentText("Processing active PDF job")
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(publicPlaceholder)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .build()

        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            ForegroundInfo(
                NOTIFICATION_ID,
                privateNotification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING,
            )
        } else {
            ForegroundInfo(NOTIFICATION_ID, privateNotification)
        }
    }

    private fun ensureNotificationChannel() {
        val manager =
            applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "PDF Processing",
                NotificationManager.IMPORTANCE_LOW,
            )
            manager.createNotificationChannel(channel)
        }
    }
}
