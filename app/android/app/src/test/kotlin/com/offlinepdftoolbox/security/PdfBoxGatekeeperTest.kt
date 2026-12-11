package com.offlinepdftoolbox.security

import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import com.tom_roush.pdfbox.cos.COSName
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.pdmodel.PDPage
import com.tom_roush.pdfbox.pdmodel.common.PDRectangle
import com.tom_roush.pdfbox.pdmodel.encryption.AccessPermission
import com.tom_roush.pdfbox.pdmodel.encryption.PDEncryption
import com.tom_roush.pdfbox.pdmodel.encryption.PublicKeySecurityHandler
import com.tom_roush.pdfbox.pdmodel.encryption.StandardProtectionPolicy
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * Wave-1 BM-07 Gatekeeper verification against qpdf-generated RC4/AES fixtures.
 */
class PdfBoxGatekeeperTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun corpusFile(relative: String): File {
        // Resolve relative to either app/android or app/ depending on Gradle cwd.
        val candidates = listOf(
            File("../../tools/corpus/out/$relative"),
            File("../../../tools/corpus/out/$relative"),
            File("../tools/corpus/out/$relative"),
        )
        return candidates.firstOrNull { it.exists() } ?: candidates.first()
    }

    @Test
    fun unencryptedBaselineReportsUnencrypted() {
        val baseline = corpusFile("BM-01_baseline_10pp.pdf")
        assumeTrue("Run tools/corpus/generate_corpus.py first", baseline.exists())

        val result = PdfBoxGatekeeper().inspectAndAuthenticate(baseline, null)
        assertFalse(result.isEncrypted)
        assertEquals(AuthRoleDto.UNENCRYPTED, result.authRole)
        assertEquals(EncryptionSchemeDto.NONE, result.encryptionScheme)
        assertEquals(10L, result.pageCount)
    }

    @Test
    fun bm07DistinguishesUserVsOwnerAcrossRc4AndAes() {
        val cases = listOf(
            "BM-07_security/BM-07_rc4_40_restricted.pdf" to EncryptionSchemeDto.RC4_40,
            "BM-07_security/BM-07_rc4_128_restricted.pdf" to EncryptionSchemeDto.RC4_128,
            "BM-07_security/BM-07_aes128_restricted.pdf" to EncryptionSchemeDto.AES128,
            "BM-07_security/BM-07_aes256_restricted.pdf" to EncryptionSchemeDto.AES256R6,
        )
        val gatekeeper = PdfBoxGatekeeper()

        for ((path, expectedScheme) in cases) {
            val file = corpusFile(path)
            assumeTrue("Missing $path", file.exists())

            val userBytes = "UserPass123!".toByteArray()
            val userRes = gatekeeper.inspectAndAuthenticate(file, userBytes)
            assertTrue("Expected zeroized userBytes", userBytes.all { it == 0.toByte() })
            assertTrue(userRes.isEncrypted)
            assertEquals("Scheme mismatch on $path", expectedScheme, userRes.encryptionScheme)
            assertEquals("User role mismatch on $path", AuthRoleDto.USER, userRes.authRole)
            assertNotNull(userRes.permissions)
            assertFalse("Extract should be restricted on $path", userRes.permissions!!.canCopyOrExtract)
            assertFalse("Modify should be restricted on $path", userRes.permissions!!.canModifyContents)

            val ownerBytes = "OwnerPass!999".toByteArray()
            val ownerRes = gatekeeper.inspectAndAuthenticate(file, ownerBytes)
            assertTrue("Expected zeroized ownerBytes", ownerBytes.all { it == 0.toByte() })
            assertTrue(ownerRes.isEncrypted)
            assertEquals("Owner role mismatch on $path", AuthRoleDto.OWNER, ownerRes.authRole)

            val wrongBytes = "WrongPass".toByteArray()
            val wrongRes = gatekeeper.inspectAndAuthenticate(file, wrongBytes)
            assertTrue("Expected zeroized wrongBytes", wrongBytes.all { it == 0.toByte() })
            assertEquals(AuthRoleDto.NONE, wrongRes.authRole)
            assertEquals(EncryptionSchemeDto.NONE, wrongRes.encryptionScheme)
        }
    }

    @Test
    fun ownerAuthPreservesIsoPermissionsFromEncryptDictionaryRatherThanInflatingAllTrue() {
        val pdf = tempFolder.newFile("owner_restricted_p.pdf")
        PDDocument().use { doc ->
            doc.addPage(PDPage(PDRectangle.A4))
            val ap = AccessPermission().apply {
                setCanPrint(true)
                setCanModify(false)
                setCanExtractContent(false)
                setCanAssembleDocument(false)
            }
            val policy = StandardProtectionPolicy("OwnerKey!1", "UserKey!1", ap).apply {
                encryptionKeyLength = 128
                isPreferAES = true
            }
            doc.protect(policy)
            doc.save(pdf)
        }

        val gatekeeper = PdfBoxGatekeeper()
        val ownerRes = gatekeeper.inspectAndAuthenticate(pdf, "OwnerKey!1".toByteArray())
        assertTrue(ownerRes.isEncrypted)
        assertEquals(AuthRoleDto.OWNER, ownerRes.authRole)
        assertEquals(EncryptionSchemeDto.AES128, ownerRes.encryptionScheme)
        assertNotNull(ownerRes.permissions)
        assertTrue(ownerRes.permissions!!.canPrint)
        assertFalse("Owner inspect must reflect restricted /P canModifyContents", ownerRes.permissions!!.canModifyContents)
        assertFalse("Owner inspect must reflect restricted /P canCopyOrExtract", ownerRes.permissions!!.canCopyOrExtract)
        assertFalse("Owner inspect must reflect restricted /P canAssembleDocument", ownerRes.permissions!!.canAssembleDocument)

        val wrongRes = gatekeeper.inspectAndAuthenticate(pdf, "BadPass".toByteArray())
        assertTrue(wrongRes.isEncrypted)
        assertEquals(AuthRoleDto.NONE, wrongRes.authRole)
        assertEquals(EncryptionSchemeDto.NONE, wrongRes.encryptionScheme)
        assertNull(wrongRes.permissions)
    }

    @Test
    fun unverifiableOwnerRoleFailsClosedAsUnknown() {
        val pdf = tempFolder.newFile("std_encrypted.pdf")
        PDDocument().use { doc ->
            doc.addPage(PDPage(PDRectangle.A4))
            val policy = StandardProtectionPolicy("OwnerKey!1", "", AccessPermission()).apply {
                encryptionKeyLength = 128
                isPreferAES = true
            }
            doc.protect(policy)
            doc.save(pdf)
        }

        // Valid standard-encrypted PDF allows owner role verification.
        PDDocument.load(pdf, "OwnerKey!1").use { doc ->
            assertTrue(PdfBoxGatekeeper.canVerifyOwnerRole(doc))
            assertEquals(AuthRoleDto.OWNER, PdfBoxGatekeeper.resolveAuthenticatedRole(doc, "OwnerKey!1".toByteArray()))
        }

        // Missing /O or /U key -> cannot verify owner -> AuthRoleDto.UNKNOWN (fail closed).
        PDDocument.load(pdf, "").use { doc ->
            doc.encryption.cosObject.removeItem(COSName.O)
            assertFalse(PdfBoxGatekeeper.canVerifyOwnerRole(doc))
            assertEquals(AuthRoleDto.UNKNOWN, PdfBoxGatekeeper.resolveAuthenticatedRole(doc, "OwnerKey!1".toByteArray()))
        }

        PDDocument.load(pdf, "").use { doc ->
            doc.encryption.cosObject.removeItem(COSName.U)
            assertFalse(PdfBoxGatekeeper.canVerifyOwnerRole(doc))
            assertEquals(AuthRoleDto.UNKNOWN, PdfBoxGatekeeper.resolveAuthenticatedRole(doc, "OwnerKey!1".toByteArray()))
        }

        // Non-StandardSecurityHandler -> cannot verify owner -> AuthRoleDto.UNKNOWN (fail closed).
        PDDocument.load(pdf, "").use { doc ->
            val nonStdEnc = PDEncryption().apply {
                securityHandler = PublicKeySecurityHandler()
            }
            doc.setEncryptionDictionary(nonStdEnc)
            assertFalse(PdfBoxGatekeeper.canVerifyOwnerRole(doc))
            assertEquals(AuthRoleDto.UNKNOWN, PdfBoxGatekeeper.resolveAuthenticatedRole(doc, "OwnerKey!1".toByteArray()))
        }
    }
}
