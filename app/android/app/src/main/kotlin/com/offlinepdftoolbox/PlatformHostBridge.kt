package com.offlinepdftoolbox

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.BackgroundJobHostApi
import com.offlinepdftoolbox.bridge.FlutterError
import com.offlinepdftoolbox.bridge.JobEventsFlutterApi
import com.offlinepdftoolbox.bridge.JobRecoveryMetadataDto
import com.offlinepdftoolbox.bridge.JobStatusDto
import com.offlinepdftoolbox.bridge.OperationCredentialsDto
import com.offlinepdftoolbox.bridge.OperationFailureDto
import com.offlinepdftoolbox.bridge.OperationRequestDto
import com.offlinepdftoolbox.bridge.OperationResultDto
import com.offlinepdftoolbox.bridge.PdfGatekeeperHostApi
import com.offlinepdftoolbox.bridge.PdfInspectionResultDto
import com.offlinepdftoolbox.bridge.ProgressEventDto
import com.offlinepdftoolbox.bridge.ThumbnailResultDto
import com.offlinepdftoolbox.isolated.IsolatedRenderErrorKey
import com.offlinepdftoolbox.isolated.IsolatedRenderException
import com.offlinepdftoolbox.isolated.PdfiumIsolatedClient
import com.offlinepdftoolbox.security.PdfBoxGatekeeper
import com.offlinepdftoolbox.storage.ShareProvider
import com.offlinepdftoolbox.storage.StorageProvider
import com.offlinepdftoolbox.storage.TemporaryFileManager
import com.offlinepdftoolbox.worker.JobEventListener
import com.offlinepdftoolbox.worker.JobQueueRepository
import com.offlinepdftoolbox.worker.PdfJobQueueWorker
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.util.Arrays
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/**
 * Activity-scoped UI/Intent/Window callbacks required by [PlatformHostBridge]
 * for `com.offlinepdftoolbox/platform_shell` calls.
 */
interface PlatformShellActivityDelegate {
    fun launchDocumentPicker(
        mimeTypes: List<String>,
        allowMultiple: Boolean,
        result: MethodChannel.Result,
    )

    fun launchSaveDestinationPicker(
        suggestedFilename: String,
        mimeType: String,
        isDirectoryTree: Boolean,
        result: MethodChannel.Result,
    )

    fun startActivitySafely(intent: Intent): Boolean
    fun setSecureScreenEnabled(enabled: Boolean)
    fun requestPostNotificationsIfNeeded()
}

/**
 * Host implementation of [PdfGatekeeperHostApi], [BackgroundJobHostApi], and
 * the `com.offlinepdftoolbox/platform_shell` [MethodChannel] (ADR-001..ADR-004).
 */
class PlatformHostBridge(
    context: Context,
    private val activityDelegate: PlatformShellActivityDelegate,
) : PdfGatekeeperHostApi,
    BackgroundJobHostApi,
    MethodChannel.MethodCallHandler,
    JobEventListener {

    private data class SessionRecord(
        val sessionId: String,
        val sessionDir: File,
        val sourcePdfFile: File?,
        val encryptedRenderFile: File?,
        val isEncrypted: Boolean,
        val isAuthenticated: Boolean,
    )

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val storageProvider = StorageProvider(appContext)
    private val temporaryFileManager = TemporaryFileManager(appContext)
    private val shareProvider = ShareProvider(appContext, temporaryFileManager)
    private val gatekeeper = PdfBoxGatekeeper(appContext)
    private val pdfiumClient = PdfiumIsolatedClient(appContext)
    private val repository = JobQueueRepository.getInstance(appContext)

    private val sessions = ConcurrentHashMap<String, SessionRecord>()
    private val pickedCacheByUri = ConcurrentHashMap<String, File>()
    private val sessionsRoot = File(appContext.cacheDir, SESSIONS_DIR).apply { mkdirs() }
    private val inspectTmpRoot = File(appContext.cacheDir, INSPECT_TMP_DIR).apply { mkdirs() }
    private val pickedCacheRoot = File(appContext.cacheDir, PICKED_CACHE_DIR).apply { mkdirs() }

    @Volatile
    private var eventsApi: JobEventsFlutterApi? = null

    fun attachEventsApi(api: JobEventsFlutterApi) {
        eventsApi = api
        repository.addListener(this)
    }

    fun detachEventsApi() {
        repository.removeListener(this)
        eventsApi = null
    }

    fun dispose() {
        detachEventsApi()
        for (sessionId in sessions.keys.toList()) {
            sessions.remove(sessionId)?.sessionDir?.deleteRecursively()
        }
        sessionsRoot.deleteRecursively()
        inspectTmpRoot.deleteRecursively()
        pickedCacheByUri.clear()
        pickedCacheRoot.deleteRecursively()
        File(appContext.cacheDir, PdfiumIsolatedClient.THUMBS_DIR_NAME).deleteRecursively()
        shareProvider.cleanupShareTmp()
        pdfiumClient.close()
        ioScope.cancel()
    }

    // -------------------------------------------------------------------------
    // PdfGatekeeperHostApi (Pigeon)
    // -------------------------------------------------------------------------

    override fun inspectAndAuthenticate(
        contentUri: String,
        passwordBytes: ByteArray?,
        callback: (Result<PdfInspectionResultDto>) -> Unit,
    ) {
        val pwdCopy = passwordBytes?.copyOf()
        zeroizeBytes(passwordBytes)

        ioScope.launch {
            var tempInspectFile: File? = null
            try {
                val (fileToInspect, isTemp) = resolveReadableInputFile(
                    contentUriOrPath = contentUri,
                    tempDir = inspectTmpRoot,
                    tempFilename = ".inspect_${UUID.randomUUID()}.pdf",
                )
                if (isTemp) {
                    tempInspectFile = fileToInspect
                }
                val result = gatekeeper.inspectAndAuthenticate(
                    stagedFile = fileToInspect,
                    passwordBytes = pwdCopy?.copyOf(),
                )
                val normalizedResult = if (isTemp) {
                    result.copy(stagedPath = contentUri)
                } else {
                    result
                }
                replyOnMain { callback(Result.success(normalizedResult)) }
            } catch (t: Throwable) {
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            } finally {
                zeroizeBytes(pwdCopy)
                if (tempInspectFile != null && tempInspectFile.exists()) {
                    tempInspectFile.delete()
                }
            }
        }
    }

    override fun openSession(
        contentUri: String,
        passwordBytes: ByteArray?,
        callback: (Result<String>) -> Unit,
    ) {
        val hasPassword = passwordBytes != null
        val pwdCopy = passwordBytes?.copyOf()
        zeroizeBytes(passwordBytes)

        ioScope.launch {
            val sessionId = UUID.randomUUID().toString()
            val sessionDir = File(sessionsRoot, sessionId)
            try {
                if (!StorageProvider.isWithinRoot(sessionsRoot, sessionDir)) {
                    throw FlutterError("invalid_input_or_range", "errInvalidInputWhat", null)
                }
                sessionDir.mkdirs()

                val (sourceFile, ownsSourceFile) = resolveReadableInputFile(
                    contentUriOrPath = contentUri,
                    tempDir = sessionDir,
                    tempFilename = "source.pdf",
                )

                val inspection = gatekeeper.inspectAndAuthenticate(
                    stagedFile = sourceFile,
                    passwordBytes = pwdCopy?.copyOf(),
                )

                val record = if (!inspection.isEncrypted) {
                    SessionRecord(
                        sessionId = sessionId,
                        sessionDir = sessionDir,
                        sourcePdfFile = sourceFile,
                        encryptedRenderFile = null,
                        isEncrypted = false,
                        isAuthenticated = true,
                    )
                } else if (inspection.authRole == AuthRoleDto.NONE) {
                    if (hasPassword) {
                        throw FlutterError("invalid_password", "errInvalidPasswordWhat", null)
                    }
                    // Allow staging encrypted inputs when passwordBytes is null; fail closed on render until authenticated.
                    SessionRecord(
                        sessionId = sessionId,
                        sessionDir = sessionDir,
                        sourcePdfFile = sourceFile,
                        encryptedRenderFile = null,
                        isEncrypted = true,
                        isAuthenticated = false,
                    )
                } else {
                    val encRenderFile = File(sessionDir, "render.enc")
                    decryptPdfToEncryptedTempFile(sourceFile, encRenderFile, pwdCopy)
                    if (ownsSourceFile && sourceFile.exists()) {
                        sourceFile.delete()
                    }
                    SessionRecord(
                        sessionId = sessionId,
                        sessionDir = sessionDir,
                        sourcePdfFile = null,
                        encryptedRenderFile = encRenderFile,
                        isEncrypted = true,
                        isAuthenticated = true,
                    )
                }

                sessions[sessionId] = record
                replyOnMain { callback(Result.success(sessionId)) }
            } catch (t: Throwable) {
                sessionDir.deleteRecursively()
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            } finally {
                zeroizeBytes(pwdCopy)
            }
        }
    }

    override fun closeSession(
        sessionId: String,
        callback: (Result<Unit>) -> Unit,
    ) {
        ioScope.launch {
            try {
                val removed = sessions.remove(sessionId)
                removed?.sessionDir?.deleteRecursively()
                val safeThumbDir = File(
                    File(appContext.cacheDir, PdfiumIsolatedClient.THUMBS_DIR_NAME),
                    sessionId.replace(Regex("[^a-zA-Z0-9_-]"), "_").trim('_').ifEmpty { "session" }.take(64),
                )
                if (safeThumbDir.exists()) {
                    safeThumbDir.deleteRecursively()
                }
                replyOnMain { callback(Result.success(Unit)) }
            } catch (t: Throwable) {
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            }
        }
    }

    override fun renderThumbnailToFile(
        sessionId: String,
        pageIndex: Long,
        maxEdgePx: Long,
        callback: (Result<ThumbnailResultDto>) -> Unit,
    ) {
        ioScope.launch {
            var transientRenderFile: File? = null
            try {
                val session = sessions[sessionId]
                    ?: throw FlutterError("invalid_input_or_range", "errDocumentSessionClosedWhat", null)
                if (session.isEncrypted && !session.isAuthenticated) {
                    throw FlutterError("invalid_password", "errInvalidPasswordWhat", null)
                }

                val pdfToRender = if (session.encryptedRenderFile != null) {
                    session.sessionDir.mkdirs()
                    val tmp = File(session.sessionDir, ".tmp_render_${UUID.randomUUID()}.pdf")
                    transientRenderFile = tmp
                    temporaryFileManager.openEncryptedTempInput(session.encryptedRenderFile).use { input ->
                        tmp.outputStream().use { output ->
                            StorageProvider.copyBounded(input, output)
                            output.flush()
                        }
                    }
                    tmp
                } else {
                    session.sourcePdfFile
                        ?: throw FlutterError("invalid_input_or_range", "errDocumentSessionClosedWhat", null)
                }

                val thumb = pdfiumClient.renderThumbnailToFile(
                    pdfFile = pdfToRender,
                    cacheDir = appContext.cacheDir,
                    sessionId = sessionId,
                    pageIndex = pageIndex.toInt(),
                    maxEdgePx = maxEdgePx.toInt(),
                )
                replyOnMain { callback(Result.success(thumb)) }
            } catch (t: Throwable) {
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            } finally {
                if (transientRenderFile != null && transientRenderFile.exists()) {
                    transientRenderFile.delete()
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // BackgroundJobHostApi (Pigeon)
    // -------------------------------------------------------------------------

    override fun enqueueJob(
        request: OperationRequestDto,
        credentials: OperationCredentialsDto?,
        callback: (Result<Unit>) -> Unit,
    ) {
        val clonedCredentials = credentials?.let { creds ->
            if (creds.passwordsByInputId.isEmpty()) {
                null
            } else {
                val map = HashMap<String, ByteArray>(creds.passwordsByInputId.size)
                for ((inputId, bytes) in creds.passwordsByInputId) {
                    map[inputId] = bytes.copyOf()
                }
                OperationCredentialsDto(map)
            }
        }
        if (credentials != null) {
            for (bytes in credentials.passwordsByInputId.values) {
                Arrays.fill(bytes, 0.toByte())
            }
        }

        val launchJob = ioScope.launch {
            try {
                // Pre-stage SAF inputs while the foreground Activity URI grant is active
                // so non-persistable OEM/document-provider grants never expire before WorkManager runs.
                val jobRoot = temporaryFileManager.jobDir(request.jobId)
                val preStageDir = File(jobRoot, ".pre_staged").apply { mkdirs() }
                for (input in request.inputs) {
                    val uri = runCatching { Uri.parse(input.contentUri) }.getOrNull() ?: continue
                    if (!storageProvider.validateIncomingUri(uri)) {
                        throw FlutterError("uri_access_denied_or_expired", "errUriAccessDeniedWhat", null)
                    }
                    val safeId = StorageProvider.sanitizeSegment(input.inputId, fallback = "in")
                    val preStagedFile = File(preStageDir, safeId)
                    if (!preStagedFile.isFile) {
                        val cachedPicked = pickedCacheByUri[input.contentUri]?.takeIf { it.isFile }
                        if (cachedPicked != null) {
                            cachedPicked.copyTo(preStagedFile, overwrite = true)
                        } else {
                            storageProvider.stageInputToFile(uri, preStagedFile, preStageDir)
                        }
                    }
                }

                repository.enqueue(request, clonedCredentials)

                val workRequest = OneTimeWorkRequestBuilder<PdfJobQueueWorker>().build()
                WorkManager.getInstance(appContext).enqueueUniqueWork(
                    PdfJobQueueWorker.UNIQUE_WORK_NAME,
                    ExistingWorkPolicy.APPEND_OR_REPLACE,
                    workRequest,
                )
                replyOnMain { callback(Result.success(Unit)) }
            } catch (t: Throwable) {
                repository.zeroizeCredentials(request.jobId)
                temporaryFileManager.deleteJobStaging(request.jobId)
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            } finally {
                if (clonedCredentials != null) {
                    for (bytes in clonedCredentials.passwordsByInputId.values) {
                        Arrays.fill(bytes, 0.toByte())
                    }
                }
            }
        }
        launchJob.invokeOnCompletion {
            if (clonedCredentials != null) {
                for (bytes in clonedCredentials.passwordsByInputId.values) {
                    Arrays.fill(bytes, 0.toByte())
                }
            }
        }
    }

    override fun cancelJob(
        jobId: String,
        callback: (Result<Unit>) -> Unit,
    ) {
        ioScope.launch {
            try {
                val isActive = repository.requestCancel(jobId)
                if (!isActive && repository.getJobStatus(jobId) != JobStatusDto.COMPLETED) {
                    temporaryFileManager.deleteJobStaging(jobId)
                }
                replyOnMain { callback(Result.success(Unit)) }
            } catch (t: Throwable) {
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            }
        }
    }

    override fun getRecoveryRecords(
        callback: (Result<List<JobRecoveryMetadataDto>>) -> Unit,
    ) {
        ioScope.launch {
            try {
                val records = repository.getRecoveryRecords().map { record ->
                    JobRecoveryMetadataDto(
                        jobId = record.jobId,
                        operationType = record.operationType,
                        request = record.request,
                        status = record.status,
                        createdAtEpochMs = record.createdAtEpochMs,
                        interruptedAtEpochMs = record.interruptedAtEpochMs,
                        requiresReauthOnRestart = record.requiresReauthOnRestart,
                    )
                }
                replyOnMain { callback(Result.success(records)) }
            } catch (t: Throwable) {
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            }
        }
    }

    override fun commitStagingToSaf(
        jobId: String,
        destinationTreeOrFileUri: String,
        callback: (Result<Unit>) -> Unit,
    ) {
        ioScope.launch {
            try {
                val destUri = runCatching { Uri.parse(destinationTreeOrFileUri) }.getOrNull()
                if (destUri == null || !storageProvider.validateIncomingUri(destUri)) {
                    throw FlutterError("uri_access_denied_or_expired", "errUriAccessDeniedWhat", null)
                }

                val jobDir = temporaryFileManager.jobDir(jobId)
                val stagedPairs = resolveStagedArtifactsForCommit(jobId, jobDir)
                if (stagedPairs.isEmpty()) {
                    throw FlutterError("invalid_input_or_range", "errNoStagedArtifactsWhat", null)
                }

                if (DocumentsContract.isTreeUri(destUri)) {
                    storageProvider.commitFilesToSafTree(stagedPairs, destUri)
                } else {
                    if (stagedPairs.size != 1) {
                        throw FlutterError("invalid_input_or_range", "errMultiFileRequiresFolderUri", null)
                    }
                    storageProvider.commitFileToSafDocument(stagedPairs.single().first, destUri)
                }

                // Mark saved while preserving Results Open/Share until next cleanup sweep.
                temporaryFileManager.markSavedToUserDestination(jobId, deleteImmediately = false)
                replyOnMain { callback(Result.success(Unit)) }
            } catch (t: Throwable) {
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            }
        }
    }

    override fun discardStaging(
        jobId: String,
        callback: (Result<Unit>) -> Unit,
    ) {
        ioScope.launch {
            try {
                temporaryFileManager.deleteJobStaging(jobId)
                replyOnMain { callback(Result.success(Unit)) }
            } catch (t: Throwable) {
                replyOnMain { callback(Result.failure(toFlutterError(t))) }
            }
        }
    }

    // -------------------------------------------------------------------------
    // MethodChannel ("com.offlinepdftoolbox/platform_shell")
    // -------------------------------------------------------------------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickDocuments" -> {
                val mimeTypes = call.argument<List<String>>("mimeTypes") ?: listOf("application/pdf")
                val allowMultiple = call.argument<Boolean>("allowMultiple") ?: false
                activityDelegate.launchDocumentPicker(mimeTypes, allowMultiple, result)
            }

            "pickSaveDestination" -> {
                val suggestedFilename = call.argument<String>("suggestedFilename") ?: "output.pdf"
                val mimeType = call.argument<String>("mimeType") ?: "application/pdf"
                val isDirectoryTree = call.argument<Boolean>("isDirectoryTree") ?: false
                activityDelegate.launchSaveDestinationPicker(
                    suggestedFilename = suggestedFilename,
                    mimeType = mimeType,
                    isDirectoryTree = isDirectoryTree,
                    result = result,
                )
            }

            "openArtifact" -> {
                val stagedPath = call.argument<String>("stagedPath")
                val filename = call.argument<String>("filename") ?: "document"
                val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
                handleOpenArtifact(stagedPath, filename, mimeType, result)
            }

            "shareArtifacts" -> {
                val rawList = call.argument<List<Map<String, Any?>>>("artifacts") ?: emptyList()
                handleShareArtifacts(rawList, result)
            }

            "setSecureScreen" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                activityDelegate.setSecureScreenEnabled(enabled)
                result.success(null)
            }

            "getStagingStats" -> {
                ioScope.launch {
                    try {
                        val totalBytes = temporaryFileManager.totalStagingBytes()
                        val payload = mapOf(
                            "totalBytes" to totalBytes,
                            "retentionHours" to 24,
                        )
                        replyOnMain { result.success(payload) }
                    } catch (t: Throwable) {
                        val err = toFlutterError(t)
                        replyOnMain { result.error(err.code, err.message, err.details) }
                    }
                }
            }

            "clearManualStaging" -> {
                val protectedFromUi = call.argument<List<String>>("protectedJobIds") ?: emptyList()
                ioScope.launch {
                    try {
                        val protectedAll = HashSet<String>(protectedFromUi)
                        protectedAll.addAll(repository.protectedStagingJobIds())
                        val freed = temporaryFileManager.clearManualCompletedOutputs(protectedAll)
                        shareProvider.cleanupShareTmp()
                        replyOnMain { result.success(freed) }
                    } catch (t: Throwable) {
                        val err = toFlutterError(t)
                        replyOnMain { result.error(err.code, err.message, err.details) }
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    // -------------------------------------------------------------------------
    // JobEventListener -> JobEventsFlutterApi (Main Thread)
    // -------------------------------------------------------------------------

    override fun onProgress(event: ProgressEventDto) {
        mainHandler.post {
            eventsApi?.onProgress(event) {}
        }
    }

    override fun onCompleted(result: OperationResultDto) {
        mainHandler.post {
            eventsApi?.onCompleted(result) {}
        }
    }

    override fun onFailed(jobId: String, failure: OperationFailureDto) {
        mainHandler.post {
            eventsApi?.onFailed(jobId, failure) {}
        }
    }

    override fun onJobStatusChanged(jobId: String, status: JobStatusDto) {
        mainHandler.post {
            eventsApi?.onJobStatusChanged(jobId, status) {}
        }
    }

    // -------------------------------------------------------------------------
    // Activity SAF Helpers
    // -------------------------------------------------------------------------

    fun buildPickedInputReference(uri: Uri): Map<String, Any>? {
        if (!storageProvider.validateIncomingUri(uri)) {
            return null
        }
        storageProvider.tryTakePersistableReadPermission(uri)
        val inputId = UUID.randomUUID().toString()
        val displayName = storageProvider.querySanitizedDisplayName(uri, fallback = "document.pdf")
        val mimeType = appContext.contentResolver.getType(uri) ?: "application/octet-stream"
        var sizeBytes = queryDocumentSize(uri)

        // Stage immediately while the Activity's ACTION_OPEN_DOCUMENT grant is fresh so
        // non-persistable OEM/provider grants remain readable for inspect and WorkManager.
        val uriKey = uri.toString()
        val cachedFile = File(pickedCacheRoot, inputId)
        val stagedBytes = runCatching {
            pickedCacheRoot.mkdirs()
            storageProvider.stageInputToFile(uri, cachedFile, pickedCacheRoot)
        }.getOrNull()
        if (stagedBytes != null && cachedFile.isFile) {
            pickedCacheByUri[uriKey] = cachedFile
            if (sizeBytes <= 0L) {
                sizeBytes = stagedBytes
            }
        } else if (cachedFile.exists()) {
            cachedFile.delete()
        }

        return mapOf(
            "inputId" to inputId,
            "contentUri" to uriKey,
            "displayName" to displayName,
            "mimeType" to mimeType,
            "sizeBytes" to sizeBytes,
        )
    }

    fun isValidIncomingSafUri(uri: Uri): Boolean = storageProvider.validateIncomingUri(uri)

    // -------------------------------------------------------------------------
    // Private Helpers
    // -------------------------------------------------------------------------

    private fun handleOpenArtifact(
        stagedPath: String?,
        filename: String,
        mimeType: String,
        result: MethodChannel.Result,
    ) {
        if (stagedPath.isNullOrBlank()) {
            result.success(false)
            return
        }
        ioScope.launch {
            try {
                val file = File(stagedPath)
                if (!file.isFile || !StorageProvider.isWithinRoot(temporaryFileManager.stagingRoot, file)) {
                    replyOnMain { result.success(false) }
                    return@launch
                }
                val intent = shareProvider.createOpenIntent(file, mimeType, filename)
                replyOnMain {
                    result.success(activityDelegate.startActivitySafely(intent))
                }
            } catch (_: Throwable) {
                replyOnMain { result.success(false) }
            }
        }
    }

    private fun handleShareArtifacts(
        rawList: List<Map<String, Any?>>,
        result: MethodChannel.Result,
    ) {
        if (rawList.isEmpty()) {
            result.success(false)
            return
        }
        ioScope.launch {
            try {
                val stagingRoot = temporaryFileManager.stagingRoot
                val refs = ArrayList<Triple<File, String, String>>(rawList.size)
                for (item in rawList) {
                    val path = item["stagedPath"] as? String ?: continue
                    val filename = item["filename"] as? String ?: "document"
                    val mimeType = item["mimeType"] as? String ?: "application/octet-stream"
                    val file = File(path)
                    if (!file.isFile || !StorageProvider.isWithinRoot(stagingRoot, file)) {
                        replyOnMain { result.success(false) }
                        return@launch
                    }
                    refs.add(Triple(file, filename, mimeType))
                }
                if (refs.isEmpty()) {
                    replyOnMain { result.success(false) }
                    return@launch
                }

                val intent = if (refs.size == 1) {
                    val (file, name, mime) = refs.single()
                    shareProvider.createShareIntent(file, mime, name)
                } else {
                    val commonMime = resolveCommonMimeType(refs.map { it.third })
                    shareProvider.createShareMultipleIntent(
                        stagedFiles = refs.map { it.first to it.second },
                        mimeType = commonMime,
                    )
                }

                val chooser = Intent.createChooser(intent, null).apply {
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                replyOnMain {
                    result.success(activityDelegate.startActivitySafely(chooser))
                }
            } catch (_: Throwable) {
                replyOnMain { result.success(false) }
            }
        }
    }

    private fun resolveCommonMimeType(mimes: List<String>): String {
        val distinct = mimes.distinct()
        if (distinct.size == 1) return distinct.single()
        return if (distinct.all { it.startsWith("image/") }) "image/*" else "*/*"
    }

    private fun resolveReadableInputFile(
        contentUriOrPath: String,
        tempDir: File,
        tempFilename: String,
    ): Pair<File, Boolean> {
        val trimmed = contentUriOrPath.trim()
        if (trimmed.startsWith("content://", ignoreCase = true)) {
            val cachedPicked = pickedCacheByUri[trimmed]?.takeIf { it.isFile }
            if (cachedPicked != null) {
                return cachedPicked to false
            }
            val uri = Uri.parse(trimmed)
            if (!storageProvider.validateIncomingUri(uri)) {
                throw FlutterError("uri_access_denied_or_expired", "errUriAccessDeniedWhat", null)
            }
            val tmpFile = File(tempDir, tempFilename)
            storageProvider.stageInputToFile(uri, tmpFile, tempDir)
            return tmpFile to true
        }
        if (trimmed.startsWith("file://", ignoreCase = true)) {
            throw FlutterError("uri_access_denied_or_expired", "errUriAccessDeniedWhat", null)
        }
        val localFile = File(trimmed)
        val inPrivateStorage = StorageProvider.isWithinRoot(appContext.filesDir, localFile) ||
            StorageProvider.isWithinRoot(appContext.cacheDir, localFile)
        if (!inPrivateStorage || !localFile.isFile) {
            throw FlutterError("uri_access_denied_or_expired", "errUriAccessDeniedWhat", null)
        }
        return localFile to false
    }

    private fun decryptPdfToEncryptedTempFile(
        sourceFile: File,
        encryptedDestFile: File,
        passwordBytes: ByteArray?,
    ) {
        temporaryFileManager.openEncryptedTempOutput(encryptedDestFile).use { encOut ->
            PdfBoxGatekeeper.decryptPdfToOutputStream(sourceFile, passwordBytes, encOut)
        }
    }

    private fun resolveStagedArtifactsForCommit(
        jobId: String,
        jobDir: File,
    ): List<Pair<File, String>> {
        val fromRepo = repository.getCompletedArtifacts(jobId)
        if (!fromRepo.isNullOrEmpty()) {
            return fromRepo.mapNotNull { artifact ->
                val f = File(artifact.stagedPath)
                if (f.isFile && StorageProvider.isWithinRoot(jobDir, f)) {
                    f to artifact.filename
                } else {
                    null
                }
            }
        }
        return (jobDir.listFiles() ?: emptyArray())
            .filter { it.isFile && !it.name.startsWith(".") }
            .sortedBy { it.name }
            .map { it to it.name }
    }

    private fun queryDocumentSize(uri: Uri): Long = storageProvider.queryDocumentSize(uri)

    private fun toFlutterError(t: Throwable): FlutterError = when (t) {
        is FlutterError -> t
        is SecurityException -> FlutterError("uri_access_denied_or_expired", "errUriAccessDeniedWhat", null)
        is IsolatedRenderException -> {
            val code = when (t.errorKey) {
                IsolatedRenderErrorKey.INVALID_INPUT_FILE,
                IsolatedRenderErrorKey.INVALID_PAGE_INDEX,
                IsolatedRenderErrorKey.INVALID_MAX_EDGE,
                IsolatedRenderErrorKey.INVALID_CUSTOM_DPI,
                IsolatedRenderErrorKey.INVALID_CUSTOM_QUALITY,
                IsolatedRenderErrorKey.INVALID_OR_EMPTY_PDF,
                IsolatedRenderErrorKey.PATH_CONTAINMENT_VIOLATION -> "invalid_input_or_range"

                IsolatedRenderErrorKey.BIND_FAILED,
                IsolatedRenderErrorKey.BIND_TIMEOUT,
                IsolatedRenderErrorKey.SERVICE_DISCONNECTED,
                IsolatedRenderErrorKey.RENDER_FAILED -> "internal_error"
            }
            FlutterError(code, t.errorKey.key, null)
        }

        is OutOfMemoryError -> FlutterError("out_of_memory", "errOutOfMemoryWhat", null)
        is IOException -> {
            val msg = t.message.orEmpty()
            val isNoSpace = msg.contains("ENOSPC", ignoreCase = true) ||
                msg.contains("No space", ignoreCase = true)
            val isUriOpenFailure = t is java.io.FileNotFoundException ||
                msg.contains("Unable to open SAF input stream", ignoreCase = true)
            when {
                isNoSpace -> FlutterError("insufficient_storage", "errInsufficientStorageWhat", null)
                isUriOpenFailure -> FlutterError("uri_access_denied_or_expired", "errUriAccessDeniedWhat", null)
                else -> FlutterError("internal_error", "errInternalWhat", null)
            }
        }

        else -> FlutterError("internal_error", "errInternalWhat", null)
    }

    private fun zeroizeBytes(bytes: ByteArray?) {
        if (bytes != null) {
            Arrays.fill(bytes, 0.toByte())
        }
    }

    private inline fun replyOnMain(crossinline block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post { block() }
        }
    }

    companion object {
        const val PLATFORM_SHELL_CHANNEL = "com.offlinepdftoolbox/platform_shell"
        const val SESSIONS_DIR = "sessions"
        const val INSPECT_TMP_DIR = "inspect_tmp"
        const val PICKED_CACHE_DIR = "picked_cache"
    }
}
