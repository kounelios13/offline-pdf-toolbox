package com.offlinepdftoolbox.worker

import android.app.ForegroundServiceStartNotAllowedException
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
import com.offlinepdftoolbox.R
import com.offlinepdftoolbox.bridge.FailureCategoryDto
import com.offlinepdftoolbox.bridge.JobStatusDto
import com.offlinepdftoolbox.bridge.OperationFailureDto
import com.offlinepdftoolbox.bridge.OperationRequestDto
import com.offlinepdftoolbox.bridge.OperationResultDto
import com.offlinepdftoolbox.isolated.AndroidParcelFdOpener
import com.offlinepdftoolbox.isolated.PdfiumIsolatedClient
import com.offlinepdftoolbox.security.PdfBoxGatekeeper
import com.offlinepdftoolbox.security.PdfBoxProcessor
import com.offlinepdftoolbox.storage.StagingJobMetadata
import com.offlinepdftoolbox.storage.StorageProvider
import com.offlinepdftoolbox.storage.TemporaryFileManager
import java.io.Closeable
import java.io.File
import java.util.Arrays
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withContext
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
        const val UNIQUE_WORK_NAME = "pdf_toolbox_queue_drainer"

        internal fun resolveForegroundServiceType(sdkInt: Int): Int? {
            return if (sdkInt >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING
            } else {
                null
            }
        }
    }

    override suspend fun doWork(): Result {
        val repository = JobQueueRepository.getInstance(applicationContext)
        if (!repository.hasQueuedJobs()) {
            return Result.success()
        }

        ensureNotificationChannel()
        try {
            setForeground(createForegroundInfo())
        } catch (e: IllegalStateException) {
            val isFgsDenied = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                e is ForegroundServiceStartNotAllowedException
            if (isFgsDenied) {
                failPendingJobsOnBackgroundRestriction(repository)
                return Result.failure()
            }
            throw e
        }

        val temporaryFileManager = TemporaryFileManager(applicationContext)
        val storageProvider = StorageProvider(applicationContext)
        val executionGateway = AttemptIsolatedExecutionStorageGateway(
            delegate = AndroidExecutionStorageGateway(storageProvider, temporaryFileManager),
            temporaryFileManager = temporaryFileManager,
            repository = repository,
        )
        val executionEngine = JobExecutionEngine(
            storageGateway = executionGateway,
            gatekeeper = PdfBoxGatekeeper(applicationContext),
            pdfBoxProcessor = PdfBoxProcessor(applicationContext),
            rustBridge = DefaultNativeRustBridge,
            renderBackend = PdfiumIsolatedClient(applicationContext),
            fdOpener = AndroidParcelFdOpener,
        )
        try {
            val drainer = QueueDrainer(
                repository = repository,
                executionEngine = executionEngine,
                deleteJobStaging = executionGateway::deleteAttemptOrJobStaging,
                cancelWatchdogMs = CANCEL_WATCHDOG_MS,
                onDeferredSlotFreed = {
                    if (repository.hasQueuedJobs()) {
                        androidx.work.WorkManager.getInstance(applicationContext).enqueueUniqueWork(
                            UNIQUE_WORK_NAME,
                            androidx.work.ExistingWorkPolicy.KEEP,
                            androidx.work.OneTimeWorkRequestBuilder<PdfJobQueueWorker>().build(),
                        )
                    }
                },
            )

            drainer.drainAll(isWorkerStopped = { isStopped })
            return Result.success()
        } finally {
            withContext(NonCancellable) {
                (executionEngine as? Closeable)?.close()
            }
        }
    }

    private fun failPendingJobsOnBackgroundRestriction(repository: JobQueueRepository) {
        val failure = OperationFailureDto(
            category = FailureCategoryDto.BACKGROUND_EXECUTION_RESTRICTED,
            whatHappenedKey = "errBackgroundRestrictedWhat",
            likelyCauseKey = "errBackgroundRestrictedCause",
            correctiveActionKey = "errBackgroundRestrictedAction",
            messageArgs = emptyMap(),
            isRetryable = true,
            requiresReauth = false,
            sanitizedDiagnostics = "fgs_start_not_allowed",
        )
        while (true) {
            val next = repository.pollNextQueued() ?: break
            repository.zeroizeCredentials(next.jobId)
            repository.markFailed(next.jobId, failure)
        }
    }

    private fun createForegroundInfo(): ForegroundInfo {
        val title = applicationContext.getString(R.string.notification_title)
        val publicText = applicationContext.getString(R.string.notification_processing_public_text)
        val privateText = applicationContext.getString(R.string.notification_processing_private_text)

        val publicPlaceholder: Notification = NotificationCompat.Builder(applicationContext, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(title)
            .setContentText(publicText)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .build()

        val privateNotification: Notification = NotificationCompat.Builder(applicationContext, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(title)
            .setContentText(privateText)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(publicPlaceholder)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .build()

        val fgsType = resolveForegroundServiceType(Build.VERSION.SDK_INT)
        return if (fgsType != null) {
            ForegroundInfo(
                NOTIFICATION_ID,
                privateNotification,
                fgsType,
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
                applicationContext.getString(R.string.notification_channel_pdf_processing_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = applicationContext.getString(
                    R.string.notification_channel_pdf_processing_description,
                )
            }
            manager.createNotificationChannel(channel)
        }
    }
}

/**
 * Sequential single-active-slot queue drainer with bounded cancellation watchdog
 * and API 35 `Service.onTimeout()` interruption handling. Extracted so JVM tests
 * can exercise watchdog teardown and timeout recovery deterministically.
 */
internal class QueueDrainer(
    private val repository: JobQueueRepository,
    private val executionEngine: JobExecutionEngine,
    private val deleteJobStaging: (String) -> Unit,
    private val cancelWatchdogMs: Long = PdfJobQueueWorker.CANCEL_WATCHDOG_MS,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val onDeferredSlotFreed: () -> Unit = {},
) {

    private sealed interface JobOutcome {
        data class Completed(val result: OperationResultDto) : JobOutcome
        data object UserCancelRequested : JobOutcome
    }

    suspend fun drainAll(isWorkerStopped: () -> Boolean = { false }) {
        while (!isWorkerStopped()) {
            val next = repository.pollNextQueued() ?: break
            runSingleJob(next, isWorkerStopped)
        }
    }

    private suspend fun runSingleJob(
        request: OperationRequestDto,
        isWorkerStopped: () -> Boolean,
    ) {
        val attemptToken = repository.currentAttemptToken(request.jobId)
        val credentials = repository.takeCredentials(request.jobId)
        val cancelSignal = CompletableDeferred<Unit>()
        repository.registerActiveCancelHook(request.jobId) {
            cancelSignal.complete(Unit)
        }

        val taskScope = CoroutineScope(SupervisorJob() + ioDispatcher)
        var activeTask: Deferred<OperationResultDto>? = null
        var cleanupDeferredToTask = false
        val postKillGraceMs = minOf(
            POST_KILL_JOIN_GRACE_MS,
            (cancelWatchdogMs / 5).coerceAtLeast(10L),
        )
        try {
            val task = taskScope.async {
                executionEngine.execute(
                    request = request,
                    passwordMap = credentials?.passwordsByInputId,
                    isCancelled = {
                        isWorkerStopped() ||
                            !repository.isCurrentAttempt(request.jobId, attemptToken) ||
                            repository.isCancelled(request.jobId)
                    },
                    onProgress = { event -> repository.emitProgress(event) },
                )
            }
            activeTask = task

            val outcome = select<JobOutcome> {
                task.onAwait { result -> JobOutcome.Completed(result) }
                cancelSignal.onAwait { JobOutcome.UserCancelRequested }
            }

            when (outcome) {
                is JobOutcome.Completed -> {
                    if (repository.isCancelled(request.jobId)) {
                        cleanupCancelledJob(request.jobId, attemptToken)
                    } else {
                        repository.markCompleted(outcome.result, expectedAttemptToken = attemptToken)
                        if (repository.isCancelled(request.jobId) &&
                            repository.isCurrentAttempt(request.jobId, attemptToken)
                        ) {
                            deleteJobStaging(request.jobId)
                        }
                    }
                }

                JobOutcome.UserCancelRequested -> {
                    val cooperativeGraceMs = (cancelWatchdogMs - postKillGraceMs).coerceAtLeast(1L)
                    val finishedCooperatively = withTimeoutOrNull(cooperativeGraceMs) {
                        task.join()
                        true
                    } ?: false

                    if (!finishedCooperatively) {
                        executionEngine.forceCancelActiveIsolatedRenderer()
                        task.cancel()
                        withTimeoutOrNull(postKillGraceMs) {
                            task.join()
                        }
                    }

                    if (!task.isCompleted) {
                        // Watchdog expired while native/PDFBox work is still winding down:
                        // keep activeJobId held until the task actually exits (single-active-slot
                        // invariant), then clean up and re-trigger queued work if needed.
                        cleanupDeferredToTask = true
                        repository.markAttemptWindingDown(request.jobId, attemptToken)
                        task.invokeOnCompletion {
                            repository.clearAttemptWindingDown(request.jobId, attemptToken)
                            cleanupCancelledJob(request.jobId, attemptToken)
                            onDeferredSlotFreed()
                        }
                    } else {
                        cleanupCancelledJob(request.jobId, attemptToken)
                    }
                }
            }
        } catch (ce: CancellationException) {
            withContext(NonCancellable) {
                executionEngine.forceCancelActiveIsolatedRenderer()
                activeTask?.cancel()
                withTimeoutOrNull(postKillGraceMs) {
                    activeTask?.join()
                }
                val task = activeTask
                if (!isWorkerStopped() && repository.isCancelled(request.jobId)) {
                    if (task == null || task.isCompleted) {
                        cleanupCancelledJob(request.jobId, attemptToken)
                    } else {
                        cleanupDeferredToTask = true
                        repository.markAttemptWindingDown(request.jobId, attemptToken)
                        task.invokeOnCompletion {
                            repository.clearAttemptWindingDown(request.jobId, attemptToken)
                            cleanupCancelledJob(request.jobId, attemptToken)
                            onDeferredSlotFreed()
                        }
                    }
                } else {
                    if (task != null && !task.isCompleted) {
                        cleanupDeferredToTask = true
                        repository.markAttemptWindingDown(request.jobId, attemptToken)
                        task.invokeOnCompletion {
                            repository.clearAttemptWindingDown(request.jobId, attemptToken)
                            if (repository.isCurrentAttempt(request.jobId, attemptToken)) {
                                deleteJobStaging(request.jobId)
                            }
                            onDeferredSlotFreed()
                        }
                    }
                    repository.markInterruptedOnTimeout(
                        request.jobId,
                        expectedAttemptToken = attemptToken,
                    )
                }
            }
            if (isWorkerStopped() || !repository.isCancelled(request.jobId)) {
                throw ce
            }
        } catch (t: Throwable) {
            if (repository.isCancelled(request.jobId)) {
                cleanupCancelledJob(request.jobId, attemptToken)
            } else {
                repository.markFailed(
                    request.jobId,
                    executionEngine.toOperationFailureDto(t),
                    expectedAttemptToken = attemptToken,
                )
                if (repository.isCancelled(request.jobId) &&
                    repository.isCurrentAttempt(request.jobId, attemptToken)
                ) {
                    deleteJobStaging(request.jobId)
                }
            }
        } finally {
            withContext(NonCancellable) {
                repository.clearActiveCancelHook(request.jobId, expectedAttemptToken = attemptToken)
                if (!cleanupDeferredToTask) {
                    taskScope.cancel()
                } else {
                    activeTask?.invokeOnCompletion { taskScope.cancel() }
                }
                credentials?.passwordsByInputId?.values?.forEach { Arrays.fill(it, 0.toByte()) }
                repository.zeroizeCredentials(request.jobId, expectedAttemptToken = attemptToken)
            }
        }
    }

    private fun cleanupCancelledJob(jobId: String, attemptToken: Long) {
        if (!repository.isCurrentAttempt(jobId, attemptToken)) {
            return
        }
        deleteJobStaging(jobId)
        repository.markStatus(
            jobId,
            JobStatusDto.CANCELLED,
            expectedAttemptToken = attemptToken,
        )
    }

    companion object {
        private const val POST_KILL_JOIN_GRACE_MS = 500L
    }
}

/**
 * Isolates per-attempt staging and `ephemeral_work` directories keyed by
 * [JobQueueRepository.currentAttemptToken] and fences cleanup so a restarted job
 * never collides with an interrupted prior attempt winding down.
 */
internal class AttemptIsolatedExecutionStorageGateway(
    private val delegate: ExecutionStorageGateway,
    private val temporaryFileManager: TemporaryFileManager,
    private val repository: JobQueueRepository,
) : ExecutionStorageGateway {

    private val attemptDirsByJobId = ConcurrentHashMap<String, Pair<Long, File>>()

    override fun validateIncomingUri(contentUri: String): Boolean =
        delegate.validateIncomingUri(contentUri)

    override fun hasSufficientHeadroom(targetDir: File, estimatedInputBytes: Long): Boolean =
        delegate.hasSufficientHeadroom(targetDir, estimatedInputBytes)

    override fun stageInputToFile(contentUri: String, targetFile: File, stagingRoot: File): Long =
        delegate.stageInputToFile(contentUri, targetFile, stagingRoot)

    override fun jobDir(jobId: String): File {
        val token = repository.currentAttemptToken(jobId)
        val jobRoot = temporaryFileManager.jobDir(jobId)
        val attemptDir = File(jobRoot, "attempt_$token").apply { mkdirs() }
        attemptDirsByJobId[jobId] = token to attemptDir
        return attemptDir
    }

    override fun ephemeralTempDir(jobId: String, attemptToken: String): File {
        val jobDirectory = attemptDirsByJobId[jobId]?.second ?: jobDir(jobId)
        val safeAttempt = StorageProvider.sanitizeSegment(attemptToken, fallback = "attempt")
        return File(jobDirectory, "ephemeral_work_$safeAttempt").apply { mkdirs() }
    }

    override fun writeJobManifest(metadata: StagingJobMetadata) =
        delegate.writeJobManifest(metadata)

    override fun markPurgeOnSessionEnd(jobId: String) =
        delegate.markPurgeOnSessionEnd(jobId)

    override fun deleteJobStaging(jobId: String) {
        deleteAttemptOrJobStaging(jobId)
    }

    fun deleteAttemptOrJobStaging(jobId: String) {
        val recorded = attemptDirsByJobId.remove(jobId)
        if (recorded != null) {
            val (token, attemptDir) = recorded
            if (attemptDir.exists()) {
                attemptDir.deleteRecursively()
            }
            if (repository.isCurrentAttempt(jobId, token) && !repository.isAttemptWindingDown(jobId)) {
                val jobRoot = temporaryFileManager.jobDir(jobId)
                if (jobRoot.listFiles().isNullOrEmpty()) {
                    jobRoot.deleteRecursively()
                }
            }
            return
        }
        if (!repository.isAttemptWindingDown(jobId)) {
            delegate.deleteJobStaging(jobId)
        }
    }

    override fun purgeEphemeralTempRoot() {
        val protectedIds = HashSet<String>().apply {
            addAll(repository.protectedStagingJobIds())
            addAll(repository.windingDownJobIds())
        }
        val protectedSafePrefixes = protectedIds.flatMap { id ->
            val safe = StorageProvider.sanitizeSegment(id, fallback = "job")
            listOf(id, safe, "${id}_attempt_", "${safe}_attempt_")
        }

        val filesRoot = temporaryFileManager.stagingRoot.parentFile ?: temporaryFileManager.stagingRoot
        val legacyRoot = File(filesRoot, "ephemeral_work")
        if (legacyRoot.isDirectory) {
            for (child in legacyRoot.listFiles() ?: emptyArray()) {
                val name = child.name
                val isProtected = protectedIds.contains(name) ||
                    protectedSafePrefixes.any { prefix ->
                        if (prefix.endsWith("_attempt_")) name.startsWith(prefix) else name == prefix
                    }
                if (!isProtected) {
                    child.deleteRecursively()
                }
            }
        }

        val jobDirs = temporaryFileManager.stagingRoot.listFiles() ?: return
        for (dir in jobDirs) {
            if (!dir.isDirectory) continue
            if (dir.name in protectedIds || dir.name in protectedSafePrefixes) continue
            dir.walkTopDown().maxDepth(2).forEach { candidate ->
                if (candidate.isDirectory && candidate.name.startsWith("ephemeral_work_")) {
                    candidate.deleteRecursively()
                }
            }
        }
    }
}
