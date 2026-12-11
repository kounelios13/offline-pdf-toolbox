import 'dart:convert';
import 'dart:typed_data';

import 'package:offline_pdf_toolbox/src/bridge/pdf_engine_api.g.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

/// Pure bidirectional conversions between v1.0.0 domain models and Pigeon DTOs.
///
/// Enforces ADR-001, ADR-002, and ADR-007 boundaries:
/// - [OperationRequestDto.paramsJson] serializes only explicit operation
///   parameters and never carries passwords, credentials, or secret tokens.
/// - [OperationCredentialsDto] carries transient byte copies that callers must
///   zeroize via [zeroizeCredentialsDto] inside `finally` blocks.
abstract final class PigeonDtoMapper {
  // ---------------------------------------------------------------------------
  // Enum conversions
  // ---------------------------------------------------------------------------

  static OperationTypeDto operationTypeToDto(OperationType value) =>
      switch (value) {
        OperationType.inspect => OperationTypeDto.inspect,
        OperationType.merge => OperationTypeDto.merge,
        OperationType.split => OperationTypeDto.split,
        OperationType.organize => OperationTypeDto.organize,
        OperationType.imagesToPdf => OperationTypeDto.imagesToPdf,
        OperationType.pdfToImages => OperationTypeDto.pdfToImages,
        OperationType.compress => OperationTypeDto.compress,
      };

  static OperationType operationTypeFromDto(OperationTypeDto dto) =>
      switch (dto) {
        OperationTypeDto.inspect => OperationType.inspect,
        OperationTypeDto.merge => OperationType.merge,
        OperationTypeDto.split => OperationType.split,
        OperationTypeDto.organize => OperationType.organize,
        OperationTypeDto.imagesToPdf => OperationType.imagesToPdf,
        OperationTypeDto.pdfToImages => OperationType.pdfToImages,
        OperationTypeDto.compress => OperationType.compress,
      };

  static AuthRoleDto authRoleToDto(AuthRole value) => switch (value) {
        AuthRole.unencrypted => AuthRoleDto.unencrypted,
        AuthRole.none => AuthRoleDto.none,
        AuthRole.user => AuthRoleDto.user,
        AuthRole.owner => AuthRoleDto.owner,
        AuthRole.unknown => AuthRoleDto.unknown,
      };

  static AuthRole authRoleFromDto(AuthRoleDto dto) => switch (dto) {
        AuthRoleDto.unencrypted => AuthRole.unencrypted,
        AuthRoleDto.none => AuthRole.none,
        AuthRoleDto.user => AuthRole.user,
        AuthRoleDto.owner => AuthRole.owner,
        AuthRoleDto.unknown => AuthRole.unknown,
      };

  static EncryptionSchemeDto encryptionSchemeToDto(EncryptionScheme value) =>
      switch (value) {
        EncryptionScheme.none => EncryptionSchemeDto.none,
        EncryptionScheme.rc4_40 => EncryptionSchemeDto.rc4_40,
        EncryptionScheme.rc4_128 => EncryptionSchemeDto.rc4_128,
        EncryptionScheme.aes128 => EncryptionSchemeDto.aes128,
        EncryptionScheme.aes256R5 => EncryptionSchemeDto.aes256R5,
        EncryptionScheme.aes256R6 => EncryptionSchemeDto.aes256R6,
        EncryptionScheme.unsupported => EncryptionSchemeDto.unsupported,
      };

  static EncryptionScheme encryptionSchemeFromDto(EncryptionSchemeDto dto) =>
      switch (dto) {
        EncryptionSchemeDto.none => EncryptionScheme.none,
        EncryptionSchemeDto.rc4_40 => EncryptionScheme.rc4_40,
        EncryptionSchemeDto.rc4_128 => EncryptionScheme.rc4_128,
        EncryptionSchemeDto.aes128 => EncryptionScheme.aes128,
        EncryptionSchemeDto.aes256R5 => EncryptionScheme.aes256R5,
        EncryptionSchemeDto.aes256R6 => EncryptionScheme.aes256R6,
        EncryptionSchemeDto.unsupported => EncryptionScheme.unsupported,
      };

  static JobStatusDto jobStatusToDto(JobStatus value) => switch (value) {
        JobStatus.awaitingAuth => JobStatusDto.awaitingAuth,
        JobStatus.queued => JobStatusDto.queued,
        JobStatus.running => JobStatusDto.running,
        JobStatus.cancelling => JobStatusDto.cancelling,
        JobStatus.completed => JobStatusDto.completed,
        JobStatus.failed => JobStatusDto.failed,
        JobStatus.cancelled => JobStatusDto.cancelled,
        JobStatus.interrupted => JobStatusDto.interrupted,
      };

  static JobStatus jobStatusFromDto(JobStatusDto dto) => switch (dto) {
        JobStatusDto.awaitingAuth => JobStatus.awaitingAuth,
        JobStatusDto.queued => JobStatus.queued,
        JobStatusDto.running => JobStatus.running,
        JobStatusDto.cancelling => JobStatus.cancelling,
        JobStatusDto.completed => JobStatus.completed,
        JobStatusDto.failed => JobStatus.failed,
        JobStatusDto.cancelled => JobStatus.cancelled,
        JobStatusDto.interrupted => JobStatus.interrupted,
      };

  static ProgressPhaseDto progressPhaseToDto(ProgressPhase value) =>
      switch (value) {
        ProgressPhase.validatingInputs => ProgressPhaseDto.validatingInputs,
        ProgressPhase.authenticating => ProgressPhaseDto.authenticating,
        ProgressPhase.stagingInputs => ProgressPhaseDto.stagingInputs,
        ProgressPhase.processingPages => ProgressPhaseDto.processingPages,
        ProgressPhase.compressing => ProgressPhaseDto.compressing,
        ProgressPhase.encodingImages => ProgressPhaseDto.encodingImages,
        ProgressPhase.rewritingMetadata => ProgressPhaseDto.rewritingMetadata,
        ProgressPhase.reencryptingOutput => ProgressPhaseDto.reencryptingOutput,
        ProgressPhase.finalizingOutput => ProgressPhaseDto.finalizingOutput,
      };

  static ProgressPhase progressPhaseFromDto(ProgressPhaseDto dto) =>
      switch (dto) {
        ProgressPhaseDto.validatingInputs => ProgressPhase.validatingInputs,
        ProgressPhaseDto.authenticating => ProgressPhase.authenticating,
        ProgressPhaseDto.stagingInputs => ProgressPhase.stagingInputs,
        ProgressPhaseDto.processingPages => ProgressPhase.processingPages,
        ProgressPhaseDto.compressing => ProgressPhase.compressing,
        ProgressPhaseDto.encodingImages => ProgressPhase.encodingImages,
        ProgressPhaseDto.rewritingMetadata => ProgressPhase.rewritingMetadata,
        ProgressPhaseDto.reencryptingOutput => ProgressPhase.reencryptingOutput,
        ProgressPhaseDto.finalizingOutput => ProgressPhase.finalizingOutput,
      };

  static ProgressUnitDto progressUnitToDto(ProgressUnit value) =>
      switch (value) {
        ProgressUnit.pages => ProgressUnitDto.pages,
        ProgressUnit.images => ProgressUnitDto.images,
        ProgressUnit.bytes => ProgressUnitDto.bytes,
        ProgressUnit.steps => ProgressUnitDto.steps,
      };

  static ProgressUnit progressUnitFromDto(ProgressUnitDto dto) => switch (dto) {
        ProgressUnitDto.pages => ProgressUnit.pages,
        ProgressUnitDto.images => ProgressUnit.images,
        ProgressUnitDto.bytes => ProgressUnit.bytes,
        ProgressUnitDto.steps => ProgressUnit.steps,
      };

  static FailureCategoryDto failureCategoryToDto(FailureCategory value) =>
      switch (value) {
        FailureCategory.invalidPassword => FailureCategoryDto.invalidPassword,
        FailureCategory.ownerPasswordRequired =>
          FailureCategoryDto.ownerPasswordRequired,
        FailureCategory.ownerRoleUnverifiable =>
          FailureCategoryDto.ownerRoleUnverifiable,
        FailureCategory.uriAccessDeniedOrExpired =>
          FailureCategoryDto.uriAccessDeniedOrExpired,
        FailureCategory.invalidInputOrRange =>
          FailureCategoryDto.invalidInputOrRange,
        FailureCategory.unsupportedFeature =>
          FailureCategoryDto.unsupportedFeature,
        FailureCategory.insufficientStorage =>
          FailureCategoryDto.insufficientStorage,
        FailureCategory.outOfMemory => FailureCategoryDto.outOfMemory,
        FailureCategory.backgroundExecutionRestricted =>
          FailureCategoryDto.backgroundExecutionRestricted,
        FailureCategory.cancelled => FailureCategoryDto.cancelled,
        FailureCategory.internalError => FailureCategoryDto.internalError,
      };

  static FailureCategory failureCategoryFromDto(FailureCategoryDto dto) =>
      switch (dto) {
        FailureCategoryDto.invalidPassword => FailureCategory.invalidPassword,
        FailureCategoryDto.ownerPasswordRequired =>
          FailureCategory.ownerPasswordRequired,
        FailureCategoryDto.ownerRoleUnverifiable =>
          FailureCategory.ownerRoleUnverifiable,
        FailureCategoryDto.uriAccessDeniedOrExpired =>
          FailureCategory.uriAccessDeniedOrExpired,
        FailureCategoryDto.invalidInputOrRange =>
          FailureCategory.invalidInputOrRange,
        FailureCategoryDto.unsupportedFeature =>
          FailureCategory.unsupportedFeature,
        FailureCategoryDto.insufficientStorage =>
          FailureCategory.insufficientStorage,
        FailureCategoryDto.outOfMemory => FailureCategory.outOfMemory,
        FailureCategoryDto.backgroundExecutionRestricted =>
          FailureCategory.backgroundExecutionRestricted,
        FailureCategoryDto.cancelled => FailureCategory.cancelled,
        FailureCategoryDto.internalError => FailureCategory.internalError,
      };

  static MetadataPolicyDto metadataPolicyToDto(MetadataPolicy value) =>
      switch (value) {
        MetadataPolicy.preserve => MetadataPolicyDto.preserve,
        MetadataPolicy.remove => MetadataPolicyDto.remove,
      };

  static MetadataPolicy metadataPolicyFromDto(MetadataPolicyDto dto) =>
      switch (dto) {
        MetadataPolicyDto.preserve => MetadataPolicy.preserve,
        MetadataPolicyDto.remove => MetadataPolicy.remove,
      };

  static OutputEncryptionPolicyDto outputEncryptionPolicyToDto(
    OutputEncryptionPolicy value,
  ) =>
      switch (value) {
        OutputEncryptionPolicy.preserveSource =>
          OutputEncryptionPolicyDto.preserveSource,
        OutputEncryptionPolicy.decryptOwnerAuthorized =>
          OutputEncryptionPolicyDto.decryptOwnerAuthorized,
      };

  static OutputEncryptionPolicy outputEncryptionPolicyFromDto(
    OutputEncryptionPolicyDto dto,
  ) =>
      switch (dto) {
        OutputEncryptionPolicyDto.preserveSource =>
          OutputEncryptionPolicy.preserveSource,
        OutputEncryptionPolicyDto.decryptOwnerAuthorized =>
          OutputEncryptionPolicy.decryptOwnerAuthorized,
      };

  // ---------------------------------------------------------------------------
  // Permissions & Inspection
  // ---------------------------------------------------------------------------

  static PdfPermissionFlagsDto permissionsToDto(PdfPermissions permissions) {
    return PdfPermissionFlagsDto(
      canPrint: permissions.canPrint,
      canModifyContents: permissions.canModifyContents,
      canCopyOrExtract: permissions.canCopyOrExtract,
      canModifyAnnotations: permissions.canModifyAnnotations,
      canFillForms: permissions.canFillForms,
      canExtractForAccessibility: permissions.canExtractForAccessibility,
      canAssembleDocument: permissions.canAssembleDocument,
      canPrintHighQuality: permissions.canPrintHighQuality,
    );
  }

  static PdfPermissions permissionsFromDto(PdfPermissionFlagsDto dto) {
    return PdfPermissions(
      canPrint: dto.canPrint,
      canModifyContents: dto.canModifyContents,
      canCopyOrExtract: dto.canCopyOrExtract,
      canModifyAnnotations: dto.canModifyAnnotations,
      canFillForms: dto.canFillForms,
      canExtractForAccessibility: dto.canExtractForAccessibility,
      canAssembleDocument: dto.canAssembleDocument,
      canPrintHighQuality: dto.canPrintHighQuality,
    );
  }

  static PdfInspectionResultDto inspectionToDto(
    PdfInspectionResult result, {
    String stagedPath = '',
    String inputSha256 = '',
  }) {
    return PdfInspectionResultDto(
      isEncrypted: result.isEncrypted,
      encryptionScheme: encryptionSchemeToDto(result.encryptionScheme),
      authRole: authRoleToDto(result.authRole),
      pageCount: result.pageCount,
      permissions: permissionsToDto(result.permissions),
      stagedPath: stagedPath,
      inputSha256: inputSha256,
    );
  }

  /// Converts a Pigeon inspection DTO to domain [PdfInspectionResult].
  ///
  /// Fails closed to [PdfPermissions.allRestricted] when [dto.permissions] is
  /// absent.
  static PdfInspectionResult inspectionFromDto(PdfInspectionResultDto dto) {
    final permsDto = dto.permissions;
    return PdfInspectionResult(
      isEncrypted: dto.isEncrypted,
      encryptionScheme: encryptionSchemeFromDto(dto.encryptionScheme),
      authRole: authRoleFromDto(dto.authRole),
      pageCount: dto.pageCount,
      permissions: permsDto != null
          ? permissionsFromDto(permsDto)
          : const PdfPermissions.allRestricted(),
    );
  }

  // ---------------------------------------------------------------------------
  // Inputs & Credentials
  // ---------------------------------------------------------------------------

  static InputSourceDto inputReferenceToDto(InputReference input) {
    return InputSourceDto(
      inputId: input.inputId,
      contentUri: input.contentUri,
      displayName: input.displayName,
      mimeType: input.mimeType,
      sizeBytes: input.sizeBytes,
    );
  }

  static InputReference inputReferenceFromDto(InputSourceDto dto) {
    return InputReference(
      inputId: dto.inputId,
      contentUri: dto.contentUri,
      displayName: dto.displayName,
      mimeType: dto.mimeType,
      sizeBytes: dto.sizeBytes,
    );
  }

  /// Copies password buffers into a transient [OperationCredentialsDto].
  ///
  /// Callers MUST invoke [zeroizeCredentialsDto] in a `finally` block.
  static OperationCredentialsDto credentialsToDto(
    OperationCredentials credentials,
  ) {
    final map = <String, Uint8List>{};
    for (final inputId in credentials.inputIds) {
      final pw = credentials.passwordFor(inputId);
      if (pw != null) {
        map[inputId] = Uint8List.fromList(pw);
      }
    }
    return OperationCredentialsDto(passwordsByInputId: map);
  }

  static OperationCredentials credentialsFromDto(
    OperationCredentialsDto dto,
  ) {
    return OperationCredentials(dto.passwordsByInputId);
  }

  static void zeroizeCredentialsDto(OperationCredentialsDto dto) {
    for (final buffer in dto.passwordsByInputId.values) {
      buffer.fillRange(0, buffer.length, 0);
    }
  }

  // ---------------------------------------------------------------------------
  // OperationParams JSON serialization (secret-free)
  // ---------------------------------------------------------------------------

  static String encodeParamsJson(OperationParams params) {
    final Map<String, Object?> payload = switch (params) {
      MergeParams() => <String, Object?>{
          'type': 'merge',
          'advancedPageSelection': params.advancedPageSelection,
          'selectedPagesByInput': <String, List<int>>{
            for (final entry in params.selectedPagesByInput.entries)
              entry.key: List<int>.from(entry.value),
          },
          'explicitMixedOutputChoice': params.explicitMixedOutputChoice,
        },
      SplitParams() => <String, Object?>{
          'type': 'split',
          'method': params.method.name,
          'pageRanges': <Map<String, int>>[
            for (final range in params.pageRanges)
              <String, int>{
                'startPage1Based': range.startPage1Based,
                'endPage1Based': range.endPage1Based,
              },
          ],
          'intervalN': params.intervalN,
          'packaging': params.packaging.name,
        },
      OrganizeParams() => <String, Object?>{
          'type': 'organize',
          'pages': <Map<String, int>>[
            for (final page in params.pages)
              <String, int>{
                'sourcePageIndex0Based': page.sourcePageIndex0Based,
                'rotationDeltaDegrees': page.rotationDeltaDegrees,
              },
          ],
          'extractOnly': params.extractOnly,
        },
      ImagesToPdfParams() => <String, Object?>{
          'type': 'imagesToPdf',
          'preset': params.preset.name,
          'customDpi': params.customDpi,
          'customQuality': params.customQuality,
        },
      PdfToImagesParams() => <String, Object?>{
          'type': 'pdfToImages',
          'format': params.format.name,
          'preset': params.preset.name,
          'packaging': params.packaging.name,
          'customDpi': params.customDpi,
          'customQuality': params.customQuality,
        },
      CompressParams() => <String, Object?>{
          'type': 'compress',
          'mode': params.mode.name,
          'preset': params.preset.name,
          'targetSizeBytes': params.targetSizeBytes,
        },
    };
    return jsonEncode(payload);
  }

  static OperationParams decodeParamsJson(
    String paramsJson, {
    OperationType? expectedType,
  }) {
    final decoded = jsonDecode(paramsJson);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('paramsJson must decode to a JSON object');
    }

    final rawType = decoded['type'];
    if (rawType != null && rawType is! String) {
      throw const FormatException('paramsJson.type must be a string');
    }
    final typeName = (rawType as String?) ?? expectedType?.name;
    if (typeName == null) {
      throw const FormatException('Missing operation params type');
    }
    if (expectedType != null && typeName != expectedType.name) {
      throw FormatException(
        'Mismatched operation params type: $typeName != ${expectedType.name}',
      );
    }

    return switch (typeName) {
      'merge' => _decodeMergeParams(decoded),
      'split' => _decodeSplitParams(decoded),
      'organize' => _decodeOrganizeParams(decoded),
      'imagesToPdf' => _decodeImagesToPdfParams(decoded),
      'pdfToImages' => _decodePdfToImagesParams(decoded),
      'compress' => _decodeCompressParams(decoded),
      _ =>
        throw FormatException('Unsupported operation params type: $typeName'),
    };
  }

  // ---------------------------------------------------------------------------
  // OperationRequest
  // ---------------------------------------------------------------------------

  static OperationRequestDto operationRequestToDto(OperationRequest request) {
    _validateParamsMatchOperationType(request.operationType, request.params);
    return OperationRequestDto(
      jobId: request.jobId,
      operationType: operationTypeToDto(request.operationType),
      inputs: request.inputs.map(inputReferenceToDto).toList(growable: false),
      metadataPolicy: metadataPolicyToDto(request.metadataPolicy),
      outputEncryptionPolicy:
          outputEncryptionPolicyToDto(request.outputEncryptionPolicy),
      requiredAuthRole: authRoleToDto(request.requiredAuthRole),
      paramsJson: encodeParamsJson(request.params),
      namingPattern: request.namingPattern,
    );
  }

  static OperationRequest operationRequestFromDto(
    OperationRequestDto dto, {
    OutputDestination outputDestination = const StagingOutputDestination(),
  }) {
    final opType = operationTypeFromDto(dto.operationType);
    return OperationRequest(
      jobId: dto.jobId,
      operationType: opType,
      inputs: dto.inputs.map(inputReferenceFromDto).toList(growable: false),
      params: decodeParamsJson(dto.paramsJson, expectedType: opType),
      metadataPolicy: metadataPolicyFromDto(dto.metadataPolicy),
      outputEncryptionPolicy:
          outputEncryptionPolicyFromDto(dto.outputEncryptionPolicy),
      outputDestination: outputDestination,
      namingPattern: dto.namingPattern,
      requiredAuthRole: authRoleFromDto(dto.requiredAuthRole),
    );
  }

  // ---------------------------------------------------------------------------
  // ProgressEvent, OperationResult & OperationFailure
  // ---------------------------------------------------------------------------

  static ProgressEventDto progressToDto(ProgressEvent event) {
    return ProgressEventDto(
      jobId: event.jobId,
      sequence: event.sequence,
      emittedAtEpochMs: event.emittedAt.toUtc().millisecondsSinceEpoch,
      phase: progressPhaseToDto(event.phase),
      isIndeterminate: event.isIndeterminate,
      fraction: event.fraction,
      completedUnits: event.completedUnits,
      totalUnits: event.totalUnits,
      unit: progressUnitToDto(event.unit),
      elapsedMs: event.elapsedTime.inMilliseconds,
      estimatedRemainingMs: event.estimatedRemaining?.inMilliseconds,
      isEtaEstimated: event.isEtaEstimated,
      speedUnitsPerSec: event.speedUnitsPerSec,
    );
  }

  static ProgressEvent progressFromDto(ProgressEventDto dto) {
    return ProgressEvent(
      jobId: dto.jobId,
      sequence: dto.sequence,
      emittedAt: DateTime.fromMillisecondsSinceEpoch(
        dto.emittedAtEpochMs,
        isUtc: true,
      ),
      phase: progressPhaseFromDto(dto.phase),
      isIndeterminate: dto.isIndeterminate,
      fraction: dto.fraction,
      completedUnits: dto.completedUnits,
      totalUnits: dto.totalUnits,
      unit: progressUnitFromDto(dto.unit),
      elapsedTime: Duration(milliseconds: dto.elapsedMs),
      estimatedRemaining: dto.estimatedRemainingMs != null
          ? Duration(milliseconds: dto.estimatedRemainingMs!)
          : null,
      isEtaEstimated: dto.isEtaEstimated,
      speedUnitsPerSec: dto.speedUnitsPerSec,
    );
  }

  static OutputArtifactDto outputArtifactToDto(OutputArtifact artifact) {
    return OutputArtifactDto(
      stagedPath: artifact.stagedPath,
      filename: artifact.filename,
      mimeType: artifact.mimeType,
      sizeBytes: artifact.sizeBytes,
      pageCount: artifact.pageCount,
      imageWidthPx: artifact.imageWidthPx,
      imageHeightPx: artifact.imageHeightPx,
      remainsPdfEncrypted: artifact.remainsPdfEncrypted,
      originatedFromEncryptedInput: artifact.originatedFromEncryptedInput,
    );
  }

  static OutputArtifact outputArtifactFromDto(OutputArtifactDto dto) {
    return OutputArtifact(
      stagedPath: dto.stagedPath,
      filename: dto.filename,
      mimeType: dto.mimeType,
      sizeBytes: dto.sizeBytes,
      pageCount: dto.pageCount,
      imageWidthPx: dto.imageWidthPx,
      imageHeightPx: dto.imageHeightPx,
      remainsPdfEncrypted: dto.remainsPdfEncrypted,
      originatedFromEncryptedInput: dto.originatedFromEncryptedInput,
    );
  }

  static OperationResultDto operationResultToDto(OperationResult result) {
    return OperationResultDto(
      jobId: result.jobId,
      engineId: result.engineId,
      engineVersion: result.engineVersion,
      artifacts:
          result.artifacts.map(outputArtifactToDto).toList(growable: false),
      originalTotalBytes: result.compressionStats?.originalBytes,
      compressedTotalBytes: result.compressionStats?.outputBytes,
      metadataPolicyApplied: metadataPolicyToDto(result.metadataPolicyApplied),
      metadataSanitizationVerified: result.metadataSanitizationVerified,
      durationMs: result.duration.inMilliseconds,
      warningKeys: List<String>.from(result.warningKeys),
    );
  }

  static OperationResult operationResultFromDto(OperationResultDto dto) {
    final orig = dto.originalTotalBytes;
    final comp = dto.compressedTotalBytes;
    return OperationResult(
      jobId: dto.jobId,
      engineId: dto.engineId,
      engineVersion: dto.engineVersion,
      artifacts:
          dto.artifacts.map(outputArtifactFromDto).toList(growable: false),
      compressionStats: orig != null && comp != null
          ? CompressionStats(originalBytes: orig, outputBytes: comp)
          : null,
      metadataPolicyApplied: metadataPolicyFromDto(dto.metadataPolicyApplied),
      metadataSanitizationVerified: dto.metadataSanitizationVerified,
      duration: Duration(milliseconds: dto.durationMs),
      warningKeys: List<String>.unmodifiable(dto.warningKeys),
    );
  }

  static OperationFailureDto operationFailureToDto(OperationFailure failure) {
    return OperationFailureDto(
      category: failureCategoryToDto(failure.category),
      whatHappenedKey: failure.whatHappenedKey,
      likelyCauseKey: failure.likelyCauseKey,
      correctiveActionKey: failure.correctiveActionKey,
      messageArgs: Map<String, String>.from(failure.messageArgs),
      isRetryable: failure.isRetryable,
      requiresReauth: failure.requiresReauth,
      sanitizedDiagnostics: failure.diagnosticDetails,
    );
  }

  static OperationFailure operationFailureFromDto(OperationFailureDto dto) {
    return OperationFailure(
      category: failureCategoryFromDto(dto.category),
      whatHappenedKey: dto.whatHappenedKey,
      likelyCauseKey: dto.likelyCauseKey,
      correctiveActionKey: dto.correctiveActionKey,
      messageArgs: Map<String, String>.unmodifiable(dto.messageArgs),
      isRetryable: dto.isRetryable,
      requiresReauth: dto.requiresReauth,
      diagnosticDetails: dto.sanitizedDiagnostics,
    );
  }

  /// Converts a Pigeon [JobRecoveryMetadataDto] to domain [JobRecoveryMetadata].
  static JobRecoveryMetadata toDomainRecoveryMetadata(
    JobRecoveryMetadataDto dto,
  ) {
    final interruptedEpochMs = dto.interruptedAtEpochMs ?? dto.createdAtEpochMs;
    return JobRecoveryMetadata(
      jobId: dto.jobId,
      operationType: operationTypeFromDto(dto.operationType),
      request: operationRequestFromDto(dto.request),
      interruptedAt: DateTime.fromMillisecondsSinceEpoch(
        interruptedEpochMs,
        isUtc: true,
      ),
      requiresReauthOnRestart: dto.requiresReauthOnRestart,
    );
  }

  // ---------------------------------------------------------------------------
  // Private params JSON helpers
  // ---------------------------------------------------------------------------

  static void _validateParamsMatchOperationType(
    OperationType type,
    OperationParams params,
  ) {
    final matches = switch (type) {
      OperationType.merge => params is MergeParams,
      OperationType.split => params is SplitParams,
      OperationType.organize => params is OrganizeParams,
      OperationType.imagesToPdf => params is ImagesToPdfParams,
      OperationType.pdfToImages => params is PdfToImagesParams,
      OperationType.compress => params is CompressParams,
      OperationType.inspect => false,
    };
    if (!matches) {
      throw ArgumentError(
        'OperationParams (${params.runtimeType}) does not match $type',
      );
    }
  }

  static MergeParams _decodeMergeParams(Map<String, Object?> map) {
    final rawSelected = map['selectedPagesByInput'];
    final selected = <String, List<int>>{};
    if (rawSelected != null) {
      if (rawSelected is! Map<String, Object?>) {
        throw const FormatException('selectedPagesByInput must be an object');
      }
      for (final entry in rawSelected.entries) {
        final rawPages = entry.value;
        if (rawPages is! List<Object?>) {
          throw const FormatException(
              'selectedPagesByInput values must be lists');
        }
        selected[entry.key] = [
          for (final item in rawPages) _asInt(item, 'pageNumber'),
        ];
      }
    }
    return MergeParams(
      advancedPageSelection: _requireBool(map, 'advancedPageSelection'),
      selectedPagesByInput: selected,
      explicitMixedOutputChoice:
          _optionalBool(map, 'explicitMixedOutputChoice') ?? false,
    );
  }

  static SplitParams _decodeSplitParams(Map<String, Object?> map) {
    final rawRanges = map['pageRanges'];
    final ranges = <({int startPage1Based, int endPage1Based})>[];
    if (rawRanges != null) {
      if (rawRanges is! List<Object?>) {
        throw const FormatException('pageRanges must be a list');
      }
      for (final item in rawRanges) {
        if (item is! Map<String, Object?>) {
          throw const FormatException('pageRanges entry must be an object');
        }
        ranges.add((
          startPage1Based: _requireInt(item, 'startPage1Based'),
          endPage1Based: _requireInt(item, 'endPage1Based'),
        ));
      }
    }
    return SplitParams(
      method: _enumByName(SplitMethod.values, _requireString(map, 'method')),
      pageRanges: ranges,
      intervalN: _optionalInt(map, 'intervalN'),
      packaging: map['packaging'] != null
          ? _enumByName(
              MultiFilePackaging.values,
              _requireString(map, 'packaging'),
            )
          : MultiFilePackaging.zipArchive,
    );
  }

  static OrganizeParams _decodeOrganizeParams(Map<String, Object?> map) {
    final rawPages = map['pages'];
    if (rawPages is! List<Object?>) {
      throw const FormatException('organize.pages must be a list');
    }
    final pages = <OrganizePageSpec>[];
    for (final item in rawPages) {
      if (item is! Map<String, Object?>) {
        throw const FormatException('organize.pages entry must be an object');
      }
      pages.add(
        OrganizePageSpec(
          sourcePageIndex0Based: _requireInt(item, 'sourcePageIndex0Based'),
          rotationDeltaDegrees: _requireInt(item, 'rotationDeltaDegrees'),
        ),
      );
    }
    return OrganizeParams(
      pages: pages,
      extractOnly: _requireBool(map, 'extractOnly'),
    );
  }

  static ImagesToPdfParams _decodeImagesToPdfParams(Map<String, Object?> map) {
    return ImagesToPdfParams(
      preset: _enumByName(
        QualityPreset.values,
        _requireString(map, 'preset'),
      ),
      customDpi: _optionalInt(map, 'customDpi'),
      customQuality: _optionalInt(map, 'customQuality'),
    );
  }

  static PdfToImagesParams _decodePdfToImagesParams(Map<String, Object?> map) {
    return PdfToImagesParams(
      format: _enumByName(
        ImageOutputFormat.values,
        _requireString(map, 'format'),
      ),
      preset: _enumByName(
        QualityPreset.values,
        _requireString(map, 'preset'),
      ),
      packaging: _enumByName(
        MultiFilePackaging.values,
        _requireString(map, 'packaging'),
      ),
      customDpi: _optionalInt(map, 'customDpi'),
      customQuality: _optionalInt(map, 'customQuality'),
    );
  }

  static CompressParams _decodeCompressParams(Map<String, Object?> map) {
    return CompressParams(
      mode: _enumByName(
        CompressionMode.values,
        _requireString(map, 'mode'),
      ),
      preset: _enumByName(
        QualityPreset.values,
        _requireString(map, 'preset'),
      ),
      targetSizeBytes: _optionalInt(map, 'targetSizeBytes'),
    );
  }

  static bool _requireBool(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! bool) {
      throw FormatException('Missing or invalid bool for $key');
    }
    return value;
  }

  static bool? _optionalBool(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value == null) return null;
    if (value is! bool) {
      throw FormatException('Invalid bool for $key');
    }
    return value;
  }

  static String _requireString(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! String) {
      throw FormatException('Missing or invalid string for $key');
    }
    return value;
  }

  static int _requireInt(Map<String, Object?> map, String key) {
    return _asInt(map[key], key);
  }

  static int? _optionalInt(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value == null) return null;
    return _asInt(value, key);
  }

  static int _asInt(Object? value, String key) {
    if (value is int) return value;
    throw FormatException('Missing or invalid int for $key');
  }

  static T _enumByName<T extends Enum>(List<T> values, String name) {
    for (final value in values) {
      if (value.name == name) return value;
    }
    throw FormatException('Unknown enum value "$name" for $T');
  }
}
