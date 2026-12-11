import 'package:pigeon/pigeon.dart';

/// Pigeon v1.0.0 host/flutter bridge schema for Offline PDF Toolbox.
///
/// Enforces ADR-001, ADR-002, ADR-003, ADR-004, and Appendix B boundaries:
/// - No raw passwords in [OperationRequestDto] or [JobRecoveryMetadataDto].
/// - Passwords are passed exclusively via transient [OperationCredentialsDto]
///   byte arrays that native Kotlin zeroizes in `finally` blocks.
/// - No raw RGBA bitmaps or large streams cross Binder/Pigeon; thumbnails write
///   to bounded staging/cache paths or Flutter textures.
@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/src/bridge/pdf_engine_api.g.dart',
    dartOptions: DartOptions(),
    kotlinOut:
        'android/app/src/main/kotlin/com/offlinepdftoolbox/bridge/PdfEngineApi.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.offlinepdftoolbox.bridge'),
  ),
)
enum OperationTypeDto {
  inspect,
  merge,
  split,
  organize,
  imagesToPdf,
  pdfToImages,
  compress,
}

enum AuthRoleDto {
  unencrypted,
  none,
  user,
  owner,
  unknown,
}

enum EncryptionSchemeDto {
  none,
  rc4_40,
  rc4_128,
  aes128,
  aes256R5,
  aes256R6,
  unsupported,
}

enum JobStatusDto {
  awaitingAuth,
  queued,
  running,
  cancelling,
  completed,
  failed,
  cancelled,
  interrupted,
}

enum ProgressPhaseDto {
  validatingInputs,
  authenticating,
  stagingInputs,
  processingPages,
  compressing,
  encodingImages,
  rewritingMetadata,
  reencryptingOutput,
  finalizingOutput,
}

enum ProgressUnitDto {
  pages,
  images,
  bytes,
  steps,
}

enum FailureCategoryDto {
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

enum MetadataPolicyDto {
  preserve,
  remove,
}

enum OutputEncryptionPolicyDto {
  preserveSource,
  decryptOwnerAuthorized,
}

class PdfPermissionFlagsDto {
  PdfPermissionFlagsDto({
    required this.canPrint,
    required this.canModifyContents,
    required this.canCopyOrExtract,
    required this.canModifyAnnotations,
    required this.canFillForms,
    required this.canExtractForAccessibility,
    required this.canAssembleDocument,
    required this.canPrintHighQuality,
  });

  bool canPrint;
  bool canModifyContents;
  bool canCopyOrExtract;
  bool canModifyAnnotations;
  bool canFillForms;
  bool canExtractForAccessibility;
  bool canAssembleDocument;
  bool canPrintHighQuality;
}

class PdfInspectionResultDto {
  PdfInspectionResultDto({
    required this.isEncrypted,
    required this.encryptionScheme,
    required this.authRole,
    required this.pageCount,
    required this.permissions,
    required this.stagedPath,
    required this.inputSha256,
  });

  bool isEncrypted;
  EncryptionSchemeDto encryptionScheme;
  AuthRoleDto authRole;
  int pageCount;
  PdfPermissionFlagsDto? permissions;
  String stagedPath;
  String inputSha256;
}

/// Secret-free input descriptor resolved by StorageProvider / TemporaryFileManager.
class InputSourceDto {
  InputSourceDto({
    required this.inputId,
    required this.contentUri,
    required this.displayName,
    required this.mimeType,
    required this.sizeBytes,
  });

  String inputId;
  String contentUri;
  String displayName;
  String mimeType;
  int sizeBytes;
}

/// Transient credential carrier. Native adapters MUST zeroize every byte array
/// immediately after authentication / re-encryption inside `finally`.
class OperationCredentialsDto {
  OperationCredentialsDto({required this.passwordsByInputId});

  Map<String, Uint8List> passwordsByInputId;
}

class OperationRequestDto {
  OperationRequestDto({
    required this.jobId,
    required this.operationType,
    required this.inputs,
    required this.metadataPolicy,
    required this.outputEncryptionPolicy,
    required this.requiredAuthRole,
    required this.paramsJson,
    required this.namingPattern,
  });

  String jobId;
  OperationTypeDto operationType;
  List<InputSourceDto> inputs;
  MetadataPolicyDto metadataPolicy;
  OutputEncryptionPolicyDto outputEncryptionPolicy;
  AuthRoleDto requiredAuthRole;
  String paramsJson;
  String namingPattern;
}

class ProgressEventDto {
  ProgressEventDto({
    required this.jobId,
    required this.sequence,
    required this.emittedAtEpochMs,
    required this.phase,
    required this.isIndeterminate,
    required this.fraction,
    required this.completedUnits,
    required this.totalUnits,
    required this.unit,
    required this.elapsedMs,
    this.estimatedRemainingMs,
    required this.isEtaEstimated,
    this.speedUnitsPerSec,
  });

  String jobId;
  int sequence;
  int emittedAtEpochMs;
  ProgressPhaseDto phase;
  bool isIndeterminate;
  double fraction;
  int completedUnits;
  int totalUnits;
  ProgressUnitDto unit;
  int elapsedMs;
  int? estimatedRemainingMs;
  bool isEtaEstimated;
  double? speedUnitsPerSec;
}

class OutputArtifactDto {
  OutputArtifactDto({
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

  String stagedPath;
  String filename;
  String mimeType;
  int sizeBytes;
  int? pageCount;
  int? imageWidthPx;
  int? imageHeightPx;
  bool remainsPdfEncrypted;
  bool originatedFromEncryptedInput;
}

class OperationResultDto {
  OperationResultDto({
    required this.jobId,
    required this.engineId,
    required this.engineVersion,
    required this.artifacts,
    this.originalTotalBytes,
    this.compressedTotalBytes,
    required this.metadataPolicyApplied,
    required this.metadataSanitizationVerified,
    required this.durationMs,
    required this.warningKeys,
  });

  String jobId;
  String engineId;
  String engineVersion;
  List<OutputArtifactDto> artifacts;
  int? originalTotalBytes;
  int? compressedTotalBytes;
  MetadataPolicyDto metadataPolicyApplied;
  bool metadataSanitizationVerified;
  int durationMs;
  List<String> warningKeys;
}

class OperationFailureDto {
  OperationFailureDto({
    required this.category,
    required this.whatHappenedKey,
    required this.likelyCauseKey,
    required this.correctiveActionKey,
    required this.messageArgs,
    required this.isRetryable,
    required this.requiresReauth,
    required this.sanitizedDiagnostics,
  });

  FailureCategoryDto category;
  String whatHappenedKey;
  String likelyCauseKey;
  String correctiveActionKey;
  Map<String, String> messageArgs;
  bool isRetryable;
  bool requiresReauth;
  String sanitizedDiagnostics;
}

class ThumbnailResultDto {
  ThumbnailResultDto({
    required this.filePath,
    required this.widthPx,
    required this.heightPx,
  });

  String filePath;
  int widthPx;
  int heightPx;
}

class JobRecoveryMetadataDto {
  JobRecoveryMetadataDto({
    required this.jobId,
    required this.operationType,
    required this.request,
    required this.status,
    required this.createdAtEpochMs,
    this.interruptedAtEpochMs,
    required this.requiresReauthOnRestart,
  });

  String jobId;
  OperationTypeDto operationType;
  OperationRequestDto request;
  JobStatusDto status;
  int createdAtEpochMs;
  int? interruptedAtEpochMs;
  bool requiresReauthOnRestart;
}

@HostApi()
abstract class PdfGatekeeperHostApi {
  @async
  PdfInspectionResultDto inspectAndAuthenticate(
    String contentUri,
    Uint8List? passwordBytes,
  );

  @async
  String openSession(String contentUri, Uint8List? passwordBytes);

  @async
  void closeSession(String sessionId);

  @async
  ThumbnailResultDto renderThumbnailToFile(
    String sessionId,
    int pageIndex,
    int maxEdgePx,
  );
}

@HostApi()
abstract class BackgroundJobHostApi {
  @async
  void enqueueJob(
    OperationRequestDto request,
    OperationCredentialsDto? credentials,
  );

  @async
  void cancelJob(String jobId);

  @async
  void commitStagingToSaf(String jobId, String destinationTreeOrFileUri);

  @async
  void discardStaging(String jobId);

  @async
  List<JobRecoveryMetadataDto> getRecoveryRecords();
}

@FlutterApi()
abstract class JobEventsFlutterApi {
  void onProgress(ProgressEventDto event);
  void onCompleted(OperationResultDto result);
  void onFailed(String jobId, OperationFailureDto failure);
  void onJobStatusChanged(String jobId, JobStatusDto status);
}
