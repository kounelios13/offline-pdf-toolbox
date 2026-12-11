import 'dart:async';

import 'package:flutter/services.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_dto_mapper.dart';
import 'package:offline_pdf_toolbox/src/bridge/pdf_engine_api.g.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

/// Injectable host gateway for [PdfGatekeeperHostApi] so tests can stub
/// Pigeon calls without platform channels.
abstract interface class PdfGatekeeperGateway {
  Future<PdfInspectionResultDto> inspectAndAuthenticate(
    String contentUri,
    Uint8List? passwordBytes,
  );

  Future<String> openSession(String contentUri, Uint8List? passwordBytes);

  Future<void> closeSession(String sessionId);

  Future<ThumbnailResultDto> renderThumbnailToFile(
    String sessionId,
    int pageIndex,
    int maxEdgePx,
  );
}

/// Default [PdfGatekeeperGateway] backed by Pigeon's [PdfGatekeeperHostApi].
class PigeonPdfGatekeeperGateway implements PdfGatekeeperGateway {
  PigeonPdfGatekeeperGateway([PdfGatekeeperHostApi? hostApi])
      : _hostApi = hostApi ?? PdfGatekeeperHostApi();

  final PdfGatekeeperHostApi _hostApi;

  @override
  Future<PdfInspectionResultDto> inspectAndAuthenticate(
    String contentUri,
    Uint8List? passwordBytes,
  ) =>
      _hostApi.inspectAndAuthenticate(contentUri, passwordBytes);

  @override
  Future<String> openSession(String contentUri, Uint8List? passwordBytes) =>
      _hostApi.openSession(contentUri, passwordBytes);

  @override
  Future<void> closeSession(String sessionId) =>
      _hostApi.closeSession(sessionId);

  @override
  Future<ThumbnailResultDto> renderThumbnailToFile(
    String sessionId,
    int pageIndex,
    int maxEdgePx,
  ) =>
      _hostApi.renderThumbnailToFile(sessionId, pageIndex, maxEdgePx);
}

/// Injectable host gateway for [BackgroundJobHostApi] so tests can stub
/// WorkManager / Pigeon calls without platform channels.
abstract interface class BackgroundJobGateway {
  Future<void> enqueueJob(
    OperationRequestDto request,
    OperationCredentialsDto? credentials,
  );

  Future<void> cancelJob(String jobId);

  Future<void> commitStagingToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  );

  Future<void> discardStaging(String jobId);

  Future<List<JobRecoveryMetadataDto>> getRecoveryRecords();
}

/// Default [BackgroundJobGateway] backed by Pigeon's [BackgroundJobHostApi].
class PigeonBackgroundJobGateway implements BackgroundJobGateway {
  PigeonBackgroundJobGateway([BackgroundJobHostApi? hostApi])
      : _hostApi = hostApi ?? BackgroundJobHostApi();

  final BackgroundJobHostApi _hostApi;

  @override
  Future<void> enqueueJob(
    OperationRequestDto request,
    OperationCredentialsDto? credentials,
  ) =>
      _hostApi.enqueueJob(request, credentials);

  @override
  Future<void> cancelJob(String jobId) => _hostApi.cancelJob(jobId);

  @override
  Future<void> commitStagingToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  ) =>
      _hostApi.commitStagingToSaf(jobId, destinationTreeOrFileUri);

  @override
  Future<void> discardStaging(String jobId) => _hostApi.discardStaging(jobId);

  @override
  Future<List<JobRecoveryMetadataDto>> getRecoveryRecords() =>
      _hostApi.getRecoveryRecords();
}

/// Pigeon-backed [PdfEngineAdapter] for gatekeeper inspection, owner-vs-user
/// authentication, session-scoped thumbnail rendering, and permission queries.
///
/// Always zeroizes transient password byte copies in `finally` blocks and emits
/// typed localization keys rather than raw English prose or native exceptions.
class PigeonGatekeeperAdapter implements PdfEngineAdapter {
  PigeonGatekeeperAdapter({
    PdfGatekeeperGateway? gateway,
    PdfGatekeeperHostApi? hostApi,
  }) : _gateway = gateway ?? PigeonPdfGatekeeperGateway(hostApi);

  final PdfGatekeeperGateway _gateway;

  @override
  PdfEngineCapabilities get capabilities => const PdfEngineCapabilities(
        engineId: 'pdfbox_gatekeeper',
        engineVersion: '1.0.0',
        supportedOperations: {OperationType.inspect},
        supportedImageFormats: {},
        canDistinguishUserVsOwnerAuth: true,
        preservesEncryptionOnOutput: true,
        ioMode: EngineIoMode.stagedFile,
        memoryProfile: EngineMemoryProfile.jvmTempFileBacked,
        cancellationGranularity: CancellationGranularity.pageBoundary,
        minApi: 31,
        supportedAbis: {'arm64-v8a', 'armeabi-v7a', 'x86_64'},
      );

  @override
  Future<EngineOutcome<PdfInspectionResult>> inspect(
    PdfDataSource source, {
    OperationCredentials? credentials,
  }) =>
      _inspectInternal(source, credentials);

  @override
  Future<EngineOutcome<PdfInspectionResult>> authenticate(
    PdfDataSource source,
    OperationCredentials? credentials,
  ) =>
      _inspectInternal(source, credentials);

  @override
  Future<EngineOutcome<PdfPermissions>> queryPermissions(
    PdfDataSource source, {
    OperationCredentials? credentials,
  }) async {
    final outcome = await _inspectInternal(source, credentials);
    return switch (outcome) {
      EngineSuccess<PdfInspectionResult>(:final value) =>
        EngineSuccess(value.permissions),
      EngineError<PdfInspectionResult>(:final failure) => EngineError(failure),
    };
  }

  @override
  Future<EngineOutcome<DocumentSession>> openSession(
    PdfDataSource source,
  ) async {
    final staged = _requireStagedSource(source);
    if (staged == null) {
      return EngineError(_unsupportedSourceFailure());
    }
    try {
      final sessionId = await _gateway.openSession(staged.stagedPath, null);
      return EngineSuccess(
        _PigeonDocumentSession(
          sessionId: sessionId,
          inputId: staged.inputId,
          sourceUriOrPath: staged.stagedPath,
          gateway: _gateway,
        ),
      );
    } on PlatformException catch (e) {
      return EngineError(_mapPlatformException(e));
    }
  }

  @override
  Future<EngineOutcome<String>> renderThumbnail(
    PdfDataSource source, {
    required int pageIndex,
    required int maxEdgePx,
    OperationCredentials? credentials,
  }) async {
    final staged = _requireStagedSource(source);
    if (staged == null) {
      return EngineError(_unsupportedSourceFailure());
    }

    final passwordCopy = _copyPassword(credentials, staged.inputId);
    String? sessionId;
    try {
      sessionId = await _gateway.openSession(staged.stagedPath, passwordCopy);
      final thumb = await _gateway.renderThumbnailToFile(
        sessionId,
        pageIndex,
        maxEdgePx,
      );
      return EngineSuccess(thumb.filePath);
    } on PlatformException catch (e) {
      return EngineError(_mapPlatformException(e));
    } finally {
      _zeroizeBytes(passwordCopy);
      if (sessionId != null) {
        try {
          await _gateway.closeSession(sessionId);
        } catch (_) {
          // Best-effort cleanup; never overwrite original outcome.
        }
      }
    }
  }

  @override
  Future<EngineOutcome<OperationResult>> merge(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async =>
      EngineError(_backgroundRequiredFailure());

  @override
  Future<EngineOutcome<OperationResult>> split(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async =>
      EngineError(_backgroundRequiredFailure());

  @override
  Future<EngineOutcome<OperationResult>> organize(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async =>
      EngineError(_backgroundRequiredFailure());

  @override
  Future<EngineOutcome<OperationResult>> imagesToPdf(
    OperationRequest request,
    List<PdfDataSource> sources,
    PdfDataSink sink, {
    ProgressCallback? onProgress,
  }) async =>
      EngineError(_backgroundRequiredFailure());

  @override
  Future<EngineOutcome<OperationResult>> pdfToImages(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async =>
      EngineError(_backgroundRequiredFailure());

  @override
  Future<EngineOutcome<OperationResult>> compress(
    OperationRequest request,
    PdfDataSource source,
    PdfDataSink sink, {
    OperationCredentials? credentials,
    ProgressCallback? onProgress,
  }) async =>
      EngineError(_backgroundRequiredFailure());

  @override
  Future<void> cancel(String jobId) async {}

  Future<EngineOutcome<PdfInspectionResult>> _inspectInternal(
    PdfDataSource source,
    OperationCredentials? credentials,
  ) async {
    final staged = _requireStagedSource(source);
    if (staged == null) {
      return EngineError(_unsupportedSourceFailure());
    }

    final passwordCopy = _copyPassword(credentials, staged.inputId);
    try {
      final dto = await _gateway.inspectAndAuthenticate(
        staged.stagedPath,
        passwordCopy,
      );
      return EngineSuccess(PigeonDtoMapper.inspectionFromDto(dto));
    } on PlatformException catch (e) {
      return EngineError(_mapPlatformException(e));
    } finally {
      _zeroizeBytes(passwordCopy);
    }
  }
}

class _PigeonDocumentSession implements DocumentSession {
  _PigeonDocumentSession({
    required String sessionId,
    required this.inputId,
    required this.sourceUriOrPath,
    required PdfGatekeeperGateway gateway,
  })  : _sessionId = sessionId,
        _gateway = gateway;

  String _sessionId;
  final String inputId;
  final String sourceUriOrPath;
  final PdfGatekeeperGateway _gateway;
  PdfPermissions? _cachedPermissions;
  bool _closed = false;

  @override
  String get sessionId => _sessionId;

  @override
  Future<EngineOutcome<PdfInspectionResult>> authenticate(
    OperationCredentials? credentials,
  ) async {
    if (_closed) {
      return EngineError(_sessionClosedFailure());
    }

    final passwordCopy = _copyPassword(credentials, inputId);
    try {
      final dto = await _gateway.inspectAndAuthenticate(
        sourceUriOrPath,
        passwordCopy,
      );
      final inspection = PigeonDtoMapper.inspectionFromDto(dto);
      _cachedPermissions = inspection.permissions;

      if (passwordCopy != null &&
          (inspection.authRole == AuthRole.user ||
              inspection.authRole == AuthRole.owner)) {
        final previousId = _sessionId;
        final authenticatedSessionId = await _gateway.openSession(
          sourceUriOrPath,
          passwordCopy,
        );
        _sessionId = authenticatedSessionId;
        try {
          await _gateway.closeSession(previousId);
        } catch (_) {
          // Best-effort closure of unauthenticated session handle.
        }
      }
      return EngineSuccess(inspection);
    } on PlatformException catch (e) {
      return EngineError(_mapPlatformException(e));
    } finally {
      _zeroizeBytes(passwordCopy);
    }
  }

  @override
  Future<EngineOutcome<PdfPermissions>> queryPermissions() async {
    if (_closed) {
      return EngineError(_sessionClosedFailure());
    }
    final cached = _cachedPermissions;
    if (cached != null) {
      return EngineSuccess(cached);
    }
    try {
      final dto = await _gateway.inspectAndAuthenticate(sourceUriOrPath, null);
      final inspection = PigeonDtoMapper.inspectionFromDto(dto);
      _cachedPermissions = inspection.permissions;
      return EngineSuccess(inspection.permissions);
    } on PlatformException catch (e) {
      return EngineError(_mapPlatformException(e));
    }
  }

  @override
  Future<EngineOutcome<String>> renderThumbnail({
    required int pageIndex,
    required int maxEdgePx,
  }) async {
    if (_closed) {
      return EngineError(_sessionClosedFailure());
    }
    try {
      final thumb = await _gateway.renderThumbnailToFile(
        _sessionId,
        pageIndex,
        maxEdgePx,
      );
      return EngineSuccess(thumb.filePath);
    } on PlatformException catch (e) {
      return EngineError(_mapPlatformException(e));
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _gateway.closeSession(_sessionId);
  }
}

/// Sealed events emitted by [PigeonBackgroundJobBridge] preserving native
/// arrival order across progress, status, completion, and failure callbacks.
sealed class JobBridgeEvent {
  const JobBridgeEvent();
}

final class JobProgressBridgeEvent extends JobBridgeEvent {
  const JobProgressBridgeEvent(this.event);

  final ProgressEvent event;
}

final class JobCompletedBridgeEvent extends JobBridgeEvent {
  const JobCompletedBridgeEvent(this.result);

  final OperationResult result;
}

final class JobFailedBridgeEvent extends JobBridgeEvent {
  const JobFailedBridgeEvent({
    required this.jobId,
    required this.failure,
  });

  final String jobId;
  final OperationFailure failure;
}

final class JobStatusChangedBridgeEvent extends JobBridgeEvent {
  const JobStatusChangedBridgeEvent({
    required this.jobId,
    required this.status,
  });

  final String jobId;
  final JobStatus status;
}

/// Wraps [BackgroundJobHostApi] and implements [JobEventsFlutterApi] callbacks,
/// bridging native WorkManager execution to domain models and streams.
class PigeonBackgroundJobBridge implements JobEventsFlutterApi {
  PigeonBackgroundJobBridge({
    BackgroundJobGateway? gateway,
    BackgroundJobHostApi? hostApi,
    bool registerFlutterApi = false,
    BinaryMessenger? binaryMessenger,
    String messageChannelSuffix = '',
  })  : _gateway = gateway ?? PigeonBackgroundJobGateway(hostApi),
        _registeredFlutterApi = registerFlutterApi,
        _binaryMessenger = binaryMessenger,
        _messageChannelSuffix = messageChannelSuffix {
    if (registerFlutterApi) {
      JobEventsFlutterApi.setUp(
        this,
        binaryMessenger: binaryMessenger,
        messageChannelSuffix: messageChannelSuffix,
      );
    }
  }

  final BackgroundJobGateway _gateway;
  final bool _registeredFlutterApi;
  final BinaryMessenger? _binaryMessenger;
  final String _messageChannelSuffix;

  final StreamController<JobBridgeEvent> _eventsController =
      StreamController<JobBridgeEvent>.broadcast();

  Stream<JobBridgeEvent> get events => _eventsController.stream;

  Stream<ProgressEvent> get progressStream => _eventsController.stream
      .where((e) => e is JobProgressBridgeEvent)
      .map((e) => (e as JobProgressBridgeEvent).event);

  Stream<OperationResult> get completedStream => _eventsController.stream
      .where((e) => e is JobCompletedBridgeEvent)
      .map((e) => (e as JobCompletedBridgeEvent).result);

  Stream<JobFailedBridgeEvent> get failedStream => _eventsController.stream
      .where((e) => e is JobFailedBridgeEvent)
      .cast<JobFailedBridgeEvent>();

  Stream<JobStatusChangedBridgeEvent> get statusChangedStream =>
      _eventsController.stream
          .where((e) => e is JobStatusChangedBridgeEvent)
          .cast<JobStatusChangedBridgeEvent>();

  Future<void> enqueueJob(
    OperationRequest request, {
    OperationCredentials? credentials,
  }) async {
    final requestDto = PigeonDtoMapper.operationRequestToDto(request);
    final credentialsDto = credentials != null
        ? PigeonDtoMapper.credentialsToDto(credentials)
        : null;
    try {
      await _gateway.enqueueJob(requestDto, credentialsDto);
    } on PlatformException catch (e) {
      throw _mapPlatformException(e);
    } finally {
      if (credentialsDto != null) {
        PigeonDtoMapper.zeroizeCredentialsDto(credentialsDto);
      }
    }
  }

  Future<void> cancelJob(String jobId) async {
    try {
      await _gateway.cancelJob(jobId);
    } on PlatformException catch (e) {
      throw _mapPlatformException(e);
    }
  }

  Future<void> commitStagingToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  ) async {
    try {
      await _gateway.commitStagingToSaf(jobId, destinationTreeOrFileUri);
    } on PlatformException catch (e) {
      throw _mapPlatformException(e);
    }
  }

  Future<void> discardStaging(String jobId) async {
    try {
      await _gateway.discardStaging(jobId);
    } on PlatformException catch (e) {
      throw _mapPlatformException(e);
    }
  }

  Future<List<JobRecoveryMetadata>> getRecoveryRecords() async {
    try {
      final dtos = await _gateway.getRecoveryRecords();
      return dtos
          .map(PigeonDtoMapper.toDomainRecoveryMetadata)
          .toList(growable: false);
    } on PlatformException catch (e) {
      throw _mapPlatformException(e);
    }
  }

  @override
  void onProgress(ProgressEventDto event) {
    if (_eventsController.isClosed) return;
    _eventsController.add(
      JobProgressBridgeEvent(PigeonDtoMapper.progressFromDto(event)),
    );
  }

  @override
  void onCompleted(OperationResultDto result) {
    if (_eventsController.isClosed) return;
    _eventsController.add(
      JobCompletedBridgeEvent(PigeonDtoMapper.operationResultFromDto(result)),
    );
  }

  @override
  void onFailed(String jobId, OperationFailureDto failure) {
    if (_eventsController.isClosed) return;
    _eventsController.add(
      JobFailedBridgeEvent(
        jobId: jobId,
        failure: PigeonDtoMapper.operationFailureFromDto(failure),
      ),
    );
  }

  @override
  void onJobStatusChanged(String jobId, JobStatusDto status) {
    if (_eventsController.isClosed) return;
    _eventsController.add(
      JobStatusChangedBridgeEvent(
        jobId: jobId,
        status: PigeonDtoMapper.jobStatusFromDto(status),
      ),
    );
  }

  Future<void> dispose() async {
    if (_registeredFlutterApi) {
      JobEventsFlutterApi.setUp(
        null,
        binaryMessenger: _binaryMessenger,
        messageChannelSuffix: _messageChannelSuffix,
      );
    }
    await _eventsController.close();
  }
}

// -----------------------------------------------------------------------------
// Shared helper functions
// -----------------------------------------------------------------------------

StagedFileSource? _requireStagedSource(PdfDataSource source) {
  return source is StagedFileSource ? source : null;
}

Uint8List? _copyPassword(OperationCredentials? credentials, String inputId) {
  if (credentials == null) return null;
  final raw = credentials.passwordFor(inputId);
  if (raw == null) return null;
  return Uint8List.fromList(raw);
}

void _zeroizeBytes(Uint8List? bytes) {
  if (bytes == null) return;
  bytes.fillRange(0, bytes.length, 0);
}

OperationFailure _unsupportedSourceFailure() => const OperationFailure(
      category: FailureCategory.unsupportedFeature,
      whatHappenedKey: 'errUnsupportedSourceWhat',
      likelyCauseKey: 'errUnsupportedSourceCause',
      correctiveActionKey: 'errUnsupportedSourceAction',
      isRetryable: false,
      requiresReauth: false,
    );

OperationFailure _backgroundRequiredFailure() => const OperationFailure(
      category: FailureCategory.unsupportedFeature,
      whatHappenedKey: 'errBackgroundWorkerRequiredWhat',
      likelyCauseKey: 'errBackgroundWorkerRequiredCause',
      correctiveActionKey: 'errBackgroundWorkerRequiredAction',
      isRetryable: false,
      requiresReauth: false,
    );

OperationFailure _sessionClosedFailure() => const OperationFailure(
      category: FailureCategory.invalidInputOrRange,
      whatHappenedKey: 'errDocumentSessionClosedWhat',
      likelyCauseKey: 'errDocumentSessionClosedCause',
      correctiveActionKey: 'errDocumentSessionClosedAction',
      isRetryable: true,
      requiresReauth: false,
    );

OperationFailure _mapPlatformException(PlatformException error) {
  final normalized = error.code.trim().toLowerCase();
  // Never copy error.message or error.details into diagnostics: native error
  // messages could inadvertently contain file paths or URIs.
  final diagnostics = 'platform_error:${error.code}';

  return switch (normalized) {
    'invalid_password' || 'invalidpassword' => OperationFailure(
        category: FailureCategory.invalidPassword,
        whatHappenedKey: 'errInvalidPasswordWhat',
        likelyCauseKey: 'errInvalidPasswordCause',
        correctiveActionKey: 'errInvalidPasswordAction',
        isRetryable: true,
        requiresReauth: true,
        diagnosticDetails: diagnostics,
      ),
    'owner_password_required' || 'ownerpasswordrequired' => OperationFailure(
        category: FailureCategory.ownerPasswordRequired,
        whatHappenedKey: 'errOwnerPasswordRequiredWhat',
        likelyCauseKey: 'errOwnerPasswordRequiredCause',
        correctiveActionKey: 'errOwnerPasswordRequiredAction',
        isRetryable: true,
        requiresReauth: true,
        diagnosticDetails: diagnostics,
      ),
    'owner_role_unverifiable' || 'ownerroleunverifiable' => OperationFailure(
        category: FailureCategory.ownerRoleUnverifiable,
        whatHappenedKey: 'errOwnerRoleUnverifiableWhat',
        likelyCauseKey: 'errOwnerRoleUnverifiableCause',
        correctiveActionKey: 'errOwnerRoleUnverifiableAction',
        isRetryable: false,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
    'uri_access_denied_or_expired' ||
    'uriaccessdeniedorexpired' ||
    'uri_access_denied' =>
      OperationFailure(
        category: FailureCategory.uriAccessDeniedOrExpired,
        whatHappenedKey: 'errUriAccessDeniedWhat',
        likelyCauseKey: 'errUriAccessDeniedCause',
        correctiveActionKey: 'errUriAccessDeniedAction',
        isRetryable: true,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
    'invalid_input_or_range' ||
    'invalidinputorrange' ||
    'invalid_input' =>
      OperationFailure(
        category: FailureCategory.invalidInputOrRange,
        whatHappenedKey: 'errInvalidInputWhat',
        likelyCauseKey: 'errInvalidInputCause',
        correctiveActionKey: 'errInvalidInputAction',
        isRetryable: false,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
    'unsupported_feature' || 'unsupportedfeature' => OperationFailure(
        category: FailureCategory.unsupportedFeature,
        whatHappenedKey: 'errUnsupportedFeatureWhat',
        likelyCauseKey: 'errUnsupportedFeatureCause',
        correctiveActionKey: 'errUnsupportedFeatureAction',
        isRetryable: false,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
    'insufficient_storage' || 'insufficientstorage' => OperationFailure(
        category: FailureCategory.insufficientStorage,
        whatHappenedKey: 'errInsufficientStorageWhat',
        likelyCauseKey: 'errInsufficientStorageCause',
        correctiveActionKey: 'errInsufficientStorageAction',
        isRetryable: true,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
    'out_of_memory' || 'outofmemory' => OperationFailure(
        category: FailureCategory.outOfMemory,
        whatHappenedKey: 'errOutOfMemoryWhat',
        likelyCauseKey: 'errOutOfMemoryCause',
        correctiveActionKey: 'errOutOfMemoryAction',
        isRetryable: false,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
    'background_execution_restricted' ||
    'backgroundexecutionrestricted' =>
      OperationFailure(
        category: FailureCategory.backgroundExecutionRestricted,
        whatHappenedKey: 'errBackgroundRestrictedWhat',
        likelyCauseKey: 'errBackgroundRestrictedCause',
        correctiveActionKey: 'errBackgroundRestrictedAction',
        isRetryable: true,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
    'cancelled' => OperationFailure(
        category: FailureCategory.cancelled,
        whatHappenedKey: 'errJobCancelledWhat',
        likelyCauseKey: 'errJobCancelledCause',
        correctiveActionKey: 'errJobCancelledAction',
        isRetryable: true,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
    _ => OperationFailure(
        category: FailureCategory.internalError,
        whatHappenedKey: 'errInternalWhat',
        likelyCauseKey: 'errInternalCause',
        correctiveActionKey: 'errInternalAction',
        isRetryable: false,
        requiresReauth: false,
        diagnosticDetails: diagnostics,
      ),
  };
}
