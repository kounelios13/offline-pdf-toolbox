import 'package:offline_pdf_toolbox/src/domain/models/job_models.dart';
import 'package:offline_pdf_toolbox/src/domain/models/operation_models.dart';
import 'package:offline_pdf_toolbox/src/domain/security/pdf_security_policy.dart';

enum EngineIoMode {
  fileDescriptor,
  stagedFile,
  hybrid,
}

enum EngineMemoryProfile {
  streamingNative,
  jvmTempFileBacked,
  isolatedNativeProcess,
}

enum CancellationGranularity {
  pageBoundary,
  operationStep,
  processKill,
}

/// Explicit per-adapter capability matrix (Section 15 / Appendix B).
class PdfEngineCapabilities {
  const PdfEngineCapabilities({
    required this.engineId,
    required this.engineVersion,
    required this.supportedOperations,
    required this.supportedImageFormats,
    required this.canDistinguishUserVsOwnerAuth,
    required this.preservesEncryptionOnOutput,
    required this.ioMode,
    required this.memoryProfile,
    required this.cancellationGranularity,
    required this.minApi,
    required this.supportedAbis,
  });

  final String engineId;
  final String engineVersion;
  final Set<OperationType> supportedOperations;
  final Set<ImageOutputFormat> supportedImageFormats;
  final bool canDistinguishUserVsOwnerAuth;
  final bool preservesEncryptionOnOutput;
  final EngineIoMode ioMode;
  final EngineMemoryProfile memoryProfile;
  final CancellationGranularity cancellationGranularity;
  final int minApi;
  final Set<String> supportedAbis;
}

sealed class PdfDataSource {
  const PdfDataSource();
}

final class FileDescriptorSource extends PdfDataSource {
  const FileDescriptorSource({
    required this.inputId,
    required this.fdHandle,
    required this.sizeBytes,
  });

  final String inputId;
  final int fdHandle;
  final int sizeBytes;
}

final class StagedFileSource extends PdfDataSource {
  const StagedFileSource({
    required this.inputId,
    required this.stagedPath,
    required this.sha256,
    required this.sizeBytes,
  });

  final String inputId;
  final String stagedPath;
  final String sha256;
  final int sizeBytes;
}

sealed class PdfDataSink {
  const PdfDataSink();
}

final class StagedFileSink extends PdfDataSink {
  const StagedFileSink({required this.stagingDirectory});

  final String stagingDirectory;
}

class PdfInspectionResult {
  const PdfInspectionResult({
    required this.isEncrypted,
    required this.encryptionScheme,
    required this.authRole,
    required this.pageCount,
    required this.permissions,
  });

  final bool isEncrypted;
  final EncryptionScheme encryptionScheme;
  final AuthRole authRole;
  final int pageCount;
  final PdfPermissions permissions;

  PdfSecurityContext toSecurityContext({
    bool requiresOwnerDecryptOutput = false,
  }) {
    return PdfSecurityContext(
      isEncrypted: isEncrypted,
      encryptionScheme: encryptionScheme,
      authRole: authRole,
      permissions: permissions,
      requiresOwnerDecryptOutput: requiresOwnerDecryptOutput,
    );
  }
}

sealed class EngineOutcome<T> {
  const EngineOutcome();
}

final class EngineSuccess<T> extends EngineOutcome<T> {
  const EngineSuccess(this.value);

  final T value;
}

final class EngineError<T> extends EngineOutcome<T> {
  const EngineError(this.failure);

  final OperationFailure failure;
}

typedef ProgressCallback = void Function(ProgressEvent event);

/// Interactive inspection & thumbnail session over a sealed staged snapshot
/// (ADR-001, Appendix B).
abstract interface class DocumentSession {
  String get sessionId;

  Future<EngineOutcome<PdfInspectionResult>> authenticate(
    OperationCredentials? credentials,
  );

  Future<EngineOutcome<PdfPermissions>> queryPermissions();

  Future<EngineOutcome<String>> renderThumbnail({
    required int pageIndex,
    required int maxEdgePx,
  });

  Future<void> close();
}

/// Replaceable PDF engine abstraction (Section 15 / Appendix B).
abstract interface class PdfEngine {
  PdfEngineCapabilities get capabilities;

  Future<EngineOutcome<DocumentSession>> openSession(PdfDataSource source);

  Future<EngineOutcome<PdfInspectionResult>> inspect(
    PdfDataSource source, {
    OperationCredentials? credentials,
  });

  Future<EngineOutcome<PdfInspectionResult>> authenticate(
    PdfDataSource source,
    OperationCredentials? credentials,
  );

  Future<EngineOutcome<PdfPermissions>> queryPermissions(
    PdfDataSource source, {
    OperationCredentials? credentials,
  });

  Future<EngineOutcome<OperationResult>> merge(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  });

  Future<EngineOutcome<OperationResult>> split(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  });

  Future<EngineOutcome<OperationResult>> organize(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  });

  Future<EngineOutcome<OperationResult>> imagesToPdf(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    ProgressCallback? onProgress,
  });

  Future<EngineOutcome<OperationResult>> pdfToImages(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  });

  Future<EngineOutcome<OperationResult>> compress(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  });

  Future<EngineOutcome<String>> renderThumbnail(
    PdfDataSource source, {
    required int pageIndex,
    required int maxEdgePx,
    OperationCredentials? credentials,
  });

  Future<void> cancel(String jobId);
}

typedef PdfEngineAdapter = PdfEngine;

/// 4-wrapper composite architecture (ADR-001, ADR-002):
/// Always runs [gatekeeper] (`PdfBoxAdapter`) inspection + [PdfSecurityPolicy]
/// before [heavyOps] (`PdfManipulatorAdapter`) or [renderer] (`PdfrxAdapter`)
/// ever touches an input PDF.
class CompositePdfEngine implements PdfEngine {
  CompositePdfEngine({
    required this.gatekeeper,
    required this.heavyOps,
    required this.renderer,
  }) : assert(
          gatekeeper.capabilities.canDistinguishUserVsOwnerAuth,
          'CompositePdfEngine gatekeeper MUST distinguish user vs owner auth.',
        );

  final PdfEngineAdapter gatekeeper;
  final PdfEngineAdapter heavyOps;
  final PdfEngineAdapter renderer;

  @override
  PdfEngineCapabilities get capabilities => PdfEngineCapabilities(
        engineId: 'composite_pdf_engine',
        engineVersion: '1.0.0-poc',
        supportedOperations: {
          ...gatekeeper.capabilities.supportedOperations,
          ...heavyOps.capabilities.supportedOperations,
          ...renderer.capabilities.supportedOperations,
        },
        supportedImageFormats: renderer.capabilities.supportedImageFormats,
        canDistinguishUserVsOwnerAuth:
            gatekeeper.capabilities.canDistinguishUserVsOwnerAuth,
        preservesEncryptionOnOutput:
            gatekeeper.capabilities.preservesEncryptionOnOutput,
        ioMode: EngineIoMode.hybrid,
        memoryProfile: EngineMemoryProfile.streamingNative,
        cancellationGranularity: CancellationGranularity.pageBoundary,
        minApi: 31,
        supportedAbis: renderer.capabilities.supportedAbis,
      );

  @override
  Future<EngineOutcome<DocumentSession>> openSession(
    PdfDataSource source,
  ) async {
    final inspectOutcome = await gatekeeper.inspect(source);
    switch (inspectOutcome) {
      case EngineError<PdfInspectionResult>(:final failure):
        return EngineError(failure);
      case EngineSuccess<PdfInspectionResult>(:final value):
        if (value.encryptionScheme == EncryptionScheme.unsupported) {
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
        // Allow opening an unauthenticated DocumentSession on AuthRole.none so
        // callers can invoke DocumentSession.authenticate; still fail closed
        // for AuthRole.unknown (ownerRoleUnverifiable).
        if (!(value.isEncrypted && value.authRole == AuthRole.none)) {
          final decision = PdfSecurityPolicy.evaluate(
            operation: PdfOperationKind.inspect,
            context: value.toSecurityContext(),
          );
          if (decision is SecurityDeny) {
            return EngineError(_failureFromSecurityDeny(decision.category));
          }
        }
        return renderer.openSession(source);
    }
  }

  @override
  Future<EngineOutcome<PdfInspectionResult>> inspect(
    PdfDataSource source, {
    OperationCredentials? credentials,
  }) =>
      gatekeeper.inspect(source, credentials: credentials);

  @override
  Future<EngineOutcome<PdfInspectionResult>> authenticate(
    PdfDataSource source,
    OperationCredentials? credentials,
  ) =>
      gatekeeper.authenticate(source, credentials);

  @override
  Future<EngineOutcome<PdfPermissions>> queryPermissions(
    PdfDataSource source, {
    OperationCredentials? credentials,
  }) =>
      gatekeeper.queryPermissions(source, credentials: credentials);

  @override
  Future<EngineOutcome<OperationResult>> merge(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async {
    final contexts = <PdfSecurityContext>[];
    for (final src in sources) {
      final authOutcome = await gatekeeper.authenticate(src, credentials);
      switch (authOutcome) {
        case EngineError<PdfInspectionResult>(:final failure):
          return EngineError(failure);
        case EngineSuccess<PdfInspectionResult>(:final value):
          contexts.add(
            value.toSecurityContext(
              requiresOwnerDecryptOutput: request.outputEncryptionPolicy ==
                  OutputEncryptionPolicy.decryptOwnerAuthorized,
            ),
          );
      }
    }
    final mergeParams = request.params;
    final explicitChoice =
        mergeParams is MergeParams && mergeParams.explicitMixedOutputChoice;
    final decision = PdfSecurityPolicy.evaluateMerge(
      inputs: contexts,
      explicitOutputChoiceMade: explicitChoice,
    );
    if (decision is SecurityDeny) {
      return EngineError(_failureFromSecurityDeny(decision.category));
    }
    return gatekeeper.merge(
      request,
      sources,
      sink,
      credentials: credentials,
      onProgress: onProgress,
    );
  }

  @override
  Future<EngineOutcome<OperationResult>> split(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async {
    final gateFailure = await _authorizeSingleSource(
      operation: PdfOperationKind.split,
      request: request,
      source: source,
      credentials: credentials,
    );
    if (gateFailure != null) {
      return EngineError(gateFailure);
    }
    return gatekeeper.split(
      request,
      source,
      sink,
      credentials: credentials,
      onProgress: onProgress,
    );
  }

  @override
  Future<EngineOutcome<OperationResult>> organize(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async {
    final params = request.params;
    final kind = params is OrganizeParams && params.extractOnly
        ? PdfOperationKind.organizeExtract
        : PdfOperationKind.organizeStructure;

    final gateFailure = await _authorizeSingleSource(
      operation: kind,
      request: request,
      source: source,
      credentials: credentials,
    );
    if (gateFailure != null) {
      return EngineError(gateFailure);
    }
    return gatekeeper.organize(
      request,
      source,
      sink,
      credentials: credentials,
      onProgress: onProgress,
    );
  }

  @override
  Future<EngineOutcome<OperationResult>> imagesToPdf(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    ProgressCallback? onProgress,
  }) =>
      heavyOps.imagesToPdf(
        request,
        sources,
        sink,
        onProgress: onProgress,
      );

  @override
  Future<EngineOutcome<OperationResult>> pdfToImages(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async {
    final gateFailure = await _authorizeSingleSource(
      operation: PdfOperationKind.pdfToImages,
      request: request,
      source: source,
      credentials: credentials,
    );
    if (gateFailure != null) {
      return EngineError(gateFailure);
    }
    return renderer.pdfToImages(
      request,
      source,
      sink,
      credentials: credentials,
      onProgress: onProgress,
    );
  }

  @override
  Future<EngineOutcome<OperationResult>> compress(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async {
    final gateFailure = await _authorizeSingleSource(
      operation: PdfOperationKind.compress,
      request: request,
      source: source,
      credentials: credentials,
    );
    if (gateFailure != null) {
      return EngineError(gateFailure);
    }

    final params = request.params;
    final isLossy =
        params is CompressParams && params.mode == CompressionMode.lossy;
    final heavySupportsCompress = heavyOps.capabilities.supportedOperations
        .contains(OperationType.compress);
    final gatekeeperSupportsCompress = gatekeeper
        .capabilities.supportedOperations
        .contains(OperationType.compress);

    final PdfEngineAdapter? target = isLossy
        ? (heavySupportsCompress ? heavyOps : null)
        : (heavySupportsCompress
            ? heavyOps
            : (gatekeeperSupportsCompress ? gatekeeper : null));
    if (target == null) {
      return EngineError(
        const OperationFailure(
          category: FailureCategory.unsupportedFeature,
          whatHappenedKey: 'errUnsupportedOperationWhat',
          likelyCauseKey: 'errUnsupportedOperationCause',
          correctiveActionKey: 'errUnsupportedOperationAction',
          isRetryable: false,
          requiresReauth: false,
        ),
      );
    }
    return target.compress(
      request,
      source,
      sink,
      credentials: credentials,
      onProgress: onProgress,
    );
  }

  @override
  Future<EngineOutcome<String>> renderThumbnail(
    PdfDataSource source, {
    required int pageIndex,
    required int maxEdgePx,
    OperationCredentials? credentials,
  }) async {
    final authOutcome = await gatekeeper.authenticate(source, credentials);
    switch (authOutcome) {
      case EngineError<PdfInspectionResult>(:final failure):
        return EngineError(failure);
      case EngineSuccess<PdfInspectionResult>(:final value):
        if (value.encryptionScheme == EncryptionScheme.unsupported) {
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
        final decision = PdfSecurityPolicy.evaluate(
          operation: PdfOperationKind.renderThumbnail,
          context: value.toSecurityContext(),
        );
        if (decision is SecurityDeny) {
          return EngineError(_failureFromSecurityDeny(decision.category));
        }
        return renderer.renderThumbnail(
          source,
          pageIndex: pageIndex,
          maxEdgePx: maxEdgePx,
          credentials: credentials,
        );
    }
  }

  @override
  Future<void> cancel(String jobId) async {
    await Future.wait([
      gatekeeper.cancel(jobId),
      heavyOps.cancel(jobId),
      renderer.cancel(jobId),
    ]);
  }

  Future<OperationFailure?> _authorizeSingleSource({
    required PdfOperationKind operation,
    required OperationRequest request,
    required PdfDataSource source,
    required OperationCredentials? credentials,
  }) async {
    final authOutcome = await gatekeeper.authenticate(source, credentials);
    switch (authOutcome) {
      case EngineError<PdfInspectionResult>(:final failure):
        return failure;
      case EngineSuccess<PdfInspectionResult>(:final value):
        final decision = PdfSecurityPolicy.evaluate(
          operation: operation,
          context: value.toSecurityContext(
            requiresOwnerDecryptOutput: request.outputEncryptionPolicy ==
                OutputEncryptionPolicy.decryptOwnerAuthorized,
          ),
        );
        if (decision is SecurityDeny) {
          return _failureFromSecurityDeny(decision.category);
        }
        return null;
    }
  }

  OperationFailure _failureFromSecurityDeny(FailureCategory category) {
    return switch (category) {
      FailureCategory.ownerPasswordRequired => const OperationFailure(
          category: FailureCategory.ownerPasswordRequired,
          whatHappenedKey: 'errOwnerPasswordRequiredWhat',
          likelyCauseKey: 'errOwnerPasswordRequiredCause',
          correctiveActionKey: 'errOwnerPasswordRequiredAction',
          isRetryable: true,
          requiresReauth: true,
        ),
      FailureCategory.ownerRoleUnverifiable => const OperationFailure(
          category: FailureCategory.ownerRoleUnverifiable,
          whatHappenedKey: 'errOwnerRoleUnverifiableWhat',
          likelyCauseKey: 'errOwnerRoleUnverifiableCause',
          correctiveActionKey: 'errOwnerRoleUnverifiableAction',
          isRetryable: false,
          requiresReauth: false,
        ),
      FailureCategory.invalidPassword => const OperationFailure(
          category: FailureCategory.invalidPassword,
          whatHappenedKey: 'errInvalidPasswordWhat',
          likelyCauseKey: 'errInvalidPasswordCause',
          correctiveActionKey: 'errInvalidPasswordAction',
          isRetryable: true,
          requiresReauth: true,
        ),
      _ => OperationFailure(
          category: category,
          whatHappenedKey: 'errSecurityBlockedWhat',
          likelyCauseKey: 'errSecurityBlockedCause',
          correctiveActionKey: 'errSecurityBlockedAction',
          isRetryable: false,
          requiresReauth: false,
        ),
    };
  }
}
