import 'dart:async';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/tool_scaffolding.dart';

/// Two-Phase Post-Save Results screen (ADR-004, ADR-005, ADR-007).
///
/// Displays output artifact summaries, compression savings (including explicit
/// non-reduction notices), metadata sanitization status, `FLAG_SECURE` when
/// displaying encrypted or encrypted-derived artifacts, and **Open**, **Share**,
/// and **Save** actions.
class JobResultsScreen extends StatefulWidget {
  const JobResultsScreen({
    super.key,
    required this.jobId,
    required this.jobController,
    required this.shellClient,
  });

  final String jobId;
  final JobQueueController jobController;
  final PlatformShellClient shellClient;

  @override
  State<JobResultsScreen> createState() => _JobResultsScreenState();
}

class _JobResultsScreenState extends State<JobResultsScreen> {
  late final SecureScreenTracker _secureScreenTracker;
  bool _busy = false;
  String? _statusMessage;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _secureScreenTracker = SecureScreenTracker(widget.shellClient);
    widget.jobController.addListener(_onControllerChanged);
    unawaited(_syncSecureScreen());
  }

  @override
  void dispose() {
    widget.jobController.removeListener(_onControllerChanged);
    _secureScreenTracker.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    unawaited(_syncSecureScreen());
    if (mounted) {
      setState(() {});
    }
  }

  bool _hasSensitiveArtifacts() {
    final result = widget.jobController.jobById(widget.jobId)?.result;
    if (result == null) return false;
    return result.artifacts.any(
      (a) =>
          a.remainsPdfEncrypted ||
          a.originatedFromEncryptedInput ||
          a.purgeAtSessionEnd,
    );
  }

  Future<void> _syncSecureScreen() async {
    await _secureScreenTracker.setEnabled(_hasSensitiveArtifacts());
  }

  ShareArtifactRef _toShareRef(OutputArtifact artifact) => ShareArtifactRef(
        stagedPath: artifact.stagedPath,
        filename: artifact.filename,
        mimeType: artifact.mimeType,
      );

  Future<void> _openPrimary(OperationResult result) async {
    if (result.artifacts.isEmpty || _busy) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _errorMessage = null;
      _statusMessage = null;
    });
    try {
      final ok = await widget.shellClient.openArtifact(
        _toShareRef(result.artifacts.first),
      );
      if (!mounted) return;
      if (!ok) {
        setState(() {
          _errorMessage = l10n.text('resultsNoViewerError');
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _errorMessage = l10n.text('resultsOpenError');
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _shareAll(OperationResult result) async {
    if (result.artifacts.isEmpty || _busy) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _errorMessage = null;
      _statusMessage = null;
    });
    try {
      final ok = await widget.shellClient.shareArtifacts(
        result.artifacts.map(_toShareRef).toList(growable: false),
      );
      if (!mounted) return;
      if (!ok) {
        setState(() {
          _errorMessage = l10n.text('resultsShareLaunchError');
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _errorMessage = l10n.text('resultsShareError');
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _saveToSaf(OperationResult result) async {
    if (result.artifacts.isEmpty || _busy) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _errorMessage = null;
      _statusMessage = null;
    });
    try {
      final isMultiFile = result.artifacts.length > 1;
      final primary = result.artifacts.first;
      final destinationUri = await widget.shellClient.pickSaveDestination(
        suggestedFilename: primary.filename,
        mimeType: primary.mimeType,
        isDirectoryTree: isMultiFile,
      );
      if (!mounted || destinationUri == null) {
        return;
      }
      await widget.jobController.commitToSaf(widget.jobId, destinationUri);
      if (!mounted) return;
      setState(() {
        _statusMessage = l10n.text('resultsSavedSuccess');
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _errorMessage = l10n.text('resultsSaveError');
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _discardStaging() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _errorMessage = null;
    });
    try {
      await widget.jobController.discardResult(widget.jobId);
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _errorMessage = l10n.text('resultsDiscardError');
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final job = widget.jobController.jobById(widget.jobId);
    final result = job?.result;

    if (job == null || result == null) {
      return Scaffold(
        appBar: AppBar(title: Text(l10n.resultsAction)),
        body: Center(
          child: Padding(
            padding: const EdgeInsetsDirectional.all(24),
            child: Text(l10n.text('resultsUnavailableMessage')),
          ),
        ),
      );
    }

    final isSaved = widget.jobController.isResultCommitted(job.id);
    final isDiscarded = widget.jobController.isResultDiscarded(job.id);
    final hasArtifacts = result.artifacts.isNotEmpty && !isDiscarded;
    final stats = result.compressionStats;
    final anyPurgeOnExit = result.artifacts.any((a) => a.purgeAtSessionEnd);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          l10n.resultsScreenTitle(
            UiLabels.operationTitle(job.operationType, l10n: l10n),
          ),
        ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            _SummaryHeaderCard(
              job: job,
              result: result,
              isSaved: isSaved,
              anyPurgeOnExit: anyPurgeOnExit,
            ),
            if (stats != null) ...[
              const SizedBox(height: 12),
              _CompressionSummaryCard(stats: stats),
            ],
            const SizedBox(height: 12),
            _MetadataStatusCard(
              operationType: job.operationType,
              policy: result.metadataPolicyApplied,
              verified: result.metadataSanitizationVerified,
            ),
            if (result.warningKeys.isNotEmpty) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsetsDirectional.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.text('resultsNoticesTitle'),
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      for (final key in result.warningKeys)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(bottom: 4),
                          child: Text(
                            UiLabels.warningKeyMessage(key, l10n: l10n),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Text(
              l10n.format('resultsOutputFilesTitle', {
                'count': result.artifacts.length,
              }),
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            for (final artifact in result.artifacts)
              _ArtifactCard(artifact: artifact),
            if (_statusMessage != null) ...[
              const SizedBox(height: 12),
              _FeedbackBanner(
                message: _statusMessage!,
                isError: false,
              ),
            ],
            if (_errorMessage != null) ...[
              const SizedBox(height: 12),
              _FeedbackBanner(
                message: _errorMessage!,
                isError: true,
              ),
            ],
            const SizedBox(height: 20),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey<String>('results_open_button'),
                  onPressed: hasArtifacts && !_busy
                      ? () => _openPrimary(result)
                      : null,
                  icon: const Icon(Icons.open_in_new),
                  label: Text(l10n.openAction),
                ),
                OutlinedButton.icon(
                  key: const ValueKey<String>('results_share_button'),
                  onPressed:
                      hasArtifacts && !_busy ? () => _shareAll(result) : null,
                  icon: const Icon(Icons.share),
                  label: Text(l10n.shareAction),
                ),
                FilledButton.icon(
                  key: const ValueKey<String>('results_save_button'),
                  onPressed: hasArtifacts && !_busy && !isSaved
                      ? () => _saveToSaf(result)
                      : null,
                  icon: Icon(isSaved ? Icons.check_circle : Icons.save_alt),
                  label: Text(isSaved ? l10n.savedAction : l10n.saveAction),
                ),
              ],
            ),
            if (hasArtifacts && !isSaved) ...[
              const SizedBox(height: 12),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  key: const ValueKey<String>('results_discard_button'),
                  onPressed: !_busy ? _discardStaging : null,
                  icon: const Icon(Icons.delete_outline),
                  label: Text(l10n.discardTempOutputAction),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SummaryHeaderCard extends StatelessWidget {
  const _SummaryHeaderCard({
    required this.job,
    required this.result,
    required this.isSaved,
    required this.anyPurgeOnExit,
  });

  final Job job;
  final OperationResult result;
  final bool isSaved;
  final bool anyPurgeOnExit;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final retentionText = isSaved
        ? l10n.text('resultsRetentionSaved')
        : anyPurgeOnExit
            ? l10n.text('resultsRetentionPurgeOnExit')
            : l10n.text('resultsRetentionTemporary');

    return Card(
      child: Padding(
        padding: const EdgeInsetsDirectional.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.check_circle, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    isSaved
                        ? l10n.text('resultsCompletedAndSaved')
                        : l10n.text('resultsReadyToSave'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              l10n.format('resultsDurationEngineSummary', {
                'duration': UiLabels.formatDuration(
                  result.duration,
                  l10n: l10n,
                ),
                'engine': result.engineId,
              }),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 8),
            Text(
              retentionText,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompressionSummaryCard extends StatelessWidget {
  const _CompressionSummaryCard({required this.stats});

  final CompressionStats stats;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final savedBytes = stats.originalBytes - stats.outputBytes;
    final savedPct = stats.originalBytes <= 0
        ? 0.0
        : (savedBytes / stats.originalBytes) * 100.0;

    return Card(
      color: stats.isNonReduction
          ? scheme.tertiaryContainer
          : scheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.text('resultsSizeComparisonTitle'),
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 16,
              runSpacing: 6,
              children: [
                Text(
                  l10n.format('resultsOriginalSize', {
                    'size': UiLabels.formatBytes(stats.originalBytes),
                  }),
                ),
                Text(
                  l10n.format('resultsOutputSize', {
                    'size': UiLabels.formatBytes(stats.outputBytes),
                  }),
                ),
                if (!stats.isNonReduction)
                  Text(
                    l10n.format('resultsSavedPercent', {
                      'percent': savedPct.toStringAsFixed(1),
                    }),
                  ),
              ],
            ),
            if (stats.isNonReduction) ...[
              const SizedBox(height: 8),
              Text(
                l10n.text('resultsNonReductionNotice'),
                key: const ValueKey<String>('non_reduction_notice'),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: scheme.onTertiaryContainer,
                      fontWeight: FontWeight.w500,
                    ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _MetadataStatusCard extends StatelessWidget {
  const _MetadataStatusCard({
    required this.operationType,
    required this.policy,
    required this.verified,
  });

  final OperationType operationType;
  final MetadataPolicy policy;
  final bool verified;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final title = policy == MetadataPolicy.remove
        ? (verified
            ? l10n.text('resultsMetadataRemovedVerified')
            : l10n.text('resultsMetadataRemovalRequested'))
        : (operationType == OperationType.merge
            ? l10n.text('resultsMetadataPreservedFirstInput')
            : l10n.text('resultsMetadataPreserved'));

    final detail = policy == MetadataPolicy.remove
        ? l10n.text('resultsMetadataRemovedDetail')
        : l10n.text('resultsMetadataPreservedDetail');

    return Card(
      child: Padding(
        padding: const EdgeInsetsDirectional.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            Text(detail, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

class _ArtifactCard extends StatelessWidget {
  const _ArtifactCard({required this.artifact});

  final OutputArtifact artifact;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final details = <String>[
      UiLabels.formatBytes(artifact.sizeBytes),
      if (artifact.pageCount != null) l10n.pageCountLabel(artifact.pageCount!),
      if (artifact.imageWidthPx != null && artifact.imageHeightPx != null)
        '${artifact.imageWidthPx}×${artifact.imageHeightPx} px',
      artifact.remainsPdfEncrypted
          ? l10n.text('artifactPdfEncrypted')
          : l10n.text('artifactUnencrypted'),
    ];

    return Card(
      margin: const EdgeInsetsDirectional.only(bottom: 8),
      child: ListTile(
        leading: Icon(
          artifact.mimeType == 'application/pdf'
              ? Icons.picture_as_pdf_outlined
              : artifact.mimeType == 'application/zip'
                  ? Icons.folder_zip_outlined
                  : Icons.image_outlined,
        ),
        title: Text(artifact.filename),
        subtitle: Text(details.join(' • ')),
      ),
    );
  }
}

class _FeedbackBanner extends StatelessWidget {
  const _FeedbackBanner({
    required this.message,
    required this.isError,
  });

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsetsDirectional.all(12),
      decoration: BoxDecoration(
        color: isError ? scheme.errorContainer : scheme.primaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        message,
        style: TextStyle(
          color: isError ? scheme.onErrorContainer : scheme.onPrimaryContainer,
        ),
      ),
    );
  }
}
