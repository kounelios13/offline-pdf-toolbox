import 'dart:typed_data';

import 'package:offline_pdf_toolbox/src/domain/security/pdf_security_policy.dart';

enum OperationType {
  inspect,
  merge,
  split,
  organize,
  imagesToPdf,
  pdfToImages,
  compress,
}

enum MetadataPolicy {
  preserve,
  remove,
}

enum OutputEncryptionPolicy {
  preserveSource,
  decryptOwnerAuthorized,
}

enum SplitMethod {
  byPageRanges,
  singlePages,
  everyNPages,
}

enum MultiFilePackaging {
  zipArchive,
  safDirectory,
}

enum CompressionMode {
  lossless,
  lossy,
}

enum QualityPreset {
  low,
  medium,
  high,
  custom,
}

enum ImageOutputFormat {
  jpeg,
  png,
  webp,
}

/// Transient credential carrier (Section 7 / ADR-002).
///
/// Passwords never live inside [OperationRequest] or persisted
/// `JobRecoveryMetadata`. Call [zeroize] in `finally` blocks immediately after
/// authentication or output re-encryption.
class OperationCredentials {
  OperationCredentials(Map<String, Uint8List> passwordsByInputId)
      : _passwordsByInputId = Map.unmodifiable({
          for (final entry in passwordsByInputId.entries)
            entry.key: Uint8List.fromList(entry.value),
        });

  final Map<String, Uint8List> _passwordsByInputId;
  bool _isZeroized = false;

  bool get isZeroized => _isZeroized;

  Uint8List? passwordFor(String inputId) {
    if (_isZeroized) {
      throw StateError('OperationCredentials accessed after zeroize()');
    }
    return _passwordsByInputId[inputId];
  }

  Iterable<String> get inputIds => _passwordsByInputId.keys;

  void zeroize() {
    for (final buffer in _passwordsByInputId.values) {
      buffer.fillRange(0, buffer.length, 0);
    }
    _isZeroized = true;
  }
}

/// Secret-free reference to an input picked via Android SAF (`content://`).
class InputReference {
  const InputReference({
    required this.inputId,
    required this.contentUri,
    required this.displayName,
    required this.mimeType,
    required this.sizeBytes,
  });

  final String inputId;
  final String contentUri;
  final String displayName;
  final String mimeType;
  final int sizeBytes;
}

sealed class OutputDestination {
  const OutputDestination();
}

/// Two-Phase Post-Save Phase 1: write into protected `filesDir/job_staging/<jobId>/`.
final class StagingOutputDestination extends OutputDestination {
  const StagingOutputDestination();
}

final class SafFileOutputDestination extends OutputDestination {
  const SafFileOutputDestination(this.treeOrFileUri);

  final String treeOrFileUri;
}

final class SafDirectoryOutputDestination extends OutputDestination {
  const SafDirectoryOutputDestination(this.treeUri);

  final String treeUri;
}

sealed class OperationParams {
  const OperationParams();
}

final class MergeParams extends OperationParams {
  const MergeParams({
    required this.advancedPageSelection,
    this.selectedPagesByInput = const {},
    this.explicitMixedOutputChoice = false,
  });

  final bool advancedPageSelection;
  final Map<String, List<int>> selectedPagesByInput;
  final bool explicitMixedOutputChoice;
}

final class SplitParams extends OperationParams {
  const SplitParams({
    required this.method,
    this.pageRanges = const [],
    this.intervalN,
    this.packaging = MultiFilePackaging.zipArchive,
  });

  final SplitMethod method;
  final List<({int startPage1Based, int endPage1Based})> pageRanges;
  final int? intervalN;
  final MultiFilePackaging packaging;
}

final class OrganizePageSpec {
  const OrganizePageSpec({
    required this.sourcePageIndex0Based,
    required this.rotationDeltaDegrees,
  });

  final int sourcePageIndex0Based;
  final int rotationDeltaDegrees;
}

final class OrganizeParams extends OperationParams {
  const OrganizeParams({
    required this.pages,
    required this.extractOnly,
  });

  final List<OrganizePageSpec> pages;
  final bool extractOnly;
}

final class ImagesToPdfParams extends OperationParams {
  const ImagesToPdfParams({
    required this.preset,
    this.customDpi,
    this.customQuality,
  });

  final QualityPreset preset;
  final int? customDpi;
  final int? customQuality;
}

final class PdfToImagesParams extends OperationParams {
  const PdfToImagesParams({
    required this.format,
    required this.preset,
    required this.packaging,
    this.customDpi,
    this.customQuality,
  });

  final ImageOutputFormat format;
  final QualityPreset preset;
  final MultiFilePackaging packaging;
  final int? customDpi;
  final int? customQuality;
}

final class CompressParams extends OperationParams {
  const CompressParams({
    required this.mode,
    required this.preset,
    this.targetSizeBytes,
  });

  final CompressionMode mode;
  final QualityPreset preset;
  final int? targetSizeBytes;
}

/// Secret-free operation request (Appendix B).
class OperationRequest {
  const OperationRequest({
    required this.jobId,
    required this.operationType,
    required this.inputs,
    required this.params,
    required this.metadataPolicy,
    required this.outputEncryptionPolicy,
    required this.outputDestination,
    required this.namingPattern,
    required this.requiredAuthRole,
  });

  final String jobId;
  final OperationType operationType;
  final List<InputReference> inputs;
  final OperationParams params;
  final MetadataPolicy metadataPolicy;
  final OutputEncryptionPolicy outputEncryptionPolicy;
  final OutputDestination outputDestination;
  final String namingPattern;
  final AuthRole requiredAuthRole;
}

class OutputArtifact {
  const OutputArtifact({
    required this.stagedPath,
    required this.filename,
    required this.mimeType,
    required this.sizeBytes,
    this.pageCount,
    this.imageWidthPx,
    this.imageHeightPx,
    required this.remainsPdfEncrypted,
    required this.originatedFromEncryptedInput,
  });

  final String stagedPath;
  final String filename;
  final String mimeType;
  final int sizeBytes;
  final int? pageCount;
  final int? imageWidthPx;
  final int? imageHeightPx;
  final bool remainsPdfEncrypted;
  final bool originatedFromEncryptedInput;

  /// ADR-004 risk-tiered retention: unencrypted derivatives of encrypted PDFs
  /// must be purged at session end rather than retained for 24 hours.
  bool get purgeAtSessionEnd =>
      originatedFromEncryptedInput && !remainsPdfEncrypted;
}

class CompressionStats {
  const CompressionStats({
    required this.originalBytes,
    required this.outputBytes,
  });

  final int originalBytes;
  final int outputBytes;

  double get ratio => originalBytes <= 0 ? 1.0 : outputBytes / originalBytes;

  bool get isNonReduction => outputBytes >= originalBytes;
}

/// Canonical result model (Appendix B, v1-contract-sync).
class OperationResult {
  const OperationResult({
    required this.jobId,
    required this.engineId,
    required this.engineVersion,
    required this.artifacts,
    this.compressionStats,
    required this.metadataPolicyApplied,
    required this.metadataSanitizationVerified,
    required this.duration,
    this.warningKeys = const [],
  });

  final String jobId;
  final String engineId;
  final String engineVersion;
  final List<OutputArtifact> artifacts;
  final CompressionStats? compressionStats;
  final MetadataPolicy metadataPolicyApplied;
  final bool metadataSanitizationVerified;
  final Duration duration;
  final List<String> warningKeys;
}

enum FailureCategory {
  invalidPassword,
  ownerPasswordRequired,
  ownerRoleUnverifiable,
  uriAccessDeniedOrExpired,
  invalidInputOrRange,
  unsupportedFeature,
  insufficientStorage,
  outOfMemory,
  backgroundExecutionRestricted,
  cancelled,
  internalError,
}

/// Canonical failure model (Appendix B, ADR-007).
///
/// Carries typed enum categories + localization keys/args rather than
/// hardcoded adapter English prose. [diagnosticDetails] must remain free of
/// passwords, SAF URIs, and user filenames.
class OperationFailure implements Exception {
  const OperationFailure({
    required this.category,
    required this.whatHappenedKey,
    required this.likelyCauseKey,
    required this.correctiveActionKey,
    this.messageArgs = const {},
    required this.isRetryable,
    required this.requiresReauth,
    this.diagnosticDetails = '',
  });

  final FailureCategory category;
  final String whatHappenedKey;
  final String likelyCauseKey;
  final String correctiveActionKey;
  final Map<String, String> messageArgs;
  final bool isRetryable;
  final bool requiresReauth;
  final String diagnosticDetails;
}
