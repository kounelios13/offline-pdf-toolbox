import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_pdf_toolbox/main.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_dto_mapper.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/bridge/pdf_engine_api.g.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

class _RecordingBackgroundGateway implements BackgroundJobGateway {
  final List<OperationRequestDto> enqueuedRequests = [];
  final List<String> cancelledJobIds = [];
  final List<(String, String)> committedSaf = [];
  final List<String> discardedJobIds = [];
  bool throwOnEnqueue = false;
  List<JobRecoveryMetadataDto> nextRecoveryRecords = const [];
  Future<void> Function(String jobId)? onCancel;

  @override
  Future<void> enqueueJob(
    OperationRequestDto request,
    OperationCredentialsDto? credentials,
  ) async {
    enqueuedRequests.add(request);
    if (throwOnEnqueue) {
      throw PlatformException(code: 'internal_error');
    }
  }

  @override
  Future<void> cancelJob(String jobId) async {
    cancelledJobIds.add(jobId);
    final handler = onCancel;
    if (handler != null) {
      await handler(jobId);
    }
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
  Future<List<JobRecoveryMetadataDto>> getRecoveryRecords() async =>
      nextRecoveryRecords;
}

OperationRequest _makeRequest(
  String jobId, {
  AuthRole requiredAuthRole = AuthRole.unencrypted,
}) {
  return OperationRequest(
    jobId: jobId,
    operationType: OperationType.compress,
    inputs: const [
      InputReference(
        inputId: 'in-1',
        contentUri: 'content://com.android.providers.downloads/document/1',
        displayName: 'doc.pdf',
        mimeType: 'application/pdf',
        sizeBytes: 4096,
      ),
    ],
    params: const CompressParams(
      mode: CompressionMode.lossy,
      preset: QualityPreset.medium,
    ),
    metadataPolicy: MetadataPolicy.remove,
    outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
    outputDestination: const StagingOutputDestination(),
    namingPattern: '{name}_compressed.pdf',
    requiredAuthRole: requiredAuthRole,
  );
}

void main() {
  late _RecordingBackgroundGateway gateway;
  late PigeonBackgroundJobBridge bridge;
  late DateTime fakeNow;
  late JobQueueController controller;

  setUp(() {
    gateway = _RecordingBackgroundGateway();
    bridge = PigeonBackgroundJobBridge(gateway: gateway);
    fakeNow = DateTime.utc(2026, 12, 6, 12, 0, 0);
    controller = JobQueueController(
      jobPort: PigeonPlatformJobPort(bridge),
      clock: () => fakeNow,
    );
  });

  tearDown(() async {
    controller.dispose();
    await bridge.dispose();
  });

  test('enforces single-active-slot invariant across queued jobs', () async {
    await controller.enqueue(_makeRequest('j1'));
    await controller.enqueue(_makeRequest('j2'));

    bridge.onJobStatusChanged('j1', JobStatusDto.running);
    await pumpEventQueue();
    expect(controller.jobById('j1')!.status, JobStatus.running);
    expect(controller.activeJob?.id, 'j1');

    // Misbehaving native callback attempting to run j2 concurrently is rejected.
    bridge.onJobStatusChanged('j2', JobStatusDto.running);
    await pumpEventQueue();
    expect(controller.jobById('j2')!.status, JobStatus.queued);
    expect(
        JobQueueValidator.satisfiesSingleActiveSlot(controller.jobs), isTrue);

    // Completing j1 frees the active slot so j2 can transition to running.
    bridge.onCompleted(
      PigeonDtoMapper.operationResultToDto(
        const OperationResult(
          jobId: 'j1',
          engineId: 'composite',
          engineVersion: '1.0',
          artifacts: [],
          metadataPolicyApplied: MetadataPolicy.remove,
          metadataSanitizationVerified: true,
          duration: Duration(seconds: 1),
        ),
      ),
    );
    await pumpEventQueue();
    expect(controller.jobById('j1')!.status, JobStatus.completed);
    expect(controller.activeJob, isNull);

    bridge.onJobStatusChanged('j2', JobStatusDto.running);
    await pumpEventQueue();
    expect(controller.jobById('j2')!.status, JobStatus.running);
    expect(
        JobQueueValidator.satisfiesSingleActiveSlot(controller.jobs), isTrue);
  });

  test('applies ProgressThrottle (<= 5 Hz) and sanitizedForUi (< 2 s / < 5%)',
      () async {
    await controller.enqueue(_makeRequest('j1'));
    bridge.onJobStatusChanged('j1', JobStatusDto.running);
    await pumpEventQueue();

    final base = DateTime.utc(2026, 12, 6, 12, 0, 0);

    // Event 1: < 2 s and < 5% -> accepted by throttle, ETA & speed stripped.
    bridge.onProgress(
      PigeonDtoMapper.progressToDto(
        ProgressEvent(
          jobId: 'j1',
          sequence: 1,
          emittedAt: base,
          phase: ProgressPhase.processingPages,
          isIndeterminate: false,
          fraction: 0.03,
          completedUnits: 3,
          totalUnits: 100,
          unit: ProgressUnit.pages,
          elapsedTime: const Duration(milliseconds: 500),
          estimatedRemaining: const Duration(seconds: 20),
          isEtaEstimated: true,
          speedUnitsPerSec: 6.0,
        ),
      ),
    );
    await pumpEventQueue();
    final p1 = controller.jobById('j1')!.latestProgress!;
    expect(p1.sequence, 1);
    expect(p1.estimatedRemaining, isNull);
    expect(p1.isEtaEstimated, isFalse);
    expect(p1.speedUnitsPerSec, isNull);

    // Event 2: 50 ms later in same phase (< 200 ms) -> throttled out!
    bridge.onProgress(
      PigeonDtoMapper.progressToDto(
        ProgressEvent(
          jobId: 'j1',
          sequence: 2,
          emittedAt: base.add(const Duration(milliseconds: 50)),
          phase: ProgressPhase.processingPages,
          isIndeterminate: false,
          fraction: 0.10,
          completedUnits: 10,
          totalUnits: 100,
          unit: ProgressUnit.pages,
          elapsedTime: const Duration(seconds: 3),
          estimatedRemaining: const Duration(seconds: 12),
          isEtaEstimated: true,
          speedUnitsPerSec: 3.3,
        ),
      ),
    );
    await pumpEventQueue();
    expect(controller.jobById('j1')!.latestProgress!.sequence, 1);

    // Event 3: 250 ms later (>= 200 ms), >= 2 s & >= 5% -> emitted with ETA.
    bridge.onProgress(
      PigeonDtoMapper.progressToDto(
        ProgressEvent(
          jobId: 'j1',
          sequence: 3,
          emittedAt: base.add(const Duration(milliseconds: 250)),
          phase: ProgressPhase.processingPages,
          isIndeterminate: false,
          fraction: 0.25,
          completedUnits: 25,
          totalUnits: 100,
          unit: ProgressUnit.pages,
          elapsedTime: const Duration(seconds: 3),
          estimatedRemaining: const Duration(seconds: 9),
          isEtaEstimated: true,
          speedUnitsPerSec: 8.3,
        ),
      ),
    );
    await pumpEventQueue();
    final p3 = controller.jobById('j1')!.latestProgress!;
    expect(p3.sequence, 3);
    expect(p3.estimatedRemaining, const Duration(seconds: 9));
    expect(p3.speedUnitsPerSec, 8.3);
  });

  test(
      'zeroizes OperationCredentials in finally on enqueue success and dispatch error',
      () async {
    final credsOk = OperationCredentials({
      'in-1': Uint8List.fromList(utf8.encode('S3cr3tPass!')),
    });
    await controller.enqueue(
      _makeRequest('j-ok', requiredAuthRole: AuthRole.owner),
      credentials: credsOk,
    );
    expect(credsOk.isZeroized, isTrue);
    expect(() => credsOk.passwordFor('in-1'), throwsStateError);

    gateway.throwOnEnqueue = true;
    final credsFail = OperationCredentials({
      'in-1': Uint8List.fromList(utf8.encode('S3cr3tPass!')),
    });
    await expectLater(
      controller.enqueue(
        _makeRequest('j-fail', requiredAuthRole: AuthRole.owner),
        credentials: credsFail,
      ),
      throwsA(isA<OperationFailure>()),
    );
    expect(credsFail.isZeroized, isTrue);
    expect(controller.jobById('j-fail')!.status, JobStatus.failed);
    expect(gateway.cancelledJobIds, contains('j-fail'));
  });

  test(
      'busy-slot dispatch failure marks job failed (not cancelled) and rolls back native enqueue',
      () async {
    await controller.enqueue(_makeRequest('j-active'));
    bridge.onJobStatusChanged('j-active', JobStatusDto.running);
    await pumpEventQueue();
    expect(controller.activeJob?.id, 'j-active');

    gateway.throwOnEnqueue = true;
    await expectLater(
      controller.enqueue(_makeRequest('j-busy-fail')),
      throwsA(isA<OperationFailure>()),
    );

    final failedJob = controller.jobById('j-busy-fail')!;
    expect(failedJob.status, JobStatus.failed);
    expect(failedJob.failure?.whatHappenedKey, 'errJobDispatchWhat');
    expect(gateway.cancelledJobIds, contains('j-busy-fail'));
    expect(controller.activeJob?.id, 'j-active');
    expect(
        JobQueueValidator.satisfiesSingleActiveSlot(controller.jobs), isTrue);
  });

  test(
      'interrupted encrypted job re-prompts via awaitingAuth and zeroizes retry credentials',
      () async {
    await controller.enqueue(
      _makeRequest('j-enc', requiredAuthRole: AuthRole.owner),
      requiresInitialAuth: false,
    );
    bridge.onJobStatusChanged('j-enc', JobStatusDto.running);
    await pumpEventQueue();

    // Process death / Android 15 timeout transitions running -> interrupted.
    bridge.onJobStatusChanged('j-enc', JobStatusDto.interrupted);
    await pumpEventQueue();
    final interruptedJob = controller.jobById('j-enc')!;
    expect(interruptedJob.status, JobStatus.interrupted);
    expect(interruptedJob.recoveryMetadata?.requiresReauthOnRestart, isTrue);

    // Calling retry without credentials moves interrupted -> awaitingAuth.
    final dispatchedWithoutCreds =
        await controller.retryInterruptedWithCredentials('j-enc');
    expect(dispatchedWithoutCreds, isFalse);
    expect(controller.jobById('j-enc')!.status, JobStatus.awaitingAuth);
    expect(gateway.enqueuedRequests.length, 1);

    // Supplying fresh credentials transitions awaitingAuth -> queued & zeroizes.
    final freshCreds = OperationCredentials({
      'in-1': Uint8List.fromList(utf8.encode('S3cr3tPass!')),
    });
    final dispatched = await controller.retryInterruptedWithCredentials(
      'j-enc',
      credentials: freshCreds,
    );
    expect(dispatched, isTrue);
    expect(freshCreds.isZeroized, isTrue);
    expect(controller.jobById('j-enc')!.status, JobStatus.queued);
    expect(gateway.enqueuedRequests.length, 2);
  });

  test('handles cancel, commitToSaf URI boundary, and discardResult', () async {
    await controller.enqueue(_makeRequest('j-run'));
    bridge.onJobStatusChanged('j-run', JobStatusDto.running);
    await pumpEventQueue();

    await controller.cancel('j-run');
    expect(controller.jobById('j-run')!.status, JobStatus.cancelling);
    expect(gateway.cancelledJobIds, ['j-run']);

    bridge.onJobStatusChanged('j-run', JobStatusDto.cancelled);
    await pumpEventQueue();
    expect(controller.jobById('j-run')!.status, JobStatus.cancelled);

    // Completed job Two-Phase Post-Save commit & discard.
    await controller.enqueue(_makeRequest('j-done'));
    bridge.onJobStatusChanged('j-done', JobStatusDto.running);
    await pumpEventQueue();
    bridge.onCompleted(
      PigeonDtoMapper.operationResultToDto(
        const OperationResult(
          jobId: 'j-done',
          engineId: 'composite',
          engineVersion: '1.0',
          artifacts: [
            OutputArtifact(
              stagedPath: '/files/job_staging/j-done/out.pdf',
              filename: 'out.pdf',
              mimeType: 'application/pdf',
              sizeBytes: 1234,
              remainsPdfEncrypted: false,
              originatedFromEncryptedInput: false,
            ),
          ],
          metadataPolicyApplied: MetadataPolicy.remove,
          metadataSanitizationVerified: true,
          duration: Duration(milliseconds: 800),
        ),
      ),
    );
    await pumpEventQueue();

    await expectLater(
      controller.commitToSaf('j-done', 'file:///sdcard/Download/out.pdf'),
      throwsArgumentError,
    );
    await expectLater(
      controller.commitToSaf(
        'j-done',
        'content://com.offlinepdftoolbox.fileprovider/staging/out.pdf',
      ),
      throwsArgumentError,
    );

    const safUri = 'content://com.android.externalstorage.documents/tree/123';
    await controller.commitToSaf('j-done', safUri);
    expect(gateway.committedSaf, [('j-done', safUri)]);
    expect(controller.isResultCommitted('j-done'), isTrue);

    await controller.discardResult('j-done');
    expect(gateway.discardedJobIds, ['j-done']);
    expect(controller.isResultDiscarded('j-done'), isTrue);
  });

  test(
      'allows queued -> interrupted and preserves terminal/interrupted state on cancelJob race',
      () async {
    expect(
      JobQueueValidator.canTransition(JobStatus.queued, JobStatus.interrupted),
      isTrue,
    );

    await controller.enqueue(_makeRequest('j-race-complete'));
    gateway.onCancel = (jobId) async {
      bridge.onJobStatusChanged(jobId, JobStatusDto.running);
      bridge.onCompleted(
        PigeonDtoMapper.operationResultToDto(
          OperationResult(
            jobId: jobId,
            engineId: 'composite',
            engineVersion: '1.0',
            artifacts: const [],
            metadataPolicyApplied: MetadataPolicy.remove,
            metadataSanitizationVerified: true,
            duration: const Duration(milliseconds: 50),
          ),
        ),
      );
      await pumpEventQueue();
    };
    await controller.cancel('j-race-complete');
    expect(controller.jobById('j-race-complete')!.status, JobStatus.completed);

    await controller.enqueue(_makeRequest('j-race-interrupt'));
    gateway.onCancel = (jobId) async {
      bridge.onJobStatusChanged(jobId, JobStatusDto.interrupted);
      await pumpEventQueue();
    };
    await controller.cancel('j-race-interrupt');
    expect(
        controller.jobById('j-race-interrupt')!.status, JobStatus.interrupted);
  });
}
