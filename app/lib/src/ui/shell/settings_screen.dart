import 'dart:async';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';

/// App privacy, staging retention, manual cleanup, and third-party notices
/// screen (ADR-004, ADR-006, ADR-007).
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.jobController,
    required this.shellClient,
  });

  final JobQueueController jobController;
  final PlatformShellClient shellClient;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  StagingStats? _stats;
  bool _loading = true;
  bool _clearing = false;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    unawaited(_loadStats());
  }

  Future<void> _loadStats() async {
    setState(() {
      _loading = true;
    });
    try {
      final stats = await widget.shellClient.getStagingStats();
      if (!mounted) return;
      setState(() {
        _stats = stats;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        _loading = false;
        _statusMessage = l10n.text('settingsStatsError');
      });
    }
  }

  Future<void> _clearManualStaging() async {
    if (_clearing) return;
    setState(() {
      _clearing = true;
      _statusMessage = null;
    });
    try {
      final protectedJobIds = widget.jobController.jobs
          .where((job) => !job.isTerminal)
          .map((job) => job.id)
          .toList(growable: false);

      final freedBytes = await widget.shellClient.clearManualStaging(
        protectedJobIds: protectedJobIds,
      );
      final updatedStats = await widget.shellClient.getStagingStats();
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        _stats = updatedStats;
        _clearing = false;
        _statusMessage = l10n.format('settingsClearedStagingMessage', {
          'size': UiLabels.formatBytes(freedBytes),
        });
      });
    } catch (_) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        _clearing = false;
        _statusMessage = l10n.text('settingsClearError');
      });
    }
  }

  void _showThirdPartyNotices() {
    final l10n = AppLocalizations.of(context);
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.text('settingsThirdPartyNoticesTitle')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.text('settingsNoticePdfium')),
              const SizedBox(height: 10),
              Text(l10n.text('settingsNoticePdfbox')),
              const SizedBox(height: 10),
              Text(l10n.text('settingsNoticeRust')),
              const SizedBox(height: 10),
              Text(l10n.text('settingsNoticeFlutter')),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              showLicensePage(
                context: context,
                applicationName: l10n.appTitle,
              );
            },
            child: Text(l10n.text('settingsAllLicensesAction')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.text('closeAction')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final stats = _stats;
    final retentionHours = stats?.retentionHours ?? 24;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsTitle)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            Card(
              color: scheme.secondaryContainer,
              child: Padding(
                padding: const EdgeInsetsDirectional.all(16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.verified_user_outlined,
                      color: scheme.onSecondaryContainer,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.text('settingsOfflineBadgeTitle'),
                            key: const ValueKey<String>(
                              'settings_offline_badge',
                            ),
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(
                                  color: scheme.onSecondaryContainer,
                                ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            l10n.text('settingsOfflineBadgeBody'),
                            style:
                                TextStyle(color: scheme.onSecondaryContainer),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsetsDirectional.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.text('settingsRetentionTitle'),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      l10n.format('settingsRetentionRuleStandard', {
                        'hours': retentionHours,
                      }),
                    ),
                    const SizedBox(height: 6),
                    Text(l10n.text('settingsRetentionRulePurgeOnExit')),
                    const SizedBox(height: 6),
                    Text(l10n.text('settingsRetentionRuleProtected')),
                    const Divider(height: 24),
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                l10n.text('settingsStagedOutputsTitle'),
                                style: Theme.of(context).textTheme.titleSmall,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                _loading
                                    ? l10n.text('settingsCalculating')
                                    : UiLabels.formatBytes(
                                        stats?.totalBytes ?? 0,
                                      ),
                                key: const ValueKey<String>(
                                  'settings_staging_size',
                                ),
                                style: Theme.of(context).textTheme.titleLarge,
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: l10n.text('settingsRefreshStatsTooltip'),
                          onPressed: _loading ? null : _loadStats,
                          icon: const Icon(Icons.refresh),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    FilledButton.tonalIcon(
                      key: const ValueKey<String>('settings_clear_staging_btn'),
                      onPressed: _clearing ? null : _clearManualStaging,
                      icon: const Icon(Icons.cleaning_services_outlined),
                      label: Text(
                        _clearing
                            ? l10n.text('settingsClearing')
                            : l10n.text('settingsClearTempOutputsAction'),
                      ),
                    ),
                    if (_statusMessage != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        _statusMessage!,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Card(
              child: ListTile(
                leading: const Icon(Icons.description_outlined),
                title: Text(l10n.text('settingsLicensesTitle')),
                subtitle: Text(l10n.text('settingsLicensesSubtitle')),
                trailing: const Icon(Icons.chevron_right),
                onTap: _showThirdPartyNotices,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
