package com.offlinepdftoolbox.worker

import android.content.ContextWrapper
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.ParcelFileDescriptor
import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import com.offlinepdftoolbox.bridge.FailureCategoryDto
import com.offlinepdftoolbox.bridge.InputSourceDto
import com.offlinepdftoolbox.bridge.JobStatusDto
import com.offlinepdftoolbox.bridge.MetadataPolicyDto
import com.offlinepdftoolbox.bridge.OperationCredentialsDto
import com.offlinepdftoolbox.bridge.OperationFailureDto
import com.offlinepdftoolbox.bridge.OperationRequestDto
import com.offlinepdftoolbox.bridge.OperationResultDto
import com.offlinepdftoolbox.bridge.OperationTypeDto
import com.offlinepdftoolbox.bridge.OutputEncryptionPolicyDto
import com.offlinepdftoolbox.bridge.ProgressEventDto
import com.offlinepdftoolbox.isolated.ParcelFdOpener
import com.offlinepdftoolbox.isolated.RenderBackend
import com.offlinepdftoolbox.security.PdfBoxGatekeeper
import com.offlinepdftoolbox.security.PdfBoxProcessor
import com.offlinepdftoolbox.storage.StagingJobMetadata
import com.offlinepdftoolbox.storage.StorageProvider
import com.offlinepdftoolbox.storage.TemporaryFileManager
import com.tom_roush.pdfbox.cos.COSDictionary
import com.tom_roush.pdfbox.cos.COSName
import com.tom_roush.pdfbox.cos.COSStream
import com.tom_roush.pdfbox.cos.COSString
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.pdmodel.PDDocumentInformation
import com.tom_roush.pdfbox.pdmodel.PDPage
import com.tom_roush.pdfbox.pdmodel.common.PDMetadata
import com.tom_roush.pdfbox.pdmodel.common.PDRectangle
import com.tom_roush.pdfbox.pdmodel.encryption.AccessPermission
import com.tom_roush.pdfbox.pdmodel.encryption.StandardProtectionPolicy
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.net.URI
import java.nio.ByteBuffer
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import java.util.zip.CRC32
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * JVM unit tests for Batch 5: [JobQueueRepository], [JobExecutionEngine], and
 * [QueueDrainer] (ADR-001, ADR-002, ADR-003, ADR-004).
 */
class PdfJobQueueWorkerTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private class FakeAppContext(
        rootDir: File,
        private val pkgName: String = "com.offlinepdftoolbox",
    ) : ContextWrapper(null) {
        private val fakeFilesDir = File(rootDir, "files").apply { mkdirs() }
        private val fakeCacheDir = File(rootDir, "cache").apply { mkdirs() }

        override fun getFilesDir(): File = fakeFilesDir
        override fun getCacheDir(): File = fakeCacheDir
        override fun getPackageName(): String = pkgName
    }

    private class RecordingEventListener : JobEventListener {
        val progressEvents = CopyOnWriteArrayList<ProgressEventDto>()
        val completedResults = CopyOnWriteArrayList<OperationResultDto>()
        val failedEvents = CopyOnWriteArrayList<Pair<String, OperationFailureDto>>()
        val statusChanges = CopyOnWriteArrayList<Pair<String, JobStatusDto>>()

        override fun onProgress(event: ProgressEventDto) {
            progressEvents.add(event)
        }

        override fun onCompleted(result: OperationResultDto) {
            completedResults.add(result)
        }

        override fun onFailed(jobId: String, failure: OperationFailureDto) {
            failedEvents.add(jobId to failure)
        }

        override fun onJobStatusChanged(jobId: String, status: JobStatusDto) {
            statusChanges.add(jobId to status)
        }
    }

    private class FakeExecutionStorageGateway(
        private val storageProvider: StorageProvider,
        private val temporaryFileManager: TemporaryFileManager,
        private val localFilesByUri: Map<String, File>,
        private val sufficientHeadroom: Boolean = true,
    ) : ExecutionStorageGateway {

        override fun validateIncomingUri(contentUri: String): Boolean {
            val parsed = runCatching { URI.create(contentUri) }.getOrNull() ?: return false
            return storageProvider.validateUriComponents(parsed.scheme, parsed.authority)
        }

        override fun hasSufficientHeadroom(targetDir: File, estimatedInputBytes: Long): Boolean =
            sufficientHeadroom

        override fun stageInputToFile(contentUri: String, targetFile: File, stagingRoot: File): Long {
            val source = localFilesByUri[contentUri]
                ?: throw SecurityException("Unknown test SAF URI")
            require(StorageProvider.isWithinRoot(stagingRoot, targetFile)) {
                "Canonical containment violation"
            }
            source.inputStream().use { input ->
                FileOutputStream(targetFile).use { output ->
                    return StorageProvider.copyBounded(input, output)
                }
            }
        }

        override fun jobDir(jobId: String): File = temporaryFileManager.jobDir(jobId)

        override fun writeJobManifest(metadata: StagingJobMetadata) =
            temporaryFileManager.writeJobManifest(metadata)

        override fun markPurgeOnSessionEnd(jobId: String) =
            temporaryFileManager.markPurgeOnSessionEnd(jobId)

        override fun deleteJobStaging(jobId: String) =
            temporaryFileManager.deleteJobStaging(jobId)
    }

    private class TrackingParcelFd(val mode: Int) : ParcelFileDescriptor(null) {
        var closed = false
            private set

        override fun close() {
            closed = true
        }
    }

    private class FakeRenderBackend(
        private val pageCount: Int = 2,
        private val blockOnRender: CompletableDeferred<Unit>? = null,
    ) : RenderBackend {
        var getPageCountCalls = 0
        var renderCalls = 0
        var forceKillCalls = 0
        val renderedOutputs = CopyOnWriteArrayList<File>()
        private val fdToFile = HashMap<ParcelFileDescriptor, File>()

        fun registerFileForFd(fd: ParcelFileDescriptor, file: File) {
            fdToFile[fd] = file
        }

        override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int {
            getPageCountCalls++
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
            blockOnRender?.await()
            val outFile = fdToFile[outputImageFd]
            if (outFile != null) {
                // Write valid minimal JPEG header + SOF0 (100x200) so readImageBounds works cleanly.
                outFile.writeBytes(minimalJpegBytes(100, 200))
                renderedOutputs.add(outFile)
            }
            return 0
        }

        override fun forceUnbindAndKillOnCancel() {
            forceKillCalls++
        }

        override fun close() = Unit
    }

    private class TrackingFakeFdOpener(
        private val backend: FakeRenderBackend,
    ) : ParcelFdOpener {
        val opened = CopyOnWriteArrayList<TrackingParcelFd>()

        override fun open(file: File, mode: Int): ParcelFileDescriptor {
            val fd = TrackingParcelFd(mode)
            opened.add(fd)
            backend.registerFileForFd(fd, file)
            return fd
        }
    }

    private class FakeRustBridge(
        var compressReturnOverride: Long? = null,
        var imagesToPdfReturnOverride: Long? = null,
    ) : NativeRustBridge {
        var compressCalls = 0
        var lastCompressInputWasEncrypted: Boolean? = null
        var imagesToPdfCalls = 0

        override fun compressPdfEx(
            inputPath: String,
            outputPath: String,
            targetPpi: Int,
            jpegQuality: Int,
            allowLossy: Boolean,
            stripMetadata: Boolean,
        ): Long {
            compressCalls++
            compressReturnOverride?.let { return it }
            val inFile = File(inputPath)
            PDDocument.load(inFile).use { doc ->
                lastCompressInputWasEncrypted = doc.isEncrypted
                doc.save(File(outputPath))
            }
            return File(outputPath).length()
        }

        override fun imagesToPdf(
            imagePaths: Array<String>,
            outputPath: String,
            targetDpi: Int,
            jpegQuality: Int,
            stripMetadata: Boolean,
        ): Long {
            imagesToPdfCalls++
            imagesToPdfReturnOverride?.let { return it }
            for (path in imagePaths) {
                val validationRc = validateImageMagicAndBounds(File(path))
                if (validationRc < 0L) {
                    return validationRc
                }
            }
            PDDocument().use { doc ->
                repeat(imagePaths.size) {
                    doc.addPage(PDPage(PDRectangle.A4))
                }
                doc.save(File(outputPath))
            }
            return File(outputPath).length()
        }

        private fun validateImageMagicAndBounds(file: File): Long {
            if (!file.isFile) return -1L
            val bytes = file.readBytes()
            if (bytes.size >= 24 &&
                bytes[0] == 0x89.toByte() &&
                bytes[1] == 0x50.toByte() &&
                bytes[2] == 0x4E.toByte() &&
                bytes[3] == 0x47.toByte() &&
                bytes[12] == 'I'.code.toByte() &&
                bytes[13] == 'H'.code.toByte() &&
                bytes[14] == 'D'.code.toByte() &&
                bytes[15] == 'R'.code.toByte()
            ) {
                val width = ByteBuffer.wrap(bytes, 16, 4).int
                val height = ByteBuffer.wrap(bytes, 20, 4).int
                if (width <= 0 || height <= 0) return -1L
                if (width > 8_192 || height > 8_192 || width.toLong() * height.toLong() > 50_000_000L) {
                    return -3L
                }
                return 0L
            }
            if (bytes.size >= 4 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte()) {
                var idx = 2
                while (idx + 3 < bytes.size) {
                    if (bytes[idx] != 0xFF.toByte()) {
                        idx++
                        continue
                    }
                    while (idx < bytes.size && bytes[idx] == 0xFF.toByte()) {
                        idx++
                    }
                    if (idx >= bytes.size) break
                    val marker = bytes[idx].toInt() and 0xFF
                    idx++
                    if (marker == 0xD8 || marker == 0xD9 || marker == 0x00) continue
                    if (idx + 1 >= bytes.size) break
                    val segLen = ((bytes[idx].toInt() and 0xFF) shl 8) or (bytes[idx + 1].toInt() and 0xFF)
                    if (segLen < 2 || idx + segLen > bytes.size) break
                    val isSof = marker in 0xC0..0xCF &&
                        marker != 0xC4 &&
                        marker != 0xC8 &&
                        marker != 0xCC
                    if (isSof && segLen >= 7) {
                        val height = ((bytes[idx + 3].toInt() and 0xFF) shl 8) or (bytes[idx + 4].toInt() and 0xFF)
                        val width = ((bytes[idx + 5].toInt() and 0xFF) shl 8) or (bytes[idx + 6].toInt() and 0xFF)
                        if (width <= 0 || height <= 0) return -1L
                        if (width > 8_192 || height > 8_192 || width.toLong() * height.toLong() > 50_000_000L) {
                            return -3L
                        }
                        return 0L
                    }
                    idx += segLen
                }
                return -1L
            }
            if (bytes.size >= 12 &&
                bytes[0] == 'R'.code.toByte() &&
                bytes[1] == 'I'.code.toByte() &&
                bytes[2] == 'F'.code.toByte() &&
                bytes[3] == 'F'.code.toByte() &&
                bytes[8] == 'W'.code.toByte() &&
                bytes[9] == 'E'.code.toByte() &&
                bytes[10] == 'B'.code.toByte() &&
                bytes[11] == 'P'.code.toByte()
            ) {
                return 0L
            }
            return -2L
        }
    }

    @Test
    fun repositoryEnforcesSingleActiveSlotAndSecretFreePersistence() {
        val filesDir = tempFolder.newFolder("repo_files")
        var nowMs = 1_000L
        val repo = JobQueueRepository(filesDir, clock = { nowMs })
        val listener = RecordingEventListener()
        repo.addListener(listener)

        val secret1 = "S3cr3tPass1!".toByteArray()
        val secret2 = "S3cr3tPass2!".toByteArray()

        val req1 = sampleRequest(
            jobId = "job-1",
            op = OperationTypeDto.COMPRESS,
            authRole = AuthRoleDto.OWNER,
        )
        val req2 = sampleRequest(
            jobId = "job-2",
            op = OperationTypeDto.ORGANIZE,
            authRole = AuthRoleDto.UNENCRYPTED,
        )

        repo.enqueue(req1, OperationCredentialsDto(mapOf("in-1" to secret1)))
        repo.enqueue(req2, OperationCredentialsDto(mapOf("in-1" to secret2)))

        // Persisted recovery state must never contain any password bytes.
        val stateFile = File(filesDir, JobQueueRepository.STATE_FILENAME)
        assertTrue(stateFile.isFile)
        val stateJson = stateFile.readText()
        assertTrue(stateJson.contains("job-1"))
        assertTrue(stateJson.contains("job-2"))
        assertFalse(stateJson.contains("S3cr3tPass1!"))
        assertFalse(stateJson.contains("S3cr3tPass2!"))

        // Single-active-slot: pollNextQueued returns job-1, then null until job-1 resolves.
        val polled1 = repo.pollNextQueued()
        assertNotNull(polled1)
        assertEquals("job-1", polled1!!.jobId)
        assertEquals(JobStatusDto.RUNNING, repo.getJobStatus("job-1"))
        assertNull(repo.pollNextQueued())

        // Simulate process death while job-1 is RUNNING: recovery reloads job-1 as INTERRUPTED
        // with zero credentials and requiresReauthOnRestart = true.
        val recoveredRepo = JobQueueRepository(filesDir, clock = { nowMs + 500L })
        val records = recoveredRepo.getRecoveryRecords()
        assertEquals(2, records.size)
        val rec1 = records.first { it.jobId == "job-1" }
        assertEquals(JobStatusDto.INTERRUPTED, rec1.status)
        assertTrue(rec1.requiresReauthOnRestart)
        assertNull(recoveredRepo.takeCredentials("job-1"))
        val rec2 = records.first { it.jobId == "job-2" }
        assertEquals(JobStatusDto.INTERRUPTED, rec2.status)
        assertFalse(rec2.requiresReauthOnRestart)

        // Completing job-1 on live repo releases the active slot so job-2 can poll next.
        repo.markCompleted(
            OperationResultDto(
                jobId = "job-1",
                engineId = "test",
                engineVersion = "1",
                artifacts = emptyList(),
                metadataPolicyApplied = MetadataPolicyDto.REMOVE,
                metadataSanitizationVerified = true,
                durationMs = 10L,
                warningKeys = emptyList(),
            ),
        )
        assertNull(repo.takeCredentials("job-1"))

        val polled2 = repo.pollNextQueued()
        assertNotNull(polled2)
        assertEquals("job-2", polled2!!.jobId)

        // Cancel job-2 while running -> CANCELLING, then timeout interruption -> INTERRUPTED.
        assertTrue(repo.requestCancel("job-2"))
        assertEquals(JobStatusDto.CANCELLING, repo.getJobStatus("job-2"))
        repo.markInterruptedOnTimeout("job-2")
        assertEquals(JobStatusDto.INTERRUPTED, repo.getJobStatus("job-2"))
        assertNull(repo.takeCredentials("job-2"))
        assertTrue(listener.statusChanges.any { it.first == "job-2" && it.second == JobStatusDto.INTERRUPTED })

        // clearCompleted removes resolved jobs and persists only unresolved ones.
        repo.clearCompleted()
        assertNull(repo.getJobStatus("job-1"))
        val afterClearJson = stateFile.readText()
        assertFalse(afterClearJson.contains("job-1"))
        assertTrue(afterClearJson.contains("job-2"))
    }

    @Test
    fun repositoryZeroizesCredentialsOnQueuedCancelAndTake() {
        val filesDir = tempFolder.newFolder("repo_zeroize")
        val repo = JobQueueRepository(filesDir)

        val rawPass = "TopSecret#99".toByteArray()
        repo.enqueue(
            sampleRequest("job-cancel", OperationTypeDto.SPLIT, AuthRoleDto.OWNER),
            OperationCredentialsDto(mapOf("in-1" to rawPass)),
        )
        // Repository cloned rawPass; cancel queued job and verify credentials are discarded.
        assertFalse(repo.requestCancel("job-cancel"))
        assertEquals(JobStatusDto.CANCELLED, repo.getJobStatus("job-cancel"))
        assertNull(repo.takeCredentials("job-cancel"))

        // Verify takeCredentials transfers ownership for active job execution.
        repo.enqueue(
            sampleRequest("job-take", OperationTypeDto.SPLIT, AuthRoleDto.OWNER),
            OperationCredentialsDto(mapOf("in-1" to "AnotherSecret!".toByteArray())),
        )
        val polled = repo.pollNextQueued()
        assertEquals("job-take", polled?.jobId)
        val taken = repo.takeCredentials("job-take")
        assertNotNull(taken)
        assertEquals("AnotherSecret!", String(taken!!.passwordsByInputId["in-1"]!!))
        assertNull(repo.takeCredentials("job-take"))
    }

    @Test
    fun encryptedPdfToImagesFlagsPurgeOnSessionEndAndZeroizesCredentials() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_pdf2img"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)

        val encryptedPdf = createTestPdf(
            name = "protected.pdf",
            pageCount = 2,
            ownerPassword = "OwnerSecret!",
            userPassword = "UserSecret!",
            allowExtract = false,
            allowModify = true,
        )

        val uri = "content://com.test.provider/doc/protected.pdf"
        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri to encryptedPdf),
        )
        val renderBackend = FakeRenderBackend(pageCount = 2)
        val fdOpener = TrackingFakeFdOpener(renderBackend)
        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = FakeRustBridge(),
            renderBackend = renderBackend,
            fdOpener = fdOpener,
        )

        // 1. User password with canCopyOrExtract=false must fail closed BEFORE PDFium runs.
        val userPassBytes = "UserSecret!".toByteArray()
        val failReq = OperationRequestDto(
            jobId = "job-p2i-deny",
            operationType = OperationTypeDto.PDF_TO_IMAGES,
            inputs = listOf(
                InputSourceDto("in-1", uri, "protected.pdf", "application/pdf", encryptedPdf.length()),
            ),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.OWNER,
            paramsJson = """{"type":"pdfToImages","format":"jpeg","preset":"medium","packaging":"zipArchive"}""",
            namingPattern = "{name}_page_{page}",
        )
        try {
            engine.execute(failReq, mapOf("in-1" to userPassBytes))
            fail("Expected OWNER_PASSWORD_REQUIRED when USER lacks canCopyOrExtract")
        } catch (e: JobExecutionException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        }
        assertTrue("Caller password must be zeroized on failure", userPassBytes.all { it == 0.toByte() })
        assertEquals(0, renderBackend.renderCalls)

        // 2. Owner password succeeds, emits unencrypted ZIP marked purge_on_session_end,
        //    deletes decrypted PDF temp, and zeroizes password bytes.
        val ownerPassBytes = "OwnerSecret!".toByteArray()
        val okReq = failReq.copy(jobId = "job-p2i-ok")
        val result = engine.execute(okReq, mapOf("in-1" to ownerPassBytes))

        assertTrue("Owner password must be zeroized in finally", ownerPassBytes.all { it == 0.toByte() })
        assertEquals(2, renderBackend.renderCalls)
        assertTrue(fdOpener.opened.all { it.closed })
        assertEquals(1, result.artifacts.size)
        val artifact = result.artifacts.single()
        assertTrue(artifact.originatedFromEncryptedInput)
        assertFalse(artifact.remainsPdfEncrypted)

        val jobDir = tempManager.jobDir("job-p2i-ok")
        val remainingFiles = jobDir.listFiles()?.map { it.name } ?: emptyList()
        assertTrue(remainingFiles.contains(".purge_on_session_end"))
        assertFalse("Decrypted render temp must be deleted", remainingFiles.any { it.startsWith(".dec_") })
        assertFalse("Staged input dir must be deleted", remainingFiles.contains(".staged_inputs"))

        val meta = tempManager.readJobMetadata("job-p2i-ok")
        assertNotNull(meta)
        assertTrue(meta!!.shouldPurgeOnSessionEnd)

        // Cold-start cleanup purges unencrypted derivative of encrypted PDF.
        tempManager.runCleanup(purgeSessionEndOutputs = true)
        assertFalse(jobDir.exists())
    }

    @Test
    fun encryptedCompressPreservesEncryptionAndZeroizesCredentials() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_compress"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)

        val encryptedPdf = createTestPdf(
            name = "contract.pdf",
            pageCount = 1,
            ownerPassword = "OwnerSecret!",
            userPassword = "UserSecret!",
            allowExtract = false,
            allowModify = false,
        )

        val uri = "content://com.test.provider/doc/contract.pdf"
        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri to encryptedPdf),
        )
        val fakeRust = FakeRustBridge()
        val gatekeeper = PdfBoxGatekeeper()
        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = gatekeeper,
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = fakeRust,
            renderBackend = FakeRenderBackend(),
        )

        val ownerBytes = "OwnerSecret!".toByteArray()
        val req = OperationRequestDto(
            jobId = "job-compress-enc",
            operationType = OperationTypeDto.COMPRESS,
            inputs = listOf(
                InputSourceDto("in-1", uri, "contract.pdf", "application/pdf", encryptedPdf.length()),
            ),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.OWNER,
            paramsJson = """{"type":"compress","mode":"lossy","preset":"medium"}""",
            namingPattern = "{name}_compressed.pdf",
        )

        val result = engine.execute(req, mapOf("in-1" to ownerBytes))
        assertTrue(ownerBytes.all { it == 0.toByte() })
        assertEquals(1, fakeRust.compressCalls)
        assertEquals(false, fakeRust.lastCompressInputWasEncrypted)

        val artifact = result.artifacts.single()
        assertTrue(artifact.remainsPdfEncrypted)
        assertTrue(artifact.originatedFromEncryptedInput)

        // Output retains AES-128 encryption & original /P restrictions.
        val outInspection = gatekeeper.inspectAndAuthenticate(
            File(artifact.stagedPath),
            "UserSecret!".toByteArray(),
        )
        assertTrue(outInspection.isEncrypted)
        assertEquals(EncryptionSchemeDto.AES128, outInspection.encryptionScheme)
        assertEquals(AuthRoleDto.USER, outInspection.authRole)
        assertFalse(outInspection.permissions!!.canCopyOrExtract)
        assertFalse(outInspection.permissions.canModifyContents)

        // Encrypted output is retained for 24h (NOT purged on session end).
        val meta = tempManager.readJobMetadata("job-compress-enc")
        assertNotNull(meta)
        assertFalse(meta!!.shouldPurgeOnSessionEnd)
        tempManager.runCleanup(purgeSessionEndOutputs = true)
        assertTrue(tempManager.jobDir("job-compress-enc").exists())
    }

    @Test
    fun imagesToPdfMapsRustErrorCodesAndRejectsFileUris() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_img2pdf"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)

        val imgFile = File(tempFolder.newFolder("imgs"), "photo.jpg").apply {
            writeBytes(minimalJpegBytes(64, 64))
        }
        val uri = "content://com.test.provider/img/photo.jpg"
        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri to imgFile),
        )
        val fakeRust = FakeRustBridge(imagesToPdfReturnOverride = -2L)
        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = fakeRust,
            renderBackend = FakeRenderBackend(),
        )

        val req = OperationRequestDto(
            jobId = "job-i2p-err",
            operationType = OperationTypeDto.IMAGES_TO_PDF,
            inputs = listOf(InputSourceDto("in-1", uri, "photo.jpg", "image/jpeg", imgFile.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.UNENCRYPTED,
            paramsJson = """{"type":"imagesToPdf","preset":"medium"}""",
            namingPattern = "{name}.pdf",
        )

        try {
            engine.execute(req)
            fail("Expected UNSUPPORTED_FEATURE for rc == -2")
        } catch (e: JobExecutionException) {
            assertEquals(FailureCategoryDto.UNSUPPORTED_FEATURE, e.category)
        }

        fakeRust.imagesToPdfReturnOverride = -3L
        try {
            engine.execute(req.copy(jobId = "job-i2p-oom"))
            fail("Expected OUT_OF_MEMORY for rc == -3")
        } catch (e: JobExecutionException) {
            assertEquals(FailureCategoryDto.OUT_OF_MEMORY, e.category)
        }

        // file:// and own FileProvider URIs must be rejected before staging.
        for (badUri in listOf(
            "file:///data/local/tmp/evil.jpg",
            "content://com.offlinepdftoolbox.fileprovider/share_tmp/evil.jpg",
        )) {
            val badReq = req.copy(
                jobId = "job-bad-uri",
                inputs = listOf(InputSourceDto("in-1", badUri, "evil.jpg", "image/jpeg", 10L)),
            )
            try {
                engine.execute(badReq)
                fail("Expected URI_ACCESS_DENIED_OR_EXPIRED for $badUri")
            } catch (e: JobExecutionException) {
                assertEquals(FailureCategoryDto.URI_ACCESS_DENIED_OR_EXPIRED, e.category)
            }
        }
    }

    @Test
    fun queueDrainerCancelWatchdogKillsWedgedPdfiumAndAdvancesQueue() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_watchdog"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)
        val repo = JobQueueRepository(ctx.filesDir)
        val listener = RecordingEventListener()
        repo.addListener(listener)

        val pdf1 = createTestPdf("first.pdf", pageCount = 1)
        val pdf2 = createTestPdf("second.pdf", pageCount = 1)
        val uri1 = "content://com.test.provider/doc/first.pdf"
        val uri2 = "content://com.test.provider/doc/second.pdf"

        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri1 to pdf1, uri2 to pdf2),
        )

        val wedgeSignal = CompletableDeferred<Unit>()
        val renderStarted = CountDownLatch(1)
        val wedgedBackend = object : RenderBackend {
            var forceKillCalls = 0
            override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int = 1
            override suspend fun renderPageToFd(
                inputPdfFd: ParcelFileDescriptor,
                outputImageFd: ParcelFileDescriptor,
                pageIndex: Int,
                maxEdgePx: Int,
                outputFormatCode: Int,
                quality: Int,
            ): Int {
                renderStarted.countDown()
                wedgeSignal.await()
                return 0
            }

            override fun forceUnbindAndKillOnCancel() {
                forceKillCalls++
                wedgeSignal.complete(Unit)
            }

            override fun close() = Unit
        }

        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = FakeRustBridge(),
            renderBackend = wedgedBackend,
            fdOpener = TrackingFakeFdOpener(FakeRenderBackend()),
        )

        val req1 = OperationRequestDto(
            jobId = "job-wedged",
            operationType = OperationTypeDto.PDF_TO_IMAGES,
            inputs = listOf(InputSourceDto("in-1", uri1, "first.pdf", "application/pdf", pdf1.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.UNENCRYPTED,
            paramsJson = """{"type":"pdfToImages","format":"jpeg","preset":"medium","packaging":"zipArchive"}""",
            namingPattern = "{name}_page_{page}",
        )
        val req2 = OperationRequestDto(
            jobId = "job-second",
            operationType = OperationTypeDto.ORGANIZE,
            inputs = listOf(InputSourceDto("in-2", uri2, "second.pdf", "application/pdf", pdf2.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.UNENCRYPTED,
            paramsJson = """{"type":"organize","pages":[{"sourcePageIndex0Based":0,"rotationDeltaDegrees":90}],"extractOnly":false}""",
            namingPattern = "{name}_organized.pdf",
        )

        repo.enqueue(req1, OperationCredentialsDto(mapOf("in-1" to "Pass1".toByteArray())))
        repo.enqueue(req2)

        val drainer = QueueDrainer(
            repository = repo,
            executionEngine = engine,
            deleteJobStaging = tempManager::deleteJobStaging,
            cancelWatchdogMs = 100L,
        )

        val drainJob = launch(Dispatchers.Default) {
            drainer.drainAll()
        }

        assertTrue("Wedged render did not start in time", renderStarted.await(3, TimeUnit.SECONDS))
        assertTrue(repo.requestCancel("job-wedged"))
        drainJob.join()

        assertTrue("Watchdog must invoke forceUnbindAndKillOnCancel", wedgedBackend.forceKillCalls >= 1)
        assertEquals(JobStatusDto.CANCELLED, repo.getJobStatus("job-wedged"))
        assertFalse(File(tempManager.stagingRoot, "job-wedged").exists())

        // Second job in queue must still drain sequentially to COMPLETED.
        assertEquals(JobStatusDto.COMPLETED, repo.getJobStatus("job-second"))
        assertEquals(1, listener.completedResults.size)
        assertEquals("job-second", listener.completedResults.single().jobId)
    }

    @Test
    fun queueDrainerTransitionsActiveJobToInterruptedOnTimeoutCancellation() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_timeout"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)
        val repo = JobQueueRepository(ctx.filesDir)

        val pdf = createTestPdf("slow.pdf", pageCount = 1)
        val uri = "content://com.test.provider/doc/slow.pdf"
        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri to pdf),
        )

        val renderStarted = CountDownLatch(1)
        val slowBackend = object : RenderBackend {
            override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int = 1
            override suspend fun renderPageToFd(
                inputPdfFd: ParcelFileDescriptor,
                outputImageFd: ParcelFileDescriptor,
                pageIndex: Int,
                maxEdgePx: Int,
                outputFormatCode: Int,
                quality: Int,
            ): Int {
                renderStarted.countDown()
                delay(10_000L)
                return 0
            }

            override fun forceUnbindAndKillOnCancel() = Unit
            override fun close() = Unit
        }

        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = FakeRustBridge(),
            renderBackend = slowBackend,
            fdOpener = TrackingFakeFdOpener(FakeRenderBackend()),
        )

        val req = OperationRequestDto(
            jobId = "job-timeout",
            operationType = OperationTypeDto.PDF_TO_IMAGES,
            inputs = listOf(InputSourceDto("in-1", uri, "slow.pdf", "application/pdf", pdf.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.OWNER,
            paramsJson = """{"type":"pdfToImages","format":"jpeg","preset":"medium","packaging":"zipArchive"}""",
            namingPattern = "{name}_page_{page}",
        )
        repo.enqueue(req, OperationCredentialsDto(mapOf("in-1" to "TimeoutSecret!".toByteArray())))

        val drainer = QueueDrainer(
            repository = repo,
            executionEngine = engine,
            deleteJobStaging = tempManager::deleteJobStaging,
        )

        var workerStopped = false
        val workerJob = launch(Dispatchers.Default) {
            try {
                drainer.drainAll(isWorkerStopped = { workerStopped })
            } catch (_: CancellationException) {
                // Expected when OS / Service.onTimeout stops worker coroutine.
            }
        }

        assertTrue(renderStarted.await(3, TimeUnit.SECONDS))
        workerStopped = true
        workerJob.cancel(CancellationException("Service.onTimeout"))
        workerJob.join()

        assertEquals(JobStatusDto.INTERRUPTED, repo.getJobStatus("job-timeout"))
        assertNull(repo.takeCredentials("job-timeout"))

        val stateText = File(ctx.filesDir, JobQueueRepository.STATE_FILENAME).readText()
        assertTrue(stateText.contains("job-timeout"))
        assertFalse(stateText.contains("TimeoutSecret!"))
    }

    @Test
    fun api34Vs35ForegroundServiceTypeGating() {
        assertNull(PdfJobQueueWorker.resolveForegroundServiceType(Build.VERSION_CODES.UPSIDE_DOWN_CAKE))
        assertEquals(
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING,
            PdfJobQueueWorker.resolveForegroundServiceType(Build.VERSION_CODES.VANILLA_ICE_CREAM),
        )
    }

    @Test
    fun repositoryFinalizesCancellingJobsAsCancelledOnCompletionAndFailureRace() {
        val filesDir = tempFolder.newFolder("repo_cancel_race")
        val repo = JobQueueRepository(filesDir)
        val listener = RecordingEventListener()
        repo.addListener(listener)

        val req1 = sampleRequest("job-race-complete", OperationTypeDto.COMPRESS, AuthRoleDto.UNENCRYPTED)
        val req2 = sampleRequest("job-race-fail", OperationTypeDto.ORGANIZE, AuthRoleDto.UNENCRYPTED)
        repo.enqueue(req1)
        repo.enqueue(req2)

        assertEquals("job-race-complete", repo.pollNextQueued()?.jobId)
        assertTrue(repo.requestCancel("job-race-complete"))
        assertEquals(JobStatusDto.CANCELLING, repo.getJobStatus("job-race-complete"))

        // Concurrent completion arrives after requestCancel -> must finalize as CANCELLED, never COMPLETED.
        repo.markCompleted(
            OperationResultDto(
                jobId = "job-race-complete",
                engineId = "test",
                engineVersion = "1",
                artifacts = emptyList(),
                metadataPolicyApplied = MetadataPolicyDto.REMOVE,
                metadataSanitizationVerified = true,
                durationMs = 5L,
                warningKeys = emptyList(),
            ),
        )
        assertEquals(JobStatusDto.CANCELLED, repo.getJobStatus("job-race-complete"))
        assertNull(repo.getActiveJobId())
        assertTrue(listener.completedResults.isEmpty())
        assertTrue(
            listener.statusChanges.any {
                it.first == "job-race-complete" && it.second == JobStatusDto.CANCELLED
            },
        )

        // Concurrent failure arrives after requestCancel -> must finalize as CANCELLED, never FAILED.
        assertEquals("job-race-fail", repo.pollNextQueued()?.jobId)
        assertTrue(repo.requestCancel("job-race-fail"))
        assertEquals(JobStatusDto.CANCELLING, repo.getJobStatus("job-race-fail"))

        repo.markFailed(
            "job-race-fail",
            OperationFailureDto(
                category = FailureCategoryDto.INTERNAL_ERROR,
                whatHappenedKey = "errInternalWhat",
                likelyCauseKey = "errInternalCause",
                correctiveActionKey = "errInternalAction",
                messageArgs = emptyMap(),
                isRetryable = false,
                requiresReauth = false,
                sanitizedDiagnostics = "race",
            ),
        )
        assertEquals(JobStatusDto.CANCELLED, repo.getJobStatus("job-race-fail"))
        assertNull(repo.getActiveJobId())
        assertTrue(listener.failedEvents.isEmpty())
        assertTrue(
            listener.statusChanges.any {
                it.first == "job-race-fail" && it.second == JobStatusDto.CANCELLED
            },
        )
    }

    @Test
    fun repositoryAllowsReenqueueForInterruptedAndAwaitingAuthAndExcludesFromProtectedStaging() {
        val filesDir = tempFolder.newFolder("repo_reenqueue")
        val repo = JobQueueRepository(filesDir)

        val reqInterrupted = sampleRequest("job-int", OperationTypeDto.SPLIT, AuthRoleDto.OWNER)
        val reqAuth = sampleRequest("job-auth", OperationTypeDto.ORGANIZE, AuthRoleDto.OWNER)
        val reqRunning = sampleRequest("job-run", OperationTypeDto.COMPRESS, AuthRoleDto.UNENCRYPTED)

        repo.enqueue(reqInterrupted)
        repo.enqueue(reqAuth)
        repo.enqueue(reqRunning)

        repo.markStatus("job-int", JobStatusDto.INTERRUPTED)
        repo.markStatus("job-auth", JobStatusDto.AWAITING_AUTH)
        // Only RUNNING (job-run) is active; QUEUED/INTERRUPTED/AWAITING_AUTH are excluded.
        assertEquals(emptySet<String>(), repo.protectedStagingJobIds())

        // Poll moves job-run to RUNNING -> protected.
        assertEquals("job-run", repo.pollNextQueued()?.jobId)
        assertEquals(setOf("job-run"), repo.protectedStagingJobIds())

        // Re-enqueueing RUNNING job must still fail.
        try {
            repo.enqueue(reqRunning)
            fail("Expected IllegalStateException for active RUNNING job")
        } catch (_: IllegalStateException) {
            // Expected
        }

        // Re-enqueueing INTERRUPTED and AWAITING_AUTH jobs succeeds with fresh credentials.
        repo.enqueue(reqInterrupted, OperationCredentialsDto(mapOf("in-1" to "FreshPass1!".toByteArray())))
        repo.enqueue(reqAuth, OperationCredentialsDto(mapOf("in-1" to "FreshPass2!".toByteArray())))
        assertEquals(JobStatusDto.QUEUED, repo.getJobStatus("job-int"))
        assertEquals(JobStatusDto.QUEUED, repo.getJobStatus("job-auth"))
        assertEquals("FreshPass1!", String(repo.takeCredentials("job-int")!!.passwordsByInputId["in-1"]!!))
        assertEquals("FreshPass2!", String(repo.takeCredentials("job-auth")!!.passwordsByInputId["in-1"]!!))
    }

    @Test
    fun queueDrainerDoesNotDeleteStagingOrFreeActiveSlotWhileCancelledTaskStillRunning() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_cancel_wait"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)
        val repo = JobQueueRepository(ctx.filesDir)

        val img = File(tempFolder.newFolder("imgs_wait"), "p.jpg").apply {
            writeBytes(minimalJpegBytes(64, 64))
        }
        val uri = "content://com.test.provider/img/p.jpg"
        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri to img),
        )

        val taskEntered = CountDownLatch(1)
        val allowTaskExit = CountDownLatch(1)
        val slowRust = object : NativeRustBridge {
            override fun compressPdfEx(
                inputPath: String,
                outputPath: String,
                targetPpi: Int,
                jpegQuality: Int,
                allowLossy: Boolean,
                stripMetadata: Boolean,
            ): Long = 0L

            override fun imagesToPdf(
                imagePaths: Array<String>,
                outputPath: String,
                targetDpi: Int,
                jpegQuality: Int,
                stripMetadata: Boolean,
            ): Long {
                taskEntered.countDown()
                allowTaskExit.await(5, TimeUnit.SECONDS)
                return 100L
            }
        }

        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = slowRust,
            renderBackend = FakeRenderBackend(),
        )
        val req = OperationRequestDto(
            jobId = "job-native-busy",
            operationType = OperationTypeDto.IMAGES_TO_PDF,
            inputs = listOf(InputSourceDto("in-1", uri, "p.jpg", "image/jpeg", img.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.UNENCRYPTED,
            paramsJson = """{"type":"imagesToPdf","preset":"medium"}""",
            namingPattern = "{name}.pdf",
        )
        repo.enqueue(req)

        val cancelledLatch = CountDownLatch(1)
        repo.addListener(
            object : JobEventListener {
                override fun onProgress(event: ProgressEventDto) = Unit
                override fun onCompleted(result: OperationResultDto) = Unit
                override fun onFailed(jobId: String, failure: OperationFailureDto) = Unit
                override fun onJobStatusChanged(jobId: String, status: JobStatusDto) {
                    if (jobId == "job-native-busy" && status == JobStatusDto.CANCELLED) {
                        cancelledLatch.countDown()
                    }
                }
            },
        )

        val drainer = QueueDrainer(
            repository = repo,
            executionEngine = engine,
            deleteJobStaging = tempManager::deleteJobStaging,
            cancelWatchdogMs = 60L,
        )
        val drainJob = launch(Dispatchers.Default) { drainer.drainAll() }

        assertTrue(taskEntered.await(3, TimeUnit.SECONDS))
        val cancelStartNs = System.nanoTime()
        assertTrue(repo.requestCancel("job-native-busy"))
        // Watchdog must unwind QueueDrainer promptly without blocking indefinitely on slowRust.
        drainJob.join()
        val watchdogElapsedMs = (System.nanoTime() - cancelStartNs) / 1_000_000L
        assertTrue("Expected QueueDrainer to exit within bounded watchdog, took ${watchdogElapsedMs}ms", watchdogElapsedMs < 2_000L)

        // While native task is still running, deferred cleanup must NOT have deleted staging or freed activeJobId.
        assertTrue("Staging dir must not be deleted while native task is still running", File(tempManager.stagingRoot, "job-native-busy").exists())
        assertEquals("Active job slot must remain held while native task is still running", "job-native-busy", repo.getActiveJobId())

        allowTaskExit.countDown()
        assertTrue("Deferred cleanup did not finalize CANCELLED in time", cancelledLatch.await(3, TimeUnit.SECONDS))
        assertEquals(JobStatusDto.CANCELLED, repo.getJobStatus("job-native-busy"))
        assertNull(repo.getActiveJobId())
        assertFalse(File(tempManager.stagingRoot, "job-native-busy").exists())
    }

    @Test
    fun queueDrainerTimeoutDuringUserCancelTriggersInterrupted() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_timeout_during_cancel"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)
        val repo = JobQueueRepository(ctx.filesDir)

        val pdf = createTestPdf("cancel_timeout.pdf", pageCount = 1)
        val uri = "content://com.test.provider/doc/cancel_timeout.pdf"
        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri to pdf),
        )

        val renderStarted = CountDownLatch(1)
        val releaseRender = CountDownLatch(1)
        val wedgedBackend = object : RenderBackend {
            override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int = 1
            override suspend fun renderPageToFd(
                inputPdfFd: ParcelFileDescriptor,
                outputImageFd: ParcelFileDescriptor,
                pageIndex: Int,
                maxEdgePx: Int,
                outputFormatCode: Int,
                quality: Int,
            ): Int {
                renderStarted.countDown()
                releaseRender.await(5, TimeUnit.SECONDS)
                return 0
            }

            override fun forceUnbindAndKillOnCancel() = Unit
            override fun close() = Unit
        }

        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = FakeRustBridge(),
            renderBackend = wedgedBackend,
            fdOpener = TrackingFakeFdOpener(FakeRenderBackend()),
        )
        val req = OperationRequestDto(
            jobId = "job-cancel-then-timeout",
            operationType = OperationTypeDto.PDF_TO_IMAGES,
            inputs = listOf(InputSourceDto("in-1", uri, "cancel_timeout.pdf", "application/pdf", pdf.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.UNENCRYPTED,
            paramsJson = """{"type":"pdfToImages","format":"jpeg","preset":"medium","packaging":"zipArchive"}""",
            namingPattern = "{name}_page_{page}",
        )
        repo.enqueue(req)

        val drainer = QueueDrainer(
            repository = repo,
            executionEngine = engine,
            deleteJobStaging = tempManager::deleteJobStaging,
            cancelWatchdogMs = 5_000L,
        )
        var stopped = false
        val workerJob = launch(Dispatchers.Default) {
            try {
                drainer.drainAll(isWorkerStopped = { stopped })
            } catch (_: CancellationException) {
                // Expected when worker times out during UserCancelRequested cooperative wait.
            }
        }

        assertTrue(renderStarted.await(3, TimeUnit.SECONDS))
        assertTrue(repo.requestCancel("job-cancel-then-timeout"))
        delay(50L)
        stopped = true
        workerJob.cancel(CancellationException("Service.onTimeout"))
        workerJob.join()

        assertEquals(JobStatusDto.INTERRUPTED, repo.getJobStatus("job-cancel-then-timeout"))
        releaseRender.countDown()
    }

    @Test
    fun queueDrainerTimeoutAndRestartAttemptIsolationFencesPriorAttemptCleanup() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_attempt_isolation"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)
        val repo = JobQueueRepository(ctx.filesDir)

        val pdf = createTestPdf("restart.pdf", pageCount = 1)
        val uri = "content://com.test.provider/doc/restart.pdf"

        val attempt1Entered = CountDownLatch(1)
        val allowAttempt1Exit = CountDownLatch(1)
        var invocationCount = 0
        val backend = object : RenderBackend {
            override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int = 1
            override suspend fun renderPageToFd(
                inputPdfFd: ParcelFileDescriptor,
                outputImageFd: ParcelFileDescriptor,
                pageIndex: Int,
                maxEdgePx: Int,
                outputFormatCode: Int,
                quality: Int,
            ): Int {
                val callNum = ++invocationCount
                if (callNum == 1) {
                    attempt1Entered.countDown()
                    allowAttempt1Exit.await(5, TimeUnit.SECONDS)
                    return -1
                }
                return 0
            }

            override fun forceUnbindAndKillOnCancel() = Unit
            override fun close() = Unit
        }
        val fdOpener = object : ParcelFdOpener {
            override fun open(file: File, mode: Int): ParcelFileDescriptor {
                val fd = TrackingParcelFd(mode)
                if (mode != ParcelFileDescriptor.MODE_READ_ONLY) {
                    file.writeBytes(minimalJpegBytes(100, 200))
                }
                return fd
            }
        }

        val baseGateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri to pdf),
        )
        val gateway1 = AttemptIsolatedExecutionStorageGateway(baseGateway, tempManager, repo)
        val engine1 = JobExecutionEngine(
            storageGateway = gateway1,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = FakeRustBridge(),
            renderBackend = backend,
            fdOpener = fdOpener,
        )
        val req = OperationRequestDto(
            jobId = "job-restart-fence",
            operationType = OperationTypeDto.PDF_TO_IMAGES,
            inputs = listOf(InputSourceDto("in-1", uri, "restart.pdf", "application/pdf", pdf.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.UNENCRYPTED,
            paramsJson = """{"type":"pdfToImages","format":"jpeg","preset":"medium","packaging":"zipArchive"}""",
            namingPattern = "{name}_page_{page}",
        )
        repo.enqueue(req)

        val drainer1 = QueueDrainer(
            repository = repo,
            executionEngine = engine1,
            deleteJobStaging = gateway1::deleteAttemptOrJobStaging,
            cancelWatchdogMs = 60L,
        )
        var stopped1 = false
        val worker1 = launch(Dispatchers.Default) {
            try {
                drainer1.drainAll(isWorkerStopped = { stopped1 })
            } catch (_: CancellationException) {
                // Expected on timeout
            }
        }
        assertTrue(attempt1Entered.await(3, TimeUnit.SECONDS))
        stopped1 = true
        worker1.cancel(CancellationException("Service.onTimeout"))
        worker1.join()
        assertEquals(JobStatusDto.INTERRUPTED, repo.getJobStatus("job-restart-fence"))

        // Immediately restart the same jobId with fresh credentials while Attempt 1 is still winding down.
        repo.enqueue(req, OperationCredentialsDto(mapOf("in-1" to "RestartPass!".toByteArray())))
        val gateway2 = AttemptIsolatedExecutionStorageGateway(baseGateway, tempManager, repo)
        val engine2 = JobExecutionEngine(
            storageGateway = gateway2,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = FakeRustBridge(),
            renderBackend = backend,
            fdOpener = fdOpener,
        )
        val drainer2 = QueueDrainer(
            repository = repo,
            executionEngine = engine2,
            deleteJobStaging = gateway2::deleteAttemptOrJobStaging,
            cancelWatchdogMs = 60L,
        )

        // Release Attempt 1 right as Attempt 2 drains: Attempt 1 cleanup must be fenced off.
        val worker2 = launch(Dispatchers.Default) { drainer2.drainAll() }
        allowAttempt1Exit.countDown()
        worker2.join()

        assertEquals(JobStatusDto.COMPLETED, repo.getJobStatus("job-restart-fence"))
        val artifacts = repo.getCompletedArtifacts("job-restart-fence")
        assertNotNull(artifacts)
        assertTrue(File(artifacts!!.single().stagedPath).isFile)
    }

    @Test
    fun queueDrainerPersistsInterruptedOnTimeoutEvenWhenBinderIpcIsWedged() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_wedged_timeout"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)
        val repo = JobQueueRepository(ctx.filesDir)

        val pdf = createTestPdf("wedged.pdf", pageCount = 1)
        val uri = "content://com.test.provider/doc/wedged.pdf"
        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(uri to pdf),
        )

        val ipcEntered = CountDownLatch(1)
        val ipcRelease = CountDownLatch(1)
        val wedgedIpcBackend = object : RenderBackend {
            var forceKillCalls = 0
            override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int = 1
            override suspend fun renderPageToFd(
                inputPdfFd: ParcelFileDescriptor,
                outputImageFd: ParcelFileDescriptor,
                pageIndex: Int,
                maxEdgePx: Int,
                outputFormatCode: Int,
                quality: Int,
            ): Int {
                ipcEntered.countDown()
                // Simulate blocking Binder IPC that ignores coroutine cancellation.
                ipcRelease.await(5, TimeUnit.SECONDS)
                return -1
            }

            override fun forceUnbindAndKillOnCancel() {
                forceKillCalls++
            }

            override fun close() = Unit
        }

        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = FakeRustBridge(),
            renderBackend = wedgedIpcBackend,
            fdOpener = TrackingFakeFdOpener(FakeRenderBackend()),
        )
        val req = OperationRequestDto(
            jobId = "job-wedged-ipc-timeout",
            operationType = OperationTypeDto.PDF_TO_IMAGES,
            inputs = listOf(InputSourceDto("in-1", uri, "wedged.pdf", "application/pdf", pdf.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.OWNER,
            paramsJson = """{"type":"pdfToImages","format":"jpeg","preset":"medium","packaging":"zipArchive"}""",
            namingPattern = "{name}_page_{page}",
        )
        repo.enqueue(req, OperationCredentialsDto(mapOf("in-1" to "WedgedPass!".toByteArray())))

        val drainer = QueueDrainer(
            repository = repo,
            executionEngine = engine,
            deleteJobStaging = tempManager::deleteJobStaging,
            cancelWatchdogMs = 100L,
        )
        var stopped = false
        val workerJob = launch(Dispatchers.Default) {
            try {
                drainer.drainAll(isWorkerStopped = { stopped })
            } catch (_: CancellationException) {
                // Expected on Service.onTimeout()
            }
        }

        assertTrue(ipcEntered.await(3, TimeUnit.SECONDS))
        stopped = true
        workerJob.cancel(CancellationException("Service.onTimeout"))
        workerJob.join()

        assertTrue("forceUnbindAndKillOnCancel must be invoked on timeout", wedgedIpcBackend.forceKillCalls >= 1)
        assertEquals(JobStatusDto.INTERRUPTED, repo.getJobStatus("job-wedged-ipc-timeout"))
        assertNull(repo.takeCredentials("job-wedged-ipc-timeout"))
        val persisted = File(ctx.filesDir, JobQueueRepository.STATE_FILENAME).readText()
        assertTrue(persisted.contains("job-wedged-ipc-timeout"))
        assertFalse(persisted.contains("WedgedPass!"))
        ipcRelease.countDown()
    }

    @Test
    fun adversarialSuiteAdv01ThroughAdv09() = runBlocking {
        val ctx = FakeAppContext(tempFolder.newFolder("ctx_adv_suite"))
        val tempManager = TemporaryFileManager(ctx)
        val storageProvider = StorageProvider(ctx)

        // ADV-01: Malformed XRef / truncated trailer fails cleanly with typed JobExecutionException.
        val adv01File = File(tempFolder.newFolder("adv01"), "ADV-01_malformed_xref.pdf").apply {
            writeBytes(
                ("%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\nxref\n0 999999\n" +
                    "0000000000 65535 f \ntrailer\n<< /Size 999999 /Root 1 0 R >>\n" +
                    "startxref\n99999999\n%%EOF\n").toByteArray(),
            )
        }
        val adv01Uri = "content://com.test.provider/adv/ADV-01.pdf"

        // ADV-02: Real /JS (/OpenAction + /Names) + /XFA XXE payload PDF processed with MetadataPolicy.REMOVE
        // strips active scripts, XFA forms, and metadata cleanly.
        val adv02File = createJsXfaXxePdf("ADV-02_js_xfa_xxe.pdf")
        val adv02Uri = "content://com.test.provider/adv/ADV-02.pdf"

        // ADV-03: Real > 8,192 px edge and > 50 MP PNG/JPEG headers rejected safely as OUT_OF_MEMORY (-3).
        val adv03PngEdgeFile = File(tempFolder.newFolder("adv03_png_edge"), "ADV-03_pixel_bomb_50k.png").apply {
            writeBytes(minimalPngWithIhdr(width = 50_000, height = 50_000))
        }
        val adv03PngMpFile = File(tempFolder.newFolder("adv03_png_mp"), "ADV-03_pixel_bomb_mp.png").apply {
            writeBytes(minimalPngWithIhdr(width = 7_100, height = 7_100))
        }
        val adv03JpegEdgeFile = File(tempFolder.newFolder("adv03_jpg_edge"), "ADV-03_pixel_bomb_9k.jpg").apply {
            writeBytes(minimalJpegBytes(width = 9_000, height = 100))
        }
        val adv03JpegMpFile = File(tempFolder.newFolder("adv03_jpg_mp"), "ADV-03_pixel_bomb_jpg_mp.jpg").apply {
            writeBytes(minimalJpegBytes(width = 7_100, height = 7_100))
        }
        val adv03PngEdgeUri = "content://com.test.provider/adv/ADV-03-edge.png"
        val adv03PngMpUri = "content://com.test.provider/adv/ADV-03-mp.png"
        val adv03JpegEdgeUri = "content://com.test.provider/adv/ADV-03-edge.jpg"
        val adv03JpegMpUri = "content://com.test.provider/adv/ADV-03-mp.jpg"

        // ADV-07 / ADV-09: Restricted encrypted PDF with distinct owner/user passwords.
        val secretPass = "S3cr3tPass!"
        val userPass = "UserOnlyPass!"
        val restrictedPdf = createTestPdf(
            name = "restricted.pdf",
            pageCount = 1,
            ownerPassword = secretPass,
            userPassword = userPass,
            allowExtract = false,
            allowModify = false,
        )
        val restrictedUri = "content://com.test.provider/adv/restricted.pdf"
        val plainPdf = createTestPdf("plain.pdf", pageCount = 1)
        val plainUri = "content://com.test.provider/adv/plain.pdf"

        val gateway = FakeExecutionStorageGateway(
            storageProvider = storageProvider,
            temporaryFileManager = tempManager,
            localFilesByUri = mapOf(
                adv01Uri to adv01File,
                adv02Uri to adv02File,
                adv03PngEdgeUri to adv03PngEdgeFile,
                adv03PngMpUri to adv03PngMpFile,
                adv03JpegEdgeUri to adv03JpegEdgeFile,
                adv03JpegMpUri to adv03JpegMpFile,
                restrictedUri to restrictedPdf,
                plainUri to plainPdf,
            ),
        )
        val renderBackend = FakeRenderBackend(pageCount = 1)
        val fdOpener = TrackingFakeFdOpener(renderBackend)
        val rustBridge = FakeRustBridge()
        val engine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = rustBridge,
            renderBackend = renderBackend,
            fdOpener = fdOpener,
        )

        // ADV-01 check
        val adv01Req = OperationRequestDto(
            jobId = "adv-01",
            operationType = OperationTypeDto.ORGANIZE,
            inputs = listOf(InputSourceDto("in-1", adv01Uri, "ADV-01.pdf", "application/pdf", adv01File.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.UNENCRYPTED,
            paramsJson = """{"type":"organize","pages":[{"sourcePageIndex0Based":0,"rotationDeltaDegrees":0}],"extractOnly":false}""",
            namingPattern = "{name}.pdf",
        )
        try {
            engine.execute(adv01Req)
            fail("ADV-01 malformed XRef must fail cleanly")
        } catch (e: JobExecutionException) {
            assertEquals(FailureCategoryDto.INVALID_INPUT_OR_RANGE, e.category)
        }

        // ADV-02 check: MetadataPolicy.REMOVE produces clean verified output with /JS, /XFA, and XXE stripped.
        val adv02Req = adv01Req.copy(
            jobId = "adv-02",
            inputs = listOf(InputSourceDto("in-1", adv02Uri, "ADV-02.pdf", "application/pdf", adv02File.length())),
        )
        val adv02Res = engine.execute(adv02Req)
        assertTrue(adv02Res.metadataSanitizationVerified)
        val adv02OutFile = File(adv02Res.artifacts.single().stagedPath)
        PDDocument.load(adv02OutFile).use { outDoc ->
            val catalog = outDoc.documentCatalog.cosObject
            assertNull(catalog.getDictionaryObject(COSName.OPEN_ACTION))
            assertNull(catalog.getDictionaryObject(COSName.NAMES))
            assertNull(catalog.getDictionaryObject(COSName.ACRO_FORM))
            assertNull(outDoc.documentCatalog.metadata)
            assertNull(outDoc.documentInformation.title)
        }
        val adv02OutText = adv02OutFile.readBytes().decodeToString()
        assertFalse(adv02OutText.contains("/etc/passwd"))
        assertFalse(adv02OutText.contains("<!ENTITY"))
        assertFalse(adv02OutText.contains("app.alert"))
        assertFalse(adv02OutText.contains("/JavaScript"))
        assertFalse(adv02OutText.contains("/XFA"))

        // ADV-03 check: real PNG IHDR & JPEG SOF0 pixel-bomb dimensions fail cleanly as OUT_OF_MEMORY (no override).
        val adv03Cases = listOf(
            "adv-03-png-edge" to InputSourceDto("in-1", adv03PngEdgeUri, "ADV-03-edge.png", "image/png", adv03PngEdgeFile.length()),
            "adv-03-png-mp" to InputSourceDto("in-1", adv03PngMpUri, "ADV-03-mp.png", "image/png", adv03PngMpFile.length()),
            "adv-03-jpg-edge" to InputSourceDto("in-1", adv03JpegEdgeUri, "ADV-03-edge.jpg", "image/jpeg", adv03JpegEdgeFile.length()),
            "adv-03-jpg-mp" to InputSourceDto("in-1", adv03JpegMpUri, "ADV-03-mp.jpg", "image/jpeg", adv03JpegMpFile.length()),
        )
        for ((jobId, inputDto) in adv03Cases) {
            val adv03Req = OperationRequestDto(
                jobId = jobId,
                operationType = OperationTypeDto.IMAGES_TO_PDF,
                inputs = listOf(inputDto),
                metadataPolicy = MetadataPolicyDto.REMOVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                requiredAuthRole = AuthRoleDto.UNENCRYPTED,
                paramsJson = """{"type":"imagesToPdf","preset":"medium"}""",
                namingPattern = "{name}.pdf",
            )
            try {
                engine.execute(adv03Req)
                fail("ADV-03 pixel bomb ($jobId) must fail cleanly with OUT_OF_MEMORY")
            } catch (e: JobExecutionException) {
                assertEquals(FailureCategoryDto.OUT_OF_MEMORY, e.category)
            }
        }

        // ADV-04..ADV-06 check: file://, own FileProvider, traversal segment, and ZIP entry rejections.
        assertFalse(storageProvider.validateUriComponents("file", ""))
        assertFalse(storageProvider.validateUriComponents("content", "com.offlinepdftoolbox.fileprovider"))
        assertFalse(storageProvider.isValidFlatZipEntryName("../evil.pdf"))
        assertFalse(storageProvider.sanitizeFilenameSegment("../../evil\u202E.pdf").contains(".."))

        // ADV-07 check: USER role denied on restricted ORGANIZE; mixed encryption MERGE refused without explicit choice.
        val userDenyReq = adv01Req.copy(
            jobId = "adv-07-user",
            inputs = listOf(InputSourceDto("in-1", restrictedUri, "restricted.pdf", "application/pdf", restrictedPdf.length())),
            requiredAuthRole = AuthRoleDto.OWNER,
        )
        val userPwdBuf = userPass.toByteArray()
        try {
            engine.execute(userDenyReq, mapOf("in-1" to userPwdBuf))
            fail("ADV-07 USER role must fail closed on restricted ORGANIZE")
        } catch (e: JobExecutionException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        }
        assertTrue(userPwdBuf.all { it == 0.toByte() })

        val mixedMergeReq = OperationRequestDto(
            jobId = "adv-07-mixed",
            operationType = OperationTypeDto.MERGE,
            inputs = listOf(
                InputSourceDto("in-1", restrictedUri, "restricted.pdf", "application/pdf", restrictedPdf.length()),
                InputSourceDto("in-2", plainUri, "plain.pdf", "application/pdf", plainPdf.length()),
            ),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.OWNER,
            paramsJson = """{"type":"merge"}""",
            namingPattern = "{name}_merged.pdf",
        )
        val ownerPwdForMixed = secretPass.toByteArray()
        try {
            engine.execute(mixedMergeReq, mapOf("in-1" to ownerPwdForMixed))
            fail("ADV-07 mixed-encryption merge must require explicit output protection choice")
        } catch (e: JobExecutionException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        }
        assertTrue(ownerPwdForMixed.all { it == 0.toByte() })

        // ADV-08 check: 20 live QueueDrainer cancel cycles with open FDs leave /proc/self/fd drift <= +2,
        // 0 leaked TrackingParcelFds, clean staging, and <= 5 s cancel SLA.
        val repo = JobQueueRepository(ctx.filesDir)
        val p2iReqBase = OperationRequestDto(
            jobId = "adv-08-base",
            operationType = OperationTypeDto.PDF_TO_IMAGES,
            inputs = listOf(InputSourceDto("in-1", plainUri, "plain.pdf", "application/pdf", plainPdf.length())),
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            requiredAuthRole = AuthRoleDto.UNENCRYPTED,
            paramsJson = """{"type":"pdfToImages","format":"jpeg","preset":"medium","packaging":"zipArchive"}""",
            namingPattern = "{name}_page_{page}",
        )
        val currentRenderEntered = AtomicReference<CountDownLatch?>(null)
        val currentKillSignal = AtomicReference<CompletableDeferred<Unit>?>(null)
        val liveCancelBackend = object : RenderBackend {
            override suspend fun getPageCount(inputPdfFd: ParcelFileDescriptor): Int = 1
            override suspend fun renderPageToFd(
                inputPdfFd: ParcelFileDescriptor,
                outputImageFd: ParcelFileDescriptor,
                pageIndex: Int,
                maxEdgePx: Int,
                outputFormatCode: Int,
                quality: Int,
            ): Int {
                currentRenderEntered.get()?.countDown()
                currentKillSignal.get()?.await()
                return -1
            }

            override fun forceUnbindAndKillOnCancel() {
                currentKillSignal.get()?.complete(Unit)
            }

            override fun close() = Unit
        }
        val liveFdOpener = TrackingFakeFdOpener(FakeRenderBackend())
        val liveEngine = JobExecutionEngine(
            storageGateway = gateway,
            gatekeeper = PdfBoxGatekeeper(),
            pdfBoxProcessor = PdfBoxProcessor(),
            rustBridge = rustBridge,
            renderBackend = liveCancelBackend,
            fdOpener = liveFdOpener,
        )
        val liveDrainer = QueueDrainer(
            repository = repo,
            executionEngine = liveEngine,
            deleteJobStaging = tempManager::deleteJobStaging,
            cancelWatchdogMs = 200L,
        )

        suspend fun runLiveCancelCycle(jobId: String): Long {
            val entered = CountDownLatch(1)
            val killed = CompletableDeferred<Unit>()
            currentRenderEntered.set(entered)
            currentKillSignal.set(killed)
            repo.enqueue(p2iReqBase.copy(jobId = jobId))
            val drainJob = launch(Dispatchers.Default) { liveDrainer.drainAll() }
            assertTrue("Render did not enter for $jobId", entered.await(3, TimeUnit.SECONDS))
            val startNs = System.nanoTime()
            assertTrue(repo.requestCancel(jobId))
            drainJob.join()
            val elapsedMs = (System.nanoTime() - startNs) / 1_000_000L
            assertEquals(JobStatusDto.CANCELLED, repo.getJobStatus(jobId))
            assertNull(repo.getActiveJobId())
            assertFalse(File(tempManager.stagingRoot, jobId).exists())
            return elapsedMs
        }

        // Warm up 1 cycle before reading /proc/self/fd baseline.
        runLiveCancelCycle("adv-08-warmup")
        val procFdDir = File("/proc/self/fd")
        val baselineFdCount = if (procFdDir.isDirectory) procFdDir.list()?.size ?: 0 else -1

        repeat(20) { cycle ->
            val elapsedMs = runLiveCancelCycle("adv-08-$cycle")
            assertTrue(
                "ADV-08 cancel cycle $cycle exceeded 5s SLA (${elapsedMs}ms)",
                elapsedMs <= PdfJobQueueWorker.CANCEL_WATCHDOG_MS,
            )
        }
        assertTrue("Expected live FDs to be opened across 20 cycles", liveFdOpener.opened.size >= 40)
        assertTrue("All opened FDs must be closed", liveFdOpener.opened.all { it.closed })
        if (baselineFdCount >= 0) {
            val afterFdCount = procFdDir.list()?.size ?: baselineFdCount
            val fdDrift = afterFdCount - baselineFdCount
            assertTrue("ADV-08 /proc/self/fd drift $fdDrift exceeded +2", fdDrift <= 2)
        }

        // ADV-09 check: 0 occurrences of secretPass across repo disk state, failure DTOs, and staging manifests.
        val adv09Req = userDenyReq.copy(jobId = "adv-09-secret")
        repo.enqueue(adv09Req, OperationCredentialsDto(mapOf("in-1" to secretPass.toByteArray())))
        val stateBeforePoll = File(ctx.filesDir, JobQueueRepository.STATE_FILENAME).readText()
        assertFalse(stateBeforePoll.contains(secretPass))

        val drainer = QueueDrainer(
            repository = repo,
            executionEngine = engine,
            deleteJobStaging = tempManager::deleteJobStaging,
        )
        drainer.drainAll()
        assertEquals(JobStatusDto.COMPLETED, repo.getJobStatus("adv-09-secret"))
        val stateAfterRun = File(ctx.filesDir, JobQueueRepository.STATE_FILENAME).readText()
        assertFalse(stateAfterRun.contains(secretPass))
        val manifestFile = File(tempManager.jobDir("adv-09-secret"), ".job_manifest")
        if (manifestFile.exists()) {
            assertFalse(manifestFile.readText().contains(secretPass))
        }
    }

    private fun sampleRequest(
        jobId: String,
        op: OperationTypeDto,
        authRole: AuthRoleDto,
    ): OperationRequestDto = OperationRequestDto(
        jobId = jobId,
        operationType = op,
        inputs = listOf(
            InputSourceDto(
                inputId = "in-1",
                contentUri = "content://com.test.provider/doc/sample.pdf",
                displayName = "sample.pdf",
                mimeType = "application/pdf",
                sizeBytes = 1024L,
            ),
        ),
        metadataPolicy = MetadataPolicyDto.REMOVE,
        outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        requiredAuthRole = authRole,
        paramsJson = """{"type":"compress","mode":"lossy","preset":"medium"}""",
        namingPattern = "{name}_compressed.pdf",
    )

    private fun createTestPdf(
        name: String,
        pageCount: Int,
        ownerPassword: String? = null,
        userPassword: String? = null,
        allowExtract: Boolean = true,
        allowModify: Boolean = true,
    ): File {
        val file = File(tempFolder.newFolder("pdf_${System.nanoTime()}"), name)
        PDDocument().use { doc ->
            repeat(pageCount) {
                doc.addPage(PDPage(PDRectangle.A4))
            }
            if (ownerPassword != null) {
                val ap = AccessPermission().apply {
                    setCanExtractContent(allowExtract)
                    setCanModify(allowModify)
                    setCanAssembleDocument(allowModify)
                }
                val policy = StandardProtectionPolicy(ownerPassword, userPassword ?: "", ap).apply {
                    encryptionKeyLength = 128
                    isPreferAES = true
                }
                doc.protect(policy)
            }
            doc.save(file)
        }
        return file
    }

    private fun createJsXfaXxePdf(name: String): File {
        val file = File(tempFolder.newFolder("pdf_js_xfa_${System.nanoTime()}"), name)
        PDDocument().use { doc ->
            doc.addPage(PDPage(PDRectangle.A4))
            doc.documentInformation = PDDocumentInformation().apply {
                title = "ADV-02 Sensitive Title"
                author = "ADV-02 Author"
            }
            doc.documentCatalog.setMetadata(
                PDMetadata(doc, ByteArrayInputStream("<x:xmpmeta>adv02-xmp</x:xmpmeta>".toByteArray())),
            )

            val jsAction = COSDictionary().apply {
                setName(COSName.S, "JavaScript")
                setString(COSName.JS, "app.alert('adv02_xss');")
            }
            doc.documentCatalog.cosObject.setItem(COSName.OPEN_ACTION, jsAction)

            val jsNames = COSDictionary().apply {
                setItem(
                    COSName.JAVA_SCRIPT,
                    COSDictionary().apply {
                        setItem("Init", jsAction)
                    },
                )
            }
            doc.documentCatalog.cosObject.setItem(COSName.NAMES, jsNames)

            val xfaStream = COSStream().apply {
                createOutputStream().use { out ->
                    out.write(
                        ("<?xml version=\"1.0\"?><!DOCTYPE xd [<!ENTITY xxe SYSTEM \"file:///etc/passwd\">]>" +
                            "<xdp:xdp xmlns:xdp=\"http://ns.adobe.com/xdp/\">&xxe;</xdp:xdp>").toByteArray(),
                    )
                }
            }
            val acroForm = COSDictionary().apply {
                setItem(COSName.getPDFName("XFA"), xfaStream)
            }
            doc.documentCatalog.cosObject.setItem(COSName.ACRO_FORM, acroForm)
            doc.save(file)
        }
        return file
    }

    private companion object {
        fun minimalPngWithIhdr(width: Int, height: Int): ByteArray {
            val out = ByteArrayOutputStream()
            out.write(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A))
            val ihdrData = ByteBuffer.allocate(13)
                .putInt(width)
                .putInt(height)
                .put(8.toByte()) // bit depth
                .put(2.toByte()) // RGB
                .put(0.toByte())
                .put(0.toByte())
                .put(0.toByte())
                .array()
            writePngChunk(out, "IHDR", ihdrData)
            writePngChunk(out, "IDAT", byteArrayOf(0x78, 0x9C.toByte(), 0x03, 0x00, 0x00, 0x00, 0x00, 0x01))
            writePngChunk(out, "IEND", ByteArray(0))
            return out.toByteArray()
        }

        private fun writePngChunk(out: ByteArrayOutputStream, type: String, data: ByteArray) {
            val typeBytes = type.toByteArray(Charsets.US_ASCII)
            out.write(ByteBuffer.allocate(4).putInt(data.size).array())
            out.write(typeBytes)
            out.write(data)
            val crc = CRC32().apply {
                update(typeBytes)
                update(data)
            }.value.toInt()
            out.write(ByteBuffer.allocate(4).putInt(crc).array())
        }

        fun minimalJpegBytes(width: Int, height: Int): ByteArray = byteArrayOf(
            0xFF.toByte(), 0xD8.toByte(), // SOI
            0xFF.toByte(), 0xC0.toByte(), // SOF0
            0x00, 0x0B, // length = 11
            0x08, // precision
            ((height ushr 8) and 0xFF).toByte(), (height and 0xFF).toByte(),
            ((width ushr 8) and 0xFF).toByte(), (width and 0xFF).toByte(),
            0x01, 0x01, 0x11, 0x00,
            0xFF.toByte(), 0xD9.toByte(), // EOI
        )
    }
}
