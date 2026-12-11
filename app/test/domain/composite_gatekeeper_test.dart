import 'package:flutter_test/flutter_test.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

class _FakeGatekeeper implements PdfEngineAdapter {
  _FakeGatekeeper({
    required this.inspection,
    Set<OperationType>? supportedOperations,
  }) : _supportedOperations = supportedOperations ??
            const {
              OperationType.inspect,
              OperationType.merge,
              OperationType.split,
              OperationType.organize,
              OperationType.compress,
            };

  final PdfInspectionResult inspection;
  final Set<OperationType> _supportedOperations;
  int authenticateCalls = 0;
  int inspectCalls = 0;

  @override
  PdfEngineCapabilities get capabilities => PdfEngineCapabilities(
        engineId: 'fake_pdfbox',
        engineVersion: '1.0',
        supportedOperations: _supportedOperations,
        supportedImageFormats: const {},
        canDistinguishUserVsOwnerAuth: true,
        preservesEncryptionOnOutput: true,
        ioMode: EngineIoMode.stagedFile,
        memoryProfile: EngineMemoryProfile.jvmTempFileBacked,
        cancellationGranularity: CancellationGranularity.pageBoundary,
        minApi: 31,
        supportedAbis: const {'arm64-v8a'},
      );

  @override
  Future<EngineOutcome<PdfInspectionResult>> authenticate(
    PdfDataSource source,
    OperationCredentials? credentials,
  ) async {
    authenticateCalls++;
    return EngineSuccess(inspection);
  }

  @override
  Future<void> cancel(String jobId) async {}

  @override
  Future<EngineOutcome<OperationResult>> compress(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<OperationResult>> imagesToPdf(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<PdfInspectionResult>> inspect(
    PdfDataSource source, {
    OperationCredentials? credentials,
  }) async {
    inspectCalls++;
    return EngineSuccess(inspection);
  }

  @override
  Future<EngineOutcome<OperationResult>> merge(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<DocumentSession>> openSession(
    PdfDataSource source,
  ) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<OperationResult>> organize(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<OperationResult>> pdfToImages(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<PdfPermissions>> queryPermissions(
    PdfDataSource source, {
    OperationCredentials? credentials,
  }) async =>
      EngineSuccess(inspection.permissions);

  @override
  Future<EngineOutcome<String>> renderThumbnail(
    PdfDataSource source, {
    required int pageIndex,
    required int maxEdgePx,
    OperationCredentials? credentials,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<OperationResult>> split(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();
}

class _SpySecondaryEngine implements PdfEngineAdapter {
  int compressCalls = 0;
  int pdfToImagesCalls = 0;
  int openSessionCalls = 0;
  int renderThumbnailCalls = 0;

  @override
  PdfEngineCapabilities get capabilities => const PdfEngineCapabilities(
        engineId: 'spy_secondary',
        engineVersion: '1.0',
        supportedOperations: {
          OperationType.compress,
          OperationType.pdfToImages,
          OperationType.imagesToPdf,
        },
        supportedImageFormats: {
          ImageOutputFormat.jpeg,
          ImageOutputFormat.png,
          ImageOutputFormat.webp,
        },
        canDistinguishUserVsOwnerAuth: false,
        preservesEncryptionOnOutput: false,
        ioMode: EngineIoMode.stagedFile,
        memoryProfile: EngineMemoryProfile.streamingNative,
        cancellationGranularity: CancellationGranularity.pageBoundary,
        minApi: 31,
        supportedAbis: {'arm64-v8a'},
      );

  @override
  Future<EngineOutcome<OperationResult>> compress(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async {
    compressCalls++;
    return EngineSuccess(
      OperationResult(
        jobId: request.jobId,
        engineId: capabilities.engineId,
        engineVersion: capabilities.engineVersion,
        artifacts: const [],
        metadataPolicyApplied: request.metadataPolicy,
        metadataSanitizationVerified: true,
        duration: Duration.zero,
      ),
    );
  }

  @override
  Future<EngineOutcome<OperationResult>> pdfToImages(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async {
    pdfToImagesCalls++;
    return EngineSuccess(
      OperationResult(
        jobId: request.jobId,
        engineId: capabilities.engineId,
        engineVersion: capabilities.engineVersion,
        artifacts: const [],
        metadataPolicyApplied: request.metadataPolicy,
        metadataSanitizationVerified: true,
        duration: Duration.zero,
      ),
    );
  }

  @override
  Future<void> cancel(String jobId) async {}

  @override
  Future<EngineOutcome<PdfInspectionResult>> authenticate(
    PdfDataSource source,
    OperationCredentials? credentials,
  ) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<OperationResult>> imagesToPdf(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<PdfInspectionResult>> inspect(
    PdfDataSource source, {
    OperationCredentials? credentials,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<OperationResult>> merge(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<DocumentSession>> openSession(
    PdfDataSource source,
  ) async {
    openSessionCalls++;
    return const EngineError(
      OperationFailure(
        category: FailureCategory.unsupportedFeature,
        whatHappenedKey: 'errUnsupportedFeatureWhat',
        likelyCauseKey: 'errUnsupportedFeatureCause',
        correctiveActionKey: 'errUnsupportedFeatureAction',
        isRetryable: false,
        requiresReauth: false,
      ),
    );
  }

  @override
  Future<EngineOutcome<OperationResult>> organize(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<PdfPermissions>> queryPermissions(
    PdfDataSource source, {
    OperationCredentials? credentials,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<String>> renderThumbnail(
    PdfDataSource source, {
    required int pageIndex,
    required int maxEdgePx,
    OperationCredentials? credentials,
  }) =>
      throw UnimplementedError();

  @override
  Future<EngineOutcome<OperationResult>> split(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) =>
      throw UnimplementedError();
}

void main() {
  test(
    'CompositePdfEngine never invokes secondary engines when PdfSecurityPolicy denies',
    () async {
      final gatekeeper = _FakeGatekeeper(
        inspection: const PdfInspectionResult(
          isEncrypted: true,
          encryptionScheme: EncryptionScheme.aes256R6,
          authRole: AuthRole.user,
          pageCount: 5,
          permissions: PdfPermissions.allRestricted(),
        ),
      );
      final heavyOps = _SpySecondaryEngine();
      final renderer = _SpySecondaryEngine();
      final composite = CompositePdfEngine(
        gatekeeper: gatekeeper,
        heavyOps: heavyOps,
        renderer: renderer,
      );

      const source = StagedFileSource(
        inputId: 'in-1',
        stagedPath: '/tmp/in.pdf',
        sha256: 'abc',
        sizeBytes: 1024,
      );
      const sink = StagedFileSink(stagingDirectory: '/tmp/out');

      final compressOutcome = await composite.compress(
        const OperationRequest(
          jobId: 'job-1',
          operationType: OperationType.compress,
          inputs: [],
          params: CompressParams(
            mode: CompressionMode.lossy,
            preset: QualityPreset.medium,
          ),
          metadataPolicy: MetadataPolicy.remove,
          outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
          outputDestination: StagingOutputDestination(),
          namingPattern: '{name}_compressed.pdf',
          requiredAuthRole: AuthRole.owner,
        ),
        source,
        sink,
      );

      expect(
        compressOutcome,
        isA<EngineError<OperationResult>>().having(
          (e) => e.failure.category,
          'category',
          FailureCategory.ownerPasswordRequired,
        ),
      );
      expect(gatekeeper.authenticateCalls, 1);
      expect(heavyOps.compressCalls, 0);
      expect(renderer.pdfToImagesCalls, 0);
    },
  );

  test(
    'CompositePdfEngine routes lossless compress to heavyOps when gatekeeper is inspect-only',
    () async {
      final gatekeeper = _FakeGatekeeper(
        inspection: const PdfInspectionResult(
          isEncrypted: false,
          encryptionScheme: EncryptionScheme.none,
          authRole: AuthRole.unencrypted,
          pageCount: 4,
          permissions: PdfPermissions.allAllowed(),
        ),
        supportedOperations: const {OperationType.inspect},
      );
      final heavyOps = _SpySecondaryEngine();
      final renderer = _SpySecondaryEngine();
      final composite = CompositePdfEngine(
        gatekeeper: gatekeeper,
        heavyOps: heavyOps,
        renderer: renderer,
      );

      const source = StagedFileSource(
        inputId: 'in-1',
        stagedPath: '/tmp/in.pdf',
        sha256: 'abc',
        sizeBytes: 1024,
      );
      const sink = StagedFileSink(stagingDirectory: '/tmp/out');

      final outcome = await composite.compress(
        const OperationRequest(
          jobId: 'job-lossless',
          operationType: OperationType.compress,
          inputs: [],
          params: CompressParams(
            mode: CompressionMode.lossless,
            preset: QualityPreset.medium,
          ),
          metadataPolicy: MetadataPolicy.remove,
          outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
          outputDestination: StagingOutputDestination(),
          namingPattern: '{name}_compressed.pdf',
          requiredAuthRole: AuthRole.unencrypted,
        ),
        source,
        sink,
      );

      expect(outcome, isA<EngineSuccess<OperationResult>>());
      expect(gatekeeper.authenticateCalls, 1);
      expect(heavyOps.compressCalls, 1);
    },
  );

  test(
    'CompositePdfEngine runs gatekeeper before renderer on openSession and renderThumbnail',
    () async {
      final gatekeeper = _FakeGatekeeper(
        inspection: const PdfInspectionResult(
          isEncrypted: true,
          encryptionScheme: EncryptionScheme.unsupported,
          authRole: AuthRole.unknown,
          pageCount: 1,
          permissions: PdfPermissions.allRestricted(),
        ),
      );
      final renderer = _SpySecondaryEngine();
      final composite = CompositePdfEngine(
        gatekeeper: gatekeeper,
        heavyOps: _SpySecondaryEngine(),
        renderer: renderer,
      );
      const source = StagedFileSource(
        inputId: 'in-1',
        stagedPath: '/tmp/enc.pdf',
        sha256: 'abc',
        sizeBytes: 1024,
      );

      final sessionOutcome = await composite.openSession(source);
      expect(
        sessionOutcome,
        isA<EngineError<DocumentSession>>().having(
          (e) => e.failure.category,
          'category',
          FailureCategory.unsupportedFeature,
        ),
      );
      expect(gatekeeper.inspectCalls, 1);
      expect(renderer.openSessionCalls, 0);

      final thumbOutcome = await composite.renderThumbnail(
        source,
        pageIndex: 0,
        maxEdgePx: 256,
      );
      expect(
        thumbOutcome,
        isA<EngineError<String>>().having(
          (e) => e.failure.category,
          'category',
          FailureCategory.unsupportedFeature,
        ),
      );
      expect(gatekeeper.authenticateCalls, 1);
      expect(renderer.renderThumbnailCalls, 0);
    },
  );

  test(
    'CompositePdfEngine allows openSession for encrypted AuthRole.none while gating renderThumbnail',
    () async {
      final gatekeeper = _FakeGatekeeper(
        inspection: const PdfInspectionResult(
          isEncrypted: true,
          encryptionScheme: EncryptionScheme.aes256R6,
          authRole: AuthRole.none,
          pageCount: 2,
          permissions: PdfPermissions.allRestricted(),
        ),
      );
      final renderer = _SpySecondaryEngine();
      final composite = CompositePdfEngine(
        gatekeeper: gatekeeper,
        heavyOps: _SpySecondaryEngine(),
        renderer: renderer,
      );
      const source = StagedFileSource(
        inputId: 'in-enc-ok',
        stagedPath: '/tmp/enc_ok.pdf',
        sha256: 'abc',
        sizeBytes: 1024,
      );

      await composite.openSession(source);
      expect(gatekeeper.inspectCalls, 1);
      expect(renderer.openSessionCalls, 1);

      final thumbOutcome = await composite.renderThumbnail(
        source,
        pageIndex: 0,
        maxEdgePx: 256,
      );
      expect(
        thumbOutcome,
        isA<EngineError<String>>().having(
          (e) => e.failure.category,
          'category',
          FailureCategory.invalidPassword,
        ),
      );
      expect(renderer.renderThumbnailCalls, 0);
    },
  );
}
