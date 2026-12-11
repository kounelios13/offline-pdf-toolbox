package com.offlinepdftoolbox.security

import android.content.Context
import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import com.offlinepdftoolbox.bridge.PdfInspectionResultDto
import com.offlinepdftoolbox.bridge.PdfPermissionFlagsDto
import com.tom_roush.pdfbox.android.PDFBoxResourceLoader
import com.tom_roush.pdfbox.cos.COSName
import com.tom_roush.pdfbox.cos.COSString
import com.tom_roush.pdfbox.io.MemoryUsageSetting
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.pdmodel.encryption.AccessPermission
import com.tom_roush.pdfbox.pdmodel.encryption.InvalidPasswordException
import com.tom_roush.pdfbox.pdmodel.encryption.PDEncryption
import com.tom_roush.pdfbox.pdmodel.encryption.StandardSecurityHandler
import java.io.File
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.text.Normalizer
import java.util.Arrays

/**
 * Wave-1 PDFBox-Android Security Gatekeeper (ADR-001, ADR-002).
 *
 * Uses `MemoryUsageSetting.setupTempFileOnly()` to stay within Tier-1 3 GB ART
 * heap budgets, inspects `AccessPermission.isOwnerPermission` + ISO `/P` flags
 * across RC4-40/128, AES-128, and AES-256 (R=5/6), and zeroizes all transient
 * password buffers inside `finally`.
 */
class PdfBoxGatekeeper(context: Context? = null) {

    init {
        if (context != null) {
            PDFBoxResourceLoader.init(context.applicationContext)
        }
    }

    fun inspectAndAuthenticate(
        stagedFile: File,
        passwordBytes: ByteArray?,
    ): PdfInspectionResultDto {
        val sha256 = sha256Hex(stagedFile)
        return withDecodedPassword(passwordBytes) { passwordStr ->
            try {
                PDDocument.load(
                    stagedFile,
                    passwordStr,
                    MemoryUsageSetting.setupTempFileOnly(),
                ).use { doc ->
                    val pageCount = doc.numberOfPages.toLong()
                    if (!doc.isEncrypted) {
                        PdfInspectionResultDto(
                            isEncrypted = false,
                            encryptionScheme = EncryptionSchemeDto.NONE,
                            authRole = AuthRoleDto.UNENCRYPTED,
                            pageCount = pageCount,
                            permissions = allAllowedFlags(),
                            stagedPath = stagedFile.absolutePath,
                            inputSha256 = sha256,
                        )
                    } else {
                        val enc = doc.encryption
                        val scheme = mapEncryptionScheme(enc)
                        val ap = if (enc != null) {
                            AccessPermission(enc.permissions)
                        } else {
                            doc.currentAccessPermission
                        }
                        val role = resolveAuthenticatedRole(doc, passwordBytes)
                        PdfInspectionResultDto(
                            isEncrypted = true,
                            encryptionScheme = scheme,
                            authRole = role,
                            pageCount = pageCount,
                            permissions = PdfPermissionFlagsDto(
                                canPrint = ap.canPrint(),
                                canModifyContents = ap.canModify(),
                                canCopyOrExtract = ap.canExtractContent(),
                                canModifyAnnotations = ap.canModifyAnnotations(),
                                canFillForms = ap.canFillInForm(),
                                canExtractForAccessibility = ap.canExtractForAccessibility(),
                                canAssembleDocument = ap.canAssembleDocument(),
                                canPrintHighQuality = ap.canPrintFaithful(),
                            ),
                            stagedPath = stagedFile.absolutePath,
                            inputSha256 = sha256,
                        )
                    }
                }
            } catch (_: InvalidPasswordException) {
                PdfInspectionResultDto(
                    isEncrypted = true,
                    encryptionScheme = EncryptionSchemeDto.NONE,
                    authRole = AuthRoleDto.NONE,
                    pageCount = 0L,
                    permissions = null,
                    stagedPath = stagedFile.absolutePath,
                    inputSha256 = sha256,
                )
            }
        }
    }

    private fun mapEncryptionScheme(enc: PDEncryption?): EncryptionSchemeDto {
        if (enc == null) return EncryptionSchemeDto.NONE
        val version = enc.version
        val revision = enc.revision
        val length = enc.length
        return when {
            version == 1 || (version == 2 && length <= 40) -> EncryptionSchemeDto.RC4_40
            version == 2 || version == 3 -> EncryptionSchemeDto.RC4_128
            version == 4 -> EncryptionSchemeDto.AES128
            version == 5 && revision == 5 -> EncryptionSchemeDto.AES256R5
            version == 5 && revision >= 6 -> EncryptionSchemeDto.AES256R6
            else -> EncryptionSchemeDto.UNSUPPORTED
        }
    }

    private fun allAllowedFlags(): PdfPermissionFlagsDto = PdfPermissionFlagsDto(
        canPrint = true,
        canModifyContents = true,
        canCopyOrExtract = true,
        canModifyAnnotations = true,
        canFillForms = true,
        canExtractForAccessibility = true,
        canAssembleDocument = true,
        canPrintHighQuality = true,
    )

    private fun sha256Hex(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buf)
                if (read <= 0) break
                digest.update(buf, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    companion object {
        inline fun <T> withDecodedPassword(
            passwordBytes: ByteArray?,
            block: (String) -> T,
        ): T {
            val workingBytes = passwordBytes?.copyOf()
            var charBuffer: CharBuffer? = null
            var passwordChars: CharArray? = null
            return try {
                val passwordStr = if (workingBytes != null && workingBytes.isNotEmpty()) {
                    charBuffer = Charsets.UTF_8.decode(ByteBuffer.wrap(workingBytes))
                    passwordChars = CharArray(charBuffer.remaining()).also { charBuffer.get(it) }
                    String(passwordChars)
                } else {
                    ""
                }
                block(passwordStr)
            } finally {
                if (workingBytes != null) Arrays.fill(workingBytes, 0.toByte())
                if (passwordBytes != null) Arrays.fill(passwordBytes, 0.toByte())
                if (passwordChars != null) Arrays.fill(passwordChars, '\u0000')
                if (charBuffer != null && charBuffer.hasArray()) {
                    Arrays.fill(charBuffer.array(), '\u0000')
                }
            }
        }

        /**
         * Decrypts [sourceFile] using transient [passwordBytes] and writes the
         * unlocked PDF stream to [outputStream], zeroizing all password buffers.
         */
        fun decryptPdfToOutputStream(
            sourceFile: File,
            passwordBytes: ByteArray?,
            outputStream: java.io.OutputStream,
        ) {
            withDecodedPassword(passwordBytes) { passwordStr ->
                PDDocument.load(sourceFile, passwordStr, MemoryUsageSetting.setupTempFileOnly()).use { doc ->
                    doc.isAllSecurityToBeRemoved = true
                    doc.save(outputStream)
                    outputStream.flush()
                }
            }
        }

        /**
         * Returns `true` iff [doc] uses `StandardSecurityHandler` with non-empty `/U`
         * and `/O` entries so owner vs. user role can be cryptographically verified.
         */
        fun canVerifyOwnerRole(doc: PDDocument): Boolean {
            if (!doc.isEncrypted) return false
            val enc = doc.encryption ?: return false
            if (enc.securityHandler !is StandardSecurityHandler) return false
            val userKey = enc.userKey ?: return false
            val ownerKey = enc.ownerKey ?: return false
            return userKey.isNotEmpty() && ownerKey.isNotEmpty()
        }

        /**
         * Resolves the fail-closed [AuthRoleDto] for an already-loaded [doc].
         * Returns [AuthRoleDto.UNKNOWN] whenever owner verification cannot be performed.
         */
        fun resolveAuthenticatedRole(doc: PDDocument, passwordBytes: ByteArray?): AuthRoleDto {
            if (!doc.isEncrypted) return AuthRoleDto.UNENCRYPTED
            if (!canVerifyOwnerRole(doc)) return AuthRoleDto.UNKNOWN
            return when (verifyCryptographicOwner(doc, passwordBytes)) {
                true -> AuthRoleDto.OWNER
                false -> AuthRoleDto.USER
                null -> AuthRoleDto.UNKNOWN
            }
        }

        /**
         * Cryptographically verifies whether [passwordBytes] matches the PDF `/O`
         * owner entry via [StandardSecurityHandler.isOwnerPassword], failing closed
         * when non-standard handlers or malformed keys are encountered.
         *
         * Note: `pdfbox-android` 2.0.27.0's `AccessPermission.isOwnerPermission()`
         * inspects only permission bits and falsely returns `true` for USER-unlocked
         * PDFs with unrestricted `/P` flags; callers MUST use this helper instead.
         */
        fun isCryptographicOwner(doc: PDDocument, passwordBytes: ByteArray?): Boolean =
            verifyCryptographicOwner(doc, passwordBytes) == true

        private fun verifyCryptographicOwner(doc: PDDocument, passwordBytes: ByteArray?): Boolean? {
            if (!canVerifyOwnerRole(doc)) return null
            val enc = doc.encryption ?: return null
            val handler = enc.securityHandler as? StandardSecurityHandler ?: return null
            val userKey = enc.userKey ?: return null
            val ownerKey = enc.ownerKey ?: return null

            val revision = enc.revision
            var keyLengthBytes = if (enc.version == 1) {
                5
            } else {
                (enc.length.takeIf { it > 0 } ?: if (revision >= 5) 256 else 128) / 8
            }
            if (enc.version == 4 || enc.version == 5) {
                val method = enc.stdCryptFilterDictionary?.cryptFilterMethod
                if (method == COSName.AESV2) {
                    val len = enc.length
                    keyLengthBytes = if (len > 0 && (len / 8) < 16) len / 8 else 16
                } else if (method == COSName.AESV3) {
                    val len = enc.length
                    keyLengthBytes = if (len > 0 && (len / 8) < 32) len / 8 else 32
                }
            }

            val idArray = doc.document.documentID
            val docIdBytes = (idArray?.getObject(0) as? COSString)?.bytes ?: ByteArray(0)
            val workingCopy = passwordBytes?.copyOf()
            var charBuffer: CharBuffer? = null
            var passwordChars: CharArray? = null
            var encodedPw: ByteArray? = null

            return try {
                val pwString = if (workingCopy != null && workingCopy.isNotEmpty()) {
                    charBuffer = Charsets.UTF_8.decode(ByteBuffer.wrap(workingCopy))
                    passwordChars = CharArray(charBuffer.remaining()).also { charBuffer.get(it) }
                    String(passwordChars)
                } else {
                    ""
                }
                val prepared = if (revision == 6 && pwString.any { it.code >= 0x80 }) {
                    Normalizer.normalize(pwString, Normalizer.Form.NFKC)
                } else {
                    pwString
                }
                val charset = if (revision >= 5) StandardCharsets.UTF_8 else StandardCharsets.ISO_8859_1
                encodedPw = prepared.toByteArray(charset)
                handler.isOwnerPassword(
                    encodedPw,
                    userKey,
                    ownerKey,
                    enc.permissions,
                    docIdBytes,
                    revision,
                    keyLengthBytes,
                    enc.isEncryptMetaData,
                )
            } catch (_: Exception) {
                null
            } finally {
                if (workingCopy != null) Arrays.fill(workingCopy, 0.toByte())
                if (encodedPw != null) Arrays.fill(encodedPw, 0.toByte())
                if (passwordChars != null) Arrays.fill(passwordChars, '\u0000')
                if (charBuffer != null && charBuffer.hasArray()) {
                    Arrays.fill(charBuffer.array(), '\u0000')
                }
            }
        }
    }
}
