import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_pdf_toolbox/main.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_dto_mapper.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/bridge/pdf_engine_api.g.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/compress_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/images_to_pdf_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/tools/pdf_to_images_screen.dart';

class _MockPlatformShellClient implements PlatformShellClient {
  List<InputReference> nextPickedDocuments = const <InputReference>[];
  final List<bool> secureScreenCalls = <bool>[];

  @override
  Future<List<InputReference>> pickDocuments({
    required List<String> mimeTypes,
    required bool allowMultiple,
  }) async {
    return nextPickedDocuments;
  }

  @override
  Future<String?> pickSaveDestination({
    required String suggestedFilename,
    required String mimeType,
    required bool isDirectoryTree,
  }) async =>
      null;

  @override
  Future<bool> openArtifact(ShareArtifactRef artifact) async => true;

  @override
  Future<bool> shareArtifacts(List<ShareArtifactRef> artifacts) async => true;

  @override
  Future<void> setSecureScreen({required bool enabled}) async {
    secureScreenCalls.add(enabled);
  }

  @override
  Future<StagingStats> getStagingStats() async =>
      const StagingStats(totalBytes: 0, retentionHours: 24);

  @override
  Future<int> clearManualStaging({
    List<String> protectedJobIds = const <String>[],
  }) async =>
      0;
}

class _MockGatekeeperGateway implements PdfGatekeeperGateway {
  PdfInspectionResultDto Function(String contentUri, String? password)?
      onInspect;

  final List<Uint8List> observedPasswordBuffers = <Uint8List>[];
  final List<String?> observedPasswords = <String?>[];

  @override
  Future<PdfInspectionResultDto> inspectAndAuthenticate(
    String contentUri,
    Uint8List? passwordBytes,
  ) async {
    String? decoded;
    if (passwordBytes != null) {
      observedPasswordBuffers.add(passwordBytes);
      decoded = utf8.decode(passwordBytes, allowMalformed: true);
    }
    observedPasswords.add(decoded);
    final handler = onInspect;
    if (handler != null) {
      return handler(contentUri, decoded);
    }
    return _unencryptedPdfDto();
  }

  @override
  Future<String> openSession(
    String contentUri,
    Uint8List? passwordBytes,
  ) async =>
      'session-1';

  @override
  Future<void> closeSession(String sessionId) async {}

  @override
  Future<ThumbnailResultDto> renderThumbnailToFile(
    String sessionId,
    int pageIndex,
    int maxEdgePx,
  ) async {
    return ThumbnailResultDto(
      filePath: '/data/user/0/app/cache/thumb.png',
      widthPx: 256,
      heightPx: 360,
    );
  }
}

class _MockBackgroundJobGateway implements BackgroundJobGateway {
  final List<OperationRequestDto> enqueuedRequests = <OperationRequestDto>[];
  final List<OperationCredentialsDto?> enqueuedCredentialDtos =
      <OperationCredentialsDto?>[];
  final List<Map<String, List<int>>> capturedPasswordSnapshots =
      <Map<String, List<int>>>[];

  @override
  Future<void> enqueueJob(
    OperationRequestDto request,
    OperationCredentialsDto? credentials,
  ) async {
    enqueuedRequests.add(request);
    enqueuedCredentialDtos.add(credentials);
    if (credentials != null) {
      capturedPasswordSnapshots.add({
        for (final entry in credentials.passwordsByInputId.entries)
          entry.key: List<int>.from(entry.value),
      });
    }
  }

  @override
  Future<void> cancelJob(String jobId) async {}

  @override
  Future<void> commitStagingToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  ) async {}

  @override
  Future<void> discardStaging(String jobId) async {}

  @override
  Future<List<JobRecoveryMetadataDto>> getRecoveryRecords() async =>
      const <JobRecoveryMetadataDto>[];
}

PdfPermissionFlagsDto _allAllowedFlags() => PdfPermissionFlagsDto(
      canPrint: true,
      canModifyContents: true,
      canCopyOrExtract: true,
      canModifyAnnotations: true,
      canFillForms: true,
      canExtractForAccessibility: true,
      canAssembleDocument: true,
      canPrintHighQuality: true,
    );

PdfPermissionFlagsDto _restrictedFlags() => PdfPermissionFlagsDto(
      canPrint: true,
      canModifyContents: false,
      canCopyOrExtract: false,
      canModifyAnnotations: false,
      canFillForms: false,
      canExtractForAccessibility: false,
      canAssembleDocument: false,
      canPrintHighQuality: false,
    );

PdfInspectionResultDto _unencryptedPdfDto({int pageCount = 8}) =>
    PdfInspectionResultDto(
      isEncrypted: false,
      encryptionScheme: EncryptionSchemeDto.none,
      authRole: AuthRoleDto.unencrypted,
      pageCount: pageCount,
      permissions: _allAllowedFlags(),
      stagedPath: '/data/user/0/app/files/staging/doc.pdf',
      inputSha256: 'abc123',
    );

PdfInspectionResultDto _encryptedPdfDto({
  required AuthRoleDto authRole,
  required PdfPermissionFlagsDto permissions,
  int pageCount = 5,
}) =>
    PdfInspectionResultDto(
      isEncrypted: true,
      encryptionScheme: EncryptionSchemeDto.aes256R6,
      authRole: authRole,
      pageCount: pageCount,
      permissions: permissions,
      stagedPath: '/data/user/0/app/files/staging/secret.pdf',
      inputSha256: 'deadbeef',
    );

InputReference _pdfInput({
  String id = 'pdf-1',
  String name = 'sample.pdf',
}) =>
    InputReference(
      inputId: id,
      contentUri: 'content://com.android.providers.downloads/document/$id',
      displayName: name,
      mimeType: 'application/pdf',
      sizeBytes: 102400,
    );

InputReference _imageInput(String id, String name, String mimeType) =>
    InputReference(
      inputId: id,
      contentUri: 'content://com.android.providers.media/images/$id',
      displayName: name,
      mimeType: mimeType,
      sizeBytes: 20480,
    );

void main() {
  late _MockPlatformShellClient shellClient;
  late _MockGatekeeperGateway gatekeeperGateway;
  late _MockBackgroundJobGateway backgroundGateway;
  late PigeonGatekeeperAdapter gatekeeper;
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
    gatekeeperGateway = _MockGatekeeperGateway();
    backgroundGateway = _MockBackgroundJobGateway();
    gatekeeper = PigeonGatekeeperAdapter(gateway: gatekeeperGateway);
    bridge = PigeonBackgroundJobBridge(gateway: backgroundGateway);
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

  Widget wrapApp(Widget child) => MaterialApp(home: child);

  group('ImagesToPdfScreen (Tool 4)', () {
    testWidgets(
      'naturally sorts picked images (img2 before img10) and reorders via '
      'Move Earlier / Move Later with Semantics',
      (tester) async {
        final semanticsHandle = tester.ensureSemantics();

        shellClient.nextPickedDocuments = [
          _imageInput('img-10', 'img10.jpg', 'image/jpeg'),
          _imageInput('img-2', 'img2.jpg', 'image/jpeg'),
          _imageInput('img-1', 'img1.png', 'image/png'),
        ];

        String? enqueuedJobId;
        await tester.pumpWidget(
          wrapApp(
            ImagesToPdfScreen(
              jobController: jobController,
              gatekeeper: gatekeeper,
              shellClient: shellClient,
              onJobEnqueued: (id) => enqueuedJobId = id,
            ),
          ),
        );

        await tester.tap(find.text('Select Images'));
        await tester.pumpAndSettle();

        // Natural sort: img1.png, img2.jpg, img10.jpg
        final yImg1 =
            tester.getTopLeft(find.byKey(const ValueKey<String>('img-1'))).dy;
        final yImg2 =
            tester.getTopLeft(find.byKey(const ValueKey<String>('img-2'))).dy;
        final yImg10 =
            tester.getTopLeft(find.byKey(const ValueKey<String>('img-10'))).dy;
        expect(yImg1, lessThan(yImg2));
        expect(yImg2, lessThan(yImg10));

        // Semantics node exposes custom actions and >= 48dp touch targets.
        final img2Semantics =
            tester.getSemantics(find.byKey(const ValueKey<String>('img-2')));
        expect(img2Semantics.label, contains('item 2 of 3'));
        expect(
          img2Semantics.getSemanticsData().customSemanticsActionIds,
          isNotEmpty,
        );

        final moveLaterBtn = find.descendant(
          of: find.byKey(const ValueKey<String>('img-2')),
          matching: find.byTooltip('Move Later'),
        );
        expect(tester.getSize(moveLaterBtn).width, greaterThanOrEqualTo(48));
        expect(tester.getSize(moveLaterBtn).height, greaterThanOrEqualTo(48));

        // Move img2 later -> order becomes img1, img10, img2.
        await tester.tap(moveLaterBtn);
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(find.byKey(const ValueKey<String>('img-10'))).dy,
          lessThan(
            tester.getTopLeft(find.byKey(const ValueKey<String>('img-2'))).dy,
          ),
        );

        // Move img10 earlier -> order becomes img10, img1, img2.
        final moveEarlierBtn = find.descendant(
          of: find.byKey(const ValueKey<String>('img-10')),
          matching: find.byTooltip('Move Earlier'),
        );
        await tester.tap(moveEarlierBtn);
        await tester.pumpAndSettle();

        final createButton = find.widgetWithText(FilledButton, 'Create PDF');
        await tester.ensureVisible(createButton);
        await tester.pumpAndSettle();
        await tester.tap(createButton);
        await tester.pumpAndSettle();

        expect(enqueuedJobId, isNotNull);
        expect(backgroundGateway.enqueuedRequests, hasLength(1));
        final dto = backgroundGateway.enqueuedRequests.single;
        expect(dto.operationType, OperationTypeDto.imagesToPdf);
        expect(dto.metadataPolicy, MetadataPolicyDto.remove);
        expect(
          dto.inputs.map((i) => i.inputId).toList(),
          ['img-10', 'img-1', 'img-2'],
        );
        semanticsHandle.dispose();
      },
    );

    testWidgets(
      'validates Custom DPI (72..600) and Quality (10..100) inline',
      (tester) async {
        shellClient.nextPickedDocuments = [
          _imageInput('img-2', 'img2.jpg', 'image/jpeg'),
        ];

        await tester.pumpWidget(
          wrapApp(
            ImagesToPdfScreen(
              jobController: jobController,
              gatekeeper: gatekeeper,
              shellClient: shellClient,
            ),
          ),
        );

        await tester.tap(find.text('Select Images'));
        await tester.pumpAndSettle();

        final customChip = find.widgetWithText(ChoiceChip, 'Custom');
        await tester.ensureVisible(customChip);
        await tester.pumpAndSettle();
        await tester.tap(customChip);
        await tester.pumpAndSettle();

        final dpiField = find.widgetWithText(TextField, 'DPI (72–600)');
        final qualityField = find.widgetWithText(TextField, 'Quality (10–100)');

        // Invalid DPI below 72 blocks submission.
        await tester.enterText(dpiField, '71');
        await tester.pumpAndSettle();
        expect(find.text('Enter DPI between 72 and 600.'), findsOneWidget);

        var submitBtn = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Create PDF'),
        );
        expect(submitBtn.onPressed, isNull);

        // Invalid DPI above 600 blocks submission.
        await tester.enterText(dpiField, '601');
        await tester.pumpAndSettle();
        expect(find.text('Enter DPI between 72 and 600.'), findsOneWidget);

        // Valid DPI + invalid Quality (9 and 101) blocks submission.
        await tester.enterText(dpiField, '240');
        await tester.enterText(qualityField, '9');
        await tester.pumpAndSettle();
        expect(
          find.text('Enter quality between 10 and 100.'),
          findsOneWidget,
        );
        submitBtn = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Create PDF'),
        );
        expect(submitBtn.onPressed, isNull);

        await tester.enterText(qualityField, '101');
        await tester.pumpAndSettle();
        expect(
          find.text('Enter quality between 10 and 100.'),
          findsOneWidget,
        );

        // Valid DPI and Quality enables submission and enqueues Custom params.
        await tester.enterText(qualityField, '88');
        await tester.pumpAndSettle();

        final createButton = find.widgetWithText(FilledButton, 'Create PDF');
        await tester.ensureVisible(createButton);
        await tester.pumpAndSettle();
        await tester.tap(createButton);
        await tester.pumpAndSettle();

        expect(backgroundGateway.enqueuedRequests, hasLength(1));
        final params = PigeonDtoMapper.decodeParamsJson(
          backgroundGateway.enqueuedRequests.single.paramsJson,
          expectedType: OperationType.imagesToPdf,
        ) as ImagesToPdfParams;
        expect(params.preset, QualityPreset.custom);
        expect(params.customDpi, 240);
        expect(params.customQuality, 88);
      },
    );
  });

  group('PdfToImagesScreen (Tool 5)', () {
    testWidgets(
      'blocks custom pattern missing {page} and submits selected format & '
      'packaging',
      (tester) async {
        shellClient.nextPickedDocuments = [_pdfInput()];
        gatekeeperGateway.onInspect = (_, __) => _unencryptedPdfDto();

        await tester.pumpWidget(
          wrapApp(
            PdfToImagesScreen(
              jobController: jobController,
              gatekeeper: gatekeeper,
              shellClient: shellClient,
            ),
          ),
        );

        await tester.tap(find.text('Select PDF'));
        await tester.pumpAndSettle();

        // Select WebP + High + SAF folder.
        await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'WEBP'));
        await tester.tap(find.widgetWithText(ChoiceChip, 'WEBP'));
        await tester.pumpAndSettle();

        await tester.ensureVisible(
          find.widgetWithText(ChoiceChip, 'High (300 DPI / Q92)'),
        );
        await tester.tap(
          find.widgetWithText(ChoiceChip, 'High (300 DPI / Q92)'),
        );
        await tester.pumpAndSettle();

        await tester
            .ensureVisible(find.widgetWithText(ChoiceChip, 'SAF folder'));
        await tester.tap(find.widgetWithText(ChoiceChip, 'SAF folder'));
        await tester.pumpAndSettle();

        // Missing {page} blocks submission.
        final patternField =
            find.widgetWithText(TextField, 'Output Filename Pattern');
        await tester.ensureVisible(patternField);
        await tester.enterText(patternField, '{name}_export');
        await tester.pumpAndSettle();

        expect(
          find.text('Multi-file pattern must include {page}.'),
          findsOneWidget,
        );
        final blockedSubmit = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Convert to Images'),
        );
        expect(blockedSubmit.onPressed, isNull);

        // Restoring {page} enables submission.
        await tester.enterText(patternField, '{name}_p_{page}');
        await tester.pumpAndSettle();

        final submitFinder =
            find.widgetWithText(FilledButton, 'Convert to Images');
        await tester.ensureVisible(submitFinder);
        await tester.pumpAndSettle();
        await tester.tap(submitFinder);
        await tester.pumpAndSettle();

        expect(backgroundGateway.enqueuedRequests, hasLength(1));
        final dto = backgroundGateway.enqueuedRequests.single;
        expect(dto.operationType, OperationTypeDto.pdfToImages);
        expect(dto.namingPattern, '{name}_p_{page}');
        final params = PigeonDtoMapper.decodeParamsJson(
          dto.paramsJson,
          expectedType: OperationType.pdfToImages,
        ) as PdfToImagesParams;
        expect(params.format, ImageOutputFormat.webp);
        expect(params.preset, QualityPreset.high);
        expect(params.packaging, MultiFilePackaging.safDirectory);
      },
    );

    testWidgets(
      'validates Custom DPI (72..600) and Quality (10..100) inline',
      (tester) async {
        shellClient.nextPickedDocuments = [_pdfInput()];
        gatekeeperGateway.onInspect = (_, __) => _unencryptedPdfDto();

        await tester.pumpWidget(
          wrapApp(
            PdfToImagesScreen(
              jobController: jobController,
              gatekeeper: gatekeeper,
              shellClient: shellClient,
            ),
          ),
        );

        await tester.tap(find.text('Select PDF'));
        await tester.pumpAndSettle();

        final customChip = find.widgetWithText(ChoiceChip, 'Custom');
        await tester.ensureVisible(customChip);
        await tester.pumpAndSettle();
        await tester.tap(customChip);
        await tester.pumpAndSettle();

        final dpiField = find.widgetWithText(TextField, 'DPI (72–600)');
        final qualityField = find.widgetWithText(TextField, 'Quality (10–100)');

        await tester.enterText(dpiField, '71');
        await tester.pumpAndSettle();
        expect(find.text('Enter DPI between 72 and 600.'), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Convert to Images'),
              )
              .onPressed,
          isNull,
        );

        await tester.enterText(dpiField, '601');
        await tester.pumpAndSettle();
        expect(find.text('Enter DPI between 72 and 600.'), findsOneWidget);

        await tester.enterText(dpiField, '240');
        await tester.enterText(qualityField, '9');
        await tester.pumpAndSettle();
        expect(
          find.text('Enter quality between 10 and 100.'),
          findsOneWidget,
        );
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Convert to Images'),
              )
              .onPressed,
          isNull,
        );

        await tester.enterText(qualityField, '101');
        await tester.pumpAndSettle();
        expect(
          find.text('Enter quality between 10 and 100.'),
          findsOneWidget,
        );

        await tester.enterText(qualityField, '88');
        await tester.pumpAndSettle();

        final submitFinder =
            find.widgetWithText(FilledButton, 'Convert to Images');
        await tester.ensureVisible(submitFinder);
        await tester.pumpAndSettle();
        await tester.tap(submitFinder);
        await tester.pumpAndSettle();

        expect(backgroundGateway.enqueuedRequests, hasLength(1));
        final params = PigeonDtoMapper.decodeParamsJson(
          backgroundGateway.enqueuedRequests.single.paramsJson,
          expectedType: OperationType.pdfToImages,
        ) as PdfToImagesParams;
        expect(params.preset, QualityPreset.custom);
        expect(params.customDpi, 240);
        expect(params.customQuality, 88);
      },
    );

    testWidgets(
      'gates passworded PDFs via PdfSecurityPolicy, shows ADR-004 purge '
      'notice, and zeroizes credential buffers',
      (tester) async {
        shellClient.nextPickedDocuments = [
          _pdfInput(id: 'enc-1', name: 'locked.pdf'),
        ];
        gatekeeperGateway.onInspect = (_, password) {
          if (password == null || password.isEmpty) {
            return _encryptedPdfDto(
              authRole: AuthRoleDto.none,
              permissions: _restrictedFlags(),
            );
          }
          if (password == 'user-no-extract') {
            return _encryptedPdfDto(
              authRole: AuthRoleDto.user,
              permissions: _restrictedFlags(),
            );
          }
          return _encryptedPdfDto(
            authRole: AuthRoleDto.owner,
            permissions: _allAllowedFlags(),
          );
        };

        await tester.pumpWidget(
          wrapApp(
            PdfToImagesScreen(
              jobController: jobController,
              gatekeeper: gatekeeper,
              shellClient: shellClient,
            ),
          ),
        );

        await tester.tap(find.text('Select PDF'));
        await tester.pumpAndSettle();

        // Session-end purge notice + FLAG_SECURE + blocked submit.
        expect(
          find.textContaining('purged automatically from staging'),
          findsOneWidget,
        );
        expect(shellClient.secureScreenCalls, contains(true));
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Convert to Images'),
              )
              .onPressed,
          isNull,
        );

        // Verify password input disables IME personalized learning & autofill.
        final pwFinder = find.widgetWithText(TextField, 'PDF Password');
        final pwWidget = tester.widget<TextField>(pwFinder);
        expect(pwWidget.obscureText, isTrue);
        expect(pwWidget.enableIMEPersonalizedLearning, isFalse);
        expect(pwWidget.enableSuggestions, isFalse);
        expect(pwWidget.autocorrect, isFalse);
        expect(pwWidget.autofillHints, anyOf(isNull, isEmpty));

        // User role without canCopyOrExtract stays blocked.
        await tester.enterText(pwFinder, 'user-no-extract');
        await tester.tap(find.widgetWithText(FilledButton, 'Unlock PDF'));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Convert to Images'),
              )
              .onPressed,
          isNull,
        );

        // Owner password unlocks and submits.
        await tester.enterText(pwFinder, 'owner-secret');
        await tester.tap(find.widgetWithText(FilledButton, 'Unlock PDF'));
        await tester.pumpAndSettle();

        final submitFinder =
            find.widgetWithText(FilledButton, 'Convert to Images');
        await tester.ensureVisible(submitFinder);
        await tester.pumpAndSettle();
        await tester.tap(submitFinder);
        await tester.pumpAndSettle();

        expect(backgroundGateway.enqueuedRequests, hasLength(1));
        expect(
          backgroundGateway.enqueuedRequests.single.requiredAuthRole,
          AuthRoleDto.owner,
        );
        expect(
          utf8.decode(
            backgroundGateway.capturedPasswordSnapshots.single['enc-1']!,
          ),
          'owner-secret',
        );
        // Transient password buffers were zeroized in finally blocks.
        for (final buf in gatekeeperGateway.observedPasswordBuffers) {
          expect(buf.every((b) => b == 0), isTrue);
        }
        final sentDto = backgroundGateway.enqueuedCredentialDtos.single!;
        expect(
          sentDto.passwordsByInputId['enc-1']!.every((b) => b == 0),
          isTrue,
        );
      },
    );
  });

  group('CompressScreen (Tool 6)', () {
    testWidgets(
      'disables target size on Lossless and accepts comma decimal (2,5) on '
      'Lossy',
      (tester) async {
        shellClient.nextPickedDocuments = [_pdfInput()];
        gatekeeperGateway.onInspect = (_, __) => _unencryptedPdfDto();

        await tester.pumpWidget(
          wrapApp(
            CompressScreen(
              jobController: jobController,
              gatekeeper: gatekeeper,
              shellClient: shellClient,
            ),
          ),
        );

        await tester.tap(find.text('Select PDF'));
        await tester.pumpAndSettle();

        // Enter comma decimal 2,5 in Lossy mode.
        final targetFieldFinder = find.widgetWithText(
          TextField,
          'Target file size (MB, optional)',
        );
        await tester.ensureVisible(targetFieldFinder);
        await tester.enterText(targetFieldFinder, '2,5');
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'High'));
        await tester.tap(find.widgetWithText(ChoiceChip, 'High'));
        await tester.pumpAndSettle();

        final submitFinder = find.widgetWithText(FilledButton, 'Compress PDF');
        await tester.ensureVisible(submitFinder);
        await tester.pumpAndSettle();
        await tester.tap(submitFinder);
        await tester.pumpAndSettle();

        expect(backgroundGateway.enqueuedRequests, hasLength(1));
        final lossyParams = PigeonDtoMapper.decodeParamsJson(
          backgroundGateway.enqueuedRequests.first.paramsJson,
          expectedType: OperationType.compress,
        ) as CompressParams;
        expect(lossyParams.mode, CompressionMode.lossy);
        expect(lossyParams.preset, QualityPreset.high);
        expect(lossyParams.targetSizeBytes, (2.5 * 1024 * 1024).round());

        // Switching to Lossless disables target size field and omits targetSizeBytes.
        await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'Lossless'));
        await tester.tap(find.widgetWithText(ChoiceChip, 'Lossless'));
        await tester.pumpAndSettle();

        final disabledTargetField = tester.widget<TextField>(targetFieldFinder);
        expect(disabledTargetField.enabled, isFalse);
        expect(
          find.textContaining('Target file size is disabled in Lossless mode'),
          findsOneWidget,
        );

        await tester.ensureVisible(submitFinder);
        await tester.pumpAndSettle();
        await tester.tap(submitFinder);
        await tester.pumpAndSettle();

        expect(backgroundGateway.enqueuedRequests, hasLength(2));
        final losslessParams = PigeonDtoMapper.decodeParamsJson(
          backgroundGateway.enqueuedRequests.last.paramsJson,
          expectedType: OperationType.compress,
        ) as CompressParams;
        expect(losslessParams.mode, CompressionMode.lossless);
        expect(losslessParams.targetSizeBytes, isNull);
      },
    );

    testWidgets(
      'blocks user-role encrypted PDFs while allowing owner-role submission '
      'with optional owner-only decrypt toggle',
      (tester) async {
        shellClient.nextPickedDocuments = [
          _pdfInput(id: 'enc-2', name: 'restricted.pdf'),
        ];
        gatekeeperGateway.onInspect = (_, password) {
          if (password == null || password.isEmpty) {
            return _encryptedPdfDto(
              authRole: AuthRoleDto.none,
              permissions: _restrictedFlags(),
            );
          }
          if (password == 'user-pass') {
            return _encryptedPdfDto(
              authRole: AuthRoleDto.user,
              permissions: _restrictedFlags(),
            );
          }
          return _encryptedPdfDto(
            authRole: AuthRoleDto.owner,
            permissions: _allAllowedFlags(),
          );
        };

        await tester.pumpWidget(
          wrapApp(
            CompressScreen(
              jobController: jobController,
              gatekeeper: gatekeeper,
              shellClient: shellClient,
            ),
          ),
        );

        await tester.tap(find.text('Select PDF'));
        await tester.pumpAndSettle();

        // User-role encrypted PDF is blocked and owner decrypt toggle is absent.
        final pwFinder = find.widgetWithText(TextField, 'PDF Password');
        await tester.enterText(pwFinder, 'user-pass');
        await tester.tap(find.widgetWithText(FilledButton, 'Unlock PDF'));
        await tester.pumpAndSettle();

        // Password controller is cleared immediately after unlock attempt.
        expect(tester.widget<TextField>(pwFinder).controller!.text, isEmpty);

        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Compress PDF'),
              )
              .onPressed,
          isNull,
        );
        expect(
          find.text('Remove encryption from output (owner-authorized)'),
          findsNothing,
        );

        // Owner-role unlocks compression and reveals the owner-only decrypt toggle.
        await tester.enterText(pwFinder, 'owner-pass');
        await tester.tap(find.widgetWithText(FilledButton, 'Unlock PDF'));
        await tester.pumpAndSettle();

        final decryptSwitch = find.widgetWithText(
          SwitchListTile,
          'Remove encryption from output (owner-authorized)',
        );
        expect(decryptSwitch, findsOneWidget);
        await tester.ensureVisible(decryptSwitch);
        await tester.tap(decryptSwitch);
        await tester.pumpAndSettle();

        expect(
          find.textContaining('Decrypted output derived from an encrypted PDF'),
          findsOneWidget,
        );

        final submitFinder = find.widgetWithText(FilledButton, 'Compress PDF');
        await tester.ensureVisible(submitFinder);
        await tester.pumpAndSettle();
        await tester.tap(submitFinder);
        await tester.pumpAndSettle();

        expect(backgroundGateway.enqueuedRequests, hasLength(1));
        final dto = backgroundGateway.enqueuedRequests.single;
        expect(dto.requiredAuthRole, AuthRoleDto.owner);
        expect(
          dto.outputEncryptionPolicy,
          OutputEncryptionPolicyDto.decryptOwnerAuthorized,
        );
        expect(
          utf8.decode(
            backgroundGateway.capturedPasswordSnapshots.single['enc-2']!,
          ),
          'owner-pass',
        );
        for (final buf in gatekeeperGateway.observedPasswordBuffers) {
          expect(buf.every((b) => b == 0), isTrue);
        }
        final sentDto = backgroundGateway.enqueuedCredentialDtos.single!;
        expect(
          sentDto.passwordsByInputId['enc-2']!.every((b) => b == 0),
          isTrue,
        );
      },
    );

    testWidgets(
      'CustomQualityFields stacks cleanly at 200% font scale without overflow',
      (tester) async {
        final view = tester.view;
        view.physicalSize = const Size(360, 640);
        view.devicePixelRatio = 1.0;

        shellClient.nextPickedDocuments = [
          _imageInput('img-scale', 'scale.jpg', 'image/jpeg'),
        ];

        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
              child: ImagesToPdfScreen(
                jobController: jobController,
                gatekeeper: gatekeeper,
                shellClient: shellClient,
              ),
            ),
          ),
        );

        await tester.tap(find.text('Select Images'));
        await tester.pumpAndSettle();

        final customChip = find.widgetWithText(ChoiceChip, 'Custom');
        await tester.ensureVisible(customChip);
        await tester.pumpAndSettle();
        await tester.tap(customChip);
        await tester.pumpAndSettle();

        final dpiField = find.widgetWithText(TextField, 'DPI (72–600)');
        final qualityField = find.widgetWithText(TextField, 'Quality (10–100)');
        expect(dpiField, findsOneWidget);
        expect(qualityField, findsOneWidget);

        // Stacked vertically at 200% font scale (DPI sits above Quality).
        expect(
          tester.getTopLeft(dpiField).dy,
          lessThan(tester.getTopLeft(qualityField).dy),
        );
        expect(tester.getSize(dpiField).width, greaterThan(250));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
