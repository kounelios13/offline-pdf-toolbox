package com.offlinepdftoolbox.security

import android.content.Context
import com.offlinepdftoolbox.bridge.AuthRoleDto
import com.offlinepdftoolbox.bridge.EncryptionSchemeDto
import com.offlinepdftoolbox.bridge.FailureCategoryDto
import com.offlinepdftoolbox.bridge.MetadataPolicyDto
import com.offlinepdftoolbox.bridge.OutputEncryptionPolicyDto
import com.offlinepdftoolbox.bridge.PdfPermissionFlagsDto
import com.tom_roush.pdfbox.android.PDFBoxResourceLoader
import com.tom_roush.pdfbox.cos.COSArray
import com.tom_roush.pdfbox.cos.COSBase
import com.tom_roush.pdfbox.cos.COSDictionary
import com.tom_roush.pdfbox.cos.COSName
import com.tom_roush.pdfbox.cos.COSStream
import com.tom_roush.pdfbox.io.MemoryUsageSetting
import com.tom_roush.pdfbox.multipdf.PDFCloneUtility
import com.tom_roush.pdfbox.pdmodel.PDDocument
import com.tom_roush.pdfbox.pdmodel.PDDocumentInformation
import com.tom_roush.pdfbox.pdmodel.PDPage
import com.tom_roush.pdfbox.pdmodel.common.PDMetadata
import com.tom_roush.pdfbox.pdmodel.common.PDStream
import com.tom_roush.pdfbox.pdmodel.encryption.AccessPermission
import com.tom_roush.pdfbox.pdmodel.encryption.InvalidPasswordException
import com.tom_roush.pdfbox.pdmodel.encryption.PDEncryption
import com.tom_roush.pdfbox.pdmodel.encryption.StandardProtectionPolicy
import com.tom_roush.pdfbox.pdmodel.encryption.StandardSecurityHandler
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CodingErrorAction
import java.util.ArrayDeque
import java.util.Arrays
import java.util.Collections
import java.util.IdentityHashMap

/**
 * Split partitioning mode supported by [PdfBoxProcessor.split].
 */
enum class SplitMethod {
    BY_PAGE_RANGES,
    SINGLE_PAGES,
    EVERY_N_PAGES,
}

/**
 * Input specification for [PdfBoxProcessor.merge].
 *
 * @property file Staged input PDF file.
 * @property passwordBytes Optional transient password bytes (zeroized by [PdfBoxProcessor.merge] in `finally`).
 * @property selectedPageIndices0Based Optional ordered **0-based** page indices (`0 until pageCount`)
 *   to include from [file]. When `null`, all pages in [file] are merged in original order.
 */
data class MergeInputSpec(
    val file: File,
    val passwordBytes: ByteArray? = null,
    val selectedPageIndices0Based: List<Int>? = null,
) {
    override fun toString(): String =
        "MergeInputSpec(selectedPages=${selectedPageIndices0Based?.size ?: "all"})"

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is MergeInputSpec) return false
        return file == other.file &&
            Arrays.equals(passwordBytes, other.passwordBytes) &&
            selectedPageIndices0Based == other.selectedPageIndices0Based
    }

    override fun hashCode(): Int {
        var result = file.hashCode()
        result = 31 * result + (passwordBytes?.contentHashCode() ?: 0)
        result = 31 * result + (selectedPageIndices0Based?.hashCode() ?: 0)
        return result
    }
}

/**
 * Single page entry for [PdfBoxProcessor.organize].
 *
 * @property sourcePageIndex0Based **0-based** index into the source PDF (`0 until pageCount`).
 * @property rotationDeltaDegrees Relative clockwise/counter-clockwise rotation delta in degrees,
 *   accumulated modulo 360 over the page's existing `/Rotate`.
 */
data class OrganizePageSpec(
    val sourcePageIndex0Based: Int,
    val rotationDeltaDegrees: Int = 0,
)

/**
 * Output protection parameters applied when `OutputEncryptionPolicyDto.PRESERVE_SOURCE` is active.
 *
 * All password buffers are zeroized in `finally` by the owning operation.
 */
data class OutputProtectionSpec(
    val encryptionScheme: EncryptionSchemeDto,
    val ownerPasswordBytes: ByteArray?,
    val userPasswordBytes: ByteArray? = null,
    val permissionFlags: PdfPermissionFlagsDto? = null,
    val rawPermissionBits: Int? = null,
) {
    override fun toString(): String = "OutputProtectionSpec(scheme=$encryptionScheme)"

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is OutputProtectionSpec) return false
        return encryptionScheme == other.encryptionScheme &&
            Arrays.equals(ownerPasswordBytes, other.ownerPasswordBytes) &&
            Arrays.equals(userPasswordBytes, other.userPasswordBytes) &&
            permissionFlags == other.permissionFlags &&
            rawPermissionBits == other.rawPermissionBits
    }

    override fun hashCode(): Int {
        var result = encryptionScheme.hashCode()
        result = 31 * result + (ownerPasswordBytes?.contentHashCode() ?: 0)
        result = 31 * result + (userPasswordBytes?.contentHashCode() ?: 0)
        result = 31 * result + (permissionFlags?.hashCode() ?: 0)
        result = 31 * result + (rawPermissionBits ?: 0)
        return result
    }
}

/**
 * Metadata returned by [PdfBoxProcessor] structural operations.
 */
data class StructuralOperationResult(
    val outputFiles: List<File>,
    val pageCounts: List<Int>,
    val remainsPdfEncrypted: Boolean,
    val originatedFromEncryptedInput: Boolean,
    val encryptionScheme: EncryptionSchemeDto,
    val metadataSanitizationVerified: Boolean,
)

/**
 * Secret-free, localization-keyed failure thrown by [PdfBoxProcessor].
 *
 * Extends [IllegalArgumentException] with [whatHappenedKey] as its message so callers
 * and tests never receive raw English prose, passwords, URIs, or filenames.
 */
class PdfBoxOperationException(
    val category: FailureCategoryDto,
    val whatHappenedKey: String,
    val likelyCauseKey: String,
    val correctiveActionKey: String,
    val messageArgs: Map<String, String> = emptyMap(),
    val isRetryable: Boolean = false,
    val requiresReauth: Boolean = false,
    val sanitizedDiagnostics: String = "",
    cause: Throwable? = null,
) : IllegalArgumentException(whatHappenedKey, cause)

/**
 * PDFBox-Android 2.0.27.0 structural PDF processor (ADR-001, ADR-002, ADR-005).
 *
 * Enforces:
 * - `MemoryUsageSetting.setupTempFileOnly()` across all loads and output documents.
 * - Fail-closed ADR-002 security checks (owner vs. user auth, `/P` permissions,
 *   mixed-encryption merge refusal, and output encryption inheritance).
 * - ADR-005 `Merge Preserve` inheritance (first input `/Info` + catalog XMP),
 *   full non-incremental `Remove` sanitization, 1-page split guard, organize
 *   `>= 1` page invariant, independent page cloning, and additive mod-360 rotation.
 * - `finally`-block zeroization of every transient password buffer.
 */
class PdfBoxProcessor(
    context: Context? = null,
    tempDir: File? = null,
) {

    private val tempDir: File? = tempDir ?: context?.filesDir?.let {
        File(it, "job_staging/ephemeral_work").apply { mkdirs() }
    }

    init {
        if (context != null) {
            PDFBoxResourceLoader.init(context.applicationContext)
        }
    }

    private enum class StructuralOpKind {
        MERGE,
        SPLIT,
        ORGANIZE_STRUCTURE,
        ORGANIZE_EXTRACT,
    }

    private class InspectedInput(
        val spec: MergeInputSpec,
        val isEncrypted: Boolean,
        val encryptionScheme: EncryptionSchemeDto,
        val authRole: AuthRoleDto,
        val pageCount: Int,
        val permissions: PdfPermissionFlagsDto,
        val rawPermissionBits: Int?,
        val ownerPasswordCopy: ByteArray?,
        val recoveredUserPasswordCopy: ByteArray?,
    ) {
        fun zeroizeSecrets() {
            zeroize(ownerPasswordCopy)
            zeroize(recoveredUserPasswordCopy)
        }
    }

    /**
     * Merges [inputs] (document-level or 0-based page selection) into [outputFile].
     *
     * Enforces ADR-002 mixed-encryption rules and ADR-005 `Merge Preserve` vs `Remove` metadata.
     */
    fun merge(
        inputs: List<MergeInputSpec>,
        outputFile: File,
        metadataPolicy: MetadataPolicyDto,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
        outputAuthSpec: OutputProtectionSpec? = null,
        onProgress: (Int, Int) -> Unit = { _, _ -> },
    ): StructuralOperationResult {
        val inspected = mutableListOf<InspectedInput>()
        val ownedSpecPasswords = mutableListOf<ByteArray?>()
        if (outputAuthSpec != null) {
            ownedSpecPasswords.add(outputAuthSpec.ownerPasswordBytes)
            ownedSpecPasswords.add(outputAuthSpec.userPasswordBytes)
        }
        var resolvedProtection: OutputProtectionSpec? = null
        try {
            if (inputs.isEmpty()) {
                throw invalidInputException("errMergeRequiresInputs")
            }

            // Pass 1: authenticate each input, validate page selections, and collect contexts.
            var totalSelectedPages = 0
            for (spec in inputs) {
                val info = inspectInputForMerge(spec, outputEncryptionPolicy)
                inspected.add(info)
                val selected = spec.selectedPageIndices0Based
                if (selected != null) {
                    if (selected.isEmpty()) {
                        throw invalidInputException("errInvalidPageRange")
                    }
                    validateZeroBasedIndices(selected, info.pageCount)
                    totalSelectedPages += selected.size
                } else {
                    totalSelectedPages += info.pageCount
                }
            }

            if (totalSelectedPages <= 0) {
                throw invalidInputException("errInvalidPageRange")
            }

            val anyEncrypted = inspected.any { it.isEncrypted }
            resolvedProtection = resolveMergeOutputProtection(
                inspected = inspected,
                outputEncryptionPolicy = outputEncryptionPolicy,
                outputAuthSpec = outputAuthSpec,
            )

            // Pass 2: clone pages sequentially (opening one source at a time to bound memory).
            var completedPages = 0
            onProgress(0, totalSelectedPages)
            var remainsEncrypted = false
            var sanitizationVerified = metadataPolicy == MetadataPolicyDto.PRESERVE

            PDDocument(MemoryUsageSetting.setupTempFileOnly()).use { destDoc ->
                for ((idx, info) in inspected.withIndex()) {
                    loadDocument(info.spec.file, info.spec.passwordBytes).use { srcDoc ->
                        if (srcDoc.version > destDoc.version) {
                            destDoc.version = srcDoc.version
                        }
                        val cloneUtility = PDFCloneUtility(destDoc)
                        if (idx == 0 && metadataPolicy == MetadataPolicyDto.PRESERVE) {
                            copyPreservedMetadataFromFirst(srcDoc, destDoc, cloneUtility)
                        }
                        val indices = info.spec.selectedPageIndices0Based
                            ?: (0 until srcDoc.numberOfPages).toList()
                        for (pageIdx in indices) {
                            clonePageInto(destDoc, srcDoc.getPage(pageIdx), cloneUtility)
                            completedPages++
                            onProgress(completedPages, totalSelectedPages)
                        }
                    }
                }

                remainsEncrypted = applyMetadataAndEncryption(
                    doc = destDoc,
                    metadataPolicy = metadataPolicy,
                    outputEncryptionPolicy = outputEncryptionPolicy,
                    protectionSpec = resolvedProtection,
                    outputFile = outputFile,
                )
                if (metadataPolicy == MetadataPolicyDto.REMOVE) {
                    sanitizationVerified = verifyMetadataStripped(destDoc)
                }
            }

            val outScheme = if (remainsEncrypted) {
                resolvedProtection?.encryptionScheme ?: EncryptionSchemeDto.NONE
            } else {
                EncryptionSchemeDto.NONE
            }
            return StructuralOperationResult(
                outputFiles = listOf(outputFile),
                pageCounts = listOf(totalSelectedPages),
                remainsPdfEncrypted = remainsEncrypted,
                originatedFromEncryptedInput = anyEncrypted,
                encryptionScheme = outScheme,
                metadataSanitizationVerified = sanitizationVerified,
            )
        } finally {
            for (info in inspected) {
                info.zeroizeSecrets()
            }
            for (spec in inputs) {
                zeroize(spec.passwordBytes)
            }
            for (buf in ownedSpecPasswords) {
                zeroize(buf)
            }
            zeroize(resolvedProtection?.ownerPasswordBytes)
            zeroize(resolvedProtection?.userPasswordBytes)
        }
    }

    /**
     * Splits [inputFile] into one or more PDF files in [outputDir].
     *
     * Supports [SplitMethod.BY_PAGE_RANGES] (1-based inclusive [ranges]), [SplitMethod.SINGLE_PAGES],
     * and [SplitMethod.EVERY_N_PAGES]. Rejects 1-page PDFs with localization key
     * `errSplitRequiresMultiplePages`.
     */
    fun split(
        inputFile: File,
        passwordBytes: ByteArray?,
        method: SplitMethod,
        ranges: List<IntRange>,
        intervalN: Int?,
        outputDir: File,
        fileNameForPart: (Int, Int) -> String,
        metadataPolicy: MetadataPolicyDto,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
        onProgress: (Int, Int) -> Unit = { _, _ -> },
        outputAuthSpec: OutputProtectionSpec? = null,
    ): StructuralOperationResult {
        var derivedProtection: OutputProtectionSpec? = null
        try {
            if (!outputDir.exists() && !outputDir.mkdirs()) {
                throw PdfBoxOperationException(
                    category = FailureCategoryDto.INSUFFICIENT_STORAGE,
                    whatHappenedKey = "errOutputDirectoryUnavailable",
                    likelyCauseKey = "errOutputDirectoryUnavailableCause",
                    correctiveActionKey = "errOutputDirectoryUnavailableAction",
                )
            }

            val outputFiles = mutableListOf<File>()
            val pageCounts = mutableListOf<Int>()
            var wasEncrypted = false
            var remainsEncrypted = false
            var outScheme = EncryptionSchemeDto.NONE
            var allSanitized = true

            loadDocument(inputFile, passwordBytes).use { srcDoc ->
                wasEncrypted = srcDoc.isEncrypted
                val auth = evaluateSingleInputAuth(
                    doc = srcDoc,
                    passwordBytes = passwordBytes,
                    opKind = StructuralOpKind.SPLIT,
                    outputEncryptionPolicy = outputEncryptionPolicy,
                    hasOverrideSpec = outputAuthSpec != null,
                )

                val pageCount = srcDoc.numberOfPages
                if (pageCount <= 1) {
                    throw PdfBoxOperationException(
                        category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
                        whatHappenedKey = "errSplitRequiresMultiplePages",
                        likelyCauseKey = "errSplitRequiresMultiplePagesCause",
                        correctiveActionKey = "errSplitRequiresMultiplePagesAction",
                        messageArgs = mapOf("pageCount" to pageCount.toString()),
                    )
                }

                val partPageLists = buildSplitParts(
                    pageCount = pageCount,
                    method = method,
                    ranges = ranges,
                    intervalN = intervalN,
                )

                derivedProtection = resolveSingleSourceOutputProtection(
                    srcFile = inputFile,
                    srcDoc = srcDoc,
                    scheme = auth.scheme,
                    authRole = auth.role,
                    passwordBytes = passwordBytes,
                    outputEncryptionPolicy = outputEncryptionPolicy,
                    overrideSpec = outputAuthSpec,
                )

                val totalParts = partPageLists.size
                onProgress(0, totalParts)

                for ((idx, zeroBasedPages) in partPageLists.withIndex()) {
                    val rawName = fileNameForPart(idx + 1, totalParts)
                    val partFile = resolveSafeChildFile(outputDir, rawName)

                    PDDocument(MemoryUsageSetting.setupTempFileOnly()).use { partDoc ->
                        partDoc.version = srcDoc.version
                        val cloneUtility = PDFCloneUtility(partDoc)
                        if (metadataPolicy == MetadataPolicyDto.PRESERVE) {
                            copyPreservedMetadataFromFirst(srcDoc, partDoc, cloneUtility)
                        }
                        for (pageIdx in zeroBasedPages) {
                            clonePageInto(partDoc, srcDoc.getPage(pageIdx), cloneUtility)
                        }

                        val partEncrypted = applyMetadataAndEncryption(
                            doc = partDoc,
                            metadataPolicy = metadataPolicy,
                            outputEncryptionPolicy = outputEncryptionPolicy,
                            protectionSpec = derivedProtection,
                            outputFile = partFile,
                        )
                        remainsEncrypted = remainsEncrypted || partEncrypted
                        if (metadataPolicy == MetadataPolicyDto.REMOVE && !verifyMetadataStripped(partDoc)) {
                            allSanitized = false
                        }
                    }

                    outputFiles.add(partFile)
                    pageCounts.add(zeroBasedPages.size)
                    onProgress(idx + 1, totalParts)
                }

                outScheme = if (remainsEncrypted) {
                    derivedProtection?.encryptionScheme ?: EncryptionSchemeDto.NONE
                } else {
                    EncryptionSchemeDto.NONE
                }
            }

            return StructuralOperationResult(
                outputFiles = outputFiles,
                pageCounts = pageCounts,
                remainsPdfEncrypted = remainsEncrypted,
                originatedFromEncryptedInput = wasEncrypted,
                encryptionScheme = outScheme,
                metadataSanitizationVerified = if (metadataPolicy == MetadataPolicyDto.REMOVE) allSanitized else true,
            )
        } finally {
            zeroize(passwordBytes)
            zeroize(outputAuthSpec?.ownerPasswordBytes)
            zeroize(outputAuthSpec?.userPasswordBytes)
            zeroize(derivedProtection?.ownerPasswordBytes)
            zeroize(derivedProtection?.userPasswordBytes)
        }
    }

    /**
     * Reorders, duplicates, deletes, extracts, and/or rotates pages of [inputFile] into [outputFile].
     *
     * Enforces the `>= 1` page invariant ([pageSpecs] must be non-empty), clones duplicated pages
     * independently, and accumulates rotation deltas modulo 360 over each page's existing `/Rotate`.
     */
    fun organize(
        inputFile: File,
        passwordBytes: ByteArray?,
        pageSpecs: List<OrganizePageSpec>,
        extractOnly: Boolean,
        outputFile: File,
        metadataPolicy: MetadataPolicyDto,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
        onProgress: (Int, Int) -> Unit = { _, _ -> },
        outputAuthSpec: OutputProtectionSpec? = null,
    ): StructuralOperationResult {
        var derivedProtection: OutputProtectionSpec? = null
        try {
            if (pageSpecs.isEmpty()) {
                throw PdfBoxOperationException(
                    category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
                    whatHappenedKey = "errOrganizeRequiresAtLeastOnePage",
                    likelyCauseKey = "errOrganizeRequiresAtLeastOnePageCause",
                    correctiveActionKey = "errOrganizeRequiresAtLeastOnePageAction",
                )
            }

            var wasEncrypted = false
            var remainsEncrypted = false
            var outScheme = EncryptionSchemeDto.NONE
            var sanitizationVerified = true

            loadDocument(inputFile, passwordBytes).use { srcDoc ->
                wasEncrypted = srcDoc.isEncrypted
                val opKind = if (extractOnly) {
                    StructuralOpKind.ORGANIZE_EXTRACT
                } else {
                    StructuralOpKind.ORGANIZE_STRUCTURE
                }
                val auth = evaluateSingleInputAuth(
                    doc = srcDoc,
                    passwordBytes = passwordBytes,
                    opKind = opKind,
                    outputEncryptionPolicy = outputEncryptionPolicy,
                    hasOverrideSpec = outputAuthSpec != null,
                )

                val totalSourcePages = srcDoc.numberOfPages
                validateZeroBasedIndices(pageSpecs.map { it.sourcePageIndex0Based }, totalSourcePages)

                derivedProtection = resolveSingleSourceOutputProtection(
                    srcFile = inputFile,
                    srcDoc = srcDoc,
                    scheme = auth.scheme,
                    authRole = auth.role,
                    passwordBytes = passwordBytes,
                    outputEncryptionPolicy = outputEncryptionPolicy,
                    overrideSpec = outputAuthSpec,
                )

                val totalOutputPages = pageSpecs.size
                onProgress(0, totalOutputPages)

                PDDocument(MemoryUsageSetting.setupTempFileOnly()).use { destDoc ->
                    destDoc.version = srcDoc.version
                    val cloneUtility = PDFCloneUtility(destDoc)
                    if (metadataPolicy == MetadataPolicyDto.PRESERVE) {
                        copyPreservedMetadataFromFirst(srcDoc, destDoc, cloneUtility)
                    }

                    for ((index, spec) in pageSpecs.withIndex()) {
                        val srcPage = srcDoc.getPage(spec.sourcePageIndex0Based)
                        val clonedPage = clonePageInto(destDoc, srcPage, cloneUtility)
                        val baseRotation = srcPage.rotation
                        val normalizedRotation = ((baseRotation + spec.rotationDeltaDegrees) % 360 + 360) % 360
                        clonedPage.rotation = normalizedRotation
                        onProgress(index + 1, totalOutputPages)
                    }

                    remainsEncrypted = applyMetadataAndEncryption(
                        doc = destDoc,
                        metadataPolicy = metadataPolicy,
                        outputEncryptionPolicy = outputEncryptionPolicy,
                        protectionSpec = derivedProtection,
                        outputFile = outputFile,
                    )
                    if (metadataPolicy == MetadataPolicyDto.REMOVE) {
                        sanitizationVerified = verifyMetadataStripped(destDoc)
                    }
                }

                outScheme = if (remainsEncrypted) {
                    derivedProtection?.encryptionScheme ?: EncryptionSchemeDto.NONE
                } else {
                    EncryptionSchemeDto.NONE
                }
            }

            return StructuralOperationResult(
                outputFiles = listOf(outputFile),
                pageCounts = listOf(pageSpecs.size),
                remainsPdfEncrypted = remainsEncrypted,
                originatedFromEncryptedInput = wasEncrypted,
                encryptionScheme = outScheme,
                metadataSanitizationVerified = sanitizationVerified,
            )
        } finally {
            zeroize(passwordBytes)
            zeroize(outputAuthSpec?.ownerPasswordBytes)
            zeroize(outputAuthSpec?.userPasswordBytes)
            zeroize(derivedProtection?.ownerPasswordBytes)
            zeroize(derivedProtection?.userPasswordBytes)
        }
    }

    /**
     * Shared helper applying [metadataPolicy] and [outputEncryptionPolicy] before performing a full
     * non-incremental rewrite to [outputFile].
     *
     * For [MetadataPolicyDto.REMOVE], strips trailer `/Info`, catalog/page/XObject XMP (`/Metadata`),
     * `/PieceInfo`, and `/Thumb`. For [OutputEncryptionPolicyDto.PRESERVE_SOURCE] with a non-empty
     * [protectionSpec], applies [StandardProtectionPolicy] preserving owner/user passwords and `/P`
     * permissions. Zeroizes all internal decoding buffers inside `finally`.
     *
     * @return `true` if [outputFile] was written encrypted, `false` otherwise.
     */
    fun applyMetadataAndEncryption(
        doc: PDDocument,
        metadataPolicy: MetadataPolicyDto,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
        protectionSpec: OutputProtectionSpec?,
        outputFile: File,
    ): Boolean {
        if (metadataPolicy == MetadataPolicyDto.REMOVE) {
            stripAllMetadata(doc)
        }

        val shouldEncrypt = outputEncryptionPolicy == OutputEncryptionPolicyDto.PRESERVE_SOURCE &&
            protectionSpec != null &&
            protectionSpec.encryptionScheme != EncryptionSchemeDto.NONE

        var ownerCharBuf: CharBuffer? = null
        var userCharBuf: CharBuffer? = null
        var ownerChars: CharArray? = null
        var userChars: CharArray? = null

        try {
            if (shouldEncrypt) {
                val spec = protectionSpec
                if (spec.encryptionScheme == EncryptionSchemeDto.UNSUPPORTED) {
                    throw PdfBoxOperationException(
                        category = FailureCategoryDto.UNSUPPORTED_FEATURE,
                        whatHappenedKey = "errUnsupportedEncryptionScheme",
                        likelyCauseKey = "errUnsupportedEncryptionSchemeCause",
                        correctiveActionKey = "errUnsupportedEncryptionSchemeAction",
                    )
                }

                val ownerStr = if (spec.ownerPasswordBytes != null && spec.ownerPasswordBytes.isNotEmpty()) {
                    ownerCharBuf = Charsets.UTF_8.decode(ByteBuffer.wrap(spec.ownerPasswordBytes))
                    ownerChars = CharArray(ownerCharBuf.remaining()).also { ownerCharBuf.get(it) }
                    String(ownerChars)
                } else {
                    ""
                }

                val userStr = if (spec.userPasswordBytes != null && spec.userPasswordBytes.isNotEmpty()) {
                    userCharBuf = Charsets.UTF_8.decode(ByteBuffer.wrap(spec.userPasswordBytes))
                    userChars = CharArray(userCharBuf.remaining()).also { userCharBuf.get(it) }
                    String(userChars)
                } else {
                    ""
                }

                val accessPermission = buildAccessPermission(spec)
                val policy = StandardProtectionPolicy(ownerStr, userStr, accessPermission)
                configureProtectionScheme(policy, spec.encryptionScheme)
                doc.isAllSecurityToBeRemoved = false
                doc.protect(policy)
            } else {
                doc.isAllSecurityToBeRemoved = true
            }

            outputFile.parentFile?.mkdirs()
            doc.save(outputFile)
            return shouldEncrypt
        } finally {
            if (ownerChars != null) Arrays.fill(ownerChars, '\u0000')
            if (userChars != null) Arrays.fill(userChars, '\u0000')
            if (ownerCharBuf != null && ownerCharBuf.hasArray()) {
                Arrays.fill(ownerCharBuf.array(), '\u0000')
            }
            if (userCharBuf != null && userCharBuf.hasArray()) {
                Arrays.fill(userCharBuf.array(), '\u0000')
            }
        }
    }

    fun loadDocument(file: File, passwordBytes: ByteArray?): PDDocument {
        val workingCopy = passwordBytes?.copyOf()
        var charBuffer: CharBuffer? = null
        var passwordChars: CharArray? = null
        try {
            val passwordStr = if (workingCopy != null && workingCopy.isNotEmpty()) {
                charBuffer = Charsets.UTF_8.decode(ByteBuffer.wrap(workingCopy))
                passwordChars = CharArray(charBuffer.remaining()).also { charBuffer.get(it) }
                String(passwordChars)
            } else {
                ""
            }
            return try {
                PDDocument.load(file, passwordStr, MemoryUsageSetting.setupTempFileOnly())
            } catch (e: InvalidPasswordException) {
                throw PdfBoxOperationException(
                    category = FailureCategoryDto.INVALID_PASSWORD,
                    whatHappenedKey = "errInvalidPasswordWhat",
                    likelyCauseKey = "errInvalidPasswordCause",
                    correctiveActionKey = "errInvalidPasswordAction",
                    isRetryable = true,
                    requiresReauth = true,
                    cause = e,
                )
            }
        } finally {
            zeroize(workingCopy)
            if (passwordChars != null) Arrays.fill(passwordChars, '\u0000')
            if (charBuffer != null && charBuffer.hasArray()) {
                Arrays.fill(charBuffer.array(), '\u0000')
            }
        }
    }

    private data class EvaluatedAuth(
        val scheme: EncryptionSchemeDto,
        val role: AuthRoleDto,
        val flags: PdfPermissionFlagsDto,
        val rawPermissionBits: Int?,
    )

    private fun evaluateSingleInputAuth(
        doc: PDDocument,
        passwordBytes: ByteArray?,
        opKind: StructuralOpKind,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
        hasOverrideSpec: Boolean = false,
    ): EvaluatedAuth {
        if (!doc.isEncrypted) {
            if (outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED) {
                throw invalidInputException("errDecryptPolicyRequiresEncryptedInput")
            }
            return EvaluatedAuth(
                scheme = EncryptionSchemeDto.NONE,
                role = AuthRoleDto.UNENCRYPTED,
                flags = allAllowedFlags(),
                rawPermissionBits = null,
            )
        }

        val enc = doc.encryption
        val scheme = mapEncryptionScheme(enc)
        if (scheme == EncryptionSchemeDto.UNSUPPORTED) {
            throw PdfBoxOperationException(
                category = FailureCategoryDto.UNSUPPORTED_FEATURE,
                whatHappenedKey = "errUnsupportedEncryptionScheme",
                likelyCauseKey = "errUnsupportedEncryptionSchemeCause",
                correctiveActionKey = "errUnsupportedEncryptionSchemeAction",
            )
        }

        val currentAp = doc.currentAccessPermission
        val role = PdfBoxGatekeeper.resolveAuthenticatedRole(doc, passwordBytes)
        if (role == AuthRoleDto.UNKNOWN) {
            throw ownerRoleUnverifiableException()
        }
        val rawBits = enc?.permissions
        val flags = flagsFromAccessPermission(
            if (rawBits != null) AccessPermission(rawBits) else currentAp,
        )

        if (role != AuthRoleDto.OWNER) {
            if (outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED || hasOverrideSpec) {
                throw ownerPasswordRequiredException()
            }
            val allowed = when (opKind) {
                StructuralOpKind.MERGE -> flags.canAssembleDocument
                StructuralOpKind.SPLIT -> flags.canAssembleDocument && flags.canCopyOrExtract
                StructuralOpKind.ORGANIZE_STRUCTURE -> flags.canAssembleDocument
                StructuralOpKind.ORGANIZE_EXTRACT -> flags.canAssembleDocument && flags.canCopyOrExtract
            }
            if (!allowed) {
                throw ownerPasswordRequiredException()
            }
            // PRESERVE_SOURCE requires verified OWNER auth when inheriting source credentials.
            if (outputEncryptionPolicy == OutputEncryptionPolicyDto.PRESERVE_SOURCE) {
                throw ownerPasswordRequiredException()
            }
        }

        return EvaluatedAuth(
            scheme = scheme,
            role = role,
            flags = flags,
            rawPermissionBits = rawBits,
        )
    }

    private fun inspectInputForMerge(
        spec: MergeInputSpec,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
    ): InspectedInput {
        loadDocument(spec.file, spec.passwordBytes).use { doc ->
            val pageCount = doc.numberOfPages
            if (!doc.isEncrypted) {
                return InspectedInput(
                    spec = spec,
                    isEncrypted = false,
                    encryptionScheme = EncryptionSchemeDto.NONE,
                    authRole = AuthRoleDto.UNENCRYPTED,
                    pageCount = pageCount,
                    permissions = allAllowedFlags(),
                    rawPermissionBits = null,
                    ownerPasswordCopy = null,
                    recoveredUserPasswordCopy = null,
                )
            }

            val enc = doc.encryption
            val scheme = mapEncryptionScheme(enc)
            if (scheme == EncryptionSchemeDto.UNSUPPORTED) {
                throw PdfBoxOperationException(
                    category = FailureCategoryDto.UNSUPPORTED_FEATURE,
                    whatHappenedKey = "errUnsupportedEncryptionScheme",
                    likelyCauseKey = "errUnsupportedEncryptionSchemeCause",
                    correctiveActionKey = "errUnsupportedEncryptionSchemeAction",
                )
            }

            val currentAp = doc.currentAccessPermission
            val role = PdfBoxGatekeeper.resolveAuthenticatedRole(doc, spec.passwordBytes)
            if (role == AuthRoleDto.UNKNOWN) {
                throw ownerRoleUnverifiableException()
            }
            val rawBits = enc?.permissions
            val flags = flagsFromAccessPermission(
                if (rawBits != null) AccessPermission(rawBits) else currentAp,
            )

            if (role != AuthRoleDto.OWNER) {
                if (outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED) {
                    throw ownerPasswordRequiredException()
                }
                if (!flags.canAssembleDocument) {
                    throw ownerPasswordRequiredException()
                }
            }

            val ownerCopy = if (role == AuthRoleDto.OWNER) spec.passwordBytes?.copyOf() else null
            val recoveredUser = if (role == AuthRoleDto.OWNER && enc != null && enc.revision in 2..4) {
                recoverLegacyUserPasswordBytes(enc, ownerCopy)
            } else {
                null
            }

            return InspectedInput(
                spec = spec,
                isEncrypted = true,
                encryptionScheme = scheme,
                authRole = role,
                pageCount = pageCount,
                permissions = flags,
                rawPermissionBits = rawBits,
                ownerPasswordCopy = ownerCopy,
                recoveredUserPasswordCopy = recoveredUser,
            )
        }
    }

    private fun resolveMergeOutputProtection(
        inspected: List<InspectedInput>,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
        outputAuthSpec: OutputProtectionSpec?,
    ): OutputProtectionSpec? {
        val encryptedInputs = inspected.filter { it.isEncrypted }
        if (encryptedInputs.isEmpty()) {
            if (outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED) {
                throw invalidInputException("errDecryptPolicyRequiresEncryptedInput")
            }
            return null
        }

        val hasMixedEncryption = encryptedInputs.size < inspected.size
        val distinctSchemes = encryptedInputs.map { it.encryptionScheme }.toSet()
        val hasExplicitChoice =
            outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED ||
                (outputAuthSpec != null && outputAuthSpec.encryptionScheme != EncryptionSchemeDto.NONE)

        if (hasMixedEncryption || distinctSchemes.size > 1) {
            val allEncryptedAreOwner = encryptedInputs.all { it.authRole == AuthRoleDto.OWNER }
            if (!allEncryptedAreOwner) {
                throw ownerPasswordRequiredException()
            }
            if (!hasExplicitChoice) {
                throw PdfBoxOperationException(
                    category = FailureCategoryDto.OWNER_PASSWORD_REQUIRED,
                    whatHappenedKey = "errMergeMixedEncryptionRequiresChoice",
                    likelyCauseKey = "errMergeMixedEncryptionRequiresChoiceCause",
                    correctiveActionKey = "errMergeMixedEncryptionRequiresChoiceAction",
                    requiresReauth = false,
                )
            }
        }

        if (outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED) {
            val allEncryptedAreOwner = encryptedInputs.all { it.authRole == AuthRoleDto.OWNER }
            if (!allEncryptedAreOwner) {
                throw ownerPasswordRequiredException()
            }
            return null
        }

        if (outputAuthSpec != null) {
            if (encryptedInputs.any { it.authRole != AuthRoleDto.OWNER }) {
                throw ownerPasswordRequiredException()
            }
            if (outputAuthSpec.encryptionScheme == EncryptionSchemeDto.NONE) {
                throw invalidInputException("errMergeMixedEncryptionRequiresChoice")
            }
            return OutputProtectionSpec(
                encryptionScheme = outputAuthSpec.encryptionScheme,
                ownerPasswordBytes = outputAuthSpec.ownerPasswordBytes?.copyOf(),
                userPasswordBytes = outputAuthSpec.userPasswordBytes?.copyOf(),
                permissionFlags = outputAuthSpec.permissionFlags,
                rawPermissionBits = outputAuthSpec.rawPermissionBits,
            )
        }

        // Uniformly encrypted inputs with PRESERVE_SOURCE and no explicit override:
        // require owner authentication on all inputs and inherit from the first input.
        if (encryptedInputs.any { it.authRole != AuthRoleDto.OWNER }) {
            throw ownerPasswordRequiredException()
        }
        val first = encryptedInputs.first()
        val isLegacyScheme = first.encryptionScheme == EncryptionSchemeDto.RC4_40 ||
            first.encryptionScheme == EncryptionSchemeDto.RC4_128 ||
            first.encryptionScheme == EncryptionSchemeDto.AES128
        val resolvedUserBytes = first.recoveredUserPasswordCopy?.copyOf() ?: run {
            if (isLegacyScheme || !canOpenWithEmptyUserPassword(first.spec.file)) {
                throw aes256UserPasswordUnrecoverableException()
            }
            ByteArray(0)
        }
        return OutputProtectionSpec(
            encryptionScheme = first.encryptionScheme,
            ownerPasswordBytes = first.ownerPasswordCopy?.copyOf(),
            userPasswordBytes = resolvedUserBytes,
            permissionFlags = first.permissions,
            rawPermissionBits = first.rawPermissionBits,
        )
    }

    fun resolveSingleSourceOutputProtection(
        srcFile: File,
        srcDoc: PDDocument,
        scheme: EncryptionSchemeDto,
        authRole: AuthRoleDto,
        passwordBytes: ByteArray?,
        outputEncryptionPolicy: OutputEncryptionPolicyDto,
        overrideSpec: OutputProtectionSpec? = null,
    ): OutputProtectionSpec? {
        if (!srcDoc.isEncrypted) {
            return null
        }
        if (authRole == AuthRoleDto.UNKNOWN) {
            throw ownerRoleUnverifiableException()
        }
        if (authRole != AuthRoleDto.OWNER) {
            throw ownerPasswordRequiredException()
        }
        if (outputEncryptionPolicy == OutputEncryptionPolicyDto.DECRYPT_OWNER_AUTHORIZED) {
            return null
        }
        val enc = srcDoc.encryption
        val rawBits = enc?.permissions
        val flags = flagsFromAccessPermission(
            if (rawBits != null) AccessPermission(rawBits) else srcDoc.currentAccessPermission,
        )

        if (overrideSpec != null) {
            return OutputProtectionSpec(
                encryptionScheme = overrideSpec.encryptionScheme,
                ownerPasswordBytes = overrideSpec.ownerPasswordBytes?.copyOf(),
                userPasswordBytes = overrideSpec.userPasswordBytes?.copyOf(),
                permissionFlags = overrideSpec.permissionFlags ?: flags,
                rawPermissionBits = overrideSpec.rawPermissionBits ?: rawBits,
            )
        }

        val ownerBytesCopy = passwordBytes?.copyOf()
        val userBytesCopy = if (enc != null) {
            recoverUserPasswordBytesIfSupported(srcFile, enc, ownerBytesCopy)
        } else {
            null
        }

        return OutputProtectionSpec(
            encryptionScheme = scheme,
            ownerPasswordBytes = ownerBytesCopy,
            userPasswordBytes = userBytesCopy,
            permissionFlags = flags,
            rawPermissionBits = rawBits,
        )
    }

    /**
     * For RC4-40, RC4-128, and AES-128 (revisions 2..4), recovers the unpadded user password
     * from `/O` using [StandardSecurityHandler.getUserPassword]. For revisions 5/6 (AES-256),
     * probes the empty user password `""` on [srcFile] and fails closed if a non-empty user
     * open password is required.
     */
    private fun recoverUserPasswordBytesIfSupported(
        srcFile: File,
        enc: PDEncryption,
        ownerPasswordUtf8: ByteArray?,
    ): ByteArray {
        val revision = enc.revision
        if (revision in 2..4) {
            return recoverLegacyUserPasswordBytes(enc, ownerPasswordUtf8)
                ?: throw aes256UserPasswordUnrecoverableException()
        }
        if (!canOpenWithEmptyUserPassword(srcFile)) {
            throw aes256UserPasswordUnrecoverableException()
        }
        return ByteArray(0)
    }

    private fun canOpenWithEmptyUserPassword(file: File): Boolean = try {
        PDDocument.load(file, "", MemoryUsageSetting.setupTempFileOnly()).use { true }
    } catch (_: InvalidPasswordException) {
        false
    } catch (_: Exception) {
        false
    }

    private fun recoverLegacyUserPasswordBytes(
        enc: PDEncryption,
        ownerPasswordUtf8: ByteArray?,
    ): ByteArray? {
        val revision = enc.revision
        if (revision !in 2..4) return null
        val ownerKey = enc.ownerKey ?: return null
        val keyLenBytes = if (enc.version == 1) 5 else (enc.length.takeIf { it > 0 } ?: 128) / 8

        var charBuf: CharBuffer? = null
        var isoBuf: ByteBuffer? = null
        var ownerIso: ByteArray? = null
        var paddedUser: ByteArray? = null
        var unpaddedIso: ByteArray? = null
        var userCharBuf: CharBuffer? = null
        var utf8Out: ByteBuffer? = null

        return try {
            ownerIso = if (ownerPasswordUtf8 != null && ownerPasswordUtf8.isNotEmpty()) {
                charBuf = Charsets.UTF_8.decode(ByteBuffer.wrap(ownerPasswordUtf8))
                val encoder = Charsets.ISO_8859_1.newEncoder()
                    .onMalformedInput(CodingErrorAction.REPLACE)
                    .onUnmappableCharacter(CodingErrorAction.REPLACE)
                isoBuf = encoder.encode(charBuf)
                ByteArray(isoBuf.remaining()).also { isoBuf.get(it) }
            } else {
                ByteArray(0)
            }

            paddedUser = StandardSecurityHandler().getUserPassword(
                ownerIso,
                ownerKey,
                revision,
                keyLenBytes,
            )
            unpaddedIso = stripStandardPdfPadding(paddedUser)
            if (unpaddedIso.isEmpty()) {
                ByteArray(0)
            } else {
                userCharBuf = Charsets.ISO_8859_1.decode(ByteBuffer.wrap(unpaddedIso))
                utf8Out = Charsets.UTF_8.encode(userCharBuf)
                ByteArray(utf8Out.remaining()).also { utf8Out.get(it) }
            }
        } catch (_: Exception) {
            null
        } finally {
            zeroize(ownerIso)
            zeroize(paddedUser)
            zeroize(unpaddedIso)
            if (charBuf != null && charBuf.hasArray()) Arrays.fill(charBuf.array(), '\u0000')
            if (userCharBuf != null && userCharBuf.hasArray()) Arrays.fill(userCharBuf.array(), '\u0000')
            if (isoBuf != null && isoBuf.hasArray()) Arrays.fill(isoBuf.array(), 0.toByte())
            if (utf8Out != null && utf8Out.hasArray()) Arrays.fill(utf8Out.array(), 0.toByte())
        }
    }

    private fun stripStandardPdfPadding(padded: ByteArray): ByteArray {
        val len = minOf(padded.size, PDF_ENCRYPT_PADDING.size)
        for (splitIdx in 0..len) {
            var matches = true
            for (j in splitIdx until len) {
                if (padded[j] != PDF_ENCRYPT_PADDING[j - splitIdx]) {
                    matches = false
                    break
                }
            }
            if (matches) {
                return padded.copyOfRange(0, splitIdx)
            }
        }
        return padded.copyOf()
    }

    private fun buildSplitParts(
        pageCount: Int,
        method: SplitMethod,
        ranges: List<IntRange>,
        intervalN: Int?,
    ): List<List<Int>> {
        return when (method) {
            SplitMethod.BY_PAGE_RANGES -> {
                if (ranges.isEmpty()) {
                    throw invalidInputException("errInvalidPageRange")
                }
                ranges.map { range ->
                    if (range.first < 1 || range.last < range.first || range.last > pageCount) {
                        throw PdfBoxOperationException(
                            category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
                            whatHappenedKey = "errInvalidPageRange",
                            likelyCauseKey = "errInvalidPageRangeCause",
                            correctiveActionKey = "errInvalidPageRangeAction",
                            messageArgs = mapOf("pageCount" to pageCount.toString()),
                        )
                    }
                    ((range.first - 1)..(range.last - 1)).toList()
                }
            }

            SplitMethod.SINGLE_PAGES -> {
                (0 until pageCount).map { listOf(it) }
            }

            SplitMethod.EVERY_N_PAGES -> {
                val n = intervalN ?: 0
                if (n < 1) {
                    throw invalidInputException("errInvalidSplitInterval")
                }
                (0 until pageCount).chunked(n)
            }
        }
    }

    private fun validateZeroBasedIndices(indices: List<Int>, pageCount: Int) {
        for (idx in indices) {
            if (idx < 0 || idx >= pageCount) {
                throw PdfBoxOperationException(
                    category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
                    whatHappenedKey = "errInvalidPageRange",
                    likelyCauseKey = "errInvalidPageRangeCause",
                    correctiveActionKey = "errInvalidPageRangeAction",
                    messageArgs = mapOf("pageCount" to pageCount.toString()),
                )
            }
        }
    }

    private fun resolveSafeChildFile(outputDir: File, rawFilename: String): File {
        if (rawFilename.isBlank() ||
            rawFilename.contains('/') ||
            rawFilename.contains('\\') ||
            rawFilename.contains('\u0000') ||
            rawFilename.contains('\u202E') ||
            rawFilename == "." ||
            rawFilename == ".." ||
            rawFilename.any { it.code < 0x20 }
        ) {
            throw invalidInputException("errInvalidOutputFilename")
        }
        val dirCanon = outputDir.canonicalFile
        val targetCanon = File(dirCanon, rawFilename).canonicalFile
        if (targetCanon.parentFile != dirCanon) {
            throw invalidInputException("errInvalidOutputFilename")
        }
        return targetCanon
    }

    private fun copyPreservedMetadataFromFirst(
        srcDoc: PDDocument,
        destDoc: PDDocument,
        cloneUtility: PDFCloneUtility,
    ) {
        val srcInfoDict = srcDoc.document.trailer.getCOSDictionary(COSName.INFO)
        if (srcInfoDict != null && srcInfoDict.size() > 0) {
            val clonedInfo = cloneUtility.cloneForNewDocument(srcInfoDict) as? COSDictionary
            if (clonedInfo != null) {
                destDoc.documentInformation = PDDocumentInformation(clonedInfo)
            }
        }
        val srcXmp = srcDoc.documentCatalog.metadata
        if (srcXmp != null) {
            srcXmp.exportXMPMetadata().use { xmpStream ->
                val xmpBytes = readBoundedBytes(xmpStream, MAX_XMP_METADATA_BYTES)
                val destXmp = PDMetadata(destDoc, ByteArrayInputStream(xmpBytes))
                destDoc.documentCatalog.setMetadata(destXmp)
            }
        }
    }

    private fun readBoundedBytes(input: InputStream, maxBytes: Int): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(16 * 1024)
        var total = 0L
        while (true) {
            val read = input.read(buf)
            if (read <= 0) break
            total += read
            if (total > maxBytes) {
                throw PdfBoxOperationException(
                    category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
                    whatHappenedKey = "errInvalidInputWhat",
                    likelyCauseKey = "errInvalidInputCause",
                    correctiveActionKey = "errInvalidInputAction",
                    sanitizedDiagnostics = "xmp_exceeds_max_bytes",
                )
            }
            out.write(buf, 0, read)
        }
        return out.toByteArray()
    }

    /**
     * Deep-clones [srcPage] into [destDoc] as a self-contained [PDPage] without walking
     * `/Parent` back into the source document's page tree.
     */
    private fun clonePageInto(
        destDoc: PDDocument,
        srcPage: PDPage,
        cloneUtility: PDFCloneUtility,
    ): PDPage {
        val srcDict = srcPage.cosObject
        val strippedCopy = COSDictionary()
        for ((key, value) in srcDict.entrySet()) {
            if (key != COSName.PARENT && key != COSName.STRUCT_PARENTS) {
                strippedCopy.setItem(key, value)
            }
        }
        if (!strippedCopy.containsKey(COSName.MEDIA_BOX) && srcPage.mediaBox != null) {
            strippedCopy.setItem(COSName.MEDIA_BOX, srcPage.mediaBox.cosArray)
        }
        if (!strippedCopy.containsKey(COSName.CROP_BOX) && srcPage.cropBox != null) {
            strippedCopy.setItem(COSName.CROP_BOX, srcPage.cropBox.cosArray)
        }
        if (!strippedCopy.containsKey(COSName.RESOURCES) && srcPage.resources != null) {
            strippedCopy.setItem(COSName.RESOURCES, srcPage.resources.cosObject)
        }
        if (!strippedCopy.containsKey(COSName.ROTATE)) {
            strippedCopy.setInt(COSName.ROTATE, srcPage.rotation)
        }

        // Temporarily detach /Parent on srcDict so annotation /P back-references never pull in
        // the source document's full /Pages tree during cloning.
        val originalParent = srcDict.getItem(COSName.PARENT)
        val clonedDict = try {
            srcDict.removeItem(COSName.PARENT)
            cloneUtility.cloneForNewDocument(strippedCopy) as COSDictionary
        } finally {
            if (originalParent != null) {
                srcDict.setItem(COSName.PARENT, originalParent)
            }
        }

        val clonedPage = PDPage(clonedDict)
        destDoc.addPage(clonedPage)
        return clonedPage
    }

    private fun stripAllMetadata(doc: PDDocument) {
        doc.documentInformation = PDDocumentInformation()
        doc.document.trailer.removeItem(COSName.INFO)

        val catalog = doc.documentCatalog
        catalog.setMetadata(null)
        for (page in doc.pages) {
            page.setMetadata(null)
        }

        visitMetadataGraph(doc) { dict, isPage ->
            dict.removeItem(COSName.METADATA)
            dict.removeItem(COSName.PIECE_INFO)
            if (isPage) {
                dict.removeItem(COSName.THUMB)
            }
            if (dict is COSStream && isDctDecodeStream(dict)) {
                stripJpegApp1FromStream(dict)
            }
            true
        }
    }

    fun verifyMetadataStripped(doc: PDDocument): Boolean {
        val infoDict = doc.document.trailer.getCOSDictionary(COSName.INFO)
        if (infoDict != null && infoDict.size() > 0) return false

        val catalog = doc.documentCatalog
        if (catalog.metadata != null) return false

        return visitMetadataGraph(doc) { dict, isPage ->
            if (dict.containsKey(COSName.METADATA) || dict.containsKey(COSName.PIECE_INFO)) {
                return@visitMetadataGraph false
            }
            if (isPage && dict.containsKey(COSName.THUMB)) {
                return@visitMetadataGraph false
            }
            if (dict is COSStream && isDctDecodeStream(dict) && hasJpegApp1Segment(dict)) {
                return@visitMetadataGraph false
            }
            true
        }
    }

    /**
     * Iterative `ArrayDeque` graph visitor shared by [stripAllMetadata] and
     * [verifyMetadataStripped]. Traverses catalog subtrees (`/AcroForm`, `/StructTreeRoot`,
     * `/Names`, `/Dests`, `/Outlines`, `/MarkInfo`, `/Pages`), pages, annotations, `/AP`
     * appearances, and all `/Resources` sub-dictionaries (`/ColorSpace`, `/ExtGState`,
     * `/Font`, `/Pattern`, `/Shading`, `/Properties`, `/XObject`) with cycle protection.
     */
    private fun visitMetadataGraph(
        doc: PDDocument,
        onDictionary: (dict: COSDictionary, isPage: Boolean) -> Boolean,
    ): Boolean {
        val visited = Collections.newSetFromMap(IdentityHashMap<COSBase, Boolean>())
        val pageDicts = Collections.newSetFromMap(IdentityHashMap<COSDictionary, Boolean>())
        val queue = ArrayDeque<COSBase>()

        fun enqueue(base: COSBase?) {
            if ((base is COSDictionary || base is COSArray) && visited.add(base)) {
                queue.addLast(base)
            }
        }

        val catalog = doc.documentCatalog
        enqueue(catalog.cosObject)
        enqueue(catalog.pages.cosObject)
        for (subtreeKey in CATALOG_SUBTREE_KEYS) {
            enqueue(catalog.cosObject.getDictionaryObject(subtreeKey))
        }
        for (page in doc.pages) {
            pageDicts.add(page.cosObject)
            enqueue(page.cosObject)
        }

        while (queue.isNotEmpty()) {
            when (val node = queue.removeFirst()) {
                is COSDictionary -> {
                    if (!onDictionary(node, node in pageDicts)) {
                        return false
                    }
                    if (node.containsKey(COSName.RESOURCES)) {
                        val res = node.getCOSDictionary(COSName.RESOURCES)
                        enqueue(res)
                        if (res != null) {
                            for (resKey in RESOURCE_METADATA_CONTAINERS) {
                                enqueue(res.getDictionaryObject(resKey))
                            }
                        }
                    }
                    for (key in node.keySet()) {
                        enqueue(node.getDictionaryObject(key))
                    }
                }

                is COSArray -> {
                    for (i in 0 until node.size()) {
                        enqueue(node.getObject(i))
                    }
                }
            }
        }
        return true
    }

    private fun isDctDecodeStream(stream: COSStream): Boolean {
        return when (val filters = stream.filters) {
            is COSName -> filters == COSName.DCT_DECODE || filters == COSName.DCT_DECODE_ABBREVIATION
            is COSArray -> {
                if (filters.size() == 0) {
                    false
                } else {
                    val last = filters.getObject(filters.size() - 1) as? COSName
                    last == COSName.DCT_DECODE || last == COSName.DCT_DECODE_ABBREVIATION
                }
            }
            else -> false
        }
    }

    private fun openDctInputStream(stream: COSStream): InputStream =
        PDStream(stream).createInputStream(
            listOf(COSName.DCT_DECODE.name, COSName.DCT_DECODE_ABBREVIATION.name),
        )

    private fun hasJpegApp1Segment(stream: COSStream): Boolean {
        return try {
            openDctInputStream(stream).use { input ->
                scanJpegInputForApp1(input)
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun scanJpegInputForApp1(input: InputStream): Boolean {
        if (input.read() != 0xFF || input.read() != 0xD8) return false
        while (true) {
            val first = input.read()
            if (first != 0xFF) return false
            var marker = input.read()
            while (marker == 0xFF) {
                marker = input.read()
            }
            if (marker == -1 || marker == 0xD9 || marker == 0xDA) return false
            if (marker == 0x00 || marker == 0x01 || marker in 0xD0..0xD8) continue

            val hi = input.read()
            val lo = input.read()
            if (hi == -1 || lo == -1) return false
            val segLen = (hi shl 8) or lo
            if (segLen < 2) return false
            if (marker == 0xE1) return true
            if (!skipFully(input, segLen - 2)) return false
        }
    }

    private fun skipFully(input: InputStream, bytesToSkip: Int): Boolean {
        var remaining = bytesToSkip
        val scratch = ByteArray(minOf(bytesToSkip, 4096))
        while (remaining > 0) {
            val n = input.read(scratch, 0, minOf(remaining, scratch.size))
            if (n <= 0) return false
            remaining -= n
        }
        return true
    }

    private fun stripJpegApp1FromStream(stream: COSStream) {
        if (!hasJpegApp1Segment(stream)) return
        val tempFile = File.createTempFile("dct_strip_", ".jpg", tempDir)
        try {
            openDctInputStream(stream).use { input ->
                tempFile.outputStream().buffered().use { out ->
                    stripJpegApp1Stream(input, out)
                }
            }
            val filters = stream.filters
            stream.createRawOutputStream().use { out ->
                tempFile.inputStream().buffered().use { it.copyTo(out) }
            }
            if (filters is COSArray && filters.size() > 1) {
                stream.setItem(COSName.FILTER, COSName.DCT_DECODE)
                val parms = stream.getDictionaryObject(COSName.DECODE_PARMS)
                if (parms is COSArray) {
                    val lastParm = if (parms.size() > 0) parms.getObject(parms.size() - 1) as? COSDictionary else null
                    if (lastParm != null) {
                        stream.setItem(COSName.DECODE_PARMS, lastParm)
                    } else {
                        stream.removeItem(COSName.DECODE_PARMS)
                    }
                }
            }
        } finally {
            tempFile.delete()
        }
    }

    private fun stripJpegApp1Stream(
        input: InputStream,
        out: java.io.OutputStream,
        maxBytes: Long = 128L * 1024L * 1024L,
    ) {
        var totalRead = 0L
        fun readByteChecked(): Int {
            val b = input.read()
            if (b >= 0) {
                totalRead++
                if (totalRead > maxBytes) {
                    throw IllegalStateException("JPEG DCT stream exceeds maximum permitted size ($maxBytes bytes)")
                }
            }
            return b
        }

        fun copyBounded(remainingBytes: Long? = null) {
            val buf = ByteArray(8192)
            var left = remainingBytes
            while (left == null || left > 0L) {
                val toRead = if (left == null) buf.size else minOf(left, buf.size.toLong()).toInt()
                val n = input.read(buf, 0, toRead)
                if (n <= 0) break
                totalRead += n
                if (totalRead > maxBytes) {
                    throw IllegalStateException("JPEG DCT stream exceeds maximum permitted size ($maxBytes bytes)")
                }
                out.write(buf, 0, n)
                if (left != null) left -= n
            }
        }

        val b0 = readByteChecked()
        val b1 = readByteChecked()
        if (b0 < 0) return
        if (b1 < 0) {
            out.write(b0)
            return
        }
        out.write(b0)
        out.write(b1)
        if (b0 != 0xFF || b1 != 0xD8) {
            copyBounded(null)
            return
        }

        while (true) {
            val next = readByteChecked()
            if (next < 0) break
            if (next != 0xFF) {
                out.write(next)
                copyBounded(null)
                break
            }
            var marker = readByteChecked()
            while (marker == 0xFF) {
                marker = readByteChecked()
            }
            if (marker < 0) {
                out.write(0xFF)
                break
            }
            if (marker == 0x00) {
                out.write(0xFF)
                out.write(0x00)
                continue
            }
            if (marker == 0xD9 || marker == 0xDA) {
                out.write(0xFF)
                out.write(marker)
                copyBounded(null)
                break
            }
            if (marker == 0x01 || marker in 0xD0..0xD8) {
                out.write(0xFF)
                out.write(marker)
                continue
            }
            val hi = readByteChecked()
            if (hi < 0) {
                out.write(0xFF)
                out.write(marker)
                break
            }
            val lo = readByteChecked()
            if (lo < 0) {
                out.write(0xFF)
                out.write(marker)
                out.write(hi)
                break
            }
            val segLen = (hi shl 8) or lo
            if (segLen < 2) {
                out.write(0xFF)
                out.write(marker)
                out.write(hi)
                out.write(lo)
                copyBounded(null)
                break
            }
            val payloadLen = (segLen - 2).toLong()
            if (marker == 0xE1) {
                // Strip APP1 (EXIF / GPS / XMP) without buffering into heap.
                val skipBuf = ByteArray(8192)
                var remaining = payloadLen
                while (remaining > 0L) {
                    val n = input.read(skipBuf, 0, minOf(remaining, skipBuf.size.toLong()).toInt())
                    if (n <= 0) break
                    totalRead += n
                    if (totalRead > maxBytes) {
                        throw IllegalStateException("JPEG DCT stream exceeds maximum permitted size ($maxBytes bytes)")
                    }
                    remaining -= n
                }
            } else {
                out.write(0xFF)
                out.write(marker)
                out.write(hi)
                out.write(lo)
                copyBounded(payloadLen)
            }
        }
    }

    private fun buildAccessPermission(spec: OutputProtectionSpec): AccessPermission {
        if (spec.rawPermissionBits != null) {
            return AccessPermission(spec.rawPermissionBits)
        }
        val flags = spec.permissionFlags ?: return AccessPermission.getOwnerAccessPermission()
        return AccessPermission().apply {
            setCanPrint(flags.canPrint)
            setCanModify(flags.canModifyContents)
            setCanExtractContent(flags.canCopyOrExtract)
            setCanModifyAnnotations(flags.canModifyAnnotations)
            setCanFillInForm(flags.canFillForms)
            setCanExtractForAccessibility(flags.canExtractForAccessibility)
            setCanAssembleDocument(flags.canAssembleDocument)
            setCanPrintFaithful(flags.canPrintHighQuality)
        }
    }

    private fun configureProtectionScheme(
        policy: StandardProtectionPolicy,
        scheme: EncryptionSchemeDto,
    ) {
        when (scheme) {
            EncryptionSchemeDto.RC4_40 -> {
                policy.encryptionKeyLength = 40
                policy.isPreferAES = false
            }

            EncryptionSchemeDto.RC4_128 -> {
                policy.encryptionKeyLength = 128
                policy.isPreferAES = false
            }

            EncryptionSchemeDto.AES128 -> {
                policy.encryptionKeyLength = 128
                policy.isPreferAES = true
            }

            EncryptionSchemeDto.AES256R5,
            EncryptionSchemeDto.AES256R6 -> {
                policy.encryptionKeyLength = 256
                policy.isPreferAES = true
            }

            EncryptionSchemeDto.NONE,
            EncryptionSchemeDto.UNSUPPORTED -> Unit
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

    private fun flagsFromAccessPermission(ap: AccessPermission): PdfPermissionFlagsDto =
        PdfPermissionFlagsDto(
            canPrint = ap.canPrint(),
            canModifyContents = ap.canModify(),
            canCopyOrExtract = ap.canExtractContent(),
            canModifyAnnotations = ap.canModifyAnnotations(),
            canFillForms = ap.canFillInForm(),
            canExtractForAccessibility = ap.canExtractForAccessibility(),
            canAssembleDocument = ap.canAssembleDocument(),
            canPrintHighQuality = ap.canPrintFaithful(),
        )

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

    fun hasAnyRestriction(flags: PdfPermissionFlagsDto): Boolean =
        !flags.canPrint ||
            !flags.canModifyContents ||
            !flags.canCopyOrExtract ||
            !flags.canModifyAnnotations ||
            !flags.canFillForms ||
            !flags.canExtractForAccessibility ||
            !flags.canAssembleDocument ||
            !flags.canPrintHighQuality

    private fun ownerPasswordRequiredException(): PdfBoxOperationException =
        PdfBoxOperationException(
            category = FailureCategoryDto.OWNER_PASSWORD_REQUIRED,
            whatHappenedKey = "errOwnerPasswordRequiredWhat",
            likelyCauseKey = "errOwnerPasswordRequiredCause",
            correctiveActionKey = "errOwnerPasswordRequiredAction",
            isRetryable = true,
            requiresReauth = true,
        )

    private fun ownerRoleUnverifiableException(): PdfBoxOperationException =
        PdfBoxOperationException(
            category = FailureCategoryDto.OWNER_ROLE_UNVERIFIABLE,
            whatHappenedKey = "errOwnerRoleUnverifiableWhat",
            likelyCauseKey = "errOwnerRoleUnverifiableCause",
            correctiveActionKey = "errOwnerRoleUnverifiableAction",
        )

    private fun aes256UserPasswordUnrecoverableException(): PdfBoxOperationException =
        PdfBoxOperationException(
            category = FailureCategoryDto.UNSUPPORTED_FEATURE,
            whatHappenedKey = "errAes256UserPasswordUnrecoverableWhat",
            likelyCauseKey = "errAes256UserPasswordUnrecoverableCause",
            correctiveActionKey = "errAes256UserPasswordUnrecoverableAction",
            sanitizedDiagnostics = "aes256_user_pw_unrecoverable",
        )

    private fun invalidInputException(whatKey: String): PdfBoxOperationException {
        val baseKey = whatKey.removeSuffix("What")
        return PdfBoxOperationException(
            category = FailureCategoryDto.INVALID_INPUT_OR_RANGE,
            whatHappenedKey = whatKey,
            likelyCauseKey = "${baseKey}Cause",
            correctiveActionKey = "${baseKey}Action",
        )
    }

    companion object {
        private const val MAX_XMP_METADATA_BYTES = 4 * 1024 * 1024
        private val RESOURCE_METADATA_CONTAINERS = listOf(
            COSName.COLORSPACE,
            COSName.EXT_G_STATE,
            COSName.FONT,
            COSName.PATTERN,
            COSName.SHADING,
            COSName.PROPERTIES,
            COSName.XOBJECT,
        )
        private val CATALOG_SUBTREE_KEYS = listOf(
            COSName.ACRO_FORM,
            COSName.STRUCT_TREE_ROOT,
            COSName.NAMES,
            COSName.DESTS,
            COSName.OUTLINES,
            COSName.MARK_INFO,
        )
        private val PDF_ENCRYPT_PADDING = byteArrayOf(
            0x28, 0xBF.toByte(), 0x4E, 0x5E, 0x4E, 0x75, 0x8A.toByte(), 0x41,
            0x64, 0x00, 0x4E, 0x56, 0xFF.toByte(), 0xFA.toByte(), 0x01, 0x08,
            0x2E, 0x2E, 0x00, 0xB6.toByte(), 0xD0.toByte(), 0x68, 0x3E, 0x80.toByte(),
            0x2F, 0x0C, 0xA9.toByte(), 0xFE.toByte(), 0x64, 0x53, 0x69, 0x7A,
        )

        private fun zeroize(bytes: ByteArray?) {
            if (bytes != null) {
                Arrays.fill(bytes, 0.toByte())
            }
        }
    }
}
