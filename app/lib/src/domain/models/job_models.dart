import 'package:offline_pdf_toolbox/src/domain/models/operation_models.dart';

enum JobStatus {
  awaitingAuth,
  queued,
  running,
  cancelling,
  completed,
  failed,
  cancelled,
  interrupted,
}

enum ProgressPhase {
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

enum ProgressUnit {
  pages,
  images,
  bytes,
  steps,
}

class ProgressEvent {
  const ProgressEvent({
    required this.jobId,
    required this.sequence,
    required this.emittedAt,
    required this.phase,
    required this.isIndeterminate,
    required this.fraction,
    required this.completedUnits,
    required this.totalUnits,
    required this.unit,
    required this.elapsedTime,
    this.estimatedRemaining,
    required this.isEtaEstimated,
    this.speedUnitsPerSec,
  });

  final String jobId;
  final int sequence;
  final DateTime emittedAt;
  final ProgressPhase phase;
  final bool isIndeterminate;
  final double fraction;
  final int completedUnits;
  final int totalUnits;
  final ProgressUnit unit;
  final Duration elapsedTime;
  final Duration? estimatedRemaining;
  final bool isEtaEstimated;
  final double? speedUnitsPerSec;

  /// Enforces ADR-007: hide unreliable ETA/speed when `< 2 s` or `< 5%`.
  ProgressEvent sanitizedForUi() {
    final tooEarly =
        elapsedTime.inMilliseconds < 2000 || fraction < 0.05 || isIndeterminate;
    if (!tooEarly) {
      return this;
    }
    return ProgressEvent(
      jobId: jobId,
      sequence: sequence,
      emittedAt: emittedAt,
      phase: phase,
      isIndeterminate: isIndeterminate,
      fraction: fraction,
      completedUnits: completedUnits,
      totalUnits: totalUnits,
      unit: unit,
      elapsedTime: elapsedTime,
      estimatedRemaining: null,
      isEtaEstimated: false,
      speedUnitsPerSec: null,
    );
  }
}

/// Throttles progress events to `<= 5 Hz` (>= 200 ms interval) per ADR-007,
/// always allowing phase transitions and 100% completion events through.
class ProgressThrottle {
  ProgressThrottle({
    this.minInterval = const Duration(milliseconds: 200),
  });

  final Duration minInterval;
  DateTime? _lastEmittedAt;
  ProgressPhase? _lastPhase;

  bool shouldEmit(ProgressEvent event) {
    final isPhaseChange = _lastPhase != event.phase;
    final isComplete = event.fraction >= 1.0;
    final elapsedSinceLast = _lastEmittedAt == null
        ? minInterval
        : event.emittedAt.difference(_lastEmittedAt!);

    if (isPhaseChange || isComplete || elapsedSinceLast >= minInterval) {
      _lastEmittedAt = event.emittedAt;
      _lastPhase = event.phase;
      return true;
    }
    return false;
  }
}

/// Persisted secret-free metadata for interrupted jobs (Section 9 / ADR-002).
class JobRecoveryMetadata {
  const JobRecoveryMetadata({
    required this.jobId,
    required this.operationType,
    required this.request,
    required this.interruptedAt,
    required this.requiresReauthOnRestart,
  });

  final String jobId;
  final OperationType operationType;
  final OperationRequest request;
  final DateTime interruptedAt;
  final bool requiresReauthOnRestart;
}

class Job {
  const Job({
    required this.id,
    required this.operationType,
    required this.status,
    required this.createdAt,
    this.startedAt,
    this.completedAt,
    required this.request,
    this.latestProgress,
    this.result,
    this.failure,
    this.recoveryMetadata,
  });

  final String id;
  final OperationType operationType;
  final JobStatus status;
  final DateTime createdAt;
  final DateTime? startedAt;
  final DateTime? completedAt;
  final OperationRequest request;
  final ProgressEvent? latestProgress;
  final OperationResult? result;
  final OperationFailure? failure;
  final JobRecoveryMetadata? recoveryMetadata;

  bool get isActiveSlot =>
      status == JobStatus.running || status == JobStatus.cancelling;

  bool get isTerminal =>
      status == JobStatus.completed ||
      status == JobStatus.failed ||
      status == JobStatus.cancelled;

  Job copyWith({
    JobStatus? status,
    DateTime? startedAt,
    DateTime? completedAt,
    ProgressEvent? latestProgress,
    OperationResult? result,
    OperationFailure? failure,
    JobRecoveryMetadata? recoveryMetadata,
  }) {
    return Job(
      id: id,
      operationType: operationType,
      status: status ?? this.status,
      createdAt: createdAt,
      startedAt: startedAt ?? this.startedAt,
      completedAt: completedAt ?? this.completedAt,
      request: request,
      latestProgress: latestProgress ?? this.latestProgress,
      result: result ?? this.result,
      failure: failure ?? this.failure,
      recoveryMetadata: recoveryMetadata ?? this.recoveryMetadata,
    );
  }
}

/// Enforces the single-active-slot queue invariant (`{running, cancelling} <= 1`).
class JobQueueValidator {
  static bool satisfiesSingleActiveSlot(Iterable<Job> jobs) {
    final activeCount = jobs.where((job) => job.isActiveSlot).length;
    return activeCount <= 1;
  }

  static bool canTransition(JobStatus from, JobStatus to) {
    return switch ((from, to)) {
      (JobStatus.awaitingAuth, JobStatus.queued) => true,
      (JobStatus.awaitingAuth, JobStatus.cancelled) => true,
      (JobStatus.queued, JobStatus.running) => true,
      (JobStatus.queued, JobStatus.awaitingAuth) => true,
      (JobStatus.queued, JobStatus.failed) => true,
      (JobStatus.queued, JobStatus.cancelled) => true,
      (JobStatus.queued, JobStatus.interrupted) => true,
      (JobStatus.running, JobStatus.cancelling) => true,
      (JobStatus.running, JobStatus.completed) => true,
      (JobStatus.running, JobStatus.failed) => true,
      (JobStatus.running, JobStatus.interrupted) => true,
      (JobStatus.running, JobStatus.awaitingAuth) => true,
      (JobStatus.cancelling, JobStatus.cancelled) => true,
      (JobStatus.cancelling, JobStatus.completed) => true,
      (JobStatus.cancelling, JobStatus.failed) => true,
      (JobStatus.cancelling, JobStatus.interrupted) => true,
      (JobStatus.interrupted, JobStatus.awaitingAuth) => true,
      (JobStatus.interrupted, JobStatus.queued) => true,
      (JobStatus.interrupted, JobStatus.cancelled) => true,
      _ => false,
    };
  }
}
