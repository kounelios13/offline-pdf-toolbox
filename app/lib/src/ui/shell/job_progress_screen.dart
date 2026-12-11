import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/auth_prompt_dialog.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/job_results_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';

/// Displays live job progress, enforces ADR-007 TalkBack cooldowns, scrolls
/// safely at 200% font scale, and transitions automatically to
/// [JobResultsScreen] on completion.
class JobProgressScreen extends StatefulWidget {
  const JobProgressScreen({
    super.key,
    required this.jobId,
    required this.jobController,
    required this.shellClient,
    this.autoNavigateToResults = true,
    this.announcementClock,
  });

  final String jobId;
  final JobQueueController jobController;
  final PlatformShellClient shellClient;
  final bool autoNavigateToResults;
  final DateTime Function()? announcementClock;

  @override
  State<JobProgressScreen> createState() => _JobProgressScreenState();
}

class _JobProgressScreenState extends State<JobProgressScreen> {
  static const Duration _announcementCooldown = Duration(seconds: 10);

  bool _navigatedToResults = false;
  bool _announcedStart = false;
  ProgressPhase? _lastAnnouncedPhase;
  JobStatus? _lastObservedStatus;
  DateTime? _lastAnnouncementAt;

  DateTime _now() => (widget.announcementClock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    widget.jobController.addListener(_onJobChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _evaluateStateAndAnnounce();
      }
    });
  }

  @override
  void dispose() {
    widget.jobController.removeListener(_onJobChanged);
    super.dispose();
  }

  void _onJobChanged() {
    if (!mounted) return;
    setState(() {});
    _evaluateStateAndAnnounce();
  }

  void _evaluateStateAndAnnounce() {
    final job = widget.jobController.jobById(widget.jobId);
    if (job == null) return;

    final l10n = AppLocalizations.of(context);
    final title = UiLabels.operationTitle(job.operationType, l10n: l10n);
    if (!_announcedStart &&
        (job.status == JobStatus.queued || job.status == JobStatus.running)) {
      _announcedStart = true;
      _announceWithCooldown(l10n.jobStartedAnnouncement(title));
    }

    final phase = job.latestProgress?.phase;
    if (phase != null && phase != _lastAnnouncedPhase) {
      final isInitialPhase = _lastAnnouncedPhase == null;
      _lastAnnouncedPhase = phase;
      if (!isInitialPhase) {
        _announceWithCooldown(UiLabels.progressPhaseLabel(phase, l10n: l10n));
      }
    }

    if (job.status != _lastObservedStatus) {
      _lastObservedStatus = job.status;
      if (job.status == JobStatus.completed) {
        _announceWithCooldown(
          l10n.jobCompletedAnnouncement(title),
          bypassCooldown: true,
        );
        if (widget.autoNavigateToResults &&
            job.result != null &&
            !_navigatedToResults) {
          _navigatedToResults = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            unawaited(
              Navigator.of(context).pushReplacement(
                MaterialPageRoute<void>(
                  builder: (_) => JobResultsScreen(
                    jobId: widget.jobId,
                    jobController: widget.jobController,
                    shellClient: widget.shellClient,
                  ),
                ),
              ),
            );
          });
        }
      } else if (job.status == JobStatus.failed) {
        _announceWithCooldown(
          l10n.jobFailedAnnouncement(title),
          bypassCooldown: true,
        );
      } else if (job.status == JobStatus.cancelled) {
        _announceWithCooldown(
          l10n.jobCancelledAnnouncement(title),
          bypassCooldown: true,
        );
      } else if (job.status == JobStatus.interrupted) {
        _announceWithCooldown(
          l10n.jobInterruptedAnnouncement(title),
          bypassCooldown: true,
        );
      }
    }
  }

  void _announceWithCooldown(
    String message, {
    bool bypassCooldown = false,
  }) {
    final now = _now();
    final last = _lastAnnouncementAt;
    if (!bypassCooldown &&
        last != null &&
        now.difference(last) < _announcementCooldown) {
      return;
    }
    _lastAnnouncementAt = now;
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        message,
        Directionality.of(context),
      ),
    );
  }

  Future<void> _unlockAndResume(Job job) async {
    final l10n = AppLocalizations.of(context);
    final requiresOwner = job.request.requiredAuthRole == AuthRole.owner;
    final bytes = await AuthPromptDialog.show(
      context,
      shellClient: widget.shellClient,
      requiresOwnerPassword: requiresOwner,
    );
    if (bytes == null) return;

    Map<String, Uint8List>? map;
    OperationCredentials? credentials;
    try {
      map = <String, Uint8List>{
        for (final input in job.request.inputs)
          input.inputId: Uint8List.fromList(bytes),
      };
      credentials = OperationCredentials(map);
      for (final buf in map.values) {
        buf.fillRange(0, buf.length, 0);
      }
      map.clear();
      if (job.status == JobStatus.awaitingAuth) {
        await widget.jobController.provideAuthAndEnqueue(job.id, credentials);
      } else if (job.status == JobStatus.interrupted) {
        await widget.jobController.retryInterruptedWithCredentials(
          job.id,
          credentials: credentials,
        );
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(UiLabels.resolveThrownError(error, l10n: l10n)),
        ),
      );
    } finally {
      bytes.fillRange(0, bytes.length, 0);
      if (map != null) {
        for (final buf in map.values) {
          buf.fillRange(0, buf.length, 0);
        }
        map.clear();
      }
      credentials?.zeroize();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final job = widget.jobController.jobById(widget.jobId);
    if (job == null) {
      return Scaffold(
        appBar: AppBar(title: Text(l10n.text('jobStatusTitle'))),
        body: Center(child: Text(l10n.text('jobNotInQueueMessage'))),
      );
    }

    final progress = job.latestProgress?.sanitizedForUi();
    final canCancel = !job.isTerminal && job.status != JobStatus.cancelling;

    return Scaffold(
      appBar: AppBar(
        title: Text(UiLabels.operationTitle(job.operationType, l10n: l10n)),
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final minHeight =
                (constraints.maxHeight - 40).clamp(0.0, double.infinity);
            return SingleChildScrollView(
              padding: const EdgeInsetsDirectional.all(20),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: minHeight),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _StatusCard(job: job, progress: progress),
                        if (job.status == JobStatus.failed) ...[
                          const SizedBox(height: 16),
                          _FailureDetailsCard(
                            failure: job.failure ??
                                const OperationFailure(
                                  category: FailureCategory.internalError,
                                  whatHappenedKey: 'errInternalWhat',
                                  likelyCauseKey: 'errInternalCause',
                                  correctiveActionKey: 'errInternalAction',
                                  isRetryable: true,
                                  requiresReauth: false,
                                ),
                          ),
                        ],
                      ],
                    ),
                    Padding(
                      padding: const EdgeInsetsDirectional.only(top: 20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (job.status == JobStatus.awaitingAuth ||
                              job.status == JobStatus.interrupted) ...[
                            FilledButton.icon(
                              key: const ValueKey<String>(
                                'progress_unlock_button',
                              ),
                              onPressed: () => _unlockAndResume(job),
                              icon: const Icon(Icons.lock_open),
                              label: Text(l10n.enterPasswordAndResumeAction),
                            ),
                            const SizedBox(height: 12),
                          ],
                          if (job.status == JobStatus.completed &&
                              job.result != null) ...[
                            FilledButton.icon(
                              key: const ValueKey<String>(
                                'progress_view_results_button',
                              ),
                              onPressed: () {
                                Navigator.of(context).pushReplacement(
                                  MaterialPageRoute<void>(
                                    builder: (_) => JobResultsScreen(
                                      jobId: job.id,
                                      jobController: widget.jobController,
                                      shellClient: widget.shellClient,
                                    ),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.check_circle_outline),
                              label: Text(l10n.viewResultsAction),
                            ),
                            const SizedBox(height: 12),
                          ],
                          if (!job.isTerminal)
                            OutlinedButton.icon(
                              key: const ValueKey<String>(
                                'progress_cancel_button',
                              ),
                              onPressed: canCancel
                                  ? () => unawaited(
                                        widget.jobController.cancel(job.id),
                                      )
                                  : null,
                              icon: const Icon(Icons.close),
                              label: Text(
                                job.status == JobStatus.cancelling
                                    ? UiLabels.jobStatusLabel(
                                        JobStatus.cancelling,
                                        l10n: l10n,
                                      )
                                    : l10n.cancelJobAction,
                              ),
                            )
                          else
                            OutlinedButton(
                              onPressed: () => Navigator.of(context).pop(),
                              child: Text(l10n.backAction),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({
    required this.job,
    required this.progress,
  });

  final Job job;
  final ProgressEvent? progress;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final textTheme = Theme.of(context).textTheme;
    final p = progress;
    final isActive = !job.isTerminal && job.status != JobStatus.interrupted;
    final isIndeterminate = p == null || p.isIndeterminate;
    final fraction = p?.fraction.clamp(0.0, 1.0);
    final eta = p?.estimatedRemaining;
    final speed = p?.speedUnitsPerSec;

    // ADR-007: Never attach Semantics(liveRegion: true) to ticking timers,
    // ETA, speed, or progress bars so TalkBack users can reach Cancel easily.
    return Card(
      child: Padding(
        padding: const EdgeInsetsDirectional.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              UiLabels.jobStatusLabel(job.status, l10n: l10n),
              style: textTheme.titleLarge,
            ),
            if (p != null) ...[
              const SizedBox(height: 6),
              Text(
                UiLabels.progressPhaseLabel(p.phase, l10n: l10n),
                style: textTheme.titleSmall?.copyWith(
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
            ],
            const SizedBox(height: 16),
            LinearProgressIndicator(
              value: !isActive
                  ? (job.status == JobStatus.completed ? 1.0 : 0.0)
                  : (isIndeterminate ? null : fraction),
              minHeight: 8,
            ),
            const SizedBox(height: 12),
            if (p != null) ...[
              Wrap(
                spacing: 16,
                runSpacing: 6,
                children: [
                  if (!p.isIndeterminate)
                    Text('${(p.fraction * 100).round().clamp(0, 100)}%'),
                  if (p.totalUnits > 0)
                    Text(
                      '${p.completedUnits} / ${p.totalUnits} '
                      '${UiLabels.progressUnitLabel(p.unit, l10n: l10n)}',
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 16,
                runSpacing: 6,
                children: [
                  Text(
                    l10n.format('progressElapsedLabel', {
                      'duration': UiLabels.formatDuration(
                        p.elapsedTime,
                        l10n: l10n,
                      ),
                    }),
                    key: const ValueKey<String>('progress_elapsed_text'),
                  ),
                  if (eta != null)
                    Text(
                      l10n.format(
                        p.isEtaEstimated
                            ? 'progressEtaEstimatedLabel'
                            : 'progressEtaLabel',
                        {
                          'duration': UiLabels.formatDuration(eta, l10n: l10n),
                        },
                      ),
                      key: const ValueKey<String>('progress_eta_text'),
                    ),
                  if (speed != null)
                    Text(
                      l10n.format('progressSpeedLabel', {
                        'speed': speed.toStringAsFixed(1),
                        'unit': UiLabels.progressUnitLabel(p.unit, l10n: l10n),
                      }),
                      key: const ValueKey<String>('progress_speed_text'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FailureDetailsCard extends StatelessWidget {
  const _FailureDetailsCard({required this.failure});

  final OperationFailure failure;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final what = UiLabels.resolveFailureKey(
      failure.whatHappenedKey,
      args: failure.messageArgs,
      fallbackCategory: failure.category,
      l10n: l10n,
    );
    final cause = UiLabels.resolveFailureKey(
      failure.likelyCauseKey,
      args: failure.messageArgs,
      l10n: l10n,
    );
    final action = UiLabels.resolveFailureKey(
      failure.correctiveActionKey,
      args: failure.messageArgs,
      l10n: l10n,
    );

    return Card(
      color: scheme.errorContainer,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              what,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    color: scheme.onErrorContainer,
                  ),
            ),
            const SizedBox(height: 6),
            Text(
              cause,
              style: TextStyle(color: scheme.onErrorContainer),
            ),
            const SizedBox(height: 6),
            Text(
              l10n.format('failureNextStepLabel', {'action': action}),
              style: TextStyle(
                color: scheme.onErrorContainer,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
