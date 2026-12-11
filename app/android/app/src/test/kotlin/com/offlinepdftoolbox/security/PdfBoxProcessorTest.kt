package com.offlinepdftoolbox.security

import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import com.offlinepdftoolbox.bridge.FailureCategoryDto
import com.offlinepdftoolbox.bridge.MetadataPolicyDto
import com.offlinepdftoolbox.bridge.OutputEncryptionPolicyDto
import com.offlinepdftoolbox.bridge.PdfPermissionFlagsDto
import com.tom_roush.pdfbox.cos.COSArray
import com.tom_roush.pdfbox.cos.COSDictionary
import com.tom_roush.pdfbox.cos.COSName
import com.tom_roush.pdfbox.cos.COSStream
import com.tom_roush.pdfbox.io.MemoryUsageSetting
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.pdmodel.PDDocumentInformation
import com.tom_roush.pdfbox.pdmodel.PDPage
import com.tom_roush.pdfbox.pdmodel.PDResources
import com.tom_roush.pdfbox.pdmodel.common.PDMetadata
import com.tom_roush.pdfbox.pdmodel.common.PDRectangle
import com.tom_roush.pdfbox.pdmodel.common.PDStream
import com.tom_roush.pdfbox.pdmodel.encryption.AccessPermission
import com.tom_roush.pdfbox.pdmodel.encryption.StandardProtectionPolicy
import com.tom_roush.pdfbox.pdmodel.graphics.form.PDFormXObject
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * JVM unit tests for [PdfBoxProcessor] covering structural Merge, Split, Organize,
 * ADR-002 security/encryption inheritance & ByteArray zeroization, and ADR-005
 * metadata preservation/sanitization & rotation accumulation.
 */
class PdfBoxProcessorTest {

    @Rule
    @JvmField
    val tempFolder = TemporaryFolder()

    private val processor = PdfBoxProcessor()
    private val gatekeeper = PdfBoxGatekeeper()

    private fun corpusFile(relative: String): File {
        val candidates = listOf(
            File("../../tools/corpus/out/$relative"),
            File("../../../tools/corpus/out/$relative"),
            File("../tools/corpus/out/$relative"),
        )
        return candidates.firstOrNull { it.exists() } ?: candidates.first()
    }

    private fun createSyntheticPdf(
        name: String,
        pageWidths: List<Float>,
        pageRotations: List<Int> = List(pageWidths.size) { 0 },
        title: String? = null,
        author: String? = null,
        subject: String? = null,
        keywords: String? = null,
        catalogXmp: String? = null,
        includeCatalogPieceInfo: Boolean = false,
        includePageArtifacts: Boolean = false,
    ): File {
        val file = tempFolder.newFile(name)
        PDDocument(MemoryUsageSetting.setupTempFileOnly()).use { doc ->
            val info = PDDocumentInformation()
            if (title != null) info.title = title
            if (author != null) info.author = author
            if (subject != null) info.subject = subject
            if (keywords != null) info.keywords = keywords
            doc.documentInformation = info

            if (catalogXmp != null) {
                val xmp = PDMetadata(doc, ByteArrayInputStream(catalogXmp.toByteArray()))
                doc.documentCatalog.setMetadata(xmp)
            }
            if (includeCatalogPieceInfo) {
                val piece = COSDictionary().apply { setString("App", "TestSuite") }
                doc.documentCatalog.cosObject.setItem(COSName.PIECE_INFO, piece)
            }

            pageWidths.forEachIndexed { idx, width ->
                val page = PDPage(PDRectangle(width, 500f))
                page.rotation = pageRotations[idx]
                if (includePageArtifacts) {
                    page.setMetadata(
                        PDMetadata(doc, ByteArrayInputStream("<xmp>page-$idx</xmp>".toByteArray())),
                    )
                    page.cosObject.setItem(
                        COSName.PIECE_INFO,
                        COSDictionary().apply { setString("PageTag", "p$idx") },
                    )
                    val thumb = PDStream(doc, ByteArrayInputStream(byteArrayOf(1, 2, 3, 4)))
                    page.cosObject.setItem(COSName.THUMB, thumb.cosObject)

                    val formXObject = PDFormXObject(doc)
                    formXObject.cosObject.setItem(
                        COSName.METADATA,
                        PDMetadata(doc, ByteArrayInputStream("<xmp>xobj-$idx</xmp>".toByteArray())).cosObject,
                    )
                    formXObject.cosObject.setItem(
                        COSName.PIECE_INFO,
                        COSDictionary().apply { setString("XObjTag", "x$idx") },
                    )
                    val resources = PDResources()
                    resources.put(COSName.getPDFName("Fm0"), formXObject)
                    page.resources = resources
                }
                doc.addPage(page)
            }
            doc.save(file)
        }
        return file
    }

    @Test
    fun mergeDocumentLevelAndPageLevelSelection() {
        val baseline = corpusFile("BM-01_baseline_10pp.pdf")
        assumeTrue("Run tools/corpus/generate_corpus.py first", baseline.exists())

        val secondDoc = createSyntheticPdf(
            name = "second.pdf",
            pageWidths = listOf(210f, 310f, 410f),
        )

        val docLevelOut = File(tempFolder.root, "merged_doc_level.pdf")
        val progressEvents = mutableListOf<Pair<Int, Int>>()
        val docRes = processor.merge(
            inputs = listOf(
                MergeInputSpec(file = baseline),
                MergeInputSpec(file = secondDoc),
            ),
            outputFile = docLevelOut,
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            outputAuthSpec = null,
            onProgress = { done, total -> progressEvents.add(done to total) },
        )

        assertEquals(listOf(13), docRes.pageCounts)
        assertFalse(docRes.remainsPdfEncrypted)
        assertEquals(0 to 13, progressEvents.first())
        assertEquals(13 to 13, progressEvents.last())
        PDDocument.load(docLevelOut).use { merged ->
            assertEquals(13, merged.numberOfPages)
            assertEquals(210f, merged.getPage(10).mediaBox.width, 0.1f)
            assertEquals(410f, merged.getPage(12).mediaBox.width, 0.1f)
        }

        val pageLevelOut = File(tempFolder.root, "merged_page_level.pdf")
        val firstDoc = createSyntheticPdf(
            name = "first.pdf",
            pageWidths = listOf(100f, 200f, 300f, 400f),
        )
        val pageRes = processor.merge(
            inputs = listOf(
                MergeInputSpec(file = firstDoc, selectedPageIndices0Based = listOf(3, 1)),
                MergeInputSpec(file = secondDoc, selectedPageIndices0Based = listOf(2)),
            ),
            outputFile = pageLevelOut,
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            outputAuthSpec = null,
        )

        assertEquals(listOf(3), pageRes.pageCounts)
        PDDocument.load(pageLevelOut).use { merged ->
            assertEquals(3, merged.numberOfPages)
            assertEquals(400f, merged.getPage(0).mediaBox.width, 0.1f)
            assertEquals(200f, merged.getPage(1).mediaBox.width, 0.1f)
            assertEquals(410f, merged.getPage(2).mediaBox.width, 0.1f)
        }
    }

    @Test
    fun mergePreserveInheritsFirstDocumentAndRemoveStripsAllMetadata() {
        val first = createSyntheticPdf(
            name = "meta_first.pdf",
            pageWidths = listOf(300f),
            title = "First Title",
            author = "First Author",
            catalogXmp = "<x:xmpmeta>first-xmp</x:xmpmeta>",
            includeCatalogPieceInfo = true,
            includePageArtifacts = true,
        )
        val second = createSyntheticPdf(
            name = "meta_second.pdf",
            pageWidths = listOf(320f),
            title = "Second Title",
            subject = "Second Conflicting Subject",
            keywords = "conflict1,conflict2",
            catalogXmp = "<x:xmpmeta>second-xmp</x:xmpmeta>",
            includeCatalogPieceInfo = true,
            includePageArtifacts = true,
        )

        val preservedOut = File(tempFolder.root, "merged_preserve.pdf")
        processor.merge(
            inputs = listOf(MergeInputSpec(first), MergeInputSpec(second)),
            outputFile = preservedOut,
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )
        PDDocument.load(preservedOut).use { doc ->
            assertEquals("First Title", doc.documentInformation.title)
            assertEquals("First Author", doc.documentInformation.author)
            assertNull(doc.documentInformation.subject)
            assertNull(doc.documentInformation.keywords)
            val xmpBytes = doc.documentCatalog.metadata?.exportXMPMetadata()?.readBytes()
            assertNotNull(xmpBytes)
            assertTrue(String(xmpBytes!!).contains("first-xmp"))
            assertFalse(String(xmpBytes).contains("second-xmp"))
        }

        val removedOut = File(tempFolder.root, "merged_remove.pdf")
        val removeRes = processor.merge(
            inputs = listOf(MergeInputSpec(first), MergeInputSpec(second)),
            outputFile = removedOut,
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )
        assertTrue(removeRes.metadataSanitizationVerified)
        PDDocument.load(removedOut).use { doc ->
            val infoDict = doc.document.trailer.getCOSDictionary(COSName.INFO)
            assertTrue(infoDict == null || infoDict.size() == 0)
            assertNull(doc.documentCatalog.metadata)
            assertFalse(doc.documentCatalog.cosObject.containsKey(COSName.PIECE_INFO))
            for (page in doc.pages) {
                assertNull(page.metadata)
                assertFalse(page.cosObject.containsKey(COSName.METADATA))
                assertFalse(page.cosObject.containsKey(COSName.PIECE_INFO))
                assertFalse(page.cosObject.containsKey(COSName.THUMB))
                val xObjects = page.cosObject
                    .getCOSDictionary(COSName.RESOURCES)
                    ?.getCOSDictionary(COSName.XOBJECT)
                if (xObjects != null) {
                    for (key in xObjects.keySet()) {
                        val xObj = xObjects.getDictionaryObject(key) as? COSDictionary
                        if (xObj != null) {
                            assertFalse(xObj.containsKey(COSName.METADATA))
                            assertFalse(xObj.containsKey(COSName.PIECE_INFO))
                        }
                    }
                }
            }
        }
    }

    @Test
    fun mergeMixedEncryptionEnforcesOwnerAndExplicitChoice() {
        val baseline = corpusFile("BM-01_baseline_10pp.pdf")
        val encrypted = corpusFile("BM-07_security/BM-07_aes128_restricted.pdf")
        assumeTrue("Run tools/corpus/generate_corpus.py first", baseline.exists() && encrypted.exists())

        // 1. User password on restricted encrypted input -> denied
        val userPw = "UserPass123!".toByteArray()
        try {
            processor.merge(
                inputs = listOf(MergeInputSpec(baseline), MergeInputSpec(encrypted, userPw)),
                outputFile = File(tempFolder.root, "mixed_user_denied.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED,
            )
            fail("Expected OWNER_PASSWORD_REQUIRED")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        }
        assertTrue(userPw.all { it == 0.toByte() })

        // 2. Owner password on mixed merge with PRESERVE_SOURCE and null outputAuthSpec -> refused
        val ownerPwNoChoice = "OwnerPass!999".toByteArray()
        try {
            processor.merge(
                inputs = listOf(MergeInputSpec(baseline), MergeInputSpec(encrypted, ownerPwNoChoice)),
                outputFile = File(tempFolder.root, "mixed_no_choice.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                outputAuthSpec = null,
            )
            fail("Expected explicit choice refusal")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
            assertEquals("errMergeMixedEncryptionRequiresChoice", e.whatHappenedKey)
        }
        assertTrue(ownerPwNoChoice.all { it == 0.toByte() })

        // 3. Owner password + explicit DECRYPT_OWNER_AUTHORIZED -> succeeds unencrypted
        val ownerPwDecrypt = "OwnerPass!999".toByteArray()
        val decryptedOut = File(tempFolder.root, "mixed_decrypted.pdf")
        val decryptRes = processor.merge(
            inputs = listOf(MergeInputSpec(baseline), MergeInputSpec(encrypted, ownerPwDecrypt)),
            outputFile = decryptedOut,
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED,
        )
        assertTrue(ownerPwDecrypt.all { it == 0.toByte() })
        assertFalse(decryptRes.remainsPdfEncrypted)
        assertTrue(decryptRes.originatedFromEncryptedInput)
        assertEquals(listOf(20), decryptRes.pageCounts)
        assertEquals(AuthRoleDto.UNENCRYPTED, gatekeeper.inspectAndAuthenticate(decryptedOut, null).authRole)

        // 4. Owner password + explicit OutputProtectionSpec -> succeeds encrypted
        val ownerPwProtect = "OwnerPass!999".toByteArray()
        val outOwnerPw = "OutOwner!1".toByteArray()
        val outUserPw = "OutUser!1".toByteArray()
        val protectedOut = File(tempFolder.root, "mixed_protected.pdf")
        val protectRes = processor.merge(
            inputs = listOf(MergeInputSpec(baseline), MergeInputSpec(encrypted, ownerPwProtect)),
            outputFile = protectedOut,
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            outputAuthSpec = OutputProtectionSpec(
                encryptionScheme = EncryptionSchemeDto.AES128,
                ownerPasswordBytes = outOwnerPw,
                userPasswordBytes = outUserPw,
                permissionFlags = PdfPermissionFlagsDto(
                    canPrint = true,
                    canModifyContents = false,
                    canCopyOrExtract = false,
                    canModifyAnnotations = false,
                    canFillForms = false,
                    canExtractForAccessibility = true,
                    canAssembleDocument = false,
                    canPrintHighQuality = false,
                ),
            ),
        )
        assertTrue(ownerPwProtect.all { it == 0.toByte() })
        assertTrue(outOwnerPw.all { it == 0.toByte() })
        assertTrue(outUserPw.all { it == 0.toByte() })
        assertTrue(protectRes.remainsPdfEncrypted)
        assertEquals(EncryptionSchemeDto.AES128, protectRes.encryptionScheme)
        val checkUser = gatekeeper.inspectAndAuthenticate(protectedOut, "OutUser!1".toByteArray())
        assertEquals(AuthRoleDto.USER, checkUser.authRole)
        assertFalse(checkUser.permissions!!.canCopyOrExtract)
        assertEquals(AuthRoleDto.OWNER, gatekeeper.inspectAndAuthenticate(protectedOut, "OutOwner!1".toByteArray()).authRole)
    }

    @Test
    fun splitRangesSinglePagesEveryNAndOnePageGuard() {
        val baseline = corpusFile("BM-01_baseline_10pp.pdf")
        assumeTrue("Run tools/corpus/generate_corpus.py first", baseline.exists())

        // BY_PAGE_RANGES
        val rangesDir = tempFolder.newFolder("split_ranges")
        val rangesRes = processor.split(
            inputFile = baseline,
            passwordBytes = null,
            method = SplitMethod.BY_PAGE_RANGES,
            ranges = listOf(1..3, 7..10),
            intervalN = null,
            outputDir = rangesDir,
            fileNameForPart = { part, total -> "range_${part}_of_${total}.pdf" },
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )
        assertEquals(listOf(3, 4), rangesRes.pageCounts)
        assertEquals(2, rangesRes.outputFiles.size)
        PDDocument.load(rangesRes.outputFiles[0]).use { assertEquals(3, it.numberOfPages) }
        PDDocument.load(rangesRes.outputFiles[1]).use { assertEquals(4, it.numberOfPages) }

        // SINGLE_PAGES
        val singleDir = tempFolder.newFolder("split_single")
        val singleRes = processor.split(
            inputFile = baseline,
            passwordBytes = null,
            method = SplitMethod.SINGLE_PAGES,
            ranges = emptyList(),
            intervalN = null,
            outputDir = singleDir,
            fileNameForPart = { part, _ -> "page_$part.pdf" },
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )
        assertEquals(10, singleRes.outputFiles.size)
        assertTrue(singleRes.pageCounts.all { it == 1 })

        // EVERY_N_PAGES
        val everyDir = tempFolder.newFolder("split_every4")
        val everyRes = processor.split(
            inputFile = baseline,
            passwordBytes = null,
            method = SplitMethod.EVERY_N_PAGES,
            ranges = emptyList(),
            intervalN = 4,
            outputDir = everyDir,
            fileNameForPart = { part, _ -> "chunk_$part.pdf" },
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )
        assertEquals(listOf(4, 4, 2), everyRes.pageCounts)
        assertEquals(3, everyRes.outputFiles.size)

        // 1-page split guard
        val onePage = createSyntheticPdf("one_page.pdf", listOf(300f))
        val onePageDir = tempFolder.newFolder("split_one")
        for (method in listOf(SplitMethod.SINGLE_PAGES, SplitMethod.EVERY_N_PAGES, SplitMethod.BY_PAGE_RANGES)) {
            try {
                processor.split(
                    inputFile = onePage,
                    passwordBytes = null,
                    method = method,
                    ranges = if (method == SplitMethod.BY_PAGE_RANGES) listOf(1..1) else emptyList(),
                    intervalN = 1,
                    outputDir = onePageDir,
                    fileNameForPart = { part, _ -> "p_$part.pdf" },
                    metadataPolicy = MetadataPolicyDto.PRESERVE,
                    outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                )
                fail("Expected 1-page split rejection for $method")
            } catch (e: PdfBoxOperationException) {
                assertEquals("errSplitRequiresMultiplePages", e.whatHappenedKey)
                assertEquals(FailureCategoryDto.INVALID_INPUT_OR_RANGE, e.category)
            }
        }
    }

    @Test
    fun organizeReorderDuplicateDeleteLastGuardAndAdditiveMod360Rotation() {
        val src = createSyntheticPdf(
            name = "org_src.pdf",
            pageWidths = listOf(200f, 300f, 400f),
            pageRotations = listOf(90, 270, 0),
        )
        val out = File(tempFolder.root, "organized.pdf")

        val res = processor.organize(
            inputFile = src,
            passwordBytes = null,
            pageSpecs = listOf(
                OrganizePageSpec(sourcePageIndex0Based = 2, rotationDeltaDegrees = -90),
                OrganizePageSpec(sourcePageIndex0Based = 0, rotationDeltaDegrees = 90),
                OrganizePageSpec(sourcePageIndex0Based = 0, rotationDeltaDegrees = 270),
                OrganizePageSpec(sourcePageIndex0Based = 0, rotationDeltaDegrees = 360),
            ),
            extractOnly = false,
            outputFile = out,
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )

        assertEquals(listOf(4), res.pageCounts)
        PDDocument.load(out).use { doc ->
            assertEquals(4, doc.numberOfPages)
            assertEquals(400f, doc.getPage(0).mediaBox.width, 0.1f)
            assertEquals(270, doc.getPage(0).rotation)

            assertEquals(200f, doc.getPage(1).mediaBox.width, 0.1f)
            assertEquals(180, doc.getPage(1).rotation)

            assertEquals(200f, doc.getPage(2).mediaBox.width, 0.1f)
            assertEquals(0, doc.getPage(2).rotation)

            assertEquals(200f, doc.getPage(3).mediaBox.width, 0.1f)
            assertEquals(90, doc.getPage(3).rotation)
        }

        // Delete-last guard: empty pageSpecs must be rejected and secrets zeroized
        val dummyPw = "Secret123".toByteArray()
        try {
            processor.organize(
                inputFile = src,
                passwordBytes = dummyPw,
                pageSpecs = emptyList(),
                extractOnly = false,
                outputFile = File(tempFolder.root, "organized_empty.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected empty organize pageSpecs rejection")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.INVALID_INPUT_OR_RANGE, e.category)
            assertEquals("errOrganizeRequiresAtLeastOnePage", e.whatHappenedKey)
        }
        assertTrue(dummyPw.all { it == 0.toByte() })
    }

    @Test
    fun ownerUnlockedSplitPreservesEncryptionAndPermissionsAcrossRc4AndAes() {
        val cases = listOf(
            "BM-07_security/BM-07_rc4_40_restricted.pdf" to EncryptionSchemeDto.RC4_40,
            "BM-07_security/BM-07_rc4_128_restricted.pdf" to EncryptionSchemeDto.RC4_128,
            "BM-07_security/BM-07_aes128_restricted.pdf" to EncryptionSchemeDto.AES128,
        )

        for ((path, expectedScheme) in cases) {
            val file = corpusFile(path)
            assumeTrue("Missing $path", file.exists())

            val outDir = tempFolder.newFolder("split_${expectedScheme.name}")
            val ownerBytes = "OwnerPass!999".toByteArray()
            val res = processor.split(
                inputFile = file,
                passwordBytes = ownerBytes,
                method = SplitMethod.BY_PAGE_RANGES,
                ranges = listOf(1..1, 2..2),
                intervalN = null,
                outputDir = outDir,
                fileNameForPart = { part, _ -> "part_$part.pdf" },
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )

            assertTrue("Expected zeroized ownerBytes for $path", ownerBytes.all { it == 0.toByte() })
            assertTrue(res.remainsPdfEncrypted)
            assertTrue(res.originatedFromEncryptedInput)
            assertEquals(expectedScheme, res.encryptionScheme)
            assertEquals(2, res.outputFiles.size)

            for (partFile in res.outputFiles) {
                val ownerInspect = gatekeeper.inspectAndAuthenticate(partFile, "OwnerPass!999".toByteArray())
                assertTrue(ownerInspect.isEncrypted)
                assertEquals(expectedScheme, ownerInspect.encryptionScheme)
                assertEquals(AuthRoleDto.OWNER, ownerInspect.authRole)

                val userInspect = gatekeeper.inspectAndAuthenticate(partFile, "UserPass123!".toByteArray())
                assertEquals(AuthRoleDto.USER, userInspect.authRole)
                assertNotNull(userInspect.permissions)
                assertFalse("Extract must stay restricted on $path", userInspect.permissions!!.canCopyOrExtract)
                assertFalse("Modify must stay restricted on $path", userInspect.permissions!!.canModifyContents)
            }
        }

        // AES-256 R=6 with empty user password preserves encryption + permissions under PRESERVE_SOURCE.
        val emptyUserAes256 = createEncryptedSyntheticPdf(
            name = "split_aes256_empty_user.pdf",
            pageCount = 2,
            ownerPassword = "OwnerPass!999",
            userPassword = "",
            keyLengthBits = 256,
            preferAes = true,
            allowExtract = false,
            allowAssemble = false,
        )
        val outDir256 = tempFolder.newFolder("split_AES256R6_empty_user")
        val ownerBytes256 = "OwnerPass!999".toByteArray()
        val res256 = processor.split(
            inputFile = emptyUserAes256,
            passwordBytes = ownerBytes256,
            method = SplitMethod.SINGLE_PAGES,
            ranges = emptyList(),
            intervalN = null,
            outputDir = outDir256,
            fileNameForPart = { part, _ -> "part_$part.pdf" },
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )
        assertTrue(ownerBytes256.all { it == 0.toByte() })
        assertTrue(res256.remainsPdfEncrypted)
        assertEquals(EncryptionSchemeDto.AES256R6, res256.encryptionScheme)
        for (partFile in res256.outputFiles) {
            val userInspect = gatekeeper.inspectAndAuthenticate(partFile, ByteArray(0))
            assertEquals(AuthRoleDto.USER, userInspect.authRole)
            assertFalse(userInspect.permissions!!.canCopyOrExtract)
            assertFalse(userInspect.permissions!!.canModifyContents)
        }

        // AES-256 R=6 with non-empty user password fails closed on PRESERVE_SOURCE without overrideSpec.
        val aes256Corpus = corpusFile("BM-07_security/BM-07_aes256_restricted.pdf")
        if (aes256Corpus.exists()) {
            val ownerCorpus = "OwnerPass!999".toByteArray()
            try {
                processor.split(
                    inputFile = aes256Corpus,
                    passwordBytes = ownerCorpus,
                    method = SplitMethod.BY_PAGE_RANGES,
                    ranges = listOf(1..1, 2..2),
                    intervalN = null,
                    outputDir = tempFolder.newFolder("split_AES256R6_nonempty"),
                    fileNameForPart = { part, _ -> "part_$part.pdf" },
                    metadataPolicy = MetadataPolicyDto.PRESERVE,
                    outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                )
                fail("Expected fail-closed errAes256UserPasswordUnrecoverableWhat for non-empty user AES-256")
            } catch (e: PdfBoxOperationException) {
                assertEquals(FailureCategoryDto.UNSUPPORTED_FEATURE, e.category)
                assertEquals("errAes256UserPasswordUnrecoverableWhat", e.whatHappenedKey)
            }
            assertTrue(ownerCorpus.all { it == 0.toByte() })
        }
    }

    @Test
    fun ownerUnlockedOrganizePreservesAndDecryptToggleRemovesEncryptionAndZeroizes() {
        val aes128File = corpusFile("BM-07_security/BM-07_aes128_restricted.pdf")
        assumeTrue("Missing BM-07_aes128_restricted.pdf", aes128File.exists())

        val emptyUserAes256 = createEncryptedSyntheticPdf(
            name = "org_aes256_empty_user.pdf",
            pageCount = 2,
            ownerPassword = "OwnerPass!999",
            userPassword = "",
            keyLengthBits = 256,
            preferAes = true,
            allowExtract = false,
            allowAssemble = false,
        )

        for ((file, expectedScheme, userPass) in listOf(
            Triple(aes128File, EncryptionSchemeDto.AES128, "UserPass123!".toByteArray()),
            Triple(emptyUserAes256, EncryptionSchemeDto.AES256R6, ByteArray(0)),
        )) {
            val preservedOut = File(tempFolder.root, "org_preserved_${expectedScheme.name}.pdf")
            val ownerPreserve = "OwnerPass!999".toByteArray()
            val preservedRes = processor.organize(
                inputFile = file,
                passwordBytes = ownerPreserve,
                pageSpecs = listOf(
                    OrganizePageSpec(0, 90),
                    OrganizePageSpec(0, 180),
                ),
                extractOnly = true,
                outputFile = preservedOut,
                metadataPolicy = MetadataPolicyDto.REMOVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            assertTrue(ownerPreserve.all { it == 0.toByte() })
            assertTrue(preservedRes.remainsPdfEncrypted)
            assertTrue(preservedRes.originatedFromEncryptedInput)
            assertTrue(preservedRes.metadataSanitizationVerified)
            assertEquals(expectedScheme, preservedRes.encryptionScheme)

            val ownerCheck = gatekeeper.inspectAndAuthenticate(preservedOut, "OwnerPass!999".toByteArray())
            assertEquals(AuthRoleDto.OWNER, ownerCheck.authRole)

            val userCheck = gatekeeper.inspectAndAuthenticate(preservedOut, userPass)
            assertEquals(AuthRoleDto.USER, userCheck.authRole)
            assertFalse(userCheck.permissions!!.canCopyOrExtract)
            assertFalse(userCheck.permissions!!.canAssembleDocument)

            // DECRYPT_OWNER_AUTHORIZED toggle strips encryption on output
            val decryptedOut = File(tempFolder.root, "org_decrypted_${expectedScheme.name}.pdf")
            val ownerDecrypt = "OwnerPass!999".toByteArray()
            val decryptedRes = processor.organize(
                inputFile = file,
                passwordBytes = ownerDecrypt,
                pageSpecs = listOf(OrganizePageSpec(0, 90)),
                extractOnly = false,
                outputFile = decryptedOut,
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED,
            )
            assertTrue(ownerDecrypt.all { it == 0.toByte() })
            assertFalse(decryptedRes.remainsPdfEncrypted)
            assertTrue(decryptedRes.originatedFromEncryptedInput)
            assertEquals(EncryptionSchemeDto.NONE, decryptedRes.encryptionScheme)

            val plainCheck = gatekeeper.inspectAndAuthenticate(decryptedOut, null)
            assertFalse(plainCheck.isEncrypted)
            assertEquals(AuthRoleDto.UNENCRYPTED, plainCheck.authRole)
        }

        // DECRYPT_OWNER_AUTHORIZED also succeeds on BM-07_aes256_restricted.pdf (non-empty user pw).
        val aes256File = corpusFile("BM-07_security/BM-07_aes256_restricted.pdf")
        if (aes256File.exists()) {
            val decryptedCorpusOut = File(tempFolder.root, "org_decrypted_corpus_AES256R6.pdf")
            val ownerDecrypt = "OwnerPass!999".toByteArray()
            val decryptedRes = processor.organize(
                inputFile = aes256File,
                passwordBytes = ownerDecrypt,
                pageSpecs = listOf(OrganizePageSpec(0, 90)),
                extractOnly = false,
                outputFile = decryptedCorpusOut,
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED,
            )
            assertTrue(ownerDecrypt.all { it == 0.toByte() })
            assertFalse(decryptedRes.remainsPdfEncrypted)
            assertEquals(AuthRoleDto.UNENCRYPTED, gatekeeper.inspectAndAuthenticate(decryptedCorpusOut, null).authRole)
        }
    }

    @Test
    fun userAuthDeniedAndWrongPasswordZeroized() {
        val restricted = corpusFile("BM-07_security/BM-07_aes256_allow_extract_only.pdf")
        assumeTrue("Missing BM-07_aes256_allow_extract_only.pdf", restricted.exists())

        val userBytesSplit = "UserPass123!".toByteArray()
        try {
            processor.split(
                inputFile = restricted,
                passwordBytes = userBytesSplit,
                method = SplitMethod.SINGLE_PAGES,
                ranges = emptyList(),
                intervalN = null,
                outputDir = tempFolder.newFolder("denied_split"),
                fileNameForPart = { p, _ -> "p$p.pdf" },
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected OWNER_PASSWORD_REQUIRED on user-authenticated split")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
            assertTrue(e.requiresReauth)
        }
        assertTrue(userBytesSplit.all { it == 0.toByte() })

        val userBytesOrg = "UserPass123!".toByteArray()
        try {
            processor.organize(
                inputFile = restricted,
                passwordBytes = userBytesOrg,
                pageSpecs = listOf(OrganizePageSpec(0, 0)),
                extractOnly = false,
                outputFile = File(tempFolder.root, "denied_org.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected OWNER_PASSWORD_REQUIRED on user-authenticated organize")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        }
        assertTrue(userBytesOrg.all { it == 0.toByte() })

        val wrongBytes = "WrongPass".toByteArray()
        try {
            processor.organize(
                inputFile = restricted,
                passwordBytes = wrongBytes,
                pageSpecs = listOf(OrganizePageSpec(0, 0)),
                extractOnly = false,
                outputFile = File(tempFolder.root, "wrong_pw.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected INVALID_PASSWORD")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.INVALID_PASSWORD, e.category)
            assertTrue(e.requiresReauth)
        }
        assertTrue(wrongBytes.all { it == 0.toByte() })
    }

    @Test
    fun aes256ProbesEmptyUserPasswordAndFailsClosedWhenNonEmptyUserRequired() {
        // 1. AES-256 with empty user password "" + non-empty owner password -> PRESERVE_SOURCE succeeds.
        val emptyUserAes256 = createEncryptedSyntheticPdf(
            name = "aes256_empty_user.pdf",
            pageCount = 2,
            ownerPassword = "OwnerSecret!256",
            userPassword = "",
            keyLengthBits = 256,
            preferAes = true,
            allowExtract = false,
            allowAssemble = false,
        )
        val preservedOut = File(tempFolder.root, "aes256_empty_preserved.pdf")
        val ownerPassEmpty = "OwnerSecret!256".toByteArray()
        val preservedRes = processor.organize(
            inputFile = emptyUserAes256,
            passwordBytes = ownerPassEmpty,
            pageSpecs = listOf(OrganizePageSpec(0, 0), OrganizePageSpec(1, 90)),
            extractOnly = false,
            outputFile = preservedOut,
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )
        assertTrue(ownerPassEmpty.all { it == 0.toByte() })
        assertTrue(preservedRes.remainsPdfEncrypted)
        assertEquals(AuthRoleDto.OWNER, gatekeeper.inspectAndAuthenticate(preservedOut, "OwnerSecret!256".toByteArray()).authRole)
        val emptyUserCheck = gatekeeper.inspectAndAuthenticate(preservedOut, ByteArray(0))
        assertEquals(AuthRoleDto.USER, emptyUserCheck.authRole)
        assertFalse(emptyUserCheck.permissions!!.canCopyOrExtract)

        // 2. AES-256 with non-empty user open password -> PRESERVE_SOURCE without override MUST fail closed!
        val nonEmptyUserAes256 = createEncryptedSyntheticPdf(
            name = "aes256_nonempty_user.pdf",
            pageCount = 2,
            ownerPassword = "OwnerSecret!256",
            userPassword = "UserOpen!256",
            keyLengthBits = 256,
            preferAes = true,
            allowExtract = false,
            allowAssemble = false,
        )

        val ownerPassOrg = "OwnerSecret!256".toByteArray()
        try {
            processor.organize(
                inputFile = nonEmptyUserAes256,
                passwordBytes = ownerPassOrg,
                pageSpecs = listOf(OrganizePageSpec(0, 0)),
                extractOnly = false,
                outputFile = File(tempFolder.root, "should_not_exist_org.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected fail-closed refusal when AES-256 non-empty user open password cannot be recovered")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.UNSUPPORTED_FEATURE, e.category)
            assertEquals("errAes256UserPasswordUnrecoverableWhat", e.whatHappenedKey)
        }
        assertTrue(ownerPassOrg.all { it == 0.toByte() })
        assertFalse(File(tempFolder.root, "should_not_exist_org.pdf").exists())

        val ownerPassSplit = "OwnerSecret!256".toByteArray()
        try {
            processor.split(
                inputFile = nonEmptyUserAes256,
                passwordBytes = ownerPassSplit,
                method = SplitMethod.SINGLE_PAGES,
                ranges = emptyList(),
                intervalN = null,
                outputDir = tempFolder.newFolder("aes256_fail_closed_split"),
                fileNameForPart = { p, _ -> "part_$p.pdf" },
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected fail-closed refusal on split for AES-256 non-empty user open password")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.UNSUPPORTED_FEATURE, e.category)
        }
        assertTrue(ownerPassSplit.all { it == 0.toByte() })

        val ownerPassMerge = "OwnerSecret!256".toByteArray()
        try {
            processor.merge(
                inputs = listOf(MergeInputSpec(nonEmptyUserAes256, ownerPassMerge)),
                outputFile = File(tempFolder.root, "should_not_exist_merge.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected fail-closed refusal on merge for AES-256 non-empty user open password")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.UNSUPPORTED_FEATURE, e.category)
        }
        assertTrue(ownerPassMerge.all { it == 0.toByte() })

        // 3. DECRYPT_OWNER_AUTHORIZED on same AES-256 file succeeds.
        val ownerPassDecrypt = "OwnerSecret!256".toByteArray()
        val decryptedOut = File(tempFolder.root, "aes256_nonempty_decrypted.pdf")
        val decryptRes = processor.organize(
            inputFile = nonEmptyUserAes256,
            passwordBytes = ownerPassDecrypt,
            pageSpecs = listOf(OrganizePageSpec(0, 0)),
            extractOnly = false,
            outputFile = decryptedOut,
            metadataPolicy = MetadataPolicyDto.PRESERVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED,
        )
        assertTrue(ownerPassDecrypt.all { it == 0.toByte() })
        assertFalse(decryptRes.remainsPdfEncrypted)
        assertEquals(AuthRoleDto.UNENCRYPTED, gatekeeper.inspectAndAuthenticate(decryptedOut, null).authRole)
    }

    @Test
    fun userAuthCannotInheritOwnerProtectionEvenWhenPermissionsAreUnrestricted() {
        val unrestrictedPdf = createEncryptedSyntheticPdf(
            name = "aes128_unrestricted.pdf",
            pageCount = 2,
            ownerPassword = "OwnerFull!128",
            userPassword = "UserFull!128",
            keyLengthBits = 128,
            preferAes = true,
            allowExtract = true,
            allowAssemble = true,
            unrestrictedAllPermissions = true,
        )

        val initialInspect = gatekeeper.inspectAndAuthenticate(unrestrictedPdf, "UserFull!128".toByteArray())
        assertTrue("Expected encrypted synthetic PDF, got $initialInspect", initialInspect.isEncrypted)
        assertEquals("Expected USER role for user password, got $initialInspect", AuthRoleDto.USER, initialInspect.authRole)

        val userPwOrg = "UserFull!128".toByteArray()
        try {
            processor.organize(
                inputFile = unrestrictedPdf,
                passwordBytes = userPwOrg,
                pageSpecs = listOf(OrganizePageSpec(0, 0)),
                extractOnly = false,
                outputFile = File(tempFolder.root, "user_unrestricted_org.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected OWNER_PASSWORD_REQUIRED when USER attempts PRESERVE_SOURCE")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        }
        assertTrue(userPwOrg.all { it == 0.toByte() })

        val userPwDirect = "UserFull!128".toByteArray()
        try {
            processor.loadDocument(unrestrictedPdf, userPwDirect).use { doc ->
                processor.resolveSingleSourceOutputProtection(
                    srcFile = unrestrictedPdf,
                    srcDoc = doc,
                    scheme = EncryptionSchemeDto.AES128,
                    authRole = AuthRoleDto.USER,
                    passwordBytes = userPwDirect,
                    outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                )
            }
            fail("Expected OWNER_PASSWORD_REQUIRED from resolveSingleSourceOutputProtection for USER")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        } finally {
            java.util.Arrays.fill(userPwDirect, 0.toByte())
        }
    }

    @Test
    fun removeMetadataStripsAnnotationsAppearanceStreamsAndPatterns() {
        val src = tempFolder.newFile("annot_pattern_meta.pdf")
        PDDocument(MemoryUsageSetting.setupTempFileOnly()).use { doc ->
            val page = PDPage(PDRectangle(300f, 300f))

            // Annotation with /Metadata, /PieceInfo, and /AP (/N direct stream + /R state sub-dict).
            val apNormalStream = PDStream(doc, ByteArrayInputStream("q Q".toByteArray())).cosObject
            apNormalStream.setItem(
                COSName.METADATA,
                PDMetadata(doc, ByteArrayInputStream("<xmp>ap-normal</xmp>".toByteArray())).cosObject,
            )
            apNormalStream.setItem(
                COSName.PIECE_INFO,
                COSDictionary().apply { setString("App", "NormalTag") },
            )

            val apRolloverStateStream = PDStream(doc, ByteArrayInputStream("q Q".toByteArray())).cosObject
            apRolloverStateStream.setItem(
                COSName.METADATA,
                PDMetadata(doc, ByteArrayInputStream("<xmp>ap-rollover</xmp>".toByteArray())).cosObject,
            )
            val rolloverStates = COSDictionary().apply {
                setItem(COSName.getPDFName("On"), apRolloverStateStream)
            }

            val apDict = COSDictionary().apply {
                setItem(COSName.N, apNormalStream)
                setItem(COSName.R, rolloverStates)
            }
            val annotDict = COSDictionary().apply {
                setItem(COSName.SUBTYPE, COSName.getPDFName("Widget"))
                setItem(
                    COSName.METADATA,
                    PDMetadata(doc, ByteArrayInputStream("<xmp>annot</xmp>".toByteArray())).cosObject,
                )
                setItem(COSName.PIECE_INFO, COSDictionary().apply { setString("Tag", "A") })
                setItem(COSName.AP, apDict)
            }
            page.cosObject.setItem(COSName.ANNOTS, COSArray().apply { add(annotDict) })

            // /Resources /Pattern with /Metadata, /PieceInfo, and nested /Resources /XObject /Metadata.
            val nestedXObj = PDFormXObject(doc)
            nestedXObj.cosObject.setItem(
                COSName.METADATA,
                PDMetadata(doc, ByteArrayInputStream("<xmp>nested-pattern-xobj</xmp>".toByteArray())).cosObject,
            )
            val patternResources = PDResources().apply {
                put(COSName.getPDFName("FmNested"), nestedXObj)
            }
            val patternStream = COSStream().apply {
                setItem(
                    COSName.METADATA,
                    PDMetadata(doc, ByteArrayInputStream("<xmp>pattern</xmp>".toByteArray())).cosObject,
                )
                setItem(COSName.PIECE_INFO, COSDictionary().apply { setString("Pat", "P") })
                setItem(COSName.RESOURCES, patternResources.cosObject)
            }
            val patternDict = COSDictionary().apply {
                setItem(COSName.getPDFName("P1"), patternStream)
            }
            val pageResources = COSDictionary().apply {
                setItem(COSName.PATTERN, patternDict)
            }
            page.cosObject.setItem(COSName.RESOURCES, pageResources)
            doc.addPage(page)
            doc.save(src)
        }

        val out = File(tempFolder.root, "annot_pattern_stripped.pdf")
        val res = processor.organize(
            inputFile = src,
            passwordBytes = null,
            pageSpecs = listOf(OrganizePageSpec(0, 0)),
            extractOnly = false,
            outputFile = out,
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )

        assertTrue(res.metadataSanitizationVerified)
        PDDocument.load(out).use { cleaned ->
            assertTrue(processor.verifyMetadataStripped(cleaned))
            val page = cleaned.getPage(0)
            val annots = page.cosObject.getCOSArray(COSName.ANNOTS)
            assertNotNull(annots)
            val annot = annots!!.getObject(0) as COSDictionary
            assertFalse(annot.containsKey(COSName.METADATA))
            assertFalse(annot.containsKey(COSName.PIECE_INFO))
            val ap = annot.getCOSDictionary(COSName.AP)!!
            val apN = ap.getDictionaryObject(COSName.N) as COSDictionary
            assertFalse(apN.containsKey(COSName.METADATA))
            assertFalse(apN.containsKey(COSName.PIECE_INFO))
            val apR = ap.getDictionaryObject(COSName.R) as COSDictionary
            val apROn = apR.getDictionaryObject(COSName.getPDFName("On")) as COSDictionary
            assertFalse(apROn.containsKey(COSName.METADATA))

            val pat = page.cosObject
                .getCOSDictionary(COSName.RESOURCES)!!
                .getCOSDictionary(COSName.PATTERN)!!
                .getDictionaryObject(COSName.getPDFName("P1")) as COSDictionary
            assertFalse(pat.containsKey(COSName.METADATA))
            assertFalse(pat.containsKey(COSName.PIECE_INFO))
            val patXObj = pat.getCOSDictionary(COSName.RESOURCES)!!
                .getCOSDictionary(COSName.XOBJECT)!!
                .getDictionaryObject(COSName.getPDFName("FmNested")) as COSDictionary
            assertFalse(patXObj.containsKey(COSName.METADATA))
        }
    }

    @Test
    fun removeMetadataStripsJpegApp1ExifXmpAndCatalogResourceSubtreesIteratively() {
        val jpegWithApp1 = buildJpegWithApp1Metadata()
        val src = tempFolder.newFile("jpeg_app1_and_subtrees.pdf")
        PDDocument(MemoryUsageSetting.setupTempFileOnly()).use { doc ->
            // Catalog subtrees with metadata
            val structRoot = COSDictionary().apply {
                setItem(
                    COSName.METADATA,
                    PDMetadata(doc, ByteArrayInputStream("<xmp>struct</xmp>".toByteArray())).cosObject,
                )
            }
            val acroForm = COSDictionary().apply {
                setItem(COSName.PIECE_INFO, COSDictionary().apply { setString("App", "Acro") })
            }
            val outline = COSDictionary().apply {
                setItem(
                    COSName.METADATA,
                    PDMetadata(doc, ByteArrayInputStream("<xmp>outline</xmp>".toByteArray())).cosObject,
                )
            }
            doc.documentCatalog.cosObject.setItem(COSName.STRUCT_TREE_ROOT, structRoot)
            doc.documentCatalog.cosObject.setItem(COSName.ACRO_FORM, acroForm)
            doc.documentCatalog.cosObject.setItem(COSName.OUTLINES, outline)

            val page = PDPage(PDRectangle(300f, 300f))
            val imgStream = COSStream().apply {
                setItem(COSName.TYPE, COSName.XOBJECT)
                setItem(COSName.SUBTYPE, COSName.IMAGE)
                setInt(COSName.WIDTH, 16)
                setInt(COSName.HEIGHT, 16)
                setItem(COSName.COLORSPACE, COSName.DEVICEGRAY)
                setInt(COSName.BITS_PER_COMPONENT, 8)
                setItem(COSName.FILTER, COSName.DCT_DECODE)
                createRawOutputStream().use { it.write(jpegWithApp1) }
            }

            // /Resources /ColorSpace [/ICCBased stream_with_metadata]
            val iccStream = COSStream().apply {
                setItem(
                    COSName.METADATA,
                    PDMetadata(doc, ByteArrayInputStream("<xmp>icc</xmp>".toByteArray())).cosObject,
                )
                createRawOutputStream().use { it.write(byteArrayOf(0, 1, 2, 3)) }
            }
            val iccArray = COSArray().apply {
                add(COSName.ICCBASED)
                add(iccStream)
            }
            val colorSpaceDict = COSDictionary().apply {
                setItem(COSName.getPDFName("CS0"), iccArray)
            }
            val xObjectDict = COSDictionary().apply {
                setItem(COSName.getPDFName("Im0"), imgStream)
            }
            val pageResources = COSDictionary().apply {
                setItem(COSName.COLORSPACE, colorSpaceDict)
                setItem(COSName.XOBJECT, xObjectDict)
            }
            page.cosObject.setItem(COSName.RESOURCES, pageResources)
            doc.addPage(page)
            doc.save(src)
        }

        // Before stripping, verifyMetadataStripped must detect the dirty APP1 & subtrees.
        PDDocument.load(src).use { dirty ->
            assertFalse(processor.verifyMetadataStripped(dirty))
        }

        val out = File(tempFolder.root, "jpeg_app1_cleaned.pdf")
        val res = processor.merge(
            inputs = listOf(MergeInputSpec(src)),
            outputFile = out,
            metadataPolicy = MetadataPolicyDto.REMOVE,
            outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
        )
        assertTrue(res.metadataSanitizationVerified)

        PDDocument.load(out).use { cleaned ->
            assertTrue(processor.verifyMetadataStripped(cleaned))
            assertFalse(cleaned.documentCatalog.cosObject.getCOSDictionary(COSName.STRUCT_TREE_ROOT)?.containsKey(COSName.METADATA) == true)
            assertFalse(cleaned.documentCatalog.cosObject.getCOSDictionary(COSName.ACRO_FORM)?.containsKey(COSName.PIECE_INFO) == true)
            assertFalse(cleaned.documentCatalog.cosObject.getCOSDictionary(COSName.OUTLINES)?.containsKey(COSName.METADATA) == true)

            val page = cleaned.getPage(0)
            val resources = page.cosObject.getCOSDictionary(COSName.RESOURCES)!!
            val csArray = resources.getCOSDictionary(COSName.COLORSPACE)!!.getDictionaryObject(COSName.getPDFName("CS0")) as COSArray
            val cleanedIcc = csArray.getObject(1) as COSStream
            assertFalse(cleanedIcc.containsKey(COSName.METADATA))

            val cleanedImg = resources.getCOSDictionary(COSName.XOBJECT)!!.getDictionaryObject(COSName.getPDFName("Im0")) as COSStream
            val cleanedJpegBytes = cleanedImg.createRawInputStream().use { it.readBytes() }
            val cleanedText = cleanedJpegBytes.decodeToString()
            assertFalse("EXIF payload must be stripped from DCTDecode stream", cleanedText.contains("Exif"))
            assertFalse("GPS/XMP payload must be stripped from DCTDecode stream", cleanedText.contains("adobe.com/xap"))
            assertTrue("JFIF APP0 header must be preserved", cleanedText.contains("JFIF"))
            assertEquals(0xFF.toByte(), cleanedJpegBytes[0])
            assertEquals(0xD8.toByte(), cleanedJpegBytes[1])
            assertEquals(0xFF.toByte(), cleanedJpegBytes[cleanedJpegBytes.size - 2])
            assertEquals(0xD9.toByte(), cleanedJpegBytes[cleanedJpegBytes.size - 1])
        }
    }

    @Test
    fun copyPreservedMetadataRejectsOversizedXmpStream() {
        val oversizedXmp = ByteArray(4 * 1024 * 1024 + 1024) { 'a'.code.toByte() }
        val src = tempFolder.newFile("oversized_xmp.pdf")
        PDDocument(MemoryUsageSetting.setupTempFileOnly()).use { doc ->
            doc.addPage(PDPage(PDRectangle(300f, 400f)))
            doc.documentCatalog.setMetadata(PDMetadata(doc, ByteArrayInputStream(oversizedXmp)))
            doc.save(src)
        }

        try {
            processor.organize(
                inputFile = src,
                passwordBytes = null,
                pageSpecs = listOf(OrganizePageSpec(0, 0)),
                extractOnly = false,
                outputFile = File(tempFolder.root, "oversized_xmp_out.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
            )
            fail("Expected PdfBoxOperationException for oversized XMP stream")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.INVALID_INPUT_OR_RANGE, e.category)
        }
    }

    @Test
    fun legacyUserPasswordRecoveryNullFailsClosedAndUserOverrideSpecRejected() {
        val pdf = createEncryptedSyntheticPdf(
            name = "legacy_aes128_override_test.pdf",
            pageCount = 2,
            ownerPassword = "OwnerLegacy!1",
            userPassword = "UserLegacy!1",
            keyLengthBits = 128,
            preferAes = true,
            allowExtract = true,
            allowAssemble = true,
            unrestrictedAllPermissions = true,
        )

        // 1. USER role cannot supply overrideSpec / outputAuthSpec to re-encrypt or alter protection.
        val overrideSpec = OutputProtectionSpec(
            encryptionScheme = EncryptionSchemeDto.AES128,
            ownerPasswordBytes = "OverrideOwner!1".toByteArray(),
            userPasswordBytes = "OverrideUser!1".toByteArray(),
        )
        val userPwDirect = "UserLegacy!1".toByteArray()
        try {
            processor.loadDocument(pdf, userPwDirect).use { doc ->
                processor.resolveSingleSourceOutputProtection(
                    srcFile = pdf,
                    srcDoc = doc,
                    scheme = EncryptionSchemeDto.AES128,
                    authRole = AuthRoleDto.USER,
                    passwordBytes = userPwDirect,
                    outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                    overrideSpec = overrideSpec,
                )
            }
            fail("Expected OWNER_PASSWORD_REQUIRED when USER supplies overrideSpec")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        } finally {
            java.util.Arrays.fill(userPwDirect, 0.toByte())
            java.util.Arrays.fill(overrideSpec.ownerPasswordBytes!!, 0.toByte())
            java.util.Arrays.fill(overrideSpec.userPasswordBytes!!, 0.toByte())
        }

        val userPwOrg = "UserLegacy!1".toByteArray()
        val orgOverride = OutputProtectionSpec(
            encryptionScheme = EncryptionSchemeDto.AES128,
            ownerPasswordBytes = "OverrideOwner!2".toByteArray(),
            userPasswordBytes = "OverrideUser!2".toByteArray(),
        )
        try {
            processor.organize(
                inputFile = pdf,
                passwordBytes = userPwOrg,
                pageSpecs = listOf(OrganizePageSpec(0, 0)),
                extractOnly = false,
                outputFile = File(tempFolder.root, "user_override_rejected.pdf"),
                metadataPolicy = MetadataPolicyDto.PRESERVE,
                outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                outputAuthSpec = orgOverride,
            )
            fail("Expected OWNER_PASSWORD_REQUIRED when USER supplies outputAuthSpec to organize")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.OWNER_PASSWORD_REQUIRED, e.category)
        }
        assertTrue(userPwOrg.all { it == 0.toByte() })

        // 2. Corrupt/missing /O on R=2..4 PDF must fail closed instead of substituting ByteArray(0).
        val ownerPw = "OwnerLegacy!1".toByteArray()
        try {
            processor.loadDocument(pdf, ownerPw).use { doc ->
                doc.encryption.cosObject.removeItem(COSName.O)
                processor.resolveSingleSourceOutputProtection(
                    srcFile = pdf,
                    srcDoc = doc,
                    scheme = EncryptionSchemeDto.AES128,
                    authRole = AuthRoleDto.OWNER,
                    passwordBytes = ownerPw,
                    outputEncryptionPolicy = OutputEncryptionPolicyDto.PRESERVE_SOURCE,
                )
            }
            fail("Expected fail-closed exception when R=2..4 /O recovery returns null")
        } catch (e: PdfBoxOperationException) {
            assertEquals(FailureCategoryDto.UNSUPPORTED_FEATURE, e.category)
        } finally {
            java.util.Arrays.fill(ownerPw, 0.toByte())
        }
    }

    private fun buildJpegWithApp1Metadata(): ByteArray {
        val out = ByteArrayOutputStream()
        // SOI
        out.write(byteArrayOf(0xFF.toByte(), 0xD8.toByte()))
        // APP0 JFIF (must be preserved)
        val app0 = "JFIF\u0000\u0001\u0001\u0000\u0000\u0001\u0000\u0001\u0000\u0000".toByteArray(Charsets.ISO_8859_1)
        out.write(0xFF)
        out.write(0xE0)
        out.write((app0.size + 2) ushr 8)
        out.write((app0.size + 2) and 0xFF)
        out.write(app0)
        // APP1 Exif GPS (must be stripped)
        val app1Exif = "Exif\u0000\u0000GPSLatitude=37.422".toByteArray(Charsets.ISO_8859_1)
        out.write(0xFF)
        out.write(0xE1)
        out.write((app1Exif.size + 2) ushr 8)
        out.write((app1Exif.size + 2) and 0xFF)
        out.write(app1Exif)
        // APP1 XMP (must be stripped)
        val app1Xmp = "http://ns.adobe.com/xap/1.0/\u0000<x:xmpmeta/>".toByteArray(Charsets.ISO_8859_1)
        out.write(0xFF)
        out.write(0xE1)
        out.write((app1Xmp.size + 2) ushr 8)
        out.write((app1Xmp.size + 2) and 0xFF)
        out.write(app1Xmp)
        // SOF0 16x16
        out.write(byteArrayOf(0xFF.toByte(), 0xC0.toByte(), 0x00, 0x0B, 0x08, 0x00, 0x10, 0x00, 0x10, 0x01, 0x01, 0x11, 0x00))
        // SOS + dummy scan + EOI
        out.write(byteArrayOf(0xFF.toByte(), 0xDA.toByte(), 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00, 0x7F, 0x00))
        out.write(byteArrayOf(0xFF.toByte(), 0xD9.toByte()))
        return out.toByteArray()
    }

    private fun createEncryptedSyntheticPdf(
        name: String,
        pageCount: Int,
        ownerPassword: String,
        userPassword: String,
        keyLengthBits: Int,
        preferAes: Boolean,
        allowExtract: Boolean,
        allowAssemble: Boolean,
        unrestrictedAllPermissions: Boolean = false,
    ): File {
        val file = tempFolder.newFile(name)
        PDDocument(MemoryUsageSetting.setupTempFileOnly()).use { doc ->
            repeat(pageCount) {
                doc.addPage(PDPage(PDRectangle(300f, 400f)))
            }
            val ap = if (unrestrictedAllPermissions) {
                AccessPermission().apply {
                    setCanPrint(true)
                    setCanModify(true)
                    setCanExtractContent(true)
                    setCanModifyAnnotations(true)
                    setCanFillInForm(true)
                    setCanExtractForAccessibility(true)
                    setCanAssembleDocument(true)
                    setCanPrintDegraded(true)
                }
            } else {
                AccessPermission().apply {
                    setCanExtractContent(allowExtract)
                    setCanAssembleDocument(allowAssemble)
                    setCanModify(allowAssemble)
                }
            }
            val policy = StandardProtectionPolicy(ownerPassword, userPassword, ap).apply {
                encryptionKeyLength = keyLengthBits
                isPreferAES = preferAes
            }
            doc.protect(policy)
            doc.save(file)
        }
        return file
    }
}
