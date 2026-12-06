package com.offlinepdftoolbox.security

import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

/**
 * Wave-1 BM-07 Gatekeeper verification against qpdf-generated RC4/AES fixtures.
 */
class PdfBoxGatekeeperTest {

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
        }
    }
}
