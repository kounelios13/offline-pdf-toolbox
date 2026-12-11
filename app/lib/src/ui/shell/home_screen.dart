import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/auth_prompt_dialog.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/job_progress_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/job_results_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/settings_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';

/// Tool-first home screen listing all 6 MVP tools, session-only active/recent
/// jobs banner (with Resume/Re-auth for interrupted jobs), and Settings.
class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.jobController,
    required this.shellClient,
    this.toolBuilders = const {},
    this.onSelectTool,
  });

  static const List<OperationType> mvpTools = <OperationType>[
    OperationType.merge,
    OperationType.split,
    OperationType.organize,
    OperationType.imagesToPdf,
    OperationType.pdfToImages,
    OperationType.compress,
  ];

  final JobQueueController jobController;
  final PlatformShellClient shellClient;
  final Map<OperationType, WidgetBuilder> toolBuilders;
  final void Function(OperationType type)? onSelectTool;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  @override
  void initState() {
    super.initState();
    widget.jobController.addListener(_onJobsChanged);
  }

  @override
  void dispose() {
    widget.jobController.removeListener(_onJobsChanged);
    super.dispose();
  }

  void _onJobsChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _openTool(OperationType type) {
    final callback = widget.onSelectTool;
    if (callback != null) {
      callback(type);
      return;
    }
    final builder = widget.toolBuilders[type];
    if (builder != null) {
      unawaited(
        Navigator.of(context).push(
          MaterialPageRoute<void>(builder: builder),
        ),
      );
    }
  }

  void _openSettings() {
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => SettingsScreen(
            jobController: widget.jobController,
            shellClient: widget.shellClient,
          ),
        ),
      ),
    );
  }

  Future<void> _resumeOrUnlockJob(Job job) async {
    final l10n = AppLocalizations.of(context);
    final needsAuth = job.recoveryMetadata?.requiresReauthOnRestart ??
        (job.request.requiredAuthRole != AuthRole.unencrypted);

    if (!needsAuth && job.status == JobStatus.interrupted) {
      try {
        await widget.jobController.retryInterruptedWithCredentials(job.id);
        if (!mounted) return;
        _openProgress(job.id);
      } catch (error) {
        if (!mounted) return;
        _showDispatchErrorSnackBar(error, l10n);
      }
      return;
    }

    final bytes = await AuthPromptDialog.show(
      context,
      shellClient: widget.shellClient,
      requiresOwnerPassword: job.request.requiredAuthRole == AuthRole.owner,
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
      if (!mounted) return;
      _openProgress(job.id);
    } catch (error) {
      if (!mounted) return;
      _showDispatchErrorSnackBar(error, l10n);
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

  void _showDispatchErrorSnackBar(Object error, AppLocalizations l10n) {
    final message = UiLabels.resolveThrownError(error, l10n: l10n);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  void _openProgress(String jobId) {
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => JobProgressScreen(
            jobId: jobId,
            jobController: widget.jobController,
            shellClient: widget.shellClient,
          ),
        ),
      ),
    );
  }

  void _openResults(String jobId) {
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => JobResultsScreen(
            jobId: jobId,
            jobController: widget.jobController,
            shellClient: widget.shellClient,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final jobs = widget.jobController.jobs.reversed.toList(growable: false);

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.appTitle),
        actions: [
          IconButton(
            key: const ValueKey<String>('home_settings_button'),
            tooltip: l10n.settingsTitle,
            icon: const Icon(Icons.settings_outlined),
            onPressed: _openSettings,
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            if (jobs.isNotEmpty) ...[
              _SessionJobsBanner(
                jobs: jobs,
                onResumeOrAuth: _resumeOrUnlockJob,
                onOpenProgress: _openProgress,
                onOpenResults: _openResults,
              ),
              const SizedBox(height: 16),
            ],
            Text(
              l10n.pdfToolsHeading,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 600 ? 2 : 1;
                final spacing = 12.0;
                final itemWidth = columns == 1
                    ? constraints.maxWidth
                    : (constraints.maxWidth - spacing) / 2;

                return Wrap(
                  spacing: spacing,
                  runSpacing: spacing,
                  children: [
                    for (final tool in HomeScreen.mvpTools)
                      SizedBox(
                        width: itemWidth,
                        child: _ToolCard(
                          operationType: tool,
                          onTap: () => _openTool(tool),
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _ToolCard extends StatelessWidget {
  const _ToolCard({
    required this.operationType,
    required this.onTap,
  });

  final OperationType operationType;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey<String>('tool_${operationType.name}'),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 76),
          child: Padding(
            padding: const EdgeInsetsDirectional.all(16),
            child: Row(
              children: [
                CircleAvatar(
                  backgroundColor: scheme.primaryContainer,
                  foregroundColor: scheme.onPrimaryContainer,
                  child: Icon(UiLabels.operationIcon(operationType)),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        UiLabels.operationTitle(operationType, l10n: l10n),
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        UiLabels.operationSubtitle(operationType, l10n: l10n),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                const Icon(Icons.chevron_right),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SessionJobsBanner extends StatelessWidget {
  const _SessionJobsBanner({
    required this.jobs,
    required this.onResumeOrAuth,
    required this.onOpenProgress,
    required this.onOpenResults,
  });

  final List<Job> jobs;
  final Future<void> Function(Job job) onResumeOrAuth;
  final void Function(String jobId) onOpenProgress;
  final void Function(String jobId) onOpenResults;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final visibleJobs = jobs.take(3).toList(growable: false);

    return Card(
      color: scheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.sessionJobsHeading,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            for (final job in visibleJobs)
              Padding(
                padding: const EdgeInsetsDirectional.only(bottom: 8),
                child: _SessionJobRow(
                  job: job,
                  onResumeOrAuth: onResumeOrAuth,
                  onOpenProgress: onOpenProgress,
                  onOpenResults: onOpenResults,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SessionJobRow extends StatelessWidget {
  const _SessionJobRow({
    required this.job,
    required this.onResumeOrAuth,
    required this.onOpenProgress,
    required this.onOpenResults,
  });

  final Job job;
  final Future<void> Function(Job job) onResumeOrAuth;
  final void Function(String jobId) onOpenProgress;
  final void Function(String jobId) onOpenResults;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final title = UiLabels.operationTitle(job.operationType, l10n: l10n);
    final status = UiLabels.jobStatusLabel(job.status, l10n: l10n);
    final failureSummary =
        (job.status == JobStatus.failed && job.failure != null)
            ? UiLabels.resolveFailureKey(
                job.failure!.whatHappenedKey,
                args: job.failure!.messageArgs,
                fallbackCategory: job.failure!.category,
                l10n: l10n,
              )
            : null;

    Widget action;
    if (job.status == JobStatus.interrupted ||
        job.status == JobStatus.awaitingAuth) {
      action = FilledButton.tonal(
        key: ValueKey<String>('resume_job_${job.id}'),
        onPressed: () => unawaited(onResumeOrAuth(job)),
        child: Text(
          job.status == JobStatus.interrupted
              ? l10n.resumeAction
              : l10n.unlockAction,
        ),
      );
    } else if (job.status == JobStatus.completed && job.result != null) {
      action = TextButton(
        onPressed: () => onOpenResults(job.id),
        child: Text(l10n.resultsAction),
      );
    } else if (!job.isTerminal || job.status == JobStatus.failed) {
      action = TextButton(
        onPressed: () => onOpenProgress(job.id),
        child: Text(l10n.progressAction),
      );
    } else {
      action = const SizedBox.shrink();
    }

    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final stackVertically = textScale >= 1.5 || constraints.maxWidth < 340;
        final summaryColumn = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleSmall),
            Text(
              failureSummary != null ? '$status — $failureSummary' : status,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        );

        if (stackVertically) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              summaryColumn,
              if (action is! SizedBox) ...[
                const SizedBox(height: 6),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: action,
                ),
              ],
            ],
          );
        }

        return Row(
          children: [
            Expanded(child: summaryColumn),
            const SizedBox(width: 8),
            action,
          ],
        );
      },
    );
  }
}
