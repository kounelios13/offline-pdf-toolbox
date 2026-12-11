import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_pdf_toolbox/main.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_dto_mapper.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/bridge/pdf_engine_api.g.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/auth_prompt_dialog.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/home_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/job_progress_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/job_results_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/merge_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/organize_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/split_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/file_order_tile.dart';

class _MockPlatformShellClient implements PlatformShellClient {
  List<InputReference> nextPickedDocuments = const [];
  String? nextSaveUri =
      'content://com.android.providers.downloads/document/out';
  bool openResult = true;
  bool shareResult = true;
  StagingStats stagingStats = const StagingStats(
    totalBytes: 2048,
    retentionHours: 24,
  );
  int clearedBytes = 2048;

  final List<bool> secureScreenCalls = <bool>[];
  final List<ShareArtifactRef> openedArtifacts = <ShareArtifactRef>[];
  final List<List<ShareArtifactRef>> sharedBatches = <List<ShareArtifactRef>>[];
  final List<List<String>> protectedClearCalls = <List<String>>[];
  final List<
          ({String suggestedFilename, String mimeType, bool isDirectoryTree})>
      savePickerCalls = [];

  @override
  Future<List<InputReference>> pickDocuments({
    required List<String> mimeTypes,
    required bool allowMultiple,
  }) async =>
      nextPickedDocuments;

  @override
  Future<String?> pickSaveDestination({
    required String suggestedFilename,
    required String mimeType,
    required bool isDirectoryTree,
  }) async {
    savePickerCalls.add((
      suggestedFilename: suggestedFilename,
      mimeType: mimeType,
      isDirectoryTree: isDirectoryTree,
    ));
    return nextSaveUri;
  }

  @override
  Future<bool> openArtifact(ShareArtifactRef artifact) async {
    openedArtifacts.add(artifact);
    return openResult;
  }

  @override
  Future<bool> shareArtifacts(List<ShareArtifactRef> artifacts) async {
    sharedBatches.add(artifacts);
    return shareResult;
  }

  @override
  Future<void> setSecureScreen({required bool enabled}) async {
    secureScreenCalls.add(enabled);
  }

  @override
  Future<StagingStats> getStagingStats() async => stagingStats;

  @override
  Future<int> clearManualStaging({
    List<String> protectedJobIds = const [],
  }) async {
    protectedClearCalls.add(protectedJobIds);
    stagingStats = const StagingStats(totalBytes: 0, retentionHours: 24);
    return clearedBytes;
  }
}

class _MockPdfGatekeeperGateway implements PdfGatekeeperGateway {
  final Map<String, PdfInspectionResultDto> unencryptedResults =
      <String, PdfInspectionResultDto>{};
  final Map<String, PdfInspectionResultDto Function(String?)> authInspectors =
      <String, PdfInspectionResultDto Function(String?)>{};

  final List<String> openedSessionUris = <String>[];
  final List<String> closedSessionIds = <String>[];
  int _sessionCounter = 0;

  @override
  Future<PdfInspectionResultDto> inspectAndAuthenticate(
    String contentUri,
    Uint8List? passwordBytes,
  ) async {
    final fn = authInspectors[contentUri];
    if (fn != null) {
      final pw = passwordBytes != null ? utf8.decode(passwordBytes) : null;
      return fn(pw);
    }
    return unencryptedResults[contentUri] ??
        PdfInspectionResultDto(
          isEncrypted: false,
          encryptionScheme: EncryptionSchemeDto.none,
          authRole: AuthRoleDto.unencrypted,
          pageCount: 3,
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
          stagedPath: '/data/user/0/app/staged.pdf',
          inputSha256: 'abc123',
        );
  }

  @override
  Future<String> openSession(
      String contentUri, Uint8List? passwordBytes) async {
    openedSessionUris.add(contentUri);
    _sessionCounter += 1;
    return 'session_$_sessionCounter';
  }

  @override
  Future<void> closeSession(String sessionId) async {
    closedSessionIds.add(sessionId);
  }

  @override
  Future<ThumbnailResultDto> renderThumbnailToFile(
    String sessionId,
    int pageIndex,
    int maxEdgePx,
  ) async {
    return ThumbnailResultDto(
      filePath: '/nonexistent/thumb_$pageIndex.png',
      widthPx: 120,
      heightPx: 160,
    );
  }
}

class _MockBackgroundJobGateway implements BackgroundJobGateway {
  final List<OperationRequestDto> enqueuedRequests = <OperationRequestDto>[];
  final List<String> cancelledJobIds = <String>[];
  final List<(String, String)> committedSaf = <(String, String)>[];
  final List<String> discardedJobIds = <String>[];
  final List<Map<String, List<int>>> capturedPasswordSnapshots =
      <Map<String, List<int>>>[];
  final List<OperationCredentialsDto?> enqueuedCredentials =
      <OperationCredentialsDto?>[];
  List<JobRecoveryMetadataDto> nextRecoveryRecords =
      const <JobRecoveryMetadataDto>[];
  bool throwOnEnqueue = false;
  bool throwOnRecovery = false;

  @override
  Future<void> enqueueJob(
    OperationRequestDto request,
    OperationCredentialsDto? credentials,
  ) async {
    enqueuedRequests.add(request);
    enqueuedCredentials.add(credentials);
    if (credentials != null) {
      capturedPasswordSnapshots.add({
        for (final entry in credentials.passwordsByInputId.entries)
          entry.key: List<int>.from(entry.value),
      });
    }
    if (throwOnEnqueue) {
      throw PlatformException(code: 'background_execution_restricted');
    }
  }

  @override
  Future<void> cancelJob(String jobId) async {
    cancelledJobIds.add(jobId);
  }

  @override
  Future<void> commitStagingToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  ) async {
    committedSaf.add((jobId, destinationTreeOrFileUri));
  }

  @override
  Future<void> discardStaging(String jobId) async {
    discardedJobIds.add(jobId);
  }

  @override
  Future<List<JobRecoveryMetadataDto>> getRecoveryRecords() async {
    if (throwOnRecovery) {
      throw PlatformException(code: 'internal_error');
    }
    return nextRecoveryRecords;
  }
}

InputReference _makeInput(String id, String name, {int sizeBytes = 4096}) =>
    InputReference(
      inputId: id,
      contentUri: 'content://com.android.providers.downloads/document/$id',
      displayName: name,
      mimeType: 'application/pdf',
      sizeBytes: sizeBytes,
    );

PdfPermissionFlagsDto _allAllowedPermsDto() => PdfPermissionFlagsDto(
      canPrint: true,
      canModifyContents: true,
      canCopyOrExtract: true,
      canModifyAnnotations: true,
      canFillForms: true,
      canExtractForAccessibility: true,
      canAssembleDocument: true,
      canPrintHighQuality: true,
    );

PdfPermissionFlagsDto _restrictedPermsDto() => PdfPermissionFlagsDto(
      canPrint: false,
      canModifyContents: false,
      canCopyOrExtract: false,
      canModifyAnnotations: false,
      canFillForms: false,
      canExtractForAccessibility: false,
      canAssembleDocument: false,
      canPrintHighQuality: false,
    );

void main() {
  late _MockPlatformShellClient shellClient;
  late _MockPdfGatekeeperGateway gatekeeper;
  late _MockBackgroundJobGateway bgGateway;
  late PigeonBackgroundJobBridge bridge;
  late JobQueueController jobController;

  setUp(() {
    final view = TestWidgetsFlutterBinding.ensureInitialized()
        .platformDispatcher
        .views
        .first;
    view.physicalSize = const Size(1080, 2400);
    view.devicePixelRatio = 1.0;

    shellClient = _MockPlatformShellClient();
    gatekeeper = _MockPdfGatekeeperGateway();
    bgGateway = _MockBackgroundJobGateway();
    bridge = PigeonBackgroundJobBridge(gateway: bgGateway);
    jobController = JobQueueController(jobPort: PigeonPlatformJobPort(bridge));
  });

  tearDown(() async {
    jobController.dispose();
    await bridge.dispose();
    final view = TestWidgetsFlutterBinding.ensureInitialized()
        .platformDispatcher
        .views
        .first;
    view.resetPhysicalSize();
    view.resetDevicePixelRatio();
  });

  group('Shell screens', () {
    testWidgets('HomeScreen renders all 6 MVP tools and interrupted job banner',
        (tester) async {
      final req = OperationRequest(
        jobId: 'job-int-1',
        operationType: OperationType.compress,
        inputs: [_makeInput('in-1', 'report.pdf')],
        params: const CompressParams(
          mode: CompressionMode.lossy,
          preset: QualityPreset.medium,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.unencrypted,
      );
      jobController.restoreInterruptedJobs([
        JobRecoveryMetadata(
          jobId: 'job-int-1',
          operationType: OperationType.compress,
          request: req,
          interruptedAt: DateTime.utc(2026, 12, 6, 12),
          requiresReauthOnRestart: false,
        ),
      ]);

      final selectedTools = <OperationType>[];
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(
            jobController: jobController,
            shellClient: shellClient,
            onSelectTool: selectedTools.add,
          ),
        ),
      );

      expect(find.text('Merge PDF'), findsOneWidget);
      expect(find.text('Split PDF'), findsOneWidget);
      expect(find.text('Organize PDF'), findsOneWidget);
      expect(find.text('Images to PDF'), findsOneWidget);
      expect(find.text('PDF to Images'), findsOneWidget);
      expect(find.text('Compress PDF'), findsNWidgets(2));
      expect(find.text('Session Jobs'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('resume_job_job-int-1')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey<String>('tool_merge')));
      await tester.pump();
      expect(selectedTools, [OperationType.merge]);

      await tester.tap(
        find.byKey(const ValueKey<String>('home_settings_button')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('settings_offline_badge')),
        findsOneWidget,
      );
      expect(find.text('2.0 KB'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('settings_clear_staging_btn')),
      );
      await tester.pumpAndSettle();
      expect(shellClient.protectedClearCalls.single, ['job-int-1']);
      expect(find.text('0 B'), findsOneWidget);
    });

    testWidgets(
        'AuthPromptDialog toggles FLAG_SECURE, disables IME learning, and returns bytes',
        (tester) async {
      Uint8List? capturedBytes;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  capturedBytes = await AuthPromptDialog.show(
                    context,
                    shellClient: shellClient,
                    documentLabel: 'secret.pdf',
                    requiresOwnerPassword: true,
                  );
                },
                child: const Text('Prompt'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Prompt'));
      await tester.pumpAndSettle();

      expect(shellClient.secureScreenCalls, [true]);
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey<String>('auth_password_field')),
      );
      expect(field.obscureText, isTrue);
      expect(field.autocorrect, isFalse);
      expect(field.enableSuggestions, isFalse);
      expect(field.enableIMEPersonalizedLearning, isFalse);
      expect(field.autofillHints, isNull);

      await tester.enterText(
        find.byKey(const ValueKey<String>('auth_password_field')),
        'OwnerPass!',
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('auth_unlock_button')),
      );
      await tester.pumpAndSettle();

      expect(shellClient.secureScreenCalls, [true, false]);
      expect(utf8.decode(capturedBytes!), 'OwnerPass!');
      capturedBytes!.fillRange(0, capturedBytes!.length, 0);
    });

    testWidgets(
        'JobProgressScreen hides ETA/speed under 2s or 5% and sets no liveRegion on timers',
        (tester) async {
      final request = OperationRequest(
        jobId: 'job-prog-1',
        operationType: OperationType.compress,
        inputs: [_makeInput('in-1', 'doc.pdf')],
        params: const CompressParams(
          mode: CompressionMode.lossy,
          preset: QualityPreset.medium,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.unencrypted,
      );
      await jobController.enqueue(request);

      bridge.onJobStatusChanged('job-prog-1', JobStatusDto.running);
      bridge.onProgress(
        ProgressEventDto(
          jobId: 'job-prog-1',
          sequence: 1,
          emittedAtEpochMs:
              DateTime.utc(2026, 12, 6, 12, 0, 1).millisecondsSinceEpoch,
          phase: ProgressPhaseDto.compressing,
          isIndeterminate: false,
          fraction: 0.03,
          completedUnits: 3,
          totalUnits: 100,
          unit: ProgressUnitDto.pages,
          elapsedMs: 1200,
          estimatedRemainingMs: 25000,
          isEtaEstimated: true,
          speedUnitsPerSec: 2.5,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: JobProgressScreen(
            jobId: 'job-prog-1',
            jobController: jobController,
            shellClient: shellClient,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('progress_elapsed_text')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('progress_eta_text')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('progress_speed_text')),
        findsNothing,
      );

      // Emit progress >= 2s and >= 5%: ETA and speed should now be shown.
      bridge.onProgress(
        ProgressEventDto(
          jobId: 'job-prog-1',
          sequence: 2,
          emittedAtEpochMs:
              DateTime.utc(2026, 12, 6, 12, 0, 4).millisecondsSinceEpoch,
          phase: ProgressPhaseDto.compressing,
          isIndeterminate: false,
          fraction: 0.25,
          completedUnits: 25,
          totalUnits: 100,
          unit: ProgressUnitDto.pages,
          elapsedMs: 4000,
          estimatedRemainingMs: 12000,
          isEtaEstimated: true,
          speedUnitsPerSec: 6.2,
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('progress_eta_text')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('progress_speed_text')),
        findsOneWidget,
      );

      // Verify ADR-007: no liveRegion: true on elapsed, ETA, or speed widgets.
      for (final key in const [
        'progress_elapsed_text',
        'progress_eta_text',
        'progress_speed_text',
      ]) {
        final semanticsWidgets = tester.widgetList<Semantics>(
          find.ancestor(
            of: find.byKey(ValueKey<String>(key)),
            matching: find.byType(Semantics),
          ),
        );
        expect(
          semanticsWidgets.any((s) => s.properties.liveRegion == true),
          isFalse,
          reason: '$key must not have liveRegion: true',
        );
      }

      await tester.tap(
        find.byKey(const ValueKey<String>('progress_cancel_button')),
      );
      await tester.pump();
      await tester.pump();
      expect(bgGateway.cancelledJobIds, ['job-prog-1']);
    });

    testWidgets(
        'JobResultsScreen displays Open/Share/Save and non-reduction warning',
        (tester) async {
      final request = OperationRequest(
        jobId: 'job-res-1',
        operationType: OperationType.compress,
        inputs: [_makeInput('in-1', 'scan.pdf')],
        params: const CompressParams(
          mode: CompressionMode.lossless,
          preset: QualityPreset.medium,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.unencrypted,
      );
      await jobController.enqueue(request);
      bridge.onJobStatusChanged('job-res-1', JobStatusDto.running);
      bridge.onCompleted(
        PigeonDtoMapper.operationResultToDto(
          const OperationResult(
            jobId: 'job-res-1',
            engineId: 'pdfbox',
            engineVersion: '1.0',
            artifacts: [
              OutputArtifact(
                stagedPath:
                    '/data/user/0/app/files/job_staging/job-res-1/out.pdf',
                filename: 'scan_compressed.pdf',
                mimeType: 'application/pdf',
                sizeBytes: 5120,
                pageCount: 4,
                remainsPdfEncrypted: false,
                originatedFromEncryptedInput: false,
              ),
            ],
            compressionStats: CompressionStats(
              originalBytes: 4096,
              outputBytes: 5120,
            ),
            metadataPolicyApplied: MetadataPolicy.remove,
            metadataSanitizationVerified: true,
            duration: Duration(seconds: 3),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      await tester.pumpWidget(
        MaterialApp(
          home: JobResultsScreen(
            jobId: 'job-res-1',
            jobController: jobController,
            shellClient: shellClient,
          ),
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('non_reduction_notice')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('results_open_button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('results_share_button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('results_save_button')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('results_open_button')),
      );
      await tester.pump();
      await tester.pump();
      expect(shellClient.openedArtifacts.length, 1);

      await tester.tap(
        find.byKey(const ValueKey<String>('results_share_button')),
      );
      await tester.pump();
      await tester.pump();
      expect(shellClient.sharedBatches.length, 1);

      await tester.tap(
        find.byKey(const ValueKey<String>('results_save_button')),
      );
      await tester.pumpAndSettle();
      expect(bgGateway.committedSaf, [
        ('job-res-1', 'content://com.android.providers.downloads/document/out'),
      ]);
      expect(find.text('Saved'), findsOneWidget);
    });
  });

  group('Tools 1-3', () {
    testWidgets(
        'MergeScreen enforces Move Earlier/Move Later ordering and mixed-encryption guard',
        (tester) async {
      final in1 = _makeInput('m1', 'plain.pdf');
      final in2 = _makeInput('m2', 'locked.pdf');
      shellClient.nextPickedDocuments = [in1, in2];

      gatekeeper.authInspectors[in2.contentUri] = (pw) {
        if (pw == 'Owner!') {
          return PdfInspectionResultDto(
            isEncrypted: true,
            encryptionScheme: EncryptionSchemeDto.aes256R6,
            authRole: AuthRoleDto.owner,
            pageCount: 2,
            permissions: _restrictedPermsDto(),
            stagedPath: '/staged/m2.pdf',
            inputSha256: 'sha2',
          );
        }
        return PdfInspectionResultDto(
          isEncrypted: true,
          encryptionScheme: EncryptionSchemeDto.aes256R6,
          authRole: AuthRoleDto.user,
          pageCount: 2,
          permissions: _allAllowedPermsDto(),
          stagedPath: '/staged/m2.pdf',
          inputSha256: 'sha2',
        );
      };

      await tester.pumpWidget(
        MaterialApp(
          home: MergeScreen(
            jobController: jobController,
            gatekeeper: gatekeeper,
            shellClient: shellClient,
          ),
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('merge_add_pdfs_button')),
      );
      await tester.pumpAndSettle();

      // Mixed encryption with user-only auth blocks merge.
      expect(
        find.byKey(const ValueKey<String>('mixed_encryption_blocked_banner')),
        findsOneWidget,
      );
      final submitDisabled = tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('merge_submit_button')),
      );
      expect(submitDisabled.onPressed, isNull);

      // Move m2 earlier (above m1).
      await tester.tap(
        find.byKey(const ValueKey<String>('move_earlier_m2')),
      );
      await tester.pump();
      await tester.pump();

      // Unlock m2 with owner password.
      await tester.tap(
        find.byKey(const ValueKey<String>('unlock_merge_m2')),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey<String>('auth_password_field')),
        'Owner!',
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('auth_unlock_button')),
      );
      await tester.pumpAndSettle();

      // Still blocked until explicit mixed output choice is made.
      final submitStillBlocked = tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('merge_submit_button')),
      );
      expect(submitStillBlocked.onPressed, isNull);

      await tester.tap(
        find.byKey(const ValueKey<String>('mixed_preserve_chip')),
      );
      await tester.pump();
      await tester.pump();

      final submitEnabled = tester.widget<FilledButton>(
        find.byKey(const ValueKey<String>('merge_submit_button')),
      );
      expect(submitEnabled.onPressed, isNotNull);

      await tester.tap(
        find.byKey(const ValueKey<String>('merge_submit_button')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(bgGateway.enqueuedRequests.length, 1);
      final enqueued = bgGateway.enqueuedRequests.single;
      // Order reflects Move Earlier: m2 before m1.
      expect(enqueued.inputs.map((i) => i.inputId).toList(), ['m2', 'm1']);
      expect(find.byType(JobProgressScreen), findsOneWidget);
    });

    testWidgets(
        'SplitScreen blocks 1-page PDFs and missing {part} naming pattern',
        (tester) async {
      final onePage = _makeInput('s1', 'single.pdf');
      final multiPage = _makeInput('s2', 'multi.pdf');

      gatekeeper.unencryptedResults[onePage.contentUri] =
          PdfInspectionResultDto(
        isEncrypted: false,
        encryptionScheme: EncryptionSchemeDto.none,
        authRole: AuthRoleDto.unencrypted,
        pageCount: 1,
        permissions: _allAllowedPermsDto(),
        stagedPath: '/staged/s1.pdf',
        inputSha256: 'sha1',
      );
      gatekeeper.unencryptedResults[multiPage.contentUri] =
          PdfInspectionResultDto(
        isEncrypted: false,
        encryptionScheme: EncryptionSchemeDto.none,
        authRole: AuthRoleDto.unencrypted,
        pageCount: 5,
        permissions: _allAllowedPermsDto(),
        stagedPath: '/staged/s2.pdf',
        inputSha256: 'sha5',
      );

      shellClient.nextPickedDocuments = [onePage];

      await tester.pumpWidget(
        MaterialApp(
          home: SplitScreen(
            jobController: jobController,
            gatekeeper: gatekeeper,
            shellClient: shellClient,
          ),
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('split_pick_pdf_button')),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('split_single_page_block')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey<String>('split_submit_button')),
            )
            .onPressed,
        isNull,
      );

      // Switch to 5-page PDF and test missing {part} validation.
      shellClient.nextPickedDocuments = [multiPage];
      await tester.tap(
        find.byKey(const ValueKey<String>('split_pick_pdf_button')),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('split_single_page_block')),
        findsNothing,
      );

      await tester.enterText(
        find.byKey(const ValueKey<String>('split_naming_field')),
        '{name}_fixed',
      );
      await tester.pump();
      await tester.pump();
      expect(
          find.text('Multi-part pattern must include {part}.'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey<String>('split_submit_button')),
            )
            .onPressed,
        isNull,
      );

      await tester.enterText(
        find.byKey(const ValueKey<String>('split_naming_field')),
        '{name}_part_{part}',
      );
      await tester.pump();
      await tester.pump();
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey<String>('split_submit_button')),
            )
            .onPressed,
        isNotNull,
      );
    });

    testWidgets(
        'OrganizeScreen manages session lifecycle and blocks deleting the last page',
        (tester) async {
      final doc = _makeInput('org1', 'two_pages.pdf');
      shellClient.nextPickedDocuments = [doc];
      gatekeeper.unencryptedResults[doc.contentUri] = PdfInspectionResultDto(
        isEncrypted: false,
        encryptionScheme: EncryptionSchemeDto.none,
        authRole: AuthRoleDto.unencrypted,
        pageCount: 2,
        permissions: _allAllowedPermsDto(),
        stagedPath: '/staged/org1.pdf',
        inputSha256: 'shaorg',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: OrganizeScreen(
            jobController: jobController,
            gatekeeper: gatekeeper,
            shellClient: shellClient,
          ),
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('organize_pick_pdf_button')),
      );
      await tester.pumpAndSettle();

      expect(gatekeeper.openedSessionUris, [doc.contentUri]);
      expect(find.text('Page 1'), findsOneWidget);
      expect(find.text('Page 2'), findsOneWidget);

      // Delete first page (leaving 1 page).
      await tester.tap(
        find.byKey(const ValueKey<String>('organize_delete_page_0')),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Page 1'), findsNothing);
      expect(find.text('Page 2'), findsOneWidget);

      // Attempt to delete the last remaining page: must be blocked.
      await tester.tap(
        find.byKey(const ValueKey<String>('organize_delete_page_1')),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Page 2'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('organize_last_page_notice')),
        findsOneWidget,
      );

      // Rotate CW and verify 90° indicator updates.
      await tester.tap(
        find.byKey(const ValueKey<String>('organize_rotate_cw_page_1')),
      );
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Rotation 90°'), findsOneWidget);

      // Disposing closes the native session.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(gatekeeper.closedSessionIds, contains('session_1'));
    });

    testWidgets(
        'JobResultsScreen enables FLAG_SECURE for encrypted/purge-on-exit artifacts and clears on dispose',
        (tester) async {
      final request = OperationRequest(
        jobId: 'job-sec-res',
        operationType: OperationType.pdfToImages,
        inputs: [_makeInput('in-sec', 'locked.pdf')],
        params: const PdfToImagesParams(
          format: ImageOutputFormat.jpeg,
          preset: QualityPreset.medium,
          packaging: MultiFilePackaging.zipArchive,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_page_{page}',
        requiredAuthRole: AuthRole.owner,
      );
      await jobController.enqueue(request);
      bridge.onJobStatusChanged('job-sec-res', JobStatusDto.running);
      bridge.onCompleted(
        PigeonDtoMapper.operationResultToDto(
          const OperationResult(
            jobId: 'job-sec-res',
            engineId: 'pdfium',
            engineVersion: '1.0',
            artifacts: [
              OutputArtifact(
                stagedPath: '/files/job_staging/job-sec-res/pages.zip',
                filename: 'pages.zip',
                mimeType: 'application/zip',
                sizeBytes: 8192,
                remainsPdfEncrypted: false,
                originatedFromEncryptedInput: true,
              ),
            ],
            metadataPolicyApplied: MetadataPolicy.remove,
            metadataSanitizationVerified: true,
            duration: Duration(seconds: 2),
            warningKeys: ['warnTargetSizeNotReached'],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      await tester.pumpWidget(
        MaterialApp(
          home: JobResultsScreen(
            jobId: 'job-sec-res',
            jobController: jobController,
            shellClient: shellClient,
          ),
        ),
      );
      await tester.pump();

      expect(shellClient.secureScreenCalls, [true]);
      expect(
        find.text(
          'Target file size could not be reached without exceeding quality limits.',
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(shellClient.secureScreenCalls, [true, false]);
    });

    testWidgets('JobProgressScreen scrolls without overflow at 200% font scale',
        (tester) async {
      final view = tester.view;
      view.physicalSize = const Size(360, 640);
      view.devicePixelRatio = 1.0;

      final request = OperationRequest(
        jobId: 'job-200-scale',
        operationType: OperationType.compress,
        inputs: [_makeInput('in-1', 'doc.pdf')],
        params: const CompressParams(
          mode: CompressionMode.lossy,
          preset: QualityPreset.medium,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.unencrypted,
      );
      await jobController.enqueue(request);
      bridge.onJobStatusChanged('job-200-scale', JobStatusDto.running);
      bridge.onFailed(
        'job-200-scale',
        OperationFailureDto(
          category: FailureCategoryDto.invalidInputOrRange,
          whatHappenedKey: 'errInvalidInputWhat',
          likelyCauseKey: 'errInvalidInputCause',
          correctiveActionKey: 'errInvalidInputAction',
          messageArgs: const {},
          isRetryable: false,
          requiresReauth: false,
          sanitizedDiagnostics: '',
        ),
      );
      await tester.pump();
      await tester.pump();

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
            child: JobProgressScreen(
              jobId: 'job-200-scale',
              jobController: jobController,
              shellClient: shellClient,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(find.text('Invalid input or page range.'), findsOneWidget);
    });

    testWidgets(
        'OrganizeScreen renders P100+ badges cleanly at 200% font scale',
        (tester) async {
      final doc = _makeInput('org105', 'big.pdf');
      shellClient.nextPickedDocuments = [doc];
      gatekeeper.unencryptedResults[doc.contentUri] = PdfInspectionResultDto(
        isEncrypted: false,
        encryptionScheme: EncryptionSchemeDto.none,
        authRole: AuthRoleDto.unencrypted,
        pageCount: 105,
        permissions: _allAllowedPermsDto(),
        stagedPath: '/staged/org105.pdf',
        inputSha256: 'sha105',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
            child: OrganizeScreen(
              jobController: jobController,
              gatekeeper: gatekeeper,
              shellClient: shellClient,
            ),
          ),
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('organize_pick_pdf_button')),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final listFinder = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.text('P105'),
        800,
        scrollable: listFinder,
        maxScrolls: 100,
      );
      expect(find.text('P105'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('FileOrderTile exposes Semantics container and Move actions',
        (tester) async {
      final semanticsHandle = tester.ensureSemantics();
      var moved = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FileOrderTile(
              itemId: 'item-1',
              index: 1,
              totalCount: 3,
              title: 'doc.pdf',
              onMoveEarlier: () => moved = true,
              onMoveLater: () {},
            ),
          ),
        ),
      );

      final node = tester.getSemantics(
        find.byKey(const ValueKey<String>('order_tile_item-1')),
      );
      expect(node.label, contains('doc.pdf, item 2 of 3'));
      expect(node.getSemanticsData().customSemanticsActionIds, isNotEmpty);

      await tester.tap(
        find.byKey(const ValueKey<String>('move_earlier_item-1')),
      );
      await tester.pump();
      expect(moved, isTrue);
      semanticsHandle.dispose();
    });

    test(
        'MethodChannelPlatformShellClient ref-counts FLAG_SECURE and validates SAF URIs/names',
        () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final recordedSecureCalls = <bool>[];

      messenger.setMockMethodCallHandler(
        const MethodChannel(MethodChannelPlatformShellClient.channelName),
        (call) async {
          switch (call.method) {
            case 'setSecureScreen':
              final args = call.arguments as Map<Object?, Object?>;
              recordedSecureCalls.add(args['enabled'] as bool);
              return null;
            case 'pickDocuments':
              return <Map<String, Object?>>[
                {
                  'inputId': 'bad-file',
                  'contentUri': 'file:///sdcard/Download/evil.pdf',
                  'displayName': 'evil.pdf',
                  'mimeType': 'application/pdf',
                  'sizeBytes': 100,
                },
                {
                  'inputId': 'bad-fp',
                  'contentUri':
                      'content://com.offlinepdftoolbox.fileprovider/staging/out.pdf',
                  'displayName': 'out.pdf',
                  'mimeType': 'application/pdf',
                  'sizeBytes': 100,
                },
                {
                  'inputId': 'good-1',
                  'contentUri':
                      'content://com.android.providers.downloads/document/42',
                  'displayName': '../../secret\u202Egpj.pdf',
                  'mimeType': 'application/pdf',
                  'sizeBytes': 2048,
                },
              ];
            case 'pickSaveDestination':
              return 'file:///sdcard/Download/out.pdf';
            default:
              return null;
          }
        },
      );

      addTearDown(() {
        messenger.setMockMethodCallHandler(
          const MethodChannel(MethodChannelPlatformShellClient.channelName),
          null,
        );
      });

      final client = MethodChannelPlatformShellClient();

      // Overlapping secure-screen holders (e.g. OrganizeScreen + AuthPromptDialog)
      await client.setSecureScreen(enabled: true);
      expect(client.secureScreenRefCount, 1);
      await client.setSecureScreen(enabled: true);
      expect(client.secureScreenRefCount, 2);
      await client.setSecureScreen(enabled: false);
      expect(client.secureScreenRefCount, 1);
      expect(recordedSecureCalls, [true]);

      await client.setSecureScreen(enabled: false);
      expect(client.secureScreenRefCount, 0);
      expect(recordedSecureCalls, [true, false]);

      // Unmatched disable does not go negative or call channel.
      await client.setSecureScreen(enabled: false);
      expect(client.secureScreenRefCount, 0);
      expect(recordedSecureCalls, [true, false]);

      final picked = await client.pickDocuments(
        mimeTypes: const ['application/pdf'],
        allowMultiple: true,
      );
      expect(picked, hasLength(1));
      expect(picked.single.inputId, 'good-1');
      expect(picked.single.displayName.contains('..'), isFalse);
      expect(picked.single.displayName.contains('/'), isFalse);
      expect(picked.single.displayName.contains('\u202E'), isFalse);

      final rejectedSave = await client.pickSaveDestination(
        suggestedFilename: '../out.pdf',
        mimeType: 'application/pdf',
        isDirectoryTree: false,
      );
      expect(rejectedSave, isNull);
    });

    test(
        'UiLabels & AppLocalizations map all engine/warning keys in EN and EL without raw key fallback',
        () {
      const failureKeys = <String>[
        'errInvalidPasswordWhat',
        'errOwnerPasswordRequiredWhat',
        'errOwnerRoleUnverifiableWhat',
        'errUriAccessDeniedWhat',
        'errInvalidInputWhat',
        'errInvalidInputCause',
        'errInvalidInputAction',
        'errEmptyInputs',
        'errEmptyInputsCause',
        'errEmptyInputsAction',
        'errMergeMixedEncryptionRequiresChoice',
        'errUnsupportedEncryptionScheme',
        'errDecryptPolicyRequiresEncryptedInput',
        'errInvalidPageRange',
        'errInvalidSplitInterval',
        'errSplitRequiresMultiplePages',
        'errOrganizeRequiresAtLeastOnePage',
        'errOutputDirectoryUnavailable',
        'errInvalidOutputFilename',
        'errInvalidCustomDpi',
        'errInvalidCustomQuality',
        'errUnsupportedImageFormatWhat',
        'errImagePixelLimitWhat',
        'errCompressFailedWhat',
        'isolatedRenderBindFailed',
        'isolatedRenderBindTimeout',
        'isolatedRenderServiceDisconnected',
        'isolatedRenderInvalidInputFile',
        'isolatedRenderInvalidPageIndex',
        'isolatedRenderInvalidMaxEdge',
        'isolatedRenderInvalidCustomDpi',
        'isolatedRenderInvalidCustomQuality',
        'isolatedRenderPageFailed',
        'isolatedRenderInvalidOrEmptyPdf',
        'isolatedRenderPathContainmentViolation',
      ];

      for (final locale in AppLocalizations.supportedLocales) {
        for (final key in failureKeys) {
          final resolved = UiLabels.resolveFailureKey(key, locale: locale);
          expect(resolved, isNotEmpty);
          expect(resolved, isNot(equals(key)));
        }
        final unknownFailure = UiLabels.resolveFailureKey(
          'unknownInternalKey',
          locale: locale,
        );
        expect(unknownFailure, isNot('unknownInternalKey'));

        for (final warn in const [
          'warnNonReductionOutput',
          'warnImageDownsampled',
          'warnMetadataPartialStrip',
          'warnTargetSizeNotReached',
          'warnCompressedLargerThanOriginal',
          'warnNonReductionSkipped',
        ]) {
          final msg = UiLabels.warningKeyMessage(warn, locale: locale);
          expect(msg, isNotEmpty);
          expect(msg, isNot(equals(warn)));
        }
        expect(
          UiLabels.warningKeyMessage('unknownWarnKey', locale: locale),
          isNot('unknownWarnKey'),
        );
      }

      expect(
        UiLabels.formatDuration(
          const Duration(hours: 1, minutes: 2, seconds: 3),
          locale: const Locale('en'),
        ),
        '1h 2m 3s',
      );
      expect(
        UiLabels.formatDuration(
          const Duration(hours: 1, minutes: 2, seconds: 3),
          locale: const Locale('el'),
        ),
        '1ώ 2λ 3δ',
      );
    });

    testWidgets(
        'OfflinePdfToolboxApp restores interrupted jobs on startup and survives recovery errors',
        (tester) async {
      final req = OperationRequest(
        jobId: 'job-startup-rec',
        operationType: OperationType.compress,
        inputs: [_makeInput('in-1', 'startup.pdf')],
        params: const CompressParams(
          mode: CompressionMode.lossy,
          preset: QualityPreset.medium,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.owner,
      );
      bgGateway.nextRecoveryRecords = [
        JobRecoveryMetadataDto(
          jobId: 'job-startup-rec',
          operationType: OperationTypeDto.compress,
          request: PigeonDtoMapper.operationRequestToDto(req),
          status: JobStatusDto.interrupted,
          createdAtEpochMs:
              DateTime.utc(2026, 12, 6, 11).millisecondsSinceEpoch,
          interruptedAtEpochMs:
              DateTime.utc(2026, 12, 6, 11, 5).millisecondsSinceEpoch,
          requiresReauthOnRestart: true,
        ),
      ];

      await tester.pumpWidget(
        OfflinePdfToolboxApp(
          gatekeeper: gatekeeper,
          bridge: bridge,
          jobController: jobController,
          shellClient: shellClient,
        ),
      );
      await tester.pumpAndSettle();

      expect(jobController.jobById('job-startup-rec')?.status,
          JobStatus.interrupted);
      expect(
        find.byKey(const ValueKey<String>('resume_job_job-startup-rec')),
        findsOneWidget,
      );

      // Failure during getRecoveryRecords must never crash app startup.
      bgGateway.throwOnRecovery = true;
      await tester.pumpWidget(
        OfflinePdfToolboxApp(
          gatekeeper: gatekeeper,
          bridge: bridge,
          shellClient: shellClient,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'HomeScreen._resumeOrUnlockJob handles dispatch errors with SnackBar and zeroizes passwords',
        (tester) async {
      final req = OperationRequest(
        jobId: 'job-enc-resume',
        operationType: OperationType.compress,
        inputs: [_makeInput('in-1', 'locked.pdf')],
        params: const CompressParams(
          mode: CompressionMode.lossy,
          preset: QualityPreset.medium,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.owner,
      );
      jobController.restoreInterruptedJobs([
        JobRecoveryMetadata(
          jobId: 'job-enc-resume',
          operationType: OperationType.compress,
          request: req,
          interruptedAt: DateTime.utc(2026, 12, 6, 12),
          requiresReauthOnRestart: true,
        ),
      ]);
      bgGateway.throwOnEnqueue = true;

      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(
            jobController: jobController,
            shellClient: shellClient,
          ),
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('resume_job_job-enc-resume')),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey<String>('auth_password_field')),
        'OwnerPass!',
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('auth_unlock_button')),
      );
      await tester.pumpAndSettle();

      // Dispatch failure is caught gracefully and shown via localized SnackBar.
      expect(tester.takeException(), isNull);
      expect(
        find.text('Background processing was interrupted.'),
        findsOneWidget,
      );
      expect(
        bgGateway.enqueuedCredentials.single!.passwordsByInputId['in-1']!
            .every((b) => b == 0),
        isTrue,
      );
      expect(shellClient.secureScreenCalls, [true, false]);
    });

    testWidgets(
        'JobProgressScreen bypasses 10s announcement cooldown for terminal states',
        (tester) async {
      final announcements = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<dynamic>(
        SystemChannels.accessibility,
        (dynamic message) async {
          if (message is Map && message['type'] == 'announce') {
            final data = message['data'] as Map?;
            final text = data?['message'] as String?;
            if (text != null) announcements.add(text);
          }
          return null;
        },
      );
      addTearDown(() {
        messenger.setMockDecodedMessageHandler<dynamic>(
          SystemChannels.accessibility,
          null,
        );
      });

      final req = OperationRequest(
        jobId: 'job-announce-term',
        operationType: OperationType.compress,
        inputs: [_makeInput('in-1', 'doc.pdf')],
        params: const CompressParams(
          mode: CompressionMode.lossy,
          preset: QualityPreset.medium,
        ),
        metadataPolicy: MetadataPolicy.remove,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: AuthRole.unencrypted,
      );
      await jobController.enqueue(req);
      bridge.onJobStatusChanged('job-announce-term', JobStatusDto.running);
      await tester.pump();

      final fixedTime = DateTime.utc(2026, 12, 6, 12, 0, 0);
      await tester.pumpWidget(
        MaterialApp(
          home: JobProgressScreen(
            jobId: 'job-announce-term',
            jobController: jobController,
            shellClient: shellClient,
            autoNavigateToResults: false,
            announcementClock: () => fixedTime,
          ),
        ),
      );
      await tester.pump();
      expect(announcements, ['Compress PDF started.']);

      // Same timestamp (< 10s cooldown): terminal completed must bypass cooldown.
      bridge.onCompleted(
        PigeonDtoMapper.operationResultToDto(
          const OperationResult(
            jobId: 'job-announce-term',
            engineId: 'composite',
            engineVersion: '1.0',
            artifacts: [],
            metadataPolicyApplied: MetadataPolicy.remove,
            metadataSanitizationVerified: true,
            duration: Duration(seconds: 1),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(
        announcements,
        ['Compress PDF started.', 'Compress PDF completed.'],
      );
    });

    test(
        'MethodChannelPlatformShellClient serializes concurrent setSecureScreen calls',
        () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final recordedSecureCalls = <bool>[];
      final firstCallCompleter = Completer<void>();
      var callCount = 0;

      messenger.setMockMethodCallHandler(
        const MethodChannel(MethodChannelPlatformShellClient.channelName),
        (call) async {
          if (call.method == 'setSecureScreen') {
            callCount++;
            final args = call.arguments as Map<Object?, Object?>;
            recordedSecureCalls.add(args['enabled'] as bool);
            if (callCount == 1) {
              await firstCallCompleter.future;
            }
          }
          return null;
        },
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(
          const MethodChannel(MethodChannelPlatformShellClient.channelName),
          null,
        );
      });

      final client = MethodChannelPlatformShellClient();
      final f1 = client.setSecureScreen(enabled: true);
      final f2 = client.setSecureScreen(enabled: true);
      final f3 = client.setSecureScreen(enabled: false);
      final f4 = client.setSecureScreen(enabled: false);

      await Future<void>.delayed(Duration.zero);
      expect(recordedSecureCalls, [true]);

      firstCallCompleter.complete();
      await Future.wait([f1, f2, f3, f4]);
      expect(client.secureScreenRefCount, 0);
      expect(recordedSecureCalls, [true, false]);
    });

    testWidgets(
        'OrganizeScreen localizes CustomSemanticsAction and container semantics in Greek',
        (tester) async {
      final semanticsHandle = tester.ensureSemantics();
      final doc = _makeInput('org-el', 'el_doc.pdf');
      shellClient.nextPickedDocuments = [doc];
      gatekeeper.unencryptedResults[doc.contentUri] = PdfInspectionResultDto(
        isEncrypted: false,
        encryptionScheme: EncryptionSchemeDto.none,
        authRole: AuthRoleDto.unencrypted,
        pageCount: 2,
        permissions: _allAllowedPermsDto(),
        stagedPath: '/staged/el_doc.pdf',
        inputSha256: 'shael',
      );

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('el'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: OrganizeScreen(
            jobController: jobController,
            gatekeeper: gatekeeper,
            shellClient: shellClient,
          ),
        ),
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('organize_pick_pdf_button')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Οργάνωση PDF'), findsOneWidget);
      expect(find.text('Σελίδα 1'), findsOneWidget);
      expect(find.byTooltip('Μετακίνηση νωρίτερα'), findsNWidgets(2));
      expect(find.byTooltip('Μετακίνηση αργότερα'), findsNWidgets(2));

      final page0Semantics = tester.getSemantics(
        find.byKey(const ValueKey<String>('page_0')),
      );
      expect(page0Semantics.label, contains('Σελίδα 1'));
      expect(
        page0Semantics.getSemanticsData().customSemanticsActionIds,
        isNotEmpty,
      );
      semanticsHandle.dispose();
    });
  });
}
