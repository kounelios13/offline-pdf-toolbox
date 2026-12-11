import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

typedef ClockFn = DateTime Function();

/// Session-only job queue orchestrator (ADR-001, ADR-002, ADR-003, ADR-007).
///
/// Enforces:
/// - Single-active-slot invariant via [JobQueueValidator.satisfiesSingleActiveSlot].
/// - Strict state transitions via [JobQueueValidator.canTransition].
/// - `<= 5 Hz` UI progress throttling via [ProgressThrottle] and early ETA/speed
///   suppression via [ProgressEvent.sanitizedForUi].
/// - Zero password persistence: [OperationCredentials] are zeroized in
///   `finally` immediately after dispatch, and interrupted jobs re-prompt via
///   `interrupted -> awaitingAuth -> queued`.
class JobQueueController extends ChangeNotifier {
  JobQueueController({
    required PlatformJobPort jobPort,
    String ownFileProviderAuthority = 'com.offlinepdftoolbox.fileprovider',
    ClockFn? clock,
  })  : _jobPort = jobPort,
        _ownFileProviderAuthority = ownFileProviderAuthority,
        _clock = clock ?? (() => DateTime.now().toUtc()) {
    _eventsSubscription = _jobPort.events.listen(_handlePortEvent);
  }

  final PlatformJobPort _jobPort;
  final String _ownFileProviderAuthority;
  final ClockFn _clock;
  late final StreamSubscription<PlatformJobEvent> _eventsSubscription;

  final List<Job> _jobs = <Job>[];
  final Map<String, ProgressThrottle> _throttlesByJobId =
      <String, ProgressThrottle>{};
  final Set<String> _committedJobIds = <String>{};
  final Set<String> _discardedJobIds = <String>{};

  UnmodifiableListView<Job> get jobs => UnmodifiableListView<Job>(_jobs);

  Job? jobById(String jobId) {
    final index = _indexOfJob(jobId);
    return index >= 0 ? _jobs[index] : null;
  }

  Job? get activeJob {
    for (final job in _jobs) {
      if (job.isActiveSlot) return job;
    }
    return null;
  }

  bool isResultCommitted(String jobId) => _committedJobIds.contains(jobId);

  bool isResultDiscarded(String jobId) => _discardedJobIds.contains(jobId);

  /// Enqueues [request] into the session-only queue and dispatches it to the
  /// native background worker unless [requiresInitialAuth] is true.
  ///
  /// Always zeroizes [credentials] inside `finally` immediately after dispatch.
  Future<void> enqueue(
    OperationRequest request, {
    OperationCredentials? credentials,
    bool requiresInitialAuth = false,
  }) async {
    try {
      if (_indexOfJob(request.jobId) >= 0) {
        throw StateError('Duplicate jobId in session queue');
      }
      if (credentials != null && credentials.isZeroized) {
        throw StateError('OperationCredentials already zeroized');
      }

      final initialStatus = requiresInitialAuth && credentials == null
          ? JobStatus.awaitingAuth
          : JobStatus.queued;

      final job = Job(
        id: request.jobId,
        operationType: request.operationType,
        status: initialStatus,
        createdAt: _clock(),
        request: request,
      );
      _jobs.add(job);
      notifyListeners();

      if (initialStatus == JobStatus.queued) {
        await _dispatchToPort(request, credentials: credentials);
      }
    } finally {
      credentials?.zeroize();
    }
  }

  /// Transitions an `awaitingAuth` job to `queued` with fresh [credentials]
  /// and dispatches it, zeroizing [credentials] in `finally`.
  Future<void> provideAuthAndEnqueue(
    String jobId,
    OperationCredentials credentials,
  ) async {
    try {
      if (credentials.isZeroized) {
        throw StateError('OperationCredentials already zeroized');
      }
      final job = _requireJob(jobId);
      if (job.status != JobStatus.awaitingAuth) {
        throw StateError('Job must be awaitingAuth before enqueuing');
      }
      _applyStatusTransition(jobId, JobStatus.queued);
      await _dispatchToPort(job.request, credentials: credentials);
    } finally {
      credentials.zeroize();
    }
  }

  /// Requests cancellation for [jobId].
  ///
  /// Active `running` jobs transition `running -> cancelling` (retaining the
  /// single active slot until native confirms `cancelled`). Queued,
  /// `awaitingAuth`, and `interrupted` jobs transition directly to `cancelled`.
  Future<void> cancel(String jobId) async {
    final job = jobById(jobId);
    if (job == null || job.isTerminal) return;

    if (job.status == JobStatus.running) {
      _applyStatusTransition(jobId, JobStatus.cancelling);
      await _jobPort.cancelJob(jobId);
      return;
    }

    if (job.status == JobStatus.cancelling) {
      await _jobPort.cancelJob(jobId);
      return;
    }

    if (job.status == JobStatus.queued ||
        job.status == JobStatus.awaitingAuth ||
        job.status == JobStatus.interrupted) {
      final initialStatus = job.status;
      await _jobPort.cancelJob(jobId);
      final latest = jobById(jobId);
      if (latest == null || latest.isTerminal) return;
      if (latest.status == JobStatus.running) {
        _applyStatusTransition(jobId, JobStatus.cancelling);
        return;
      }
      if (latest.status == JobStatus.cancelling) {
        return;
      }
      if (initialStatus != JobStatus.interrupted &&
          latest.status == JobStatus.interrupted) {
        return;
      }
      _applyStatusTransition(jobId, JobStatus.cancelled);
    }
  }

  /// Restores secret-free [JobRecoveryMetadata] records as `interrupted` jobs
  /// (e.g., after process death) so the user can manually re-authenticate.
  void restoreInterruptedJobs(Iterable<JobRecoveryMetadata> recovered) {
    var changed = false;
    for (final meta in recovered) {
      if (_indexOfJob(meta.jobId) >= 0) continue;
      _jobs.add(
        Job(
          id: meta.jobId,
          operationType: meta.operationType,
          status: JobStatus.interrupted,
          createdAt: meta.interruptedAt,
          request: meta.request,
          recoveryMetadata: meta,
        ),
      );
      changed = true;
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// Restarts an `interrupted` (or `awaitingAuth`) job, enforcing ADR-002
  /// re-prompting (`interrupted -> awaitingAuth -> queued`) when credentials
  /// are required and always zeroizing [credentials] in `finally`.
  ///
  /// Returns `true` if the job was re-queued and dispatched, or `false` if the
  /// job transitioned to `awaitingAuth` to prompt the user for a password.
  Future<bool> retryInterruptedWithCredentials(
    String jobId, {
    OperationCredentials? credentials,
  }) async {
    try {
      if (credentials != null && credentials.isZeroized) {
        throw StateError('OperationCredentials already zeroized');
      }

      final job = _requireJob(jobId);
      if (job.status != JobStatus.interrupted &&
          job.status != JobStatus.awaitingAuth) {
        throw StateError(
          'Only interrupted or awaitingAuth jobs can be retried',
        );
      }

      final requiresReauth = job.recoveryMetadata?.requiresReauthOnRestart ??
          (job.request.requiredAuthRole != AuthRole.unencrypted);

      if (requiresReauth && credentials == null) {
        if (job.status == JobStatus.interrupted) {
          _applyStatusTransition(jobId, JobStatus.awaitingAuth);
        }
        return false;
      }

      if (job.status == JobStatus.interrupted) {
        if (requiresReauth) {
          _applyStatusTransition(jobId, JobStatus.awaitingAuth);
        }
        _applyStatusTransition(jobId, JobStatus.queued);
      } else {
        _applyStatusTransition(jobId, JobStatus.queued);
      }

      await _dispatchToPort(job.request, credentials: credentials);
      return true;
    } finally {
      credentials?.zeroize();
    }
  }

  /// Two-Phase Post-Save Phase 2: commits a completed job's staged artifacts to
  /// a user-selected Android SAF `content://` URI.
  Future<void> commitToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  ) async {
    if (!UriBoundaryValidator.isAllowedInputUri(
      destinationTreeOrFileUri,
      ownFileProviderAuthority: _ownFileProviderAuthority,
    )) {
      throw ArgumentError('Invalid SAF destination URI');
    }

    final job = _requireJob(jobId);
    if (job.status != JobStatus.completed || job.result == null) {
      throw StateError(
          'Only completed jobs with staged artifacts can be saved');
    }
    if (_discardedJobIds.contains(jobId)) {
      throw StateError('Staged artifacts for job were already discarded');
    }

    await _jobPort.commitStagingToSaf(jobId, destinationTreeOrFileUri);
    _committedJobIds.add(jobId);
    notifyListeners();
  }

  /// Discards staged output files for [jobId] when the user declines saving.
  Future<void> discardResult(String jobId) async {
    _requireJob(jobId);
    await _jobPort.discardStaging(jobId);
    _discardedJobIds.add(jobId);
    notifyListeners();
  }

  Future<void> _dispatchToPort(
    OperationRequest request, {
    OperationCredentials? credentials,
  }) async {
    try {
      await _jobPort.enqueueJob(request, credentials: credentials);
    } catch (e) {
      // Best-effort rollback of any partial platform queue/staging state.
      try {
        await _jobPort.cancelJob(request.jobId);
      } catch (_) {
        // Never mask the original dispatch failure.
      }
      final job = jobById(request.jobId);
      if (job != null && !job.isTerminal) {
        final failure = (e is OperationFailure &&
                e.category != FailureCategory.internalError)
            ? e
            : const OperationFailure(
                category: FailureCategory.internalError,
                whatHappenedKey: 'errJobDispatchWhat',
                likelyCauseKey: 'errJobDispatchCause',
                correctiveActionKey: 'errJobDispatchAction',
                isRetryable: true,
                requiresReauth: false,
              );
        _applyFailure(request.jobId, failure);
      }
      rethrow;
    }
  }

  void _handlePortEvent(PlatformJobEvent event) {
    switch (event) {
      case PlatformJobProgressEvent(:final event):
        _applyProgress(event);
      case PlatformJobCompletedEvent(:final result):
        _applyCompletion(result);
      case PlatformJobFailedEvent(:final jobId, :final failure):
        _applyFailure(jobId, failure);
      case PlatformJobStatusChangedEvent(:final jobId, :final status):
        _applyStatusTransition(jobId, status);
    }
  }

  void _applyProgress(ProgressEvent event) {
    final index = _indexOfJob(event.jobId);
    if (index < 0) return;
    final current = _jobs[index];
    if (current.isTerminal ||
        current.status == JobStatus.awaitingAuth ||
        current.status == JobStatus.interrupted) {
      return;
    }

    final throttle = _throttlesByJobId.putIfAbsent(
      event.jobId,
      ProgressThrottle.new,
    );
    if (!throttle.shouldEmit(event)) return;

    _jobs[index] = current.copyWith(latestProgress: event.sanitizedForUi());
    notifyListeners();
  }

  void _applyCompletion(OperationResult result) {
    final index = _indexOfJob(result.jobId);
    if (index < 0) return;
    final current = _jobs[index];

    if (current.status == JobStatus.completed && current.result == null) {
      _jobs[index] = current.copyWith(
        completedAt: current.completedAt ?? _clock(),
        result: result,
      );
      _throttlesByJobId.remove(result.jobId);
      notifyListeners();
      return;
    }

    if (!JobQueueValidator.canTransition(current.status, JobStatus.completed)) {
      return;
    }

    _jobs[index] = current.copyWith(
      status: JobStatus.completed,
      completedAt: _clock(),
      result: result,
    );
    _throttlesByJobId.remove(result.jobId);
    notifyListeners();
  }

  void _applyFailure(String jobId, OperationFailure failure) {
    final index = _indexOfJob(jobId);
    if (index < 0) return;
    final current = _jobs[index];

    if (current.status == JobStatus.failed && current.failure == null) {
      _jobs[index] = current.copyWith(
        completedAt: current.completedAt ?? _clock(),
        failure: failure,
      );
      _throttlesByJobId.remove(jobId);
      notifyListeners();
      return;
    }

    if (!JobQueueValidator.canTransition(current.status, JobStatus.failed)) {
      return;
    }

    _jobs[index] = current.copyWith(
      status: JobStatus.failed,
      completedAt: _clock(),
      failure: failure,
    );
    _throttlesByJobId.remove(jobId);
    notifyListeners();
  }

  bool _applyStatusTransition(String jobId, JobStatus nextStatus) {
    final index = _indexOfJob(jobId);
    if (index < 0) return false;
    final current = _jobs[index];
    if (current.status == nextStatus) return true;

    if (!JobQueueValidator.canTransition(current.status, nextStatus)) {
      return false;
    }

    final now = _clock();
    final updated = current.copyWith(
      status: nextStatus,
      startedAt: nextStatus == JobStatus.running && current.startedAt == null
          ? now
          : null,
      completedAt: _isTerminalStatus(nextStatus) && current.completedAt == null
          ? now
          : null,
      recoveryMetadata: nextStatus == JobStatus.interrupted
          ? JobRecoveryMetadata(
              jobId: current.id,
              operationType: current.operationType,
              request: current.request,
              interruptedAt: now,
              requiresReauthOnRestart:
                  current.request.requiredAuthRole != AuthRole.unencrypted,
            )
          : null,
    );

    final candidateJobs = List<Job>.of(_jobs);
    candidateJobs[index] = updated;
    if (!JobQueueValidator.satisfiesSingleActiveSlot(candidateJobs)) {
      return false;
    }

    _jobs[index] = updated;
    if (_isTerminalStatus(nextStatus) || nextStatus == JobStatus.interrupted) {
      _throttlesByJobId.remove(jobId);
    }
    notifyListeners();
    return true;
  }

  Job _requireJob(String jobId) {
    final job = jobById(jobId);
    if (job == null) {
      throw StateError('Unknown jobId in session queue');
    }
    return job;
  }

  int _indexOfJob(String jobId) {
    for (var i = 0; i < _jobs.length; i++) {
      if (_jobs[i].id == jobId) return i;
    }
    return -1;
  }

  static bool _isTerminalStatus(JobStatus status) =>
      status == JobStatus.completed ||
      status == JobStatus.failed ||
      status == JobStatus.cancelled;

  @override
  void dispose() {
    unawaited(_eventsSubscription.cancel());
    super.dispose();
  }
}
