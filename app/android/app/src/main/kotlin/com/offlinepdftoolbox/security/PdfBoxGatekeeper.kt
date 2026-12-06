package com.offlinepdftoolbox.security

import android.content.Context
import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import com.offlinepdftoolbox.bridge.PdfInspectionResultDto
import com.offlinepdftoolbox.bridge.PdfPermissionFlagsDto
import com.tom_roush.pdfbox.android.PDFBoxResourceLoader
import com.tom_roush.pdfbox.io.MemoryUsageSetting
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.pdmodel.encryption.InvalidPasswordException
import com.tom_roush.pdfbox.pdmodel.encryption.PDEncryption
import java.io.File
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.security.MessageDigest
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
        val workingBytes = passwordBytes?.copyOf()
        var charBuffer: CharBuffer? = null
        var passwordChars: CharArray? = null

        try {
            val passwordStr = if (workingBytes != null && workingBytes.isNotEmpty()) {
                charBuffer = Charsets.UTF_8.decode(ByteBuffer.wrap(workingBytes))
                passwordChars = CharArray(charBuffer.remaining())
                charBuffer.get(passwordChars)
                String(passwordChars)
            } else {
                ""
            }

            return try {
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
                        val ap = doc.currentAccessPermission
                        val role = if (ap.isOwnerPermission) {
                            AuthRoleDto.OWNER
                        } else {
                            AuthRoleDto.USER
                        }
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
                    encryptionScheme = EncryptionSchemeDto.UNSUPPORTED,
                    authRole = AuthRoleDto.NONE,
                    pageCount = 0L,
                    permissions = null,
                    stagedPath = stagedFile.absolutePath,
                    inputSha256 = sha256,
                )
            }
        } finally {
            if (workingBytes != null) Arrays.fill(workingBytes, 0.toByte())
            if (passwordBytes != null) Arrays.fill(passwordBytes, 0.toByte())
            if (passwordChars != null) Arrays.fill(passwordChars, '\u0000')
            if (charBuffer != null && charBuffer.hasArray()) {
                Arrays.fill(charBuffer.array(), '\u0000')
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
}
