package com.offlinepdftoolbox.worker

import android.content.Context
import android.net.Uri
import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import com.offlinepdftoolbox.bridge.FailureCategoryDto
import com.offlinepdftoolbox.bridge.MetadataPolicyDto
import com.offlinepdftoolbox.bridge.OperationFailureDto
import com.offlinepdftoolbox.bridge.OperationRequestDto
import com.offlinepdftoolbox.bridge.OperationResultDto
import com.offlinepdftoolbox.bridge.OperationTypeDto
import com.offlinepdftoolbox.bridge.OutputArtifactDto
import com.offlinepdftoolbox.bridge.OutputEncryptionPolicyDto
import com.offlinepdftoolbox.bridge.PdfInspectionResultDto
import com.offlinepdftoolbox.bridge.PdfPermissionFlagsDto
import com.offlinepdftoolbox.bridge.ProgressEventDto
import com.offlinepdftoolbox.bridge.ProgressPhaseDto
import com.offlinepdftoolbox.bridge.ProgressUnitDto
import com.offlinepdftoolbox.isolated.AndroidParcelFdOpener
import com.offlinepdftoolbox.isolated.ImageOutputFormat
import com.offlinepdftoolbox.isolated.ImagePackagingMode
import com.offlinepdftoolbox.isolated.ImageQualityPreset
import com.offlinepdftoolbox.isolated.IsolatedRenderErrorKey
import com.offlinepdftoolbox.isolated.IsolatedRenderException
import com.offlinepdftoolbox.isolated.ParcelFdOpener
import com.offlinepdftoolbox.isolated.PdfToImagesOptions
import com.offlinepdftoolbox.isolated.PdfToImagesProcessor
import com.offlinepdftoolbox.isolated.PdfiumIsolatedClient
import com.offlinepdftoolbox.isolated.RenderBackend
import com.offlinepdftoolbox.rust.PdfOxideJniBridge
import com.offlinepdftoolbox.security.MergeInputSpec
import com.offlinepdftoolbox.security.OrganizePageSpec
import com.offlinepdftoolbox.security.OutputProtectionSpec
import com.offlinepdftoolbox.security.PdfBoxGatekeeper
import com.offlinepdftoolbox.security.PdfBoxOperationException
import com.offlinepdftoolbox.security.PdfBoxProcessor
import com.offlinepdftoolbox.security.SplitMethod
import com.offlinepdftoolbox.storage.StagingJobMetadata
import com.offlinepdftoolbox.storage.StorageProvider
import com.offlinepdftoolbox.storage.TemporaryFileManager
import java.io.BufferedOutputStream
import java.io.Closeable
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.util.Arrays
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlinx.coroutines.CancellationException

/**
 * Storage & staging abstraction consumed by [JobExecutionEngine] so production
 * code uses [StorageProvider] + [TemporaryFileManager] while JVM tests can supply
 * deterministic local file stagers without Android `ContentResolver` or `StatFs`.
 */
interface ExecutionStorageGateway {
    fun validateIncomingUri(contentUri: String): Boolean
    fun hasSufficientHeadroom(targetDir: File, estimatedInputBytes: Long): Boolean
    fun stageInputToFile(contentUri: String, targetFile: File, stagingRoot: File): Long
    fun jobDir(jobId: String): File
    fun writeJobManifest(metadata: StagingJobMetadata)
    fun markPurgeOnSessionEnd(jobId: String)
    fun deleteJobStaging(jobId: String)

    fun ephemeralTempDir(jobId: String, attemptToken: String = "default"): File {
        val jobDirectory = jobDir(jobId)
        val safeAttempt = StorageProvider.sanitizeSegment(attemptToken, fallback = "attempt")
        return File(jobDirectory, "ephemeral_work_$safeAttempt").apply { mkdirs() }
    }

    fun purgeEphemeralTempRoot() = Unit
}

/**
 * Production [ExecutionStorageGateway] backed by [StorageProvider] and [TemporaryFileManager].
 */
class AndroidExecutionStorageGateway(
    private val storageProvider: StorageProvider,
    private val temporaryFileManager: TemporaryFileManager,
) : ExecutionStorageGateway {
    override fun validateIncomingUri(contentUri: String): Boolean {
        val uri = runCatching { Uri.parse(contentUri) }.getOrNull() ?: return false
        return storageProvider.validateIncomingUri(uri)
    }

    override fun hasSufficientHeadroom(targetDir: File, estimatedInputBytes: Long): Boolean =
        storageProvider.hasSufficientHeadroom(targetDir, estimatedInputBytes)

    override fun stageInputToFile(contentUri: String, targetFile: File, stagingRoot: File): Long =
        storageProvider.stageInputToFile(Uri.parse(contentUri), targetFile, stagingRoot)

    override fun jobDir(jobId: String): File = temporaryFileManager.jobDir(jobId)

    override fun writeJobManifest(metadata: StagingJobMetadata) =
        temporaryFileManager.writeJobManifest(metadata)

    override fun markPurgeOnSessionEnd(jobId: String) =
        temporaryFileManager.markPurgeOnSessionEnd(jobId)

    override fun deleteJobStaging(jobId: String) =
        temporaryFileManager.deleteJobStaging(jobId)

    override fun ephemeralTempDir(jobId: String, attemptToken: String): File {
        val jobDirectory = jobDir(jobId)
        val safeAttempt = StorageProvider.sanitizeSegment(attemptToken, fallback = "attempt")
        return File(jobDirectory, "ephemeral_work_$safeAttempt").apply { mkdirs() }
    }

    override fun purgeEphemeralTempRoot() {
        val legacyRoot = File(
            temporaryFileManager.stagingRoot.parentFile ?: temporaryFileManager.stagingRoot,
            "ephemeral_work",
        )
        if (legacyRoot.exists()) {
            legacyRoot.deleteRecursively()
        }
        val jobDirs = temporaryFileManager.stagingRoot.listFiles() ?: return
        for (dir in jobDirs) {
            if (!dir.isDirectory) continue
            dir.listFiles()?.forEach { child ->
                if (child.isDirectory && child.name.startsWith("ephemeral_work_")) {
                    child.deleteRecursively()
                }
            }
        }
    }
}

/**
 * Rust JNI abstraction consumed by [JobExecutionEngine] for `IMAGES_TO_PDF` and `COMPRESS`.
 */
interface NativeRustBridge {
    val scrubsMetadataOnRewrite: Boolean get() = false

    fun compressPdfEx(
        inputPath: String,
        outputPath: String,
        targetPpi: Int,
        jpegQuality: Int,
        allowLossy: Boolean,
        stripMetadata: Boolean,
    ): Long

    fun imagesToPdf(
        imagePaths: Array<String>,
        outputPath: String,
        targetDpi: Int,
        jpegQuality: Int,
        stripMetadata: Boolean,
    ): Long

    fun createCancelToken(): Long = 0L

    fun cancelToken(tokenHandle: Long) = Unit

    fun destroyCancelToken(tokenHandle: Long) = Unit

    fun compressPdfWithCancel(
        inputPath: String,
        outputPath: String,
        targetPpi: Int,
        jpegQuality: Int,
        allowLossy: Boolean,
        stripMetadata: Boolean,
        cancelHandle: Long,
    ): Long = compressPdfEx(
        inputPath = inputPath,
        outputPath = outputPath,
        targetPpi = targetPpi,
        jpegQuality = jpegQuality,
        allowLossy = allowLossy,
        stripMetadata = stripMetadata,
    )

    fun imagesToPdfWithCancel(
        imagePaths: Array<String>,
        outputPath: String,
        targetDpi: Int,
        jpegQuality: Int,
        stripMetadata: Boolean,
        cancelHandle: Long,
    ): Long = imagesToPdf(
        imagePaths = imagePaths,
        outputPath = outputPath,
        targetDpi = targetDpi,
        jpegQuality = jpegQuality,
        stripMetadata = stripMetadata,
    )
}

object DefaultNativeRustBridge : NativeRustBridge {
    override val scrubsMetadataOnRewrite: Boolean = true

    override fun compressPdfEx(
        inputPath: String,
        outputPath: String,
        targetPpi: Int,
        jpegQuality: Int,
        allowLossy: Boolean,
        stripMetadata: Boolean,
    ): Long = PdfOxideJniBridge.nativeCompressPdfEx(
        inputPath = inputPath,
        outputPath = outputPath,
        targetPpi = targetPpi,
        jpegQuality = jpegQuality,
        allowLossy = allowLossy,
        stripMetadata = stripMetadata,
    )

    override fun imagesToPdf(
        imagePaths: Array<String>,
        outputPath: String,
        targetDpi: Int,
        jpegQuality: Int,
        stripMetadata: Boolean,
    ): Long = PdfOxideJniBridge.nativeImagesToPdf(
        imagePaths = imagePaths,
        outputPath = outputPath,
        targetDpi = targetDpi,
        jpegQuality = jpegQuality,
        stripMetadata = stripMetadata,
    )

    override fun createCancelToken(): Long = try {
        PdfOxideJniBridge.nativeCreateCancelToken()
    } catch (_: UnsatisfiedLinkError) {
        0L
    }

    override fun cancelToken(tokenHandle: Long) {
        if (tokenHandle == 0L) return
        try {
            PdfOxideJniBridge.nativeCancelToken(tokenHandle)
        } catch (_: UnsatisfiedLinkError) {
        }
    }

    override fun destroyCancelToken(tokenHandle: Long) {
        if (tokenHandle == 0L) return
        try {
            PdfOxideJniBridge.nativeDestroyCancelToken(tokenHandle)
        } catch (_: UnsatisfiedLinkError) {
        }
    }

    override fun compressPdfWithCancel(
        inputPath: String,
        outputPath: String,
        targetPpi: Int,
        jpegQuality: Int,
        allowLossy: Boolean,
        stripMetadata: Boolean,
        cancelHandle: Long,
    ): Long = if (cancelHandle == 0L) {
        compressPdfEx(
            inputPath = inputPath,
            outputPath = outputPath,
            targetPpi = targetPpi,
            jpegQuality = jpegQuality,
            allowLossy = allowLossy,
            stripMetadata = stripMetadata,
        )
    } else {
        PdfOxideJniBridge.nativeCompressPdfWithCancel(
            inputPath = inputPath,
            outputPath = outputPath,
            targetPpi = targetPpi,
            jpegQuality = jpegQuality,
            allowLossy = allowLossy,
            stripMetadata = stripMetadata,
            cancelHandle = cancelHandle,
        )
    }

    override fun imagesToPdfWithCancel(
        imagePaths: Array<String>,
        outputPath: String,
        targetDpi: Int,
        jpegQuality: Int,
        stripMetadata: Boolean,
        cancelHandle: Long,
    ): Long = if (cancelHandle == 0L) {
        imagesToPdf(
            imagePaths = imagePaths,
            outputPath = outputPath,
            targetDpi = targetDpi,
            jpegQuality = jpegQuality,
            stripMetadata = stripMetadata,
        )
    } else {
        PdfOxideJniBridge.nativeImagesToPdfWithCancel(
            imagePaths = imagePaths,
            outputPath = outputPath,
            targetDpi = targetDpi,
            jpegQuality = jpegQuality,
            stripMetadata = stripMetadata,
            cancelHandle = cancelHandle,
        )
    }
}

/**
 * Secret-free, localization-keyed exception thrown by [JobExecutionEngine].
 */
class JobExecutionException(
    val category: FailureCategoryDto,
    val whatHappenedKey: String,
    val likelyCauseKey: String,
    val correctiveActionKey: String,
    val messageArgs: Map<String, String> = emptyMap(),
    val isRetryable: Boolean = false,
    val requiresReauth: Boolean = false,
    val sanitizedDiagnostics: String = "",
    cause: Throwable? = null,
) : Exception(whatHappenedKey, cause)

/**
 * Unified native execution engine wiring Batches 1–4 across all 6 MVP operations
 * (`MERGE`, `SPLIT`, `ORGANIZE`, `IMAGES_TO_PDF`, `PDF_TO_IMAGES`, `COMPRESS`).
 *
 * Enforces ADR-001/ADR-002 Composite Gatekeeper order, ADR-003 isolated PDFium
 * cancellation, ADR-004 two-phase staging + session-end retention flagging, and
 * `finally`-block password `ByteArray` zeroization.
 */
class JobExecutionEngine(
    private val storageGateway: ExecutionStorageGateway,
    private val gatekeeper: PdfBoxGatekeeper,
    private val pdfBoxProcessor: PdfBoxProcessor,
    private val rustBridge: NativeRustBridge = DefaultNativeRustBridge,
    private val renderBackend: RenderBackend,
    private val fdOpener: ParcelFdOpener = AndroidParcelFdOpener,
    private val clock: () -> Long = System::currentTimeMillis,
) : Closeable {

    init {
        runCatching { storageGateway.purgeEphemeralTempRoot() }
    }

    constructor(context: Context) : this(
        storageGateway = AndroidExecutionStorageGateway(
            storageProvider = StorageProvider(context.applicationContext),
            temporaryFileManager = TemporaryFileManager(context.applicationContext),
        ),
        gatekeeper = PdfBoxGatekeeper(context.applicationContext),
        pdfBoxProcessor = PdfBoxProcessor(context.applicationContext),
        rustBridge = DefaultNativeRustBridge,
        renderBackend = PdfiumIsolatedClient(context.applicationContext),
        fdOpener = AndroidParcelFdOpener,
    )

    private val rustTokenLock = Any()
    private val stagingFenceLock = Any()
    private var activeRustCancelHandle: Long = 0L
    private val activeExecutions = AtomicInteger(0)

    private data class StagedInput(
        val inputId: String,
        val displayName: String,
        val file: File,
    )

    /**
     * Executes [request] inside protected staging, always zeroizing [passwordMap]
     * and deleting transient input/decrypted intermediates inside `finally`.
     */
    suspend fun execute(
        request: OperationRequestDto,
        passwordMap: Map<String, ByteArray>? = null,
        isCancelled: () -> Boolean = { false },
        onProgress: (ProgressEventDto) -> Unit = {},
    ): OperationResultDto {
        val startedAtMs = clock()
        val workingPasswords = HashMap<String, ByteArray>()
        if (passwordMap != null) {
            for ((inputId, bytes) in passwordMap) {
                workingPasswords[inputId] = bytes.copyOf()
            }
        }

        val attemptToken = UUID.randomUUID().toString()
        val jobDir = storageGateway.jobDir(request.jobId)
        val attemptMarker = File(jobDir, ACTIVE_ATTEMPT_FILE)
        synchronized(stagingFenceLock) {
            jobDir.mkdirs()
            attemptMarker.writeText(attemptToken)
        }
        val ephemeralTempDir = storageGateway.ephemeralTempDir(request.jobId, attemptToken).apply { mkdirs() }
        val inputsTempDir = File(ephemeralTempDir, STAGED_INPUTS_DIR).apply { mkdirs() }
        val progressEmitter = ThrottledProgressEmitter(
            jobId = request.jobId,
            startedAtMs = startedAtMs,
            clock = clock,
            onProgress = onProgress,
        )

        activeExecutions.incrementAndGet()
        try {
            checkNotCancelled(isCancelled)
            if (request.inputs.isEmpty()) {
                throw invalidInputException("errEmptyInputs")
            }

            // 1. Validate every SAF URI and check StatFs headroom.
            progressEmitter.emit(
                phase = ProgressPhaseDto.VALIDATING_INPUTS,
                completedUnits = 0L,
                totalUnits = request.inputs.size.toLong(),
                unit = ProgressUnitDto.STEPS,
                force = true,
            )
            var totalEstimatedBytes = 0L
            for (input in request.inputs) {
                if (!storageGateway.validateIncomingUri(input.contentUri)) {
                    throw uriDeniedException()
                }
                totalEstimatedBytes = saturatingAdd(
                    totalEstimatedBytes,
                    input.sizeBytes.coerceAtLeast(1024L),
                )
            }
            if (!storageGateway.hasSufficientHeadroom(jobDir, totalEstimatedBytes)) {
                throw insufficientStorageException()
            }

            // 2. Stage inputs into protected job staging directory.
            val stagedInputs = ArrayList<StagedInput>(request.inputs.size)
            val usedStageNames = HashSet<String>()
            var stagedBytesTotal = 0L
            for ((idx, input) in request.inputs.withIndex()) {
                checkNotCancelled(isCancelled)
                val safeName = StorageProvider.resolveUniqueFilename(
                    pattern = "${idx + 1}_{name}",
                    baseName = input.displayName,
                    extensionWithDot = extractExtensionWithDot(input.displayName),
                    existingNames = usedStageNames,
                )
                val targetFile = File(inputsTempDir, safeName)
                val safePreStageId = StorageProvider.sanitizeSegment(input.inputId, fallback = "in")
                val preStagedCandidate = listOfNotNull(
                    File(jobDir, ".pre_staged/$safePreStageId"),
                    jobDir.parentFile?.let { File(it, ".pre_staged/$safePreStageId") },
                ).firstOrNull { it.isFile }
                val bytesCopied = try {
                    if (preStagedCandidate != null) {
                        if (!preStagedCandidate.renameTo(targetFile)) {
                            preStagedCandidate.copyTo(targetFile, overwrite = true)
                            preStagedCandidate.delete()
                        }
                        targetFile.length()
                    } else {
                        storageGateway.stageInputToFile(input.contentUri, targetFile, jobDir)
                    }
                } catch (e: SecurityException) {
                    throw uriDeniedException(e)
                } catch (e: IOException) {
                    throw mapIoException(e)
                }
                stagedBytesTotal += bytesCopied
                stagedInputs.add(
                    StagedInput(
                        inputId = input.inputId,
                        displayName = input.displayName,
                        file = targetFile,
                    ),
                )
                progressEmitter.emit(
                    phase = ProgressPhaseDto.STAGING_INPUTS,
                    completedUnits = (idx + 1).toLong(),
                    totalUnits = request.inputs.size.toLong(),
                    unit = ProgressUnitDto.STEPS,
                )
            }

            checkNotCancelled(isCancelled)

            // 3. Parse paramsJson (secret-free).
            val paramsMap = parseParamsJson(request.paramsJson)

            // 4. Composite Gatekeeper First for all PDF operations (ADR-001, ADR-002).
            val inspections = if (request.operationType != OperationTypeDto.IMAGES_TO_PDF) {
                progressEmitter.emit(
                    phase = ProgressPhaseDto.AUTHENTICATING,
                    completedUnits = 0L,
                    totalUnits = stagedInputs.size.toLong(),
                    unit = ProgressUnitDto.STEPS,
                    force = true,
                )
                authenticateAndAuthorizeInputs(
                    request = request,
                    stagedInputs = stagedInputs,
                    workingPasswords = workingPasswords,
                    paramsMap = paramsMap,
                )
            } else {
                emptyList()
            }

            checkNotCancelled(isCancelled)

            // 5. Route to operation implementation.
            val result = when (request.operationType) {
                OperationTypeDto.MERGE -> executeMerge(
                    request = request,
                    stagedInputs = stagedInputs,
                    inspections = inspections,
                    workingPasswords = workingPasswords,
                    jobDir = jobDir,
                    paramsMap = paramsMap,
                    startedAtMs = startedAtMs,
                    isCancelled = isCancelled,
                    progressEmitter = progressEmitter,
                )

                OperationTypeDto.SPLIT -> executeSplit(
                    request = request,
                    stagedInput = stagedInputs.singleOrThrow(),
                    passwordBytes = workingPasswords[stagedInputs.first().inputId],
                    jobDir = jobDir,
                    ephemeralTempDir = ephemeralTempDir,
                    paramsMap = paramsMap,
                    startedAtMs = startedAtMs,
                    isCancelled = isCancelled,
                    progressEmitter = progressEmitter,
                )

                OperationTypeDto.ORGANIZE -> executeOrganize(
                    request = request,
                    stagedInput = stagedInputs.singleOrThrow(),
                    passwordBytes = workingPasswords[stagedInputs.first().inputId],
                    jobDir = jobDir,
                    paramsMap = paramsMap,
                    startedAtMs = startedAtMs,
                    isCancelled = isCancelled,
                    progressEmitter = progressEmitter,
                )

                OperationTypeDto.IMAGES_TO_PDF -> executeImagesToPdf(
                    request = request,
                    stagedInputs = stagedInputs,
                    jobDir = jobDir,
                    ephemeralTempDir = ephemeralTempDir,
                    paramsMap = paramsMap,
                    startedAtMs = startedAtMs,
                    isCancelled = isCancelled,
                    progressEmitter = progressEmitter,
                )

                OperationTypeDto.PDF_TO_IMAGES -> executePdfToImages(
                    request = request,
                    stagedInput = stagedInputs.singleOrThrow(),
                    inspection = inspections.first(),
                    passwordBytes = workingPasswords[stagedInputs.first().inputId],
                    jobDir = jobDir,
                    ephemeralTempDir = ephemeralTempDir,
                    paramsMap = paramsMap,
                    startedAtMs = startedAtMs,
                    isCancelled = isCancelled,
                    progressEmitter = progressEmitter,
                )

                OperationTypeDto.COMPRESS -> executeCompress(
                    request = request,
                    stagedInput = stagedInputs.singleOrThrow(),
                    inspection = inspections.first(),
                    passwordBytes = workingPasswords[stagedInputs.first().inputId],
                    originalTotalBytes = stagedBytesTotal,
                    jobDir = jobDir,
                    ephemeralTempDir = ephemeralTempDir,
                    paramsMap = paramsMap,
                    startedAtMs = startedAtMs,
                    isCancelled = isCancelled,
                    progressEmitter = progressEmitter,
                )

                OperationTypeDto.INSPECT -> throw JobExecutionException(
                    category = FailureCategoryDto.UNSUPPORTED_FEATURE,
                    whatHappenedKey = "errUnsupportedOperationWhat",
                    likelyCauseKey = "errUnsupportedOperationCause",
                    correctiveActionKey = "errUnsupportedOperationAction",
                )
            }

            // 6. Write ADR-004 StagingJobMetadata manifest and enforce session-end marker if needed.
            val originatedFromEncrypted = result.artifacts.any { it.originatedFromEncryptedInput }
            val remainsPdfEncrypted = result.artifacts.isNotEmpty() &&
                result.artifacts.all { it.remainsPdfEncrypted }
            val metadata = StagingJobMetadata(
                jobId = request.jobId,
                originatedFromEncryptedInput = originatedFromEncrypted,
                remainsPdfEncrypted = remainsPdfEncrypted,
                isSavedToUserDestination = false,
                createdAtMs = clock(),
            )
            storageGateway.writeJobManifest(metadata)
            if (metadata.shouldPurgeOnSessionEnd) {
                storageGateway.markPurgeOnSessionEnd(request.jobId)
            }
            synchronized(stagingFenceLock) {
                if (attemptMarker.isFile && runCatching { attemptMarker.readText() }.getOrNull() == attemptToken) {
                    attemptMarker.delete()
                }
            }

            return result
        } catch (t: Throwable) {
            synchronized(stagingFenceLock) {
                val activeOwner = if (attemptMarker.isFile) {
                    runCatching { attemptMarker.readText() }.getOrNull()
                } else {
                    null
                }
                if (activeOwner == attemptToken) {
                    storageGateway.deleteJobStaging(request.jobId)
                }
            }
            throw t
        } finally {
            activeExecutions.decrementAndGet()
            for (bytes in workingPasswords.values) {
                Arrays.fill(bytes, 0.toByte())
            }
            workingPasswords.clear()
            if (passwordMap != null) {
                for (bytes in passwordMap.values) {
                    Arrays.fill(bytes, 0.toByte())
                }
            }
            if (inputsTempDir.exists()) {
                inputsTempDir.deleteRecursively()
            }
            if (ephemeralTempDir.exists()) {
                ephemeralTempDir.deleteRecursively()
            }
            File(jobDir, ".pre_staged").takeIf { it.exists() }?.deleteRecursively()
            jobDir.parentFile?.let { parent ->
                File(parent, ".pre_staged").takeIf { it.exists() }?.deleteRecursively()
            }
        }
    }

    fun forceCancelActiveIsolatedRenderer() {
        signalActiveRustCancel()
        renderBackend.forceUnbindAndKillOnCancel()
    }

    override fun close() {
        signalActiveRustCancel()
        runCatching { renderBackend.close() }
        if (activeExecutions.get() == 0) {
            runCatching { storageGateway.purgeEphemeralTempRoot() }
        }
    }

    /**
     * Maps any caught execution [Throwable] into a secret-free [OperationFailureDto]
     * using typed localization keys only (ADR-006, ADR-007).
     */
    fun toOperationFailureDto(throwable: Throwable): OperationFailureDto = when (throwable) {
        is JobExecutionException -> OperationFailureDto(
            category = throwable.category,
            whatHappenedKey = throwable.whatHappenedKey,
            likelyCauseKey = throwable.likelyCauseKey,
            correctiveActionKey = throwable.correctiveActionKey,
            messageArgs = throwable.messageArgs,
            isRetryable = throwable.isRetryable,
            requiresReauth = throwable.requiresReauth,
            sanitizedDiagnostics = throwable.sanitizedDiagnostics,
        )

        is PdfBoxOperationException -> OperationFailureDto(
            category = throwable.category,
            whatHappenedKey = throwable.whatHappenedKey,
            likelyCauseKey = throwable.likelyCauseKey,
            correctiveActionKey = throwable.correctiveActionKey,
            messageArgs = throwable.messageArgs,
            isRetryable = throwable.isRetryable,
            requiresReauth = throwable.requiresReauth,
            sanitizedDiagnostics = throwable.sanitizedDiagnostics,
        )

        is IsolatedRenderException -> mapIsolatedRenderException(throwable)

        is OutOfMemoryError -> OperationFailureDto(
            category = FailureCategoryDto.OUT_OF_MEMORY,
            whatHappenedKey = "errOutOfMemoryWhat",
            likelyCauseKey = "errOutOfMemoryCause",
            correctiveActionKey = "errOutOfMemoryAction",
            messageArgs = emptyMap(),
            isRetryable = false,
            requiresReauth = false,
            sanitizedDiagnostics = "oom:${throwable.javaClass.simpleName}",
        )

        is SecurityException -> OperationFailureDto(
            category = FailureCategoryDto.URI_ACCESS_DENIED_OR_EXPIRED,
            whatHappenedKey = "errUriAccessDeniedWhat",
            likelyCauseKey = "errUriAccessDeniedCause",
            correctiveActionKey = "errUriAccessDeniedAction",
            messageArgs = emptyMap(),
            isRetryable = true,
            requiresReauth = false,
            sanitizedDiagnostics = "security:${throwable.javaClass.simpleName}",
        )

        is IOException -> {
            val isNoSpace = throwable.message?.contains("ENOSPC", ignoreCase = true) == true ||
                throwable.message?.contains("No space", ignoreCase = true) == true
            if (isNoSpace) {
                OperationFailureDto(
                    category = FailureCategoryDto.INSUFFICIENT_STORAGE,
                    whatHappenedKey = "errInsufficientStorageWhat",
                    likelyCauseKey = "errInsufficientStorageCause",
                    correctiveActionKey = "errInsufficientStorageAction",
                    messageArgs = emptyMap(),
                    isRetryable = true,
                    requiresReauth = false,
                    sanitizedDiagnostics = "io:enospc",
                )
            } else {
                OperationFailureDto(
                    category = FailureCategoryDto.INTERNAL_ERROR,
                    whatHappenedKey = "errInternalWhat",
                    likelyCauseKey = "errInternalCause",
                    correctiveActionKey = "errInternalAction",
                    messageArgs = emptyMap(),
                    isRetryable = true,
                    requiresReauth = false,
                    sanitizedDiagnostics = "io:${throwable.javaClass.simpleName}",
                )
            }
        }

        else -> OperationFailureDto(
            category = FailureCategoryDto.INTERNAL_ERROR,
            whatHappenedKey = "errInternalWhat",
            likelyCauseKey = "errInternalCause",
            correctiveActionKey = "errInternalAction",
            messageArgs = emptyMap(),
            isRetryable = false,
            requiresReauth = false,
            sanitizedDiagnostics = "internal:${throwable.javaClass.simpleName}",
        )
    }

    private fun authenticateAndAuthorizeInputs(
        request: OperationRequestDto,
        stagedInputs: List<StagedInput>,
        workingPasswords: Map<String, ByteArray>,
        paramsMap: Map<String, Any?>,
    ): List<PdfInspectionResultDto> {
        val inspections = ArrayList<PdfInspectionResultDto>(stagedInputs.size)
        for (staged in stagedInputs) {
            val pwdCopy = workingPasswords[staged.inputId]?.copyOf()
            val inspection = try {
                gatekeeper.inspectAndAuthenticate(staged.file, pwdCopy)
            } catch (e: Exception) {
                throw JobExecutionException(
                    category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
                    whatHappenedKey = "errInvalidInputWhat",
                    likelyCauseKey = "errInvalidInputCause",
                    correctiveActionKey = "errInvalidInputAction",
                    sanitizedDiagnostics = "gatekeeper:${e.javaClass.simpleName}",
                    cause = e,
                )
            } finally {
                if (pwdCopy != null) Arrays.fill(pwdCopy, 0.toByte())
            }
            evaluateSingleInputPolicy(request, inspection, paramsMap)
            inspections.add(inspection)
        }

        if (request.operationType == OperationTypeDto.MERGE) {
            val encrypted = inspections.filter { it.isEncrypted }
            if (encrypted.isNotEmpty()) {
                val hasMixed = encrypted.size < inspections.size
                val distinctSchemes = encrypted.map { it.encryptionScheme }.toSet()
                if (hasMixed || distinctSchemes.size > 1) {
                    val allOwner = encrypted.all { it.authRole == AuthRoleDto.OWNER }
                    if (!allOwner) {
                        throw ownerPasswordRequiredException()
                    }
                    val explicitChoice = (paramsMap["explicitMixedOutputChoice"] as? Boolean == true) ||
                        request.outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED
                    if (!explicitChoice) {
                        throw JobExecutionException(
                            category = FailureCategoryDto.OWNER_PASSWORD_REQUIRED,
                            whatHappenedKey = "errMergeMixedEncryptionRequiresChoice",
                            likelyCauseKey = "errMergeMixedEncryptionRequiresChoiceCause",
                            correctiveActionKey = "errMergeMixedEncryptionRequiresChoiceAction",
                        )
                    }
                }
            }
        }
        return inspections
    }

    private fun evaluateSingleInputPolicy(
        request: OperationRequestDto,
        inspection: PdfInspectionResultDto,
        paramsMap: Map<String, Any?>,
    ) {
        if (request.operationType == OperationTypeDto.IMAGES_TO_PDF) {
            return
        }

        if (inspection.encryptionScheme == EncryptionSchemeDto.UNSUPPORTED) {
            throw JobExecutionException(
                category = FailureCategoryDto.UNSUPPORTED_FEATURE,
                whatHappenedKey = "errUnsupportedEncryptionScheme",
                likelyCauseKey = "errUnsupportedEncryptionSchemeCause",
                correctiveActionKey = "errUnsupportedEncryptionSchemeAction",
            )
        }

        if (request.operationType == OperationTypeDto.INSPECT) {
            if (inspection.isEncrypted && inspection.authRole == AuthRoleDto.NONE) {
                throw invalidPasswordException()
            }
            return
        }

        if (!inspection.isEncrypted || inspection.authRole == AuthRoleDto.UNENCRYPTED) {
            if (request.outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED) {
                throw invalidInputException("errDecryptPolicyRequiresEncryptedInput")
            }
            return
        }

        when (inspection.authRole) {
            AuthRoleDto.NONE -> throw invalidPasswordException()

            AuthRoleDto.UNKNOWN -> throw JobExecutionException(
                category = FailureCategoryDto.OWNER_ROLE_UNVERIFIABLE,
                whatHappenedKey = "errOwnerRoleUnverifiableWhat",
                likelyCauseKey = "errOwnerRoleUnverifiableCause",
                correctiveActionKey = "errOwnerRoleUnverifiableAction",
            )

            AuthRoleDto.OWNER -> return

            AuthRoleDto.USER -> {
                if (request.outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED) {
                    throw ownerPasswordRequiredException()
                }
                val perms = inspection.permissions ?: throw ownerPasswordRequiredException()
                val allowedByFlags = when (request.operationType) {
                    OperationTypeDto.MERGE -> perms.canAssembleDocument
                    OperationTypeDto.SPLIT -> perms.canAssembleDocument && perms.canCopyOrExtract
                    OperationTypeDto.ORGANIZE -> {
                        val extractOnly = paramsMap["extractOnly"] as? Boolean ?: false
                        if (extractOnly) {
                            perms.canAssembleDocument && perms.canCopyOrExtract
                        } else {
                            perms.canAssembleDocument
                        }
                    }
                    OperationTypeDto.PDF_TO_IMAGES -> perms.canCopyOrExtract
                    OperationTypeDto.COMPRESS -> perms.canModifyContents
                    OperationTypeDto.IMAGES_TO_PDF, OperationTypeDto.INSPECT -> true
                }
                if (!allowedByFlags) {
                    throw ownerPasswordRequiredException()
                }
                // PDF-emitting operations under PRESERVE_SOURCE require verified OWNER
                // credentials to re-apply source encryption (ADR-002 §4.2).
                if (request.outputEncryptionPolicy == OutputEncryptionPolicyDto.PRESERVE_SOURCE &&
                    request.operationType != OperationTypeDto.PDF_TO_IMAGES
                ) {
                    throw ownerPasswordRequiredException()
                }
            }

            AuthRoleDto.UNENCRYPTED -> Unit
        }
    }

    private fun executeMerge(
        request: OperationRequestDto,
        stagedInputs: List<StagedInput>,
        inspections: List<PdfInspectionResultDto>,
        workingPasswords: Map<String, ByteArray>,
        jobDir: File,
        paramsMap: Map<String, Any?>,
        startedAtMs: Long,
        isCancelled: () -> Boolean,
        progressEmitter: ThrottledProgressEmitter,
    ): OperationResultDto {
        val advancedSelection = paramsMap["advancedPageSelection"] as? Boolean ?: false
        val selectedByInput = paramsMap["selectedPagesByInput"] as? Map<*, *>
        val mergeSpecs = ArrayList<MergeInputSpec>(stagedInputs.size)
        var derivedMixedOutputSpec: OutputProtectionSpec? = null

        try {
            for (input in stagedInputs) {
                val selectedIndices0Based = if (advancedSelection && selectedByInput != null && selectedByInput.containsKey(input.inputId)) {
                    val rawPages = selectedByInput[input.inputId] as? List<*>
                        ?: throw invalidInputException("errInvalidPageRange")
                    rawPages.map { entry ->
                        val pageNum1Based = (entry as? Number)?.toInt()
                            ?: throw invalidInputException("errInvalidPageRange")
                        if (pageNum1Based < 1) {
                            throw invalidInputException("errInvalidPageRange")
                        }
                        pageNum1Based - 1
                    }
                } else {
                    null
                }
                mergeSpecs.add(
                    MergeInputSpec(
                        file = input.file,
                        passwordBytes = workingPasswords[input.inputId]?.copyOf(),
                        selectedPageIndices0Based = selectedIndices0Based,
                    ),
                )
            }

            val explicitMixedChoice = paramsMap["explicitMixedOutputChoice"] as? Boolean == true
            if (explicitMixedChoice && request.outputEncryptionPolicy == OutputEncryptionPolicyDto.PRESERVE_SOURCE) {
                val primaryEncIdx = inspections.indexOfFirst {
                    it.isEncrypted && it.authRole == AuthRoleDto.OWNER
                }
                if (primaryEncIdx >= 0) {
                    val primaryInput = stagedInputs[primaryEncIdx]
                    val primaryInspection = inspections[primaryEncIdx]
                    val primaryPassword = workingPasswords[primaryInput.inputId]
                    pdfBoxProcessor.loadDocument(primaryInput.file, primaryPassword).use { primaryDoc ->
                        derivedMixedOutputSpec = pdfBoxProcessor.resolveSingleSourceOutputProtection(
                            srcFile = primaryInput.file,
                            srcDoc = primaryDoc,
                            scheme = primaryInspection.encryptionScheme,
                            authRole = primaryInspection.authRole,
                            passwordBytes = primaryPassword,
                            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                        )
                    }
                }
            }

            val usedNames = HashSet<String>()
            val baseStem = stripExtension(stagedInputs.first().displayName)
            val outName = StorageProvider.resolveUniqueFilename(
                pattern = request.namingPattern.ifBlank { "{name}_merged" },
                baseName = baseStem,
                extensionWithDot = ".pdf",
                existingNames = usedNames,
            )
            val outputFile = File(jobDir, outName)

            val structuralResult = pdfBoxProcessor.merge(
                inputs = mergeSpecs,
                outputFile = outputFile,
                metadataPolicy = request.metadataPolicy,
                outputEncryptionPolicy = request.outputEncryptionPolicy,
                outputAuthSpec = derivedMixedOutputSpec,
                onProgress = { completed, total ->
                    checkNotCancelled(isCancelled)
                    progressEmitter.emit(
                        phase = ProgressPhaseDto.PROCESSING_PAGES,
                        completedUnits = completed.toLong(),
                        totalUnits = total.toLong(),
                        unit = ProgressUnitDto.PAGES,
                    )
                },
            )
            checkNotCancelled(isCancelled)

            val artifact = OutputArtifactDto(
                stagedPath = outputFile.absolutePath,
                filename = outName,
                mimeType = "application/pdf",
                sizeBytes = outputFile.length(),
                pageCount = structuralResult.pageCounts.firstOrNull()?.toLong(),
                remainsPdfEncrypted = structuralResult.remainsPdfEncrypted,
                originatedFromEncryptedInput = structuralResult.originatedFromEncryptedInput,
            )

            return OperationResultDto(
                jobId = request.jobId,
                engineId = ENGINE_ID_PDFBOX,
                engineVersion = ENGINE_VER_PDFBOX,
                artifacts = listOf(artifact),
                metadataPolicyApplied = request.metadataPolicy,
                metadataSanitizationVerified = structuralResult.metadataSanitizationVerified,
                durationMs = (clock() - startedAtMs).coerceAtLeast(0L),
                warningKeys = emptyList(),
            )
        } finally {
            for (spec in mergeSpecs) {
                spec.passwordBytes?.let { Arrays.fill(it, 0.toByte()) }
            }
            derivedMixedOutputSpec?.ownerPasswordBytes?.let { Arrays.fill(it, 0.toByte()) }
            derivedMixedOutputSpec?.userPasswordBytes?.let { Arrays.fill(it, 0.toByte()) }
        }
    }

    private fun executeSplit(
        request: OperationRequestDto,
        stagedInput: StagedInput,
        passwordBytes: ByteArray?,
        jobDir: File,
        ephemeralTempDir: File,
        paramsMap: Map<String, Any?>,
        startedAtMs: Long,
        isCancelled: () -> Boolean,
        progressEmitter: ThrottledProgressEmitter,
    ): OperationResultDto {
        val method = when (paramsMap["method"] as? String) {
            "singlePages" -> SplitMethod.SINGLE_PAGES
            "everyNPages" -> SplitMethod.EVERY_N_PAGES
            "byPageRanges", null -> SplitMethod.BY_PAGE_RANGES
            else -> throw invalidInputException("errInvalidInputWhat")
        }

        val ranges = (paramsMap["pageRanges"] as? List<*>)?.mapNotNull { entry ->
            val obj = entry as? Map<*, *> ?: return@mapNotNull null
            val start = (obj["startPage1Based"] as? Number)?.toInt() ?: return@mapNotNull null
            val end = (obj["endPage1Based"] as? Number)?.toInt() ?: return@mapNotNull null
            start..end
        } ?: emptyList()

        val intervalN = (paramsMap["intervalN"] as? Number)?.toInt()
        val packagingRaw = paramsMap["packaging"] as? String ?: "zipArchive"
        val isZipPackaging = packagingRaw == "zipArchive"

        val baseStem = stripExtension(stagedInput.displayName)
        val defaultPattern = if (method == SplitMethod.SINGLE_PAGES) "{name}_page_{page}" else "{name}_part_{part}"
        val activePattern = request.namingPattern.ifBlank { defaultPattern }
        if (request.namingPattern.isNotBlank()) {
            val valid = when (method) {
                SplitMethod.SINGLE_PAGES ->
                    activePattern.contains("{page}") || activePattern.contains("{part}")
                SplitMethod.BY_PAGE_RANGES, SplitMethod.EVERY_N_PAGES ->
                    activePattern.contains("{part}")
            }
            if (!valid) {
                throw invalidInputException("errInvalidInputWhat")
            }
        }

        val splitTargetDir = if (isZipPackaging) {
            File(ephemeralTempDir, "split_parts").apply { mkdirs() }
        } else {
            jobDir
        }
        val usedPartNames = HashSet<String>()
        val passwordCopy = passwordBytes?.copyOf()

        val structuralResult = try {
            pdfBoxProcessor.split(
                inputFile = stagedInput.file,
                passwordBytes = passwordCopy,
                method = method,
                ranges = ranges,
                intervalN = intervalN,
                outputDir = splitTargetDir,
                fileNameForPart = { part1Based, totalParts ->
                    val padWidth = totalParts.coerceAtLeast(1).toString().length.coerceAtLeast(3)
                    StorageProvider.resolveUniqueFilename(
                        pattern = activePattern,
                        baseName = baseStem,
                        extensionWithDot = ".pdf",
                        page1Based = part1Based,
                        part1Based = part1Based,
                        existingNames = usedPartNames,
                        padWidth = padWidth,
                    )
                },
                metadataPolicy = request.metadataPolicy,
                outputEncryptionPolicy = request.outputEncryptionPolicy,
                onProgress = { completed, total ->
                    checkNotCancelled(isCancelled)
                    progressEmitter.emit(
                        phase = ProgressPhaseDto.PROCESSING_PAGES,
                        completedUnits = completed.toLong(),
                        totalUnits = total.toLong(),
                        unit = ProgressUnitDto.PAGES,
                    )
                },
            )
        } finally {
            passwordCopy?.let { Arrays.fill(it, 0.toByte()) }
        }
        checkNotCancelled(isCancelled)

        val artifacts = if (isZipPackaging) {
            val zipFilename = StorageProvider.resolveUniqueFilename(
                pattern = "{name}_split",
                baseName = baseStem,
                extensionWithDot = ".zip",
                existingNames = HashSet(),
            )
            val zipFile = File(jobDir, zipFilename)
            packageFilesIntoFlatZip(structuralResult.outputFiles, zipFile, isCancelled)
            val totalPages = structuralResult.pageCounts.sum().toLong()
            listOf(
                OutputArtifactDto(
                    stagedPath = zipFile.absolutePath,
                    filename = zipFilename,
                    mimeType = "application/zip",
                    sizeBytes = zipFile.length(),
                    pageCount = totalPages,
                    remainsPdfEncrypted = structuralResult.remainsPdfEncrypted,
                    originatedFromEncryptedInput = structuralResult.originatedFromEncryptedInput,
                ),
            )
        } else {
            structuralResult.outputFiles.mapIndexed { idx, file ->
                OutputArtifactDto(
                    stagedPath = file.absolutePath,
                    filename = file.name,
                    mimeType = "application/pdf",
                    sizeBytes = file.length(),
                    pageCount = structuralResult.pageCounts.getOrNull(idx)?.toLong(),
                    remainsPdfEncrypted = structuralResult.remainsPdfEncrypted,
                    originatedFromEncryptedInput = structuralResult.originatedFromEncryptedInput,
                )
            }
        }

        return OperationResultDto(
            jobId = request.jobId,
            engineId = ENGINE_ID_PDFBOX,
            engineVersion = ENGINE_VER_PDFBOX,
            artifacts = artifacts,
            metadataPolicyApplied = request.metadataPolicy,
            metadataSanitizationVerified = structuralResult.metadataSanitizationVerified,
            durationMs = (clock() - startedAtMs).coerceAtLeast(0L),
            warningKeys = emptyList(),
        )
    }

    private fun executeOrganize(
        request: OperationRequestDto,
        stagedInput: StagedInput,
        passwordBytes: ByteArray?,
        jobDir: File,
        paramsMap: Map<String, Any?>,
        startedAtMs: Long,
        isCancelled: () -> Boolean,
        progressEmitter: ThrottledProgressEmitter,
    ): OperationResultDto {
        val rawPages = paramsMap["pages"] as? List<*>
            ?: throw invalidInputException("errOrganizeRequiresAtLeastOnePage")
        val pageSpecs = rawPages.map { item ->
            val obj = item as? Map<*, *> ?: throw invalidInputException("errInvalidPageRange")
            val index0 = (obj["sourcePageIndex0Based"] as? Number)?.toInt()
                ?: throw invalidInputException("errInvalidPageRange")
            val delta = (obj["rotationDeltaDegrees"] as? Number)?.toInt() ?: 0
            OrganizePageSpec(sourcePageIndex0Based = index0, rotationDeltaDegrees = delta)
        }
        val extractOnly = paramsMap["extractOnly"] as? Boolean ?: false

        val baseStem = stripExtension(stagedInput.displayName)
        val outName = StorageProvider.resolveUniqueFilename(
            pattern = request.namingPattern.ifBlank { "{name}_organized" },
            baseName = baseStem,
            extensionWithDot = ".pdf",
            existingNames = HashSet(),
        )
        val outputFile = File(jobDir, outName)

        val passwordCopy = passwordBytes?.copyOf()
        val structuralResult = try {
            pdfBoxProcessor.organize(
                inputFile = stagedInput.file,
                passwordBytes = passwordCopy,
                pageSpecs = pageSpecs,
                extractOnly = extractOnly,
                outputFile = outputFile,
                metadataPolicy = request.metadataPolicy,
                outputEncryptionPolicy = request.outputEncryptionPolicy,
                onProgress = { completed, total ->
                    checkNotCancelled(isCancelled)
                    progressEmitter.emit(
                        phase = ProgressPhaseDto.PROCESSING_PAGES,
                        completedUnits = completed.toLong(),
                        totalUnits = total.toLong(),
                        unit = ProgressUnitDto.PAGES,
                    )
                },
            )
        } finally {
            passwordCopy?.let { Arrays.fill(it, 0.toByte()) }
        }
        checkNotCancelled(isCancelled)

        val artifact = OutputArtifactDto(
            stagedPath = outputFile.absolutePath,
            filename = outName,
            mimeType = "application/pdf",
            sizeBytes = outputFile.length(),
            pageCount = structuralResult.pageCounts.firstOrNull()?.toLong(),
            remainsPdfEncrypted = structuralResult.remainsPdfEncrypted,
            originatedFromEncryptedInput = structuralResult.originatedFromEncryptedInput,
        )

        return OperationResultDto(
            jobId = request.jobId,
            engineId = ENGINE_ID_PDFBOX,
            engineVersion = ENGINE_VER_PDFBOX,
            artifacts = listOf(artifact),
            metadataPolicyApplied = request.metadataPolicy,
            metadataSanitizationVerified = structuralResult.metadataSanitizationVerified,
            durationMs = (clock() - startedAtMs).coerceAtLeast(0L),
            warningKeys = emptyList(),
        )
    }

    private fun executeImagesToPdf(
        request: OperationRequestDto,
        stagedInputs: List<StagedInput>,
        jobDir: File,
        ephemeralTempDir: File,
        paramsMap: Map<String, Any?>,
        startedAtMs: Long,
        isCancelled: () -> Boolean,
        progressEmitter: ThrottledProgressEmitter,
    ): OperationResultDto {
        val (dpi, quality) = resolveImageQualitySettings(paramsMap)
        val stripMetadata = request.metadataPolicy == MetadataPolicyDto.REMOVE

        val baseStem = stripExtension(stagedInputs.first().displayName)
        val outName = StorageProvider.resolveUniqueFilename(
            pattern = request.namingPattern.ifBlank { "{name}" },
            baseName = baseStem,
            extensionWithDot = ".pdf",
            existingNames = HashSet(),
        )
        val outputFile = File(jobDir, outName)

        progressEmitter.emit(
            phase = ProgressPhaseDto.ENCODING_IMAGES,
            completedUnits = 0L,
            totalUnits = stagedInputs.size.toLong(),
            unit = ProgressUnitDto.IMAGES,
            force = true,
        )

        val imagePathArray = stagedInputs.map { it.file.absolutePath }.toTypedArray()
        val rc = runWithRustCancelToken(isCancelled) { cancelHandle ->
            rustBridge.imagesToPdfWithCancel(
                imagePaths = imagePathArray,
                outputPath = outputFile.absolutePath,
                targetDpi = dpi,
                jpegQuality = quality,
                stripMetadata = stripMetadata,
                cancelHandle = cancelHandle,
            )
        }

        when {
            rc == -1L -> throw invalidInputException("errInvalidInputWhat")
            rc == -2L -> throw JobExecutionException(
                category = FailureCategoryDto.UNSUPPORTED_FEATURE,
                whatHappenedKey = "errUnsupportedImageFormatWhat",
                likelyCauseKey = "errUnsupportedImageFormatCause",
                correctiveActionKey = "errUnsupportedImageFormatAction",
            )
            rc == -3L -> throw JobExecutionException(
                category = FailureCategoryDto.OUT_OF_MEMORY,
                whatHappenedKey = "errImagePixelLimitWhat",
                likelyCauseKey = "errImagePixelLimitCause",
                correctiveActionKey = "errImagePixelLimitAction",
            )
            rc < 0L -> throw JobExecutionException(
                category = FailureCategoryDto.INTERNAL_ERROR,
                whatHappenedKey = "errInternalWhat",
                likelyCauseKey = "errInternalCause",
                correctiveActionKey = "errInternalAction",
                sanitizedDiagnostics = "rust_images_to_pdf:$rc",
            )
        }

        val metadataVerified = if (stripMetadata) {
            if (rustBridge.scrubsMetadataOnRewrite) {
                true
            } else {
                verifyAndEnforceMetadataRemoval(
                    pdfFile = outputFile,
                    tempDir = ephemeralTempDir,
                    outputEncryptionPolicy = OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED,
                )
            }
        } else {
            true
        }

        progressEmitter.emit(
            phase = ProgressPhaseDto.FINALIZING_OUTPUT,
            completedUnits = stagedInputs.size.toLong(),
            totalUnits = stagedInputs.size.toLong(),
            unit = ProgressUnitDto.IMAGES,
            force = true,
        )

        val artifact = OutputArtifactDto(
            stagedPath = outputFile.absolutePath,
            filename = outName,
            mimeType = "application/pdf",
            sizeBytes = outputFile.length(),
            pageCount = stagedInputs.size.toLong(),
            remainsPdfEncrypted = false,
            originatedFromEncryptedInput = false,
        )

        return OperationResultDto(
            jobId = request.jobId,
            engineId = ENGINE_ID_RUST,
            engineVersion = ENGINE_VER_RUST,
            artifacts = listOf(artifact),
            metadataPolicyApplied = request.metadataPolicy,
            metadataSanitizationVerified = metadataVerified,
            durationMs = (clock() - startedAtMs).coerceAtLeast(0L),
            warningKeys = emptyList(),
        )
    }

    private suspend fun executePdfToImages(
        request: OperationRequestDto,
        stagedInput: StagedInput,
        inspection: PdfInspectionResultDto,
        passwordBytes: ByteArray?,
        jobDir: File,
        ephemeralTempDir: File,
        paramsMap: Map<String, Any?>,
        startedAtMs: Long,
        isCancelled: () -> Boolean,
        progressEmitter: ThrottledProgressEmitter,
    ): OperationResultDto {
        val format = when (paramsMap["format"] as? String) {
            "png" -> ImageOutputFormat.PNG
            "webp" -> ImageOutputFormat.WEBP
            "jpeg", null -> ImageOutputFormat.JPEG
            else -> throw invalidInputException("errInvalidInputWhat")
        }
        val preset = when (paramsMap["preset"] as? String) {
            "low" -> ImageQualityPreset.LOW
            "high" -> ImageQualityPreset.HIGH
            "custom" -> ImageQualityPreset.CUSTOM
            "medium", null -> ImageQualityPreset.MEDIUM
            else -> throw invalidInputException("errInvalidInputWhat")
        }
        val packagingRaw = paramsMap["packaging"] as? String ?: "zipArchive"
        val packaging = if (packagingRaw == "safDirectory") {
            ImagePackagingMode.STAGED_DIRECTORY
        } else {
            ImagePackagingMode.ZIP_ARCHIVE
        }
        val customDpi = (paramsMap["customDpi"] as? Number)?.toInt()
        val customQuality = (paramsMap["customQuality"] as? Number)?.toInt()

        val pattern = request.namingPattern.ifBlank { "{name}_page_{page}" }
        if (request.namingPattern.isNotBlank() && !pattern.contains("{page}")) {
            throw invalidInputException("errInvalidInputWhat")
        }

        val wasEncrypted = inspection.isEncrypted
        var decryptedTempPdf: File? = null

        try {
            val (renderInputPdf, pageSizesPt) = preparePdfForIsolatedRender(
                stagedPdf = stagedInput.file,
                wasEncrypted = wasEncrypted,
                passwordBytes = passwordBytes,
                tempDir = ephemeralTempDir,
            )
            if (wasEncrypted) {
                decryptedTempPdf = renderInputPdf
            }

            val baseStem = stripExtension(stagedInput.displayName)
            val options = PdfToImagesOptions(
                format = format,
                preset = preset,
                packaging = packaging,
                customDpi = customDpi,
                customQuality = customQuality,
                pageSizePtProvider = { idx -> pageSizesPt.getOrNull(idx) },
            )

            val outputTarget = if (packaging == ImagePackagingMode.ZIP_ARCHIVE) {
                val zipName = StorageProvider.resolveUniqueFilename(
                    pattern = "{name}_images",
                    baseName = baseStem,
                    extensionWithDot = ".zip",
                    existingNames = HashSet(),
                )
                File(jobDir, zipName)
            } else {
                jobDir
            }

            val usedPageNames = HashSet<String>()
            val processor = PdfToImagesProcessor(renderBackend, fdOpener)

            val exportResult = processor.export(
                inputPdfFile = renderInputPdf,
                outputTarget = outputTarget,
                options = options,
                tempDir = ephemeralTempDir,
                filenameForPage = { page1Based, totalPages ->
                    val padWidth = totalPages.coerceAtLeast(1).toString().length.coerceAtLeast(3)
                    StorageProvider.resolveUniqueFilename(
                        pattern = pattern,
                        baseName = baseStem,
                        extensionWithDot = format.extensionWithDot,
                        page1Based = page1Based,
                        part1Based = page1Based,
                        existingNames = usedPageNames,
                        padWidth = padWidth,
                    )
                },
                isCancelled = isCancelled,
                onProgress = { completed, total ->
                    progressEmitter.emit(
                        phase = ProgressPhaseDto.ENCODING_IMAGES,
                        completedUnits = completed.toLong(),
                        totalUnits = total.toLong(),
                        unit = ProgressUnitDto.IMAGES,
                    )
                },
            )
            checkNotCancelled(isCancelled)

            val artifacts = if (packaging == ImagePackagingMode.ZIP_ARCHIVE) {
                val zipFile = exportResult.outputFiles.single()
                listOf(
                    OutputArtifactDto(
                        stagedPath = zipFile.absolutePath,
                        filename = zipFile.name,
                        mimeType = "application/zip",
                        sizeBytes = zipFile.length(),
                        pageCount = exportResult.totalPages.toLong(),
                        remainsPdfEncrypted = false,
                        originatedFromEncryptedInput = wasEncrypted,
                    ),
                )
            } else {
                exportResult.outputFiles.map { imgFile ->
                    val (w, h) = PdfiumIsolatedClient.readImageBounds(imgFile)
                    OutputArtifactDto(
                        stagedPath = imgFile.absolutePath,
                        filename = imgFile.name,
                        mimeType = format.mimeType,
                        sizeBytes = imgFile.length(),
                        pageCount = 1L,
                        imageWidthPx = w.takeIf { it > 0 }?.toLong(),
                        imageHeightPx = h.takeIf { it > 0 }?.toLong(),
                        remainsPdfEncrypted = false,
                        originatedFromEncryptedInput = wasEncrypted,
                    )
                }
            }

            return OperationResultDto(
                jobId = request.jobId,
                engineId = ENGINE_ID_PDFIUM,
                engineVersion = ENGINE_VER_PDFIUM,
                artifacts = artifacts,
                metadataPolicyApplied = request.metadataPolicy,
                metadataSanitizationVerified = true,
                durationMs = (clock() - startedAtMs).coerceAtLeast(0L),
                warningKeys = emptyList(),
            )
        } finally {
            if (decryptedTempPdf != null && decryptedTempPdf.exists()) {
                decryptedTempPdf.delete()
            }
        }
    }

    private fun executeCompress(
        request: OperationRequestDto,
        stagedInput: StagedInput,
        inspection: PdfInspectionResultDto,
        passwordBytes: ByteArray?,
        originalTotalBytes: Long,
        jobDir: File,
        ephemeralTempDir: File,
        paramsMap: Map<String, Any?>,
        startedAtMs: Long,
        isCancelled: () -> Boolean,
        progressEmitter: ThrottledProgressEmitter,
    ): OperationResultDto {
        val allowLossy = (paramsMap["mode"] as? String ?: "lossy") != "lossless"
        val (basePpi, baseQuality) = when (paramsMap["preset"] as? String ?: "medium") {
            "low" -> 200 to 85
            "high" -> 96 to 55
            "medium", "custom" -> 150 to 75
            else -> throw invalidInputException("errInvalidInputWhat")
        }
        val targetSizeBytes = (paramsMap["targetSizeBytes"] as? Number)?.toLong()
        val stripMetadata = request.metadataPolicy == MetadataPolicyDto.REMOVE

        val baseStem = stripExtension(stagedInput.displayName)
        val outName = StorageProvider.resolveUniqueFilename(
            pattern = request.namingPattern.ifBlank { "{name}_compressed" },
            baseName = baseStem,
            extensionWithDot = ".pdf",
            existingNames = HashSet(),
        )
        val finalOutputFile = File(jobDir, outName)

        var decryptedTempPdf: File? = null
        var compressedTempPdf: File? = null
        var protectionSpec: OutputProtectionSpec? = null

        try {
            val wasEncrypted = inspection.isEncrypted
            val preserveEncryption = wasEncrypted &&
                request.outputEncryptionPolicy == OutputEncryptionPolicyDto.PRESERVE_SOURCE

            if (wasEncrypted && preserveEncryption && inspection.authRole != AuthRoleDto.OWNER) {
                throw ownerPasswordRequiredException()
            }

            val compressInputFile = if (wasEncrypted) {
                val (tempPlaintext, spec) = decryptForCompressionAndCaptureProtection(
                    stagedFile = stagedInput.file,
                    passwordBytes = passwordBytes,
                    authRole = inspection.authRole,
                    scheme = inspection.encryptionScheme,
                    outputEncryptionPolicy = request.outputEncryptionPolicy,
                    tempDir = ephemeralTempDir,
                )
                decryptedTempPdf = tempPlaintext
                protectionSpec = spec
                tempPlaintext
            } else {
                stagedInput.file
            }

            val rustOutputFile = if (preserveEncryption) {
                File(ephemeralTempDir, ".compressed_${UUID.randomUUID()}.pdf").also {
                    compressedTempPdf = it
                }
            } else {
                finalOutputFile
            }

            progressEmitter.emit(
                phase = ProgressPhaseDto.COMPRESSING,
                completedUnits = 0L,
                totalUnits = 1L,
                unit = ProgressUnitDto.STEPS,
                force = true,
            )

            val warningKeys = ArrayList<String>()
            val compressionCandidates = buildCompressionAttempts(
                basePpi = basePpi,
                baseQuality = baseQuality,
                allowLossy = allowLossy,
                targetSizeBytes = targetSizeBytes,
            )

            var bestBytes = Long.MAX_VALUE
            val attemptTemp = File(ephemeralTempDir, ".compress_attempt_${UUID.randomUUID()}.pdf")
            try {
                for ((idx, attempt) in compressionCandidates.withIndex()) {
                    checkNotCancelled(isCancelled)
                    val (ppi, quality) = attempt
                    val targetOut = if (idx == 0) rustOutputFile else attemptTemp
                    val rc = runWithRustCancelToken(isCancelled) { cancelHandle ->
                        rustBridge.compressPdfWithCancel(
                            inputPath = compressInputFile.absolutePath,
                            outputPath = targetOut.absolutePath,
                            targetPpi = ppi,
                            jpegQuality = quality,
                            allowLossy = allowLossy,
                            stripMetadata = stripMetadata,
                            cancelHandle = cancelHandle,
                        )
                    }
                    if (rc < 0L || !targetOut.exists()) {
                        throw JobExecutionException(
                            category = FailureCategoryDto.INTERNAL_ERROR,
                            whatHappenedKey = "errCompressFailedWhat",
                            likelyCauseKey = "errCompressFailedCause",
                            correctiveActionKey = "errCompressFailedAction",
                            sanitizedDiagnostics = "rust_compress:$rc",
                        )
                    }
                    val actualSize = targetOut.length()
                    if (actualSize < bestBytes) {
                        bestBytes = actualSize
                        if (targetOut != rustOutputFile) {
                            if (rustOutputFile.exists()) rustOutputFile.delete()
                            if (!targetOut.renameTo(rustOutputFile)) {
                                targetOut.copyTo(rustOutputFile, overwrite = true)
                                targetOut.delete()
                            }
                        }
                    } else if (targetOut.exists() && targetOut != rustOutputFile) {
                        targetOut.delete()
                    }
                    if (targetSizeBytes == null || targetSizeBytes <= 0L || bestBytes <= targetSizeBytes) {
                        break
                    }
                }
            } finally {
                if (attemptTemp.exists()) attemptTemp.delete()
            }

            var remainsEncrypted = false
            var metadataVerified = true

            if (preserveEncryption) {
                progressEmitter.emit(
                    phase = ProgressPhaseDto.REENCRYPTING_OUTPUT,
                    completedUnits = 1L,
                    totalUnits = 1L,
                    unit = ProgressUnitDto.STEPS,
                    force = true,
                )
                pdfBoxProcessor.loadDocument(rustOutputFile, null).use { compressedDoc ->
                    remainsEncrypted = pdfBoxProcessor.applyMetadataAndEncryption(
                        doc = compressedDoc,
                        metadataPolicy = request.metadataPolicy,
                        outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                        protectionSpec = protectionSpec,
                        outputFile = finalOutputFile,
                    )
                    if (stripMetadata) {
                        metadataVerified = pdfBoxProcessor.verifyMetadataStripped(compressedDoc)
                    }
                }
            } else if (stripMetadata) {
                metadataVerified = if (rustBridge.scrubsMetadataOnRewrite) {
                    true
                } else {
                    verifyAndEnforceMetadataRemoval(
                        pdfFile = finalOutputFile,
                        tempDir = ephemeralTempDir,
                        outputEncryptionPolicy = request.outputEncryptionPolicy,
                    )
                }
            }

            val finalSize = finalOutputFile.length()
            if (targetSizeBytes != null && targetSizeBytes > 0L && finalSize > targetSizeBytes) {
                warningKeys.add("warnTargetSizeNotReached")
            }
            if (finalSize >= originalTotalBytes) {
                warningKeys.add("warnCompressedLargerThanOriginal")
            }

            progressEmitter.emit(
                phase = ProgressPhaseDto.FINALIZING_OUTPUT,
                completedUnits = 1L,
                totalUnits = 1L,
                unit = ProgressUnitDto.STEPS,
                force = true,
            )

            val artifact = OutputArtifactDto(
                stagedPath = finalOutputFile.absolutePath,
                filename = outName,
                mimeType = "application/pdf",
                sizeBytes = finalSize,
                pageCount = inspection.pageCount,
                remainsPdfEncrypted = remainsEncrypted,
                originatedFromEncryptedInput = wasEncrypted,
            )

            return OperationResultDto(
                jobId = request.jobId,
                engineId = ENGINE_ID_RUST,
                engineVersion = ENGINE_VER_RUST,
                artifacts = listOf(artifact),
                originalTotalBytes = originalTotalBytes,
                compressedTotalBytes = finalSize,
                metadataPolicyApplied = request.metadataPolicy,
                metadataSanitizationVerified = metadataVerified,
                durationMs = (clock() - startedAtMs).coerceAtLeast(0L),
                warningKeys = warningKeys,
            )
        } finally {
            if (decryptedTempPdf != null && decryptedTempPdf.exists()) {
                decryptedTempPdf.delete()
            }
            if (compressedTempPdf != null && compressedTempPdf.exists()) {
                compressedTempPdf.delete()
            }
            if (protectionSpec != null) {
                protectionSpec.ownerPasswordBytes?.let { Arrays.fill(it, 0.toByte()) }
                protectionSpec.userPasswordBytes?.let { Arrays.fill(it, 0.toByte()) }
            }
        }
    }

    private fun preparePdfForIsolatedRender(
        stagedPdf: File,
        wasEncrypted: Boolean,
        passwordBytes: ByteArray?,
        tempDir: File,
    ): Pair<File, List<Pair<Double, Double>>> {
        val pageSizes = ArrayList<Pair<Double, Double>>()
        pdfBoxProcessor.loadDocument(stagedPdf, if (wasEncrypted) passwordBytes else null).use { doc ->
            for (page in doc.pages) {
                val box = page.cropBox ?: page.mediaBox
                if (box != null) {
                    val rot = ((page.rotation % 360) + 360) % 360
                    val w = box.width.toDouble()
                    val h = box.height.toDouble()
                    if (rot == 90 || rot == 270) {
                        pageSizes.add(h to w)
                    } else {
                        pageSizes.add(w to h)
                    }
                } else {
                    pageSizes.add(PdfToImagesProcessor.DEFAULT_A4_WIDTH_PT to PdfToImagesProcessor.DEFAULT_A4_HEIGHT_PT)
                }
            }
            if (!wasEncrypted) {
                return stagedPdf to pageSizes
            }
            tempDir.mkdirs()
            val decFile = File(tempDir, ".dec_render_${UUID.randomUUID()}.pdf")
            doc.isAllSecurityToBeRemoved = true
            doc.save(decFile)
            return decFile to pageSizes
        }
    }

    private fun decryptForCompressionAndCaptureProtection(
        stagedFile: File,
        passwordBytes: ByteArray?,
        authRole: AuthRoleDto,
        scheme: EncryptionSchemeDto,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
        tempDir: File,
    ): Pair<File, OutputProtectionSpec?> {
        pdfBoxProcessor.loadDocument(stagedFile, passwordBytes).use { doc ->
            val spec = pdfBoxProcessor.resolveSingleSourceOutputProtection(
                srcFile = stagedFile,
                srcDoc = doc,
                scheme = scheme,
                authRole = authRole,
                passwordBytes = passwordBytes,
                outputEncryptionPolicy = outputEncryptionPolicy,
            )

            tempDir.mkdirs()
            val decryptedFile = File(tempDir, ".dec_compress_${UUID.randomUUID()}.pdf")
            doc.isAllSecurityToBeRemoved = true
            doc.save(decryptedFile)
            return decryptedFile to spec
        }
    }

    private fun verifyAndEnforceMetadataRemoval(
        pdfFile: File,
        tempDir: File,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
    ): Boolean {
        pdfBoxProcessor.loadDocument(pdfFile, null).use { doc ->
            if (pdfBoxProcessor.verifyMetadataStripped(doc)) {
                return true
            }
            tempDir.mkdirs()
            val scrubbedTemp = File(tempDir, ".scrubbed_${UUID.randomUUID()}.pdf")
            try {
                pdfBoxProcessor.applyMetadataAndEncryption(
                    doc = doc,
                    metadataPolicy = MetadataPolicyDto.REMOVE,
                    outputEncryptionPolicy = outputEncryptionPolicy,
                    protectionSpec = null,
                    outputFile = scrubbedTemp,
                )
                if (pdfFile.exists()) {
                    pdfFile.delete()
                }
                if (!scrubbedTemp.renameTo(pdfFile)) {
                    scrubbedTemp.copyTo(pdfFile, overwrite = true)
                    scrubbedTemp.delete()
                }
            } finally {
                if (scrubbedTemp.exists()) {
                    scrubbedTemp.delete()
                }
            }
        }
        return pdfBoxProcessor.loadDocument(pdfFile, null).use { rescanned ->
            pdfBoxProcessor.verifyMetadataStripped(rescanned)
        }
    }

    private fun runWithRustCancelToken(
        isCancelled: () -> Boolean,
        block: (cancelHandle: Long) -> Long,
    ): Long {
        checkNotCancelled(isCancelled)
        val tokenHandle = rustBridge.createCancelToken()
        val finished = AtomicBoolean(false)
        synchronized(rustTokenLock) {
            activeRustCancelHandle = tokenHandle
        }
        val watcher = if (tokenHandle != 0L) {
            Thread({
                while (!finished.get()) {
                    if (isCancelled()) {
                        signalActiveRustCancel(expectedHandle = tokenHandle)
                        break
                    }
                    try {
                        Thread.sleep(RUST_CANCEL_POLL_MS)
                    } catch (_: InterruptedException) {
                        if (isCancelled()) {
                            signalActiveRustCancel(expectedHandle = tokenHandle)
                        }
                        break
                    }
                }
            }, "rust-cancel-watcher").apply {
                isDaemon = true
                start()
            }
        } else {
            null
        }

        return try {
            val rc = block(tokenHandle)
            if (rc == RUST_RC_CANCELLED) {
                throw CancellationException("Rust operation cancelled")
            }
            checkNotCancelled(isCancelled)
            rc
        } finally {
            finished.set(true)
            synchronized(rustTokenLock) {
                if (activeRustCancelHandle == tokenHandle) {
                    activeRustCancelHandle = 0L
                }
            }
            watcher?.interrupt()
            if (watcher != null) {
                try {
                    watcher.join()
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                }
            }
            if (tokenHandle != 0L) {
                rustBridge.destroyCancelToken(tokenHandle)
            }
        }
    }

    private fun signalActiveRustCancel(expectedHandle: Long? = null) {
        synchronized(rustTokenLock) {
            val handle = activeRustCancelHandle
            if (handle != 0L && (expectedHandle == null || handle == expectedHandle)) {
                rustBridge.cancelToken(handle)
            }
        }
    }

    private fun saturatingAdd(a: Long, b: Long): Long {
        if (b <= 0L) return a
        return if (a > Long.MAX_VALUE - b) Long.MAX_VALUE else a + b
    }

    private fun packageFilesIntoFlatZip(
        partFiles: List<File>,
        outputZipFile: File,
        isCancelled: () -> Boolean,
    ) {
        val tempZip = File(outputZipFile.parentFile, ".${outputZipFile.name}.${UUID.randomUUID()}.tmp")
        val buffer = ByteArray(ZIP_BUFFER_BYTES)
        try {
            ZipOutputStream(BufferedOutputStream(FileOutputStream(tempZip))).use { zos ->
                for (partFile in partFiles) {
                    checkNotCancelled(isCancelled)
                    val entryName = partFile.name
                    if (!StorageProvider.isValidFlatZipEntryName(entryName)) {
                        throw invalidInputException("errInvalidOutputFilename")
                    }
                    zos.putNextEntry(ZipEntry(entryName))
                    FileInputStream(partFile).use { input ->
                        while (true) {
                            val read = input.read(buffer)
                            if (read <= 0) break
                            zos.write(buffer, 0, read)
                        }
                    }
                    zos.closeEntry()
                }
            }
            if (outputZipFile.exists()) outputZipFile.delete()
            if (!tempZip.renameTo(outputZipFile)) {
                tempZip.copyTo(outputZipFile, overwrite = true)
                tempZip.delete()
            }
        } finally {
            if (tempZip.exists()) tempZip.delete()
        }
    }

    private fun resolveImageQualitySettings(paramsMap: Map<String, Any?>): Pair<Int, Int> {
        val preset = paramsMap["preset"] as? String ?: "medium"
        return when (preset) {
            "low" -> 96 to 60
            "medium" -> 150 to 80
            "high" -> 300 to 92
            "custom" -> {
                val dpi = (paramsMap["customDpi"] as? Number)?.toInt()
                    ?: throw invalidInputException("errInvalidCustomDpi")
                val quality = (paramsMap["customQuality"] as? Number)?.toInt()
                    ?: throw invalidInputException("errInvalidCustomQuality")
                if (dpi !in PdfToImagesProcessor.MIN_CUSTOM_DPI..PdfToImagesProcessor.MAX_CUSTOM_DPI) {
                    throw invalidInputException("errInvalidCustomDpi")
                }
                if (quality !in PdfToImagesProcessor.MIN_CUSTOM_QUALITY..PdfToImagesProcessor.MAX_CUSTOM_QUALITY) {
                    throw invalidInputException("errInvalidCustomQuality")
                }
                dpi to quality
            }
            else -> throw invalidInputException("errInvalidInputWhat")
        }
    }

    private fun buildCompressionAttempts(
        basePpi: Int,
        baseQuality: Int,
        allowLossy: Boolean,
        targetSizeBytes: Long?,
    ): List<Pair<Int, Int>> {
        if (!allowLossy || targetSizeBytes == null || targetSizeBytes <= 0L) {
            return listOf(basePpi to baseQuality)
        }
        val attempts = ArrayList<Pair<Int, Int>>(3)
        attempts.add(basePpi to baseQuality)
        if (basePpi > 110 || baseQuality > 60) {
            attempts.add(110 to 60)
        }
        if (basePpi > 72 || baseQuality > 45) {
            attempts.add(72 to 45)
        }
        return attempts
    }

    private fun parseParamsJson(paramsJson: String): Map<String, Any?> {
        if (paramsJson.isBlank()) return emptyMap()
        return try {
            WorkerJsonCodec.decodeObject(paramsJson)
        } catch (e: Exception) {
            throw JobExecutionException(
                category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
                whatHappenedKey = "errInvalidInputWhat",
                likelyCauseKey = "errInvalidInputCause",
                correctiveActionKey = "errInvalidInputAction",
                sanitizedDiagnostics = "params_parse:${e.javaClass.simpleName}",
                cause = e,
            )
        }
    }

    private fun mapIsolatedRenderException(e: IsolatedRenderException): OperationFailureDto {
        val category = when (e.errorKey) {
            IsolatedRenderErrorKey.INVALID_INPUT_FILE,
            IsolatedRenderErrorKey.INVALID_PAGE_INDEX,
            IsolatedRenderErrorKey.INVALID_MAX_EDGE,
            IsolatedRenderErrorKey.INVALID_CUSTOM_DPI,
            IsolatedRenderErrorKey.INVALID_CUSTOM_QUALITY,
            IsolatedRenderErrorKey.INVALID_OR_EMPTY_PDF,
            IsolatedRenderErrorKey.PATH_CONTAINMENT_VIOLATION -> FailureCategoryDto.INVALID_INPUT_OR_RANGE

            IsolatedRenderErrorKey.BIND_FAILED,
            IsolatedRenderErrorKey.BIND_TIMEOUT,
            IsolatedRenderErrorKey.SERVICE_DISCONNECTED,
            IsolatedRenderErrorKey.RENDER_FAILED -> FailureCategoryDto.INTERNAL_ERROR
        }
        val retryable = e.errorKey == IsolatedRenderErrorKey.BIND_TIMEOUT ||
            e.errorKey == IsolatedRenderErrorKey.SERVICE_DISCONNECTED
        return OperationFailureDto(
            category = category,
            whatHappenedKey = e.errorKey.key,
            likelyCauseKey = "${e.errorKey.key}Cause",
            correctiveActionKey = "${e.errorKey.key}Action",
            messageArgs = e.errorArgs,
            isRetryable = retryable,
            requiresReauth = false,
            sanitizedDiagnostics = "isolated:${e.errorKey.name}",
        )
    }

    private fun List<StagedInput>.singleOrThrow(): StagedInput {
        if (size != 1) {
            throw invalidInputException("errInvalidInputWhat")
        }
        return first()
    }

    private fun checkNotCancelled(isCancelled: () -> Boolean) {
        if (isCancelled()) {
            throw CancellationException("Job cancelled")
        }
    }

    private fun extractExtensionWithDot(displayName: String): String {
        val dot = displayName.lastIndexOf('.')
        return if (dot in 1 until displayName.length - 1) {
            ".${StorageProvider.sanitizeSegment(displayName.substring(dot + 1), fallback = "")}"
        } else {
            ""
        }
    }

    private fun stripExtension(displayName: String): String {
        val sanitized = StorageProvider.sanitizeSegment(displayName, fallback = "document")
        val dot = sanitized.lastIndexOf('.')
        return if (dot > 0) sanitized.substring(0, dot) else sanitized
    }

    private fun mapIoException(e: IOException): JobExecutionException {
        val msg = e.message.orEmpty()
        val isNoSpace = msg.contains("ENOSPC", ignoreCase = true) ||
            msg.contains("No space", ignoreCase = true)
        if (isNoSpace) {
            return insufficientStorageException(e)
        }
        val isUriOpenFailure = e is java.io.FileNotFoundException ||
            msg.contains("Unable to open SAF input stream", ignoreCase = true)
        return if (isUriOpenFailure) {
            JobExecutionException(
                category = FailureCategoryDto.URI_ACCESS_DENIED_OR_EXPIRED,
                whatHappenedKey = "errUriAccessDeniedWhat",
                likelyCauseKey = "errUriAccessDeniedCause",
                correctiveActionKey = "errUriAccessDeniedAction",
                isRetryable = true,
                sanitizedDiagnostics = "io_uri:${e.javaClass.simpleName}",
                cause = e,
            )
        } else {
            JobExecutionException(
                category = FailureCategoryDto.INTERNAL_ERROR,
                whatHappenedKey = "errInternalWhat",
                likelyCauseKey = "errInternalCause",
                correctiveActionKey = "errInternalAction",
                isRetryable = false,
                sanitizedDiagnostics = "io:${e.javaClass.simpleName}",
                cause = e,
            )
        }
    }

    private fun uriDeniedException(cause: Throwable? = null) = JobExecutionException(
        category = FailureCategoryDto.URI_ACCESS_DENIED_OR_EXPIRED,
        whatHappenedKey = "errUriAccessDeniedWhat",
        likelyCauseKey = "errUriAccessDeniedCause",
        correctiveActionKey = "errUriAccessDeniedAction",
        isRetryable = true,
        sanitizedDiagnostics = "uri_rejected",
        cause = cause,
    )

    private fun insufficientStorageException(cause: Throwable? = null) = JobExecutionException(
        category = FailureCategoryDto.INSUFFICIENT_STORAGE,
        whatHappenedKey = "errInsufficientStorageWhat",
        likelyCauseKey = "errInsufficientStorageCause",
        correctiveActionKey = "errInsufficientStorageAction",
        isRetryable = true,
        sanitizedDiagnostics = "insufficient_storage",
        cause = cause,
    )

    private fun invalidPasswordException() = JobExecutionException(
        category = FailureCategoryDto.INVALID_PASSWORD,
        whatHappenedKey = "errInvalidPasswordWhat",
        likelyCauseKey = "errInvalidPasswordCause",
        correctiveActionKey = "errInvalidPasswordAction",
        isRetryable = true,
        requiresReauth = true,
    )

    private fun ownerPasswordRequiredException() = JobExecutionException(
        category = FailureCategoryDto.OWNER_PASSWORD_REQUIRED,
        whatHappenedKey = "errOwnerPasswordRequiredWhat",
        likelyCauseKey = "errOwnerPasswordRequiredCause",
        correctiveActionKey = "errOwnerPasswordRequiredAction",
        isRetryable = true,
        requiresReauth = true,
    )

    private fun invalidInputException(whatKey: String): JobExecutionException {
        val baseKey = whatKey.removeSuffix("What")
        return JobExecutionException(
            category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
            whatHappenedKey = whatKey,
            likelyCauseKey = "${baseKey}Cause",
            correctiveActionKey = "${baseKey}Action",
        )
    }

    private class ThrottledProgressEmitter(
        private val jobId: String,
        private val startedAtMs: Long,
        private val clock: () -> Long,
        private val onProgress: (ProgressEventDto) -> Unit,
    ) {
        private val sequence = AtomicLong(0L)
        private var lastEmittedAtMs = 0L
        private var lastPhase: ProgressPhaseDto? = null

        @Synchronized
        fun emit(
            phase: ProgressPhaseDto,
            completedUnits: Long,
            totalUnits: Long,
            unit: ProgressUnitDto,
            force: Boolean = false,
        ) {
            val nowMs = clock()
            val phaseChanged = lastPhase != phase
            val isTerminalUnit = totalUnits > 0L && completedUnits >= totalUnits
            if (!force && !phaseChanged && !isTerminalUnit && (nowMs - lastEmittedAtMs) < MIN_PROGRESS_INTERVAL_MS) {
                return
            }
            lastEmittedAtMs = nowMs
            lastPhase = phase

            val elapsedMs = (nowMs - startedAtMs).coerceAtLeast(0L)
            val fraction = if (totalUnits > 0L) {
                (completedUnits.toDouble() / totalUnits.toDouble()).coerceIn(0.0, 1.0)
            } else {
                0.0
            }

            val showEta = completedUnits > 0L &&
                elapsedMs >= MIN_ETA_ELAPSED_MS &&
                fraction >= MIN_ETA_FRACTION &&
                totalUnits > completedUnits
            val speed = if (showEta) {
                completedUnits.toDouble() * 1000.0 / elapsedMs.toDouble()
            } else {
                null
            }
            val etaMs = if (showEta) {
                ((totalUnits - completedUnits).toDouble() * elapsedMs.toDouble() / completedUnits.toDouble()).toLong()
            } else {
                null
            }

            onProgress(
                ProgressEventDto(
                    jobId = jobId,
                    sequence = sequence.incrementAndGet(),
                    emittedAtEpochMs = nowMs,
                    phase = phase,
                    isIndeterminate = totalUnits <= 0L,
                    fraction = fraction,
                    completedUnits = completedUnits,
                    totalUnits = totalUnits,
                    unit = unit,
                    elapsedMs = elapsedMs,
                    estimatedRemainingMs = etaMs,
                    isEtaEstimated = showEta,
                    speedUnitsPerSec = speed,
                ),
            )
        }
    }

    companion object {
        const val MIN_PROGRESS_INTERVAL_MS = 200L // <= 5 Hz
        const val MIN_ETA_ELAPSED_MS = 2_000L
        const val MIN_ETA_FRACTION = 0.05
        private const val STAGED_INPUTS_DIR = ".staged_inputs"
        private const val ACTIVE_ATTEMPT_FILE = ".active_attempt"
        private const val ZIP_BUFFER_BYTES = 64 * 1024

        private const val ENGINE_ID_PDFBOX = "pdfbox_processor"
        private const val ENGINE_VER_PDFBOX = "2.0.27.0"
        private const val ENGINE_ID_RUST = "pdf_oxide_jni"
        private const val ENGINE_VER_RUST = "0.1.0"
        private const val ENGINE_ID_PDFIUM = "pdfium_isolated"
        private const val ENGINE_VER_PDFIUM = "1.0.0"
        private const val RUST_CANCEL_POLL_MS = 50L
        private const val RUST_RC_CANCELLED = -5L
    }
}
