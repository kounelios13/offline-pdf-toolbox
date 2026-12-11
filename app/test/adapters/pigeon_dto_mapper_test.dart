import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_dto_mapper.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/bridge/pdf_engine_api.g.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

class _FakeGatekeeperGateway implements PdfGatekeeperGateway {
  PdfInspectionResultDto nextInspection = PdfInspectionResultDto(
    isEncrypted: true,
    encryptionScheme: EncryptionSchemeDto.aes256R6,
    authRole: AuthRoleDto.owner,
    pageCount: 12,
    permissions: PdfPermissionFlagsDto(
      canPrint: true,
      canModifyContents: true,
      canCopyOrExtract: true,
      canModifyAnnotations: true,
      canFillForms: true,
      canExtractForAccessibility: true,
      canAssembleDocument: true,
      canPrintHighQuality: true,
    ),
    stagedPath: '/data/user/0/app/files/staging/doc.pdf',
    inputSha256: 'deadbeef',
  );

  PlatformException? throwOnInspect;
  Uint8List? observedPasswordRef;
  List<int>? observedPasswordSnapshot;
  int closeCalls = 0;

  @override
  Future<PdfInspectionResultDto> inspectAndAuthenticate(
    String contentUri,
    Uint8List? passwordBytes,
  ) async {
    observedPasswordRef = passwordBytes;
    observedPasswordSnapshot =
        passwordBytes == null ? null : List<int>.from(passwordBytes);
    if (throwOnInspect != null) {
      throw throwOnInspect!;
    }
    return nextInspection;
  }

  @override
  Future<String> openSession(
    String contentUri,
    Uint8List? passwordBytes,
  ) async {
    observedPasswordRef = passwordBytes;
    return 'sess-1';
  }

  @override
  Future<void> closeSession(String sessionId) async {
    closeCalls++;
  }

  @override
  Future<ThumbnailResultDto> renderThumbnailToFile(
    String sessionId,
    int pageIndex,
    int maxEdgePx,
  ) async {
    return ThumbnailResultDto(
      filePath: '/data/user/0/app/cache/thumb_0.png',
      widthPx: 256,
      heightPx: 360,
    );
  }
}

class _FakeBackgroundGateway implements BackgroundJobGateway {
  OperationCredentialsDto? lastCredentialsDto;
  List<int>? lastPasswordSnapshot;
  bool shouldThrowOnEnqueue = false;

  @override
  Future<void> enqueueJob(
    OperationRequestDto request,
    OperationCredentialsDto? credentials,
  ) async {
    lastCredentialsDto = credentials;
    final bytes = credentials?.passwordsByInputId['in-1'];
    lastPasswordSnapshot = bytes == null ? null : List<int>.from(bytes);
    if (shouldThrowOnEnqueue) {
      throw PlatformException(code: 'internal_error');
    }
  }

  @override
  Future<void> cancelJob(String jobId) async {}

  @override
  Future<void> commitStagingToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  ) async {}

  List<JobRecoveryMetadataDto> nextRecoveryRecords = const [];
  bool shouldThrowOnRecovery = false;

  @override
  Future<void> discardStaging(String jobId) async {}

  @override
  Future<List<JobRecoveryMetadataDto>> getRecoveryRecords() async {
    if (shouldThrowOnRecovery) {
      throw PlatformException(code: 'internal_error');
    }
    return nextRecoveryRecords;
  }
}

void main() {
  const sampleInput = InputReference(
    inputId: 'in-1',
    contentUri: 'content://com.android.providers.downloads/document/42',
    displayName: 'report.pdf',
    mimeType: 'application/pdf',
    sizeBytes: 204800,
  );

  group('PigeonDtoMapper', () {
    test('round-trips all 6 OperationParams variants via OperationRequestDto',
        () {
      final variants = <(OperationType, OperationParams)>[
        (
          OperationType.merge,
          const MergeParams(
            advancedPageSelection: true,
            selectedPagesByInput: {
              'in-1': [1, 3, 5],
              'in-2': [2],
            },
            explicitMixedOutputChoice: true,
          ),
        ),
        (
          OperationType.split,
          const SplitParams(
            method: SplitMethod.byPageRanges,
            pageRanges: [
              (startPage1Based: 1, endPage1Based: 4),
              (startPage1Based: 5, endPage1Based: 10),
            ],
            intervalN: 2,
            packaging: MultiFilePackaging.safDirectory,
          ),
        ),
        (
          OperationType.organize,
          const OrganizeParams(
            pages: [
              OrganizePageSpec(
                sourcePageIndex0Based: 2,
                rotationDeltaDegrees: 90,
              ),
              OrganizePageSpec(
                sourcePageIndex0Based: 0,
                rotationDeltaDegrees: 270,
              ),
            ],
            extractOnly: true,
          ),
        ),
        (
          OperationType.imagesToPdf,
          const ImagesToPdfParams(
            preset: QualityPreset.custom,
            customDpi: 300,
            customQuality: 85,
          ),
        ),
        (
          OperationType.pdfToImages,
          const PdfToImagesParams(
            format: ImageOutputFormat.webp,
            preset: QualityPreset.high,
            packaging: MultiFilePackaging.zipArchive,
            customDpi: 150,
            customQuality: 90,
          ),
        ),
        (
          OperationType.compress,
          const CompressParams(
            mode: CompressionMode.lossy,
            preset: QualityPreset.medium,
            targetSizeBytes: 1048576,
          ),
        ),
      ];

      for (final (opType, params) in variants) {
        final req = OperationRequest(
          jobId: 'job-${opType.name}',
          operationType: opType,
          inputs: const [sampleInput],
          params: params,
          metadataPolicy: MetadataPolicy.remove,
          outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
          outputDestination: const StagingOutputDestination(),
          namingPattern: '{name}_part_{part}',
          requiredAuthRole: AuthRole.owner,
        );

        final dto = PigeonDtoMapper.operationRequestToDto(req);
        expect(dto.paramsJson.contains('S3cr3t'), isFalse);
        final decodedJson = jsonDecode(dto.paramsJson) as Map<String, Object?>;
        expect(decodedJson.containsKey('password'), isFalse);
        expect(decodedJson.containsKey('passwordsByInputId'), isFalse);

        final roundTripped = PigeonDtoMapper.operationRequestFromDto(dto);
        expect(roundTripped.jobId, req.jobId);
        expect(roundTripped.operationType, req.operationType);
        expect(roundTripped.metadataPolicy, req.metadataPolicy);
        expect(
          roundTripped.outputEncryptionPolicy,
          req.outputEncryptionPolicy,
        );
        expect(roundTripped.requiredAuthRole, req.requiredAuthRole);
        expect(roundTripped.namingPattern, req.namingPattern);
        expect(roundTripped.inputs.single.inputId, sampleInput.inputId);

        switch ((params, roundTripped.params)) {
          case (final MergeParams a, final MergeParams b):
            expect(b.advancedPageSelection, a.advancedPageSelection);
            expect(b.selectedPagesByInput, a.selectedPagesByInput);
            expect(b.explicitMixedOutputChoice, a.explicitMixedOutputChoice);
          case (final SplitParams a, final SplitParams b):
            expect(b.method, a.method);
            expect(b.pageRanges, a.pageRanges);
            expect(b.intervalN, a.intervalN);
            expect(b.packaging, a.packaging);
          case (final OrganizeParams a, final OrganizeParams b):
            expect(b.extractOnly, a.extractOnly);
            expect(b.pages.length, a.pages.length);
            expect(
              b.pages.first.sourcePageIndex0Based,
              a.pages.first.sourcePageIndex0Based,
            );
            expect(
              b.pages.first.rotationDeltaDegrees,
              a.pages.first.rotationDeltaDegrees,
            );
          case (final ImagesToPdfParams a, final ImagesToPdfParams b):
            expect(b.preset, a.preset);
            expect(b.customDpi, a.customDpi);
            expect(b.customQuality, a.customQuality);
          case (final PdfToImagesParams a, final PdfToImagesParams b):
            expect(b.format, a.format);
            expect(b.preset, a.preset);
            expect(b.packaging, a.packaging);
            expect(b.customDpi, a.customDpi);
            expect(b.customQuality, a.customQuality);
          case (final CompressParams a, final CompressParams b):
            expect(b.mode, a.mode);
            expect(b.preset, a.preset);
            expect(b.targetSizeBytes, a.targetSizeBytes);
          default:
            fail('Unexpected params type: ${roundTripped.params.runtimeType}');
        }
      }
    });

    test('round-trips PdfInspectionResult and fails closed on null permissions',
        () {
      const inspection = PdfInspectionResult(
        isEncrypted: true,
        encryptionScheme: EncryptionScheme.aes256R5,
        authRole: AuthRole.user,
        pageCount: 24,
        permissions: PdfPermissions(
          canPrint: true,
          canModifyContents: false,
          canCopyOrExtract: true,
          canModifyAnnotations: false,
          canFillForms: true,
          canExtractForAccessibility: true,
          canAssembleDocument: false,
          canPrintHighQuality: false,
        ),
      );

      final dto = PigeonDtoMapper.inspectionToDto(
        inspection,
        stagedPath: '/tmp/staged.pdf',
        inputSha256: 'abc123',
      );
      final restored = PigeonDtoMapper.inspectionFromDto(dto);
      expect(restored.isEncrypted, isTrue);
      expect(restored.encryptionScheme, EncryptionScheme.aes256R5);
      expect(restored.authRole, AuthRole.user);
      expect(restored.pageCount, 24);
      expect(restored.permissions.canPrint, isTrue);
      expect(restored.permissions.canModifyContents, isFalse);
      expect(restored.permissions.canCopyOrExtract, isTrue);
      expect(restored.permissions.canAssembleDocument, isFalse);

      final nullPermDto = PdfInspectionResultDto(
        isEncrypted: true,
        encryptionScheme: EncryptionSchemeDto.aes128,
        authRole: AuthRoleDto.unknown,
        pageCount: 3,
        permissions: null,
        stagedPath: '/tmp/s.pdf',
        inputSha256: '00',
      );
      final failClosed = PigeonDtoMapper.inspectionFromDto(nullPermDto);
      expect(failClosed.permissions.canPrint, isFalse);
      expect(failClosed.permissions.canAssembleDocument, isFalse);
      expect(failClosed.permissions.canCopyOrExtract, isFalse);
      expect(failClosed.permissions.canModifyContents, isFalse);
    });

    test('round-trips ProgressEvent, OperationResult, and OperationFailure',
        () {
      final emittedAt = DateTime.utc(2026, 12, 6, 14, 30, 0);
      final progress = ProgressEvent(
        jobId: 'job-99',
        sequence: 7,
        emittedAt: emittedAt,
        phase: ProgressPhase.compressing,
        isIndeterminate: false,
        fraction: 0.55,
        completedUnits: 55,
        totalUnits: 100,
        unit: ProgressUnit.pages,
        elapsedTime: const Duration(seconds: 12),
        estimatedRemaining: const Duration(seconds: 9),
        isEtaEstimated: true,
        speedUnitsPerSec: 4.5,
      );

      final progressDto = PigeonDtoMapper.progressToDto(progress);
      final progressBack = PigeonDtoMapper.progressFromDto(progressDto);
      expect(progressBack.jobId, 'job-99');
      expect(progressBack.sequence, 7);
      expect(progressBack.emittedAt, emittedAt);
      expect(progressBack.phase, ProgressPhase.compressing);
      expect(progressBack.fraction, 0.55);
      expect(progressBack.elapsedTime, const Duration(seconds: 12));
      expect(progressBack.estimatedRemaining, const Duration(seconds: 9));
      expect(progressBack.speedUnitsPerSec, 4.5);

      const result = OperationResult(
        jobId: 'job-99',
        engineId: 'composite_pdf_engine',
        engineVersion: '1.0.0',
        artifacts: [
          OutputArtifact(
            stagedPath: '/files/job_staging/job-99/out.pdf',
            filename: 'out.pdf',
            mimeType: 'application/pdf',
            sizeBytes: 512000,
            pageCount: 100,
            remainsPdfEncrypted: true,
            originatedFromEncryptedInput: true,
          ),
        ],
        compressionStats: CompressionStats(
          originalBytes: 1024000,
          outputBytes: 512000,
        ),
        metadataPolicyApplied: MetadataPolicy.remove,
        metadataSanitizationVerified: true,
        duration: Duration(milliseconds: 4200),
        warningKeys: ['warnNonReductionSkipped'],
      );

      final resultDto = PigeonDtoMapper.operationResultToDto(result);
      final resultBack = PigeonDtoMapper.operationResultFromDto(resultDto);
      expect(resultBack.jobId, 'job-99');
      expect(resultBack.engineId, 'composite_pdf_engine');
      expect(resultBack.artifacts.single.remainsPdfEncrypted, isTrue);
      expect(resultBack.artifacts.single.purgeAtSessionEnd, isFalse);
      expect(resultBack.compressionStats?.originalBytes, 1024000);
      expect(resultBack.compressionStats?.outputBytes, 512000);
      expect(resultBack.metadataPolicyApplied, MetadataPolicy.remove);
      expect(resultBack.metadataSanitizationVerified, isTrue);
      expect(resultBack.duration, const Duration(milliseconds: 4200));
      expect(resultBack.warningKeys, ['warnNonReductionSkipped']);

      const failure = OperationFailure(
        category: FailureCategory.ownerPasswordRequired,
        whatHappenedKey: 'errOwnerPasswordRequiredWhat',
        likelyCauseKey: 'errOwnerPasswordRequiredCause',
        correctiveActionKey: 'errOwnerPasswordRequiredAction',
        messageArgs: {'operation': 'compress'},
        isRetryable: true,
        requiresReauth: true,
        diagnosticDetails: 'platform_error:owner_password_required',
      );

      final failureDto = PigeonDtoMapper.operationFailureToDto(failure);
      final failureBack = PigeonDtoMapper.operationFailureFromDto(failureDto);
      expect(failureBack.category, FailureCategory.ownerPasswordRequired);
      expect(failureBack.whatHappenedKey, failure.whatHappenedKey);
      expect(failureBack.messageArgs, {'operation': 'compress'});
      expect(failureBack.isRetryable, isTrue);
      expect(failureBack.requiresReauth, isTrue);
      expect(
        failureBack.diagnosticDetails,
        'platform_error:owner_password_required',
      );
    });

    test('round-trips all enums exhaustively', () {
      for (final value in AuthRole.values) {
        expect(
          PigeonDtoMapper.authRoleFromDto(PigeonDtoMapper.authRoleToDto(value)),
          value,
        );
      }
      for (final value in EncryptionScheme.values) {
        expect(
          PigeonDtoMapper.encryptionSchemeFromDto(
            PigeonDtoMapper.encryptionSchemeToDto(value),
          ),
          value,
        );
      }
      for (final value in JobStatus.values) {
        expect(
          PigeonDtoMapper.jobStatusFromDto(
            PigeonDtoMapper.jobStatusToDto(value),
          ),
          value,
        );
      }
      for (final value in FailureCategory.values) {
        expect(
          PigeonDtoMapper.failureCategoryFromDto(
            PigeonDtoMapper.failureCategoryToDto(value),
          ),
          value,
        );
      }
    });
  });

  group('Pigeon adapters secret hygiene & error mapping', () {
    test(
        'PigeonGatekeeperAdapter zeroizes password copy in finally on success & error',
        () async {
      final gateway = _FakeGatekeeperGateway();
      final adapter = PigeonGatekeeperAdapter(gateway: gateway);
      const source = StagedFileSource(
        inputId: 'in-1',
        stagedPath: '/files/staging/doc.pdf',
        sha256: 'abc',
        sizeBytes: 100,
      );
      final creds = OperationCredentials({
        'in-1': Uint8List.fromList(utf8.encode('S3cr3tPass!')),
      });

      final ok = await adapter.authenticate(source, creds);
      expect(ok, isA<EngineSuccess<PdfInspectionResult>>());
      expect(
        gateway.observedPasswordSnapshot,
        utf8.encode('S3cr3tPass!'),
      );
      expect(gateway.observedPasswordRef!.every((b) => b == 0), isTrue);

      gateway.throwOnInspect = PlatformException(
        code: 'invalid_password',
        message: 'wrong password for /sdcard/secret_name.pdf',
      );
      final err = await adapter.authenticate(source, creds);
      expect(
        err,
        isA<EngineError<PdfInspectionResult>>()
            .having(
              (e) => e.failure.category,
              'category',
              FailureCategory.invalidPassword,
            )
            .having(
              (e) => e.failure.diagnosticDetails.contains('secret_name.pdf'),
              'never leaks filename from PlatformException.message',
              isFalse,
            ),
      );
      expect(gateway.observedPasswordRef!.every((b) => b == 0), isTrue);
      creds.zeroize();
    });

    test(
        'PigeonBackgroundJobBridge zeroizes OperationCredentialsDto in finally',
        () async {
      final gateway = _FakeBackgroundGateway()..shouldThrowOnEnqueue = true;
      final bridge = PigeonBackgroundJobBridge(gateway: gateway);
      const req = OperationRequest(
        jobId: 'job-err',
        operationType: OperationType.compress,
        inputs: [
          InputReference(
            inputId: 'in-1',
            contentUri: 'content://docs/1',
            displayName: 'a.pdf',
            mimeType: 'application/pdf',
            sizeBytes: 100,
          ),
        ],
        params: CompressParams(
          mode: CompressionMode.lossless,
          preset: QualityPreset.high,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.owner,
      );
      final creds = OperationCredentials({
        'in-1': Uint8List.fromList(utf8.encode('S3cr3tPass!')),
      });

      await expectLater(
        bridge.enqueueJob(req, credentials: creds),
        throwsA(
          isA<OperationFailure>()
              .having(
                  (f) => f.category, 'category', FailureCategory.internalError)
              .having(
                (f) => f.diagnosticDetails,
                'diagnosticDetails',
                'platform_error:internal_error',
              ),
        ),
      );
      expect(
        gateway.lastPasswordSnapshot,
        utf8.encode('S3cr3tPass!'),
      );
      expect(
        gateway.lastCredentialsDto!.passwordsByInputId['in-1']!
            .every((b) => b == 0),
        isTrue,
      );
      creds.zeroize();
      await bridge.dispose();
    });

    test(
        'PigeonDtoMapper.toDomainRecoveryMetadata and PigeonBackgroundJobBridge.getRecoveryRecords map DTOs and errors',
        () async {
      final gateway = _FakeBackgroundGateway();
      final bridge = PigeonBackgroundJobBridge(gateway: gateway);
      const req = OperationRequest(
        jobId: 'job-rec-1',
        operationType: OperationType.compress,
        inputs: [sampleInput],
        params: CompressParams(
          mode: CompressionMode.lossless,
          preset: QualityPreset.high,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.owner,
      );
      final reqDto = PigeonDtoMapper.operationRequestToDto(req);
      final createdMs = DateTime.utc(2026, 12, 6, 10, 0).millisecondsSinceEpoch;
      final interruptedMs =
          DateTime.utc(2026, 12, 6, 10, 5).millisecondsSinceEpoch;

      gateway.nextRecoveryRecords = [
        JobRecoveryMetadataDto(
          jobId: 'job-rec-1',
          operationType: OperationTypeDto.compress,
          request: reqDto,
          status: JobStatusDto.interrupted,
          createdAtEpochMs: createdMs,
          interruptedAtEpochMs: interruptedMs,
          requiresReauthOnRestart: true,
        ),
        JobRecoveryMetadataDto(
          jobId: 'job-rec-2',
          operationType: OperationTypeDto.compress,
          request: OperationRequestDto(
            jobId: 'job-rec-2',
            operationType: reqDto.operationType,
            inputs: reqDto.inputs,
            metadataPolicy: reqDto.metadataPolicy,
            outputEncryptionPolicy: reqDto.outputEncryptionPolicy,
            requiredAuthRole: AuthRoleDto.unencrypted,
            paramsJson: reqDto.paramsJson,
            namingPattern: reqDto.namingPattern,
          ),
          status: JobStatusDto.interrupted,
          createdAtEpochMs: createdMs,
          interruptedAtEpochMs: null,
          requiresReauthOnRestart: false,
        ),
      ];

      final records = await bridge.getRecoveryRecords();
      expect(records, hasLength(2));
      expect(records[0].jobId, 'job-rec-1');
      expect(records[0].operationType, OperationType.compress);
      expect(records[0].interruptedAt.millisecondsSinceEpoch, interruptedMs);
      expect(records[0].requiresReauthOnRestart, isTrue);
      expect(records[1].interruptedAt.millisecondsSinceEpoch, createdMs);
      expect(records[1].requiresReauthOnRestart, isFalse);

      gateway.shouldThrowOnRecovery = true;
      await expectLater(
        bridge.getRecoveryRecords(),
        throwsA(isA<OperationFailure>()),
      );
      await bridge.dispose();
    });
  });
}
