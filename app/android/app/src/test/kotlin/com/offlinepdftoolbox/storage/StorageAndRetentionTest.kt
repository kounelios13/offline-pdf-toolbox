package com.offlinepdftoolbox.storage

import android.content.ContextWrapper
import java.io.File
import java.io.IOException
import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertArrayEquals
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
 * JVM unit tests for ADR-004 / ADR-005 storage sanitization, collision
 * deduplication, batch rollback, risk-tiered retention, and ShareProvider.
 */
class StorageAndRetentionTest {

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

    @Test
    fun sanitizeFilenameSegmentStripsTraversalSeparatorsBidiAndControlChars() {
        val provider = StorageProvider(FakeAppContext(tempFolder.newFolder("ctx1")))

        val traversal = provider.sanitizeFilenameSegment("../../shared_prefs/settings.xml")
        assertFalse(traversal.contains(".."))
        assertFalse(traversal.contains("/"))
        assertFalse(traversal.contains("\\"))
        assertTrue(traversal.endsWith("settings.xml"))

        val backslash = provider.sanitizeFilenameSegment("foo\\bar")
        assertFalse(backslash.contains("\\"))
        assertEquals("foo_bar", backslash)

        val bidi = provider.sanitizeFilenameSegment("\u202Egpj.exe")
        assertFalse(bidi.contains("\u202E"))
        assertEquals("gpj.exe", bidi)

        val nulAndCtrl = provider.sanitizeFilenameSegment("a\u0000b\u001Fc.pdf")
        assertEquals("abc.pdf", nulAndCtrl)

        val dotsOnly = provider.sanitizeFilenameSegment("...")
        assertEquals("document", dotsOnly)

        val trailingDots = provider.sanitizeFilenameSegment("report...")
        assertEquals("report_", trailingDots)
        assertEquals("report", provider.sanitizeFilenameSegment("report."))

        val longName = "a".repeat(200)
        assertEquals(120, provider.sanitizeFilenameSegment(longName).length)
    }

    @Test
    fun canonicalContainmentRejectsTraversalAndSiblingPrefixes() {
        val root = tempFolder.newFolder("staging_root")
        val inside = File(root, "job-1/out.pdf")
        val escaped = File(root, "job-1/../../shared_prefs/settings.xml")
        val siblingPrefix = File(root.parentFile, "${root.name}_other/out.pdf")

        assertTrue(StorageProvider.isWithinRoot(root, inside))
        assertFalse(StorageProvider.isWithinRoot(root, escaped))
        assertFalse(StorageProvider.isWithinRoot(root, siblingPrefix))
    }

    @Test
    fun flatZipEntryValidationRejectsSeparatorsTraversalAndBidi() {
        val provider = StorageProvider(FakeAppContext(tempFolder.newFolder("ctx2")))

        assertTrue(provider.isValidFlatZipEntryName("doc_page_001.jpg"))
        assertTrue(provider.isValidFlatZipEntryName("report.pdf"))

        assertFalse(provider.isValidFlatZipEntryName(""))
        assertFalse(provider.isValidFlatZipEntryName("."))
        assertFalse(provider.isValidFlatZipEntryName(".."))
        assertFalse(provider.isValidFlatZipEntryName("../evil.jpg"))
        assertFalse(provider.isValidFlatZipEntryName("sub/dir.jpg"))
        assertFalse(provider.isValidFlatZipEntryName("sub\\dir.jpg"))
        assertFalse(provider.isValidFlatZipEntryName("evil\u202E.jpg"))
        assertFalse(provider.isValidFlatZipEntryName("evil\u0000.jpg"))
    }

    @Test
    fun resolveUniqueFilenameZeroPadsAndDeduplicatesDeterministically() {
        val provider = StorageProvider(FakeAppContext(tempFolder.newFolder("ctx3")))
        val existing = mutableSetOf<String>()

        val firstPage = provider.resolveUniqueFilename(
            pattern = "{name}_page_{page}",
            baseName = "scan",
            extensionWithDot = ".jpg",
            page1Based = 7,
            existingNames = existing,
        )
        assertEquals("scan_page_007.jpg", firstPage)
        assertTrue(provider.isValidFlatZipEntryName(firstPage))

        val partOut = provider.resolveUniqueFilename(
            pattern = "{name}_part_{part}",
            baseName = "../../evil\\doc",
            extensionWithDot = "pdf",
            part1Based = 2,
            existingNames = existing,
        )
        assertFalse(partOut.contains(".."))
        assertFalse(partOut.contains("/"))
        assertFalse(partOut.contains("\\"))
        assertTrue(partOut.endsWith("_part_002.pdf"))
        assertTrue(provider.isValidFlatZipEntryName(partOut))

        val dupBase = provider.resolveUniqueFilename(
            pattern = "{name}",
            baseName = "report",
            extensionWithDot = ".pdf",
            existingNames = existing,
        )
        val dup1 = provider.resolveUniqueFilename(
            pattern = "{name}",
            baseName = "report",
            extensionWithDot = ".pdf",
            existingNames = existing,
        )
        val dup2 = provider.resolveUniqueFilename(
            pattern = "{name}",
            baseName = "REPORT",
            extensionWithDot = ".pdf",
            existingNames = existing,
        )
        assertEquals("report.pdf", dupBase)
        assertEquals("report_1.pdf", dup1)
        assertEquals("REPORT_2.pdf", dup2)
    }

    @Test
    fun validateUriComponentsRejectsFileAndOwnFileProvider() {
        val provider = StorageProvider(FakeAppContext(tempFolder.newFolder("ctx4")))

        assertTrue(provider.validateUriComponents("content", "com.android.providers.downloads.documents"))
        assertFalse(provider.validateUriComponents("file", ""))
        assertFalse(provider.validateUriComponents("content", "com.offlinepdftoolbox.fileprovider"))
        assertFalse(provider.validateUriComponents("content", "COM.OFFLINEPDFTOOLBOX.FILEPROVIDER"))
        assertFalse(provider.validateUriComponents(null, "com.example"))
    }

    @Test
    fun commitBatchDeduplicatesAndRollsBackOnMidCopyIoException() {
        val ctxRoot = tempFolder.newFolder("ctx5")
        val provider = StorageProvider(FakeAppContext(ctxRoot))
        val f1 = File(ctxRoot, "p1.jpg").apply { writeBytes(ByteArray(128) { 1 }) }
        val f2 = File(ctxRoot, "p2.jpg").apply { writeBytes(ByteArray(256) { 2 }) }
        val f3 = File(ctxRoot, "p3.jpg").apply { writeBytes(ByteArray(512) { 3 }) }

        // Success case with existing collision in destination folder.
        val existing = mutableSetOf("page.jpg")
        val createdNames = mutableListOf<String>()
        val handles = provider.commitBatch(
            stagedFiles = listOf(f1 to "page.jpg", f2 to "../../evil\u202E.jpg"),
            existingNames = existing,
            createEntry = { _, name ->
                createdNames.add(name)
                "handle:$name"
            },
            writeEntry = { file, _ -> file.length() },
            deleteEntry = { true },
        )
        assertEquals(listOf("handle:page_1.jpg", "handle:____evil.jpg"), handles)
        assertEquals(listOf("page_1.jpg", "____evil.jpg"), createdNames)

        // Mid-copy ENOSPC failure on 3rd file must roll back handles 1, 2, and 3 in reverse order.
        val deletedOrder = mutableListOf<String>()
        var count = 0
        try {
            provider.commitBatch(
                stagedFiles = listOf(f1 to "a.jpg", f2 to "b.jpg", f3 to "c.jpg"),
                existingNames = mutableSetOf(),
                createEntry = { _, name -> "doc:$name" },
                writeEntry = { file, _ ->
                    count++
                    if (count == 3) throw IOException("ENOSPC")
                    file.length()
                },
                deleteEntry = { handle ->
                    deletedOrder.add(handle)
                    true
                },
            )
            fail("Expected IOException on mid-copy failure")
        } catch (expected: IOException) {
            assertEquals(listOf("doc:c.jpg", "doc:b.jpg", "doc:a.jpg"), deletedOrder)
        }

        // Mid-copy SecurityException / RuntimeException must roll back created entries and rethrow original error.
        val secRollback = mutableListOf<String>()
        try {
            provider.commitBatch(
                stagedFiles = listOf(f1 to "a.jpg", f2 to "b.jpg"),
                existingNames = mutableSetOf(),
                createEntry = { _, name -> "doc:$name" },
                writeEntry = { _, handle ->
                    if (handle == "doc:b.jpg") throw SecurityException("SAF grant revoked")
                    10L
                },
                deleteEntry = { handle ->
                    secRollback.add(handle)
                    true
                },
            )
            fail("Expected SecurityException on mid-copy grant revocation")
        } catch (expected: SecurityException) {
            assertEquals(listOf("doc:b.jpg", "doc:a.jpg"), secRollback)
        }

        // CancellationException must roll back without being wrapped into IOException.
        val cancelRollback = mutableListOf<String>()
        try {
            provider.commitBatch(
                stagedFiles = listOf(f1 to "a.jpg"),
                existingNames = mutableSetOf(),
                createEntry = { _, name -> "doc:$name" },
                writeEntry = { _, _ -> throw CancellationException("User cancelled") },
                deleteEntry = { handle ->
                    cancelRollback.add(handle)
                    true
                },
            )
            fail("Expected CancellationException")
        } catch (expected: CancellationException) {
            assertEquals(listOf("doc:a.jpg"), cancelRollback)
        }
    }

    @Test
    fun temporaryFileManagerEnforcesRiskTieredRetentionProtectedJobsAndTelemetry() {
        val mgr = TemporaryFileManager(FakeAppContext(tempFolder.newFolder("ctx6")))
        val baseTime = 1_700_000_000_000L

        // 1. Unencrypted output derived from encrypted PDF -> purge on session end.
        val encDerivedDir = mgr.jobDir("job_enc_to_plain")
        File(encDerivedDir, "page_001.jpg").writeBytes(ByteArray(100))
        mgr.writeJobManifest(
            StagingJobMetadata(
                jobId = "job_enc_to_plain",
                originatedFromEncryptedInput = true,
                remainsPdfEncrypted = false,
                createdAtMs = baseTime,
            ),
        )

        // 2. Output that remains PDF-encrypted -> retained 24h across session end.
        val stillEncryptedDir = mgr.jobDir("job_still_encrypted")
        File(stillEncryptedDir, "out.pdf").writeBytes(ByteArray(200))
        mgr.writeJobManifest(
            StagingJobMetadata(
                jobId = "job_still_encrypted",
                originatedFromEncryptedInput = true,
                remainsPdfEncrypted = true,
                createdAtMs = baseTime,
            ),
        )

        // 3. Unencrypted-source output -> retained 24h, purged once expired.
        val plainDir = mgr.jobDir("job_plain")
        File(plainDir, "merged.pdf").writeBytes(ByteArray(300))
        mgr.writeJobManifest(
            StagingJobMetadata(
                jobId = "job_plain",
                originatedFromEncryptedInput = false,
                remainsPdfEncrypted = false,
                createdAtMs = baseTime,
            ),
        )

        // 4. Protected active/interrupted job -> never deleted even if past 24h or session-end marked.
        val protectedDir = mgr.jobDir("job_active")
        File(protectedDir, "in_progress.tmp").writeBytes(ByteArray(400))
        mgr.writeJobManifest(
            StagingJobMetadata(
                jobId = "job_active",
                originatedFromEncryptedInput = true,
                remainsPdfEncrypted = false,
                createdAtMs = baseTime,
            ),
        )

        assertNotNull(mgr.readJobMetadata("job_enc_to_plain"))
        assertTrue(mgr.totalStagingBytes() >= 1000L)

        // Same-session cleanup (purgeSessionEndOutputs = false): keeps everything within 24h.
        mgr.runCleanup(
            protectedJobIds = setOf("job_active"),
            purgeSessionEndOutputs = false,
            nowMs = baseTime + 60_000L,
        )
        assertTrue(encDerivedDir.exists())
        assertTrue(stillEncryptedDir.exists())
        assertTrue(plainDir.exists())
        assertTrue(protectedDir.exists())

        // Cold-start / session-end cleanup: purges unencrypted derivative of encrypted PDF only.
        mgr.runCleanup(
            protectedJobIds = setOf("job_active"),
            purgeSessionEndOutputs = true,
            nowMs = baseTime + 60_000L,
        )
        assertFalse(encDerivedDir.exists())
        assertNull(mgr.readJobMetadata("job_enc_to_plain"))
        assertTrue(stillEncryptedDir.exists())
        assertTrue(plainDir.exists())
        assertTrue(protectedDir.exists())

        // Still within 24h retention.
        mgr.runCleanup(
            protectedJobIds = setOf("job_active"),
            purgeSessionEndOutputs = true,
            nowMs = baseTime + TemporaryFileManager.RETENTION_MS - 1L,
        )
        assertTrue(stillEncryptedDir.exists())
        assertTrue(plainDir.exists())

        // Past 24h expiry -> expired jobs deleted, protected job preserved.
        mgr.runCleanup(
            protectedJobIds = setOf("job_active"),
            purgeSessionEndOutputs = true,
            nowMs = baseTime + TemporaryFileManager.RETENTION_MS + 1L,
        )
        assertFalse(stillEncryptedDir.exists())
        assertFalse(plainDir.exists())
        assertTrue(protectedDir.exists())

        // Manual clear removes remaining completed jobs while preserving protectedJobIds.
        val extraCompleted = mgr.jobDir("job_extra_completed")
        File(extraCompleted, "extra.pdf").writeBytes(ByteArray(512))
        val beforeClear = mgr.totalStagingBytes()
        val freed = mgr.clearManualCompletedOutputs(protectedJobIds = setOf("job_active"))
        assertTrue(freed >= 512L)
        assertEquals(beforeClear - freed, mgr.totalStagingBytes())
        assertFalse(extraCompleted.exists())
        assertTrue(protectedDir.exists())

        // runCleanup(purgeSessionEndOutputs = true) purges share_tmp/, idle ephemeral_work/, un-manifested dirs, and .staged_inputs.
        val shareTmpFile = File(mgr.shareTmpDir, "leaked_share.pdf").apply { writeBytes(ByteArray(64)) }
        val idleEphemeralDir = File(mgr.ephemeralWorkDir, "job_old_ephemeral").apply { mkdirs() }
        File(idleEphemeralDir, "temp.pdf").writeBytes(ByteArray(64))
        val activeEphemeralDir = File(mgr.ephemeralWorkDir, "job_active_attempt_1").apply { mkdirs() }
        File(activeEphemeralDir, "temp.pdf").writeBytes(ByteArray(64))
        val unmanifestedDir = mgr.jobDir("job_crashed_unmanifested")
        File(unmanifestedDir, "partial.tmp").writeBytes(ByteArray(64))
        val protectedStagedInputs = File(protectedDir, ".staged_inputs").apply { mkdirs() }
        File(protectedStagedInputs, "in.pdf").writeBytes(ByteArray(32))

        mgr.runCleanup(
            protectedJobIds = setOf("job_active"),
            purgeSessionEndOutputs = true,
            nowMs = baseTime + 60_000L,
        )
        assertFalse(shareTmpFile.exists())
        assertFalse(idleEphemeralDir.exists())
        assertTrue("Protected active ephemeral dir must remain untouched", activeEphemeralDir.exists())
        assertFalse(unmanifestedDir.exists())
        assertTrue("Protected active job must remain untouched", protectedDir.exists())

        // Manual clear also cleans share_tmp/ and idle ephemeral_work/ while preserving protected jobs.
        val shareTmp2 = File(mgr.shareTmpDir, "manual_share.pdf").apply { writeBytes(ByteArray(32)) }
        val idleEphemeral2 = File(mgr.ephemeralWorkDir, "job_idle_2").apply { mkdirs() }
        File(idleEphemeral2, "scratch.tmp").writeBytes(ByteArray(32))
        mgr.clearManualCompletedOutputs(protectedJobIds = setOf("job_active"))
        assertFalse(shareTmp2.exists())
        assertFalse(idleEphemeral2.exists())
        assertTrue(activeEphemeralDir.exists())
        assertTrue(protectedDir.exists())
    }

    @Test
    fun sanitizeAndResolveUniqueFilenamePreserveExtensionAndPatternSuffixOver120Chars() {
        val provider = StorageProvider(FakeAppContext(tempFolder.newFolder("ctx_long_names")))
        val existing = mutableSetOf<String>()

        val longWithExt = provider.sanitizeFilenameSegment("a".repeat(200) + ".pdf")
        assertTrue(longWithExt.length <= 120)
        assertTrue("Expected .pdf extension preserved, got $longWithExt", longWithExt.endsWith(".pdf"))

        val longPaged = provider.resolveUniqueFilename(
            pattern = "{name}_page_{page}",
            baseName = "x".repeat(200),
            extensionWithDot = ".jpg",
            page1Based = 7,
            existingNames = existing,
        )
        assertTrue(longPaged.length <= 120)
        assertTrue("Expected _page_007.jpg preserved, got $longPaged", longPaged.endsWith("_page_007.jpg"))

        val longPagedCollision = provider.resolveUniqueFilename(
            pattern = "{name}_page_{page}",
            baseName = "x".repeat(200),
            extensionWithDot = ".jpg",
            page1Based = 7,
            existingNames = existing,
        )
        assertTrue(longPagedCollision.length <= 120)
        assertTrue(
            "Expected _page_007_1.jpg preserved, got $longPagedCollision",
            longPagedCollision.endsWith("_page_007_1.jpg"),
        )

        val longPart = provider.resolveUniqueFilename(
            pattern = "{name}_part_{part}",
            baseName = "y".repeat(200),
            extensionWithDot = ".pdf",
            part1Based = 12,
            existingNames = existing,
        )
        assertTrue(longPart.length <= 120)
        assertTrue("Expected _part_012.pdf preserved, got $longPart", longPart.endsWith("_part_012.pdf"))
    }

    @Test
    fun safCommitValidationEnforcesCanonicalJobStagingContainment() {
        val context = FakeAppContext(tempFolder.newFolder("ctx_commit_containment"))
        val tempMgr = TemporaryFileManager(context)
        val provider = StorageProvider(context)

        val validOutput = File(tempMgr.jobDir("job_commit_ok"), "result.pdf").apply {
            writeBytes(ByteArray(32) { 1 })
        }
        assertEquals(validOutput.canonicalFile, provider.requireValidStagedArtifact(validOutput))

        val outsideFiles = listOf(
            File(context.filesDir, "job_queue_state.json").apply { writeText("{}") },
            File(context.cacheDir, "cached.pdf").apply { writeBytes(ByteArray(16)) },
            File(tempMgr.jobDir("job_commit_ok"), "../../files/job_queue_state.json"),
            File(tempMgr.jobDir("job_commit_ok"), ".job_manifest").apply { writeText("jobId=x\n") },
            File(tempMgr.jobDir("job_commit_ok"), ".purge_on_session_end").apply { writeText("1") },
            File(File(tempMgr.jobDir("job_commit_ok"), ".staged_inputs").apply { mkdirs() }, "in.pdf").apply {
                writeBytes(ByteArray(16))
            },
        )
        for (outside in outsideFiles) {
            try {
                provider.requireValidStagedArtifact(outside)
                fail("Expected IllegalArgumentException for ${outside.path}")
            } catch (_: IllegalArgumentException) {
                // Expected containment / internal-metadata rejection
            }
        }
    }

    @Test
    fun temporaryFileManagerAesGcmTempRoundTrip() {
        val mgr = TemporaryFileManager(FakeAppContext(tempFolder.newFolder("ctx7")))
        val encFile = File(mgr.jobDir("job_aes"), "decrypted.tmp")
        val payload = "sensitive-decrypted-pdf-bytes".toByteArray()

        mgr.openEncryptedTempOutput(encFile).use { it.write(payload) }
        val decrypted = mgr.openEncryptedTempInput(encFile).use { it.readBytes() }
        assertArrayEquals(payload, decrypted)

        // Corrupt IV header must fail cleanly without leaking the underlying stream.
        val badHeaderFile = File(mgr.jobDir("job_aes"), "corrupt.tmp").apply {
            writeBytes(byteArrayOf(0x03, 0x01))
        }
        try {
            mgr.openEncryptedTempInput(badHeaderFile)
            fail("Expected IllegalArgumentException for invalid AES-GCM header")
        } catch (_: IllegalArgumentException) {
            assertTrue(badHeaderFile.delete())
        }
    }

    @Test
    fun shareProviderRejectsFilesOutsideStagingRootAndInternalMetadata() {
        val ctxRoot = tempFolder.newFolder("ctx_share_reject")
        val context = FakeAppContext(ctxRoot)
        val tempMgr = TemporaryFileManager(context)
        val shareProvider = ShareProvider(context, tempMgr)

        val outsideFile = File(context.filesDir, "job_queue_state.json").apply { writeText("{}") }
        try {
            shareProvider.prepareShareFile(outsideFile)
            fail("Expected IllegalArgumentException for file outside job_staging/")
        } catch (_: IllegalArgumentException) {
            // Expected containment rejection
        }

        val jobDir = tempMgr.jobDir("job_internal")
        val manifest = File(jobDir, ".job_manifest").apply { writeText("jobId=job_internal\n") }
        val marker = File(jobDir, ".purge_on_session_end").apply { writeText("1") }
        val stagedInputDir = File(jobDir, ".staged_inputs").apply { mkdirs() }
        val stagedInput = File(stagedInputDir, "secret.pdf").apply { writeBytes(ByteArray(16)) }

        for (forbidden in listOf(manifest, marker, stagedInput)) {
            try {
                shareProvider.prepareShareFile(forbidden)
                fail("Expected IllegalArgumentException for ${forbidden.name}")
            } catch (_: IllegalArgumentException) {
                // Expected metadata/input rejection
            }
        }
    }

    @Test
    fun shareProviderCopiesSanitizedArtifactAndCleansUpShareTmp() {
        val ctxRoot = tempFolder.newFolder("ctx8")
        val context = FakeAppContext(ctxRoot, pkgName = "com.offlinepdftoolbox.test")
        val tempMgr = TemporaryFileManager(context)
        val shareProvider = ShareProvider(
            context = context,
            temporaryFileManager = tempMgr,
        )

        val staged = File(tempMgr.jobDir("job_share"), "output.pdf").apply {
            writeBytes(ByteArray(1024) { 42 })
        }

        val copied1 = shareProvider.prepareShareFile(staged, "../../\u202Esecret/report.pdf")
        assertTrue(copied1.exists())
        assertTrue(StorageProvider.isWithinRoot(tempMgr.shareTmpDir, copied1))
        assertFalse(copied1.name.contains(".."))
        assertFalse(copied1.name.contains("\u202E"))
        assertEquals(1024L, copied1.length())

        val copied2 = shareProvider.prepareShareFile(staged, "../../\u202Esecret/report.pdf")
        assertTrue(copied2.exists())
        assertTrue(copied2.name != copied1.name)
        assertTrue(copied2.name.endsWith("_1.pdf"))

        assertEquals("com.offlinepdftoolbox.test.fileprovider", shareProvider.authority)

        val freed = shareProvider.cleanupShareTmp()
        assertTrue(freed >= 2048L)
        assertEquals(0, tempMgr.shareTmpDir.listFiles()?.size ?: 0)
    }
}
