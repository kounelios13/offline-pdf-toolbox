import 'package:flutter_test/flutter_test.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

class _FakeGatekeeper implements PdfEngineAdapter {
  _FakeGatekeeper({required this.inspection});

  final PdfInspectionResult inspection;
  int authenticateCalls = 0;

  @override
  PdfEngineCapabilities get capabilities => const PdfEngineCapabilities(
        engineId: 'fake_pdfbox',
        engineVersion: '1.0',
        supportedOperations: {
          OperationType.inspect,
          OperationType.merge,
          OperationType.split,
          OperationType.organize,
          OperationType.compress,
        },
        supportedImageFormats: {},
        canDistinguishUserVsOwnerAuth: true,
        preservesEncryptionOnOutput: true,
        ioMode: EngineIoMode.stagedFile,
        memoryProfile: EngineMemoryProfile.jvmTempFileBacked,
        cancellationGranularity: CancellationGranularity.pageBoundary,
        minApi: 31,
        supportedAbis: {'arm64-v8a'},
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
  }) async =>
      EngineSuccess(inspection);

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
  Future<EngineOutcome<DocumentSession>> openSession(PdfDataSource source) =>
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
  Future<EngineOutcome<DocumentSession>> openSession(PdfDataSource source) =>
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
}
