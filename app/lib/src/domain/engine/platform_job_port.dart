import 'package:offline_pdf_toolbox/src/domain/models/job_models.dart';
import 'package:offline_pdf_toolbox/src/domain/models/operation_models.dart';

/// Sealed events emitted by a [PlatformJobPort] implementation preserving
/// native arrival order across progress, completion, failure, and status
/// transitions (ADR-001, ADR-003).
sealed class PlatformJobEvent {
  const PlatformJobEvent();
}

final class PlatformJobProgressEvent extends PlatformJobEvent {
  const PlatformJobProgressEvent(this.event);

  final ProgressEvent event;
}

final class PlatformJobCompletedEvent extends PlatformJobEvent {
  const PlatformJobCompletedEvent(this.result);

  final OperationResult result;
}

final class PlatformJobFailedEvent extends PlatformJobEvent {
  const PlatformJobFailedEvent({
    required this.jobId,
    required this.failure,
  });

  final String jobId;
  final OperationFailure failure;
}

final class PlatformJobStatusChangedEvent extends PlatformJobEvent {
  const PlatformJobStatusChangedEvent({
    required this.jobId,
    required this.status,
  });

  final String jobId;
  final JobStatus status;
}

/// Domain port decoupling [JobQueueController] from platform/Pigeon adapters
/// (ADR-001, ADR-003).
abstract interface class PlatformJobPort {
  Stream<PlatformJobEvent> get events;

  Future<void> enqueueJob(
    OperationRequest request, {
    OperationCredentials? credentials,
  });

  Future<void> cancelJob(String jobId);

  Future<void> commitStagingToSaf(
    String jobId,
    String destinationTreeOrFileUri,
  );

  Future<void> discardStaging(String jobId);

  Future<List<JobRecoveryMetadata>> getRecoveryRecords();
}
