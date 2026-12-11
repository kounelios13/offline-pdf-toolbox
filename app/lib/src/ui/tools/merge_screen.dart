import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/file_order_tile.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/metadata_encryption_card.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/pdf_input_auth_helper.dart';

/// Merge PDF tool screen (Tool 1 — ADR-002, ADR-005, ADR-007).
///
/// Supports whole-document and advanced page-level selection, accessible
/// `Move Earlier` / `Move Later` ordering, per-file authentication, mixed
/// encryption guards, and `Preserve` (first-input) / `Remove` metadata modes.
class MergeScreen extends StatefulWidget {
  const MergeScreen({
    super.key,
    required this.jobController,
    required this.gatekeeper,
    required this.shellClient,
  });

  final JobQueueController jobController;
  final PdfGatekeeperGateway gatekeeper;
  final PlatformShellClient shellClient;

  @override
  State<MergeScreen> createState() => _MergeScreenState();
}

class _MergeInputEntry {
  _MergeInputEntry({
    required this.input,
    required this.inspection,
    required this.pageRangeController,
  });

  final InputReference input;
  PdfInspectionResult? inspection;
  final TextEditingController pageRangeController;
  String? errorMessage;
}

class _MergeScreenState extends State<MergeScreen> {
  final List<_MergeInputEntry> _entries = <_MergeInputEntry>[];
  final Map<String, Uint8List> _volatilePasswords = <String, Uint8List>{};
  final TextEditingController _namingController =
      TextEditingController(text: '{name}_merged.pdf');

  bool _advancedPageSelection = false;
  MetadataPolicy _metadataPolicy = MetadataPolicy.preserve;
  OutputEncryptionPolicy _outputEncryptionPolicy =
      OutputEncryptionPolicy.preserveSource;
  bool _explicitMixedOutputChoice = false;
  bool _busy = false;
  String? _statusError;

  @override
  void dispose() {
    PdfToolHelpers.zeroizePasswordMap(_volatilePasswords);
    for (final entry in _entries) {
      entry.pageRangeController.dispose();
    }
    _namingController.dispose();
    super.dispose();
  }

  Future<void> _pickPdfs() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _statusError = null;
    });

    try {
      final picked = await widget.shellClient.pickDocuments(
        mimeTypes: const ['application/pdf'],
        allowMultiple: true,
      );
      for (final input in picked) {
        if (_entries.any((e) => e.input.inputId == input.inputId)) continue;
        final inspected = await PdfToolHelpers.inspectInput(
          widget.gatekeeper,
          input,
          l10n: l10n,
        );
        final entry = _MergeInputEntry(
          input: input,
          inspection: inspected.result,
          pageRangeController: TextEditingController(
            text: inspected.result != null && inspected.result!.pageCount > 0
                ? '1-${inspected.result!.pageCount}'
                : '',
          ),
        )..errorMessage = inspected.error;

        if (!mounted) {
          entry.pageRangeController.dispose();
          return;
        }
        setState(() {
          _entries.add(entry);
          _explicitMixedOutputChoice = false;
        });

        if (entry.inspection != null &&
            entry.inspection!.isEncrypted &&
            entry.inspection!.authRole == AuthRole.none &&
            mounted) {
          await _authenticateEntry(entry, requiresOwnerPassword: false);
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _statusError = l10n.text('mergeLoadFailedError');
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _authenticateEntry(
    _MergeInputEntry entry, {
    required bool requiresOwnerPassword,
  }) async {
    final outcome = await PdfToolHelpers.promptAndAuthenticate(
      context: context,
      gatekeeper: widget.gatekeeper,
      shellClient: widget.shellClient,
      input: entry.input,
      volatilePasswords: _volatilePasswords,
      requiresOwnerPassword: requiresOwnerPassword,
    );
    if (!mounted) return;
    setState(() {
      if (outcome.result != null) {
        entry.inspection = outcome.result;
        if (entry.pageRangeController.text.isEmpty &&
            outcome.result!.pageCount > 0) {
          entry.pageRangeController.text = '1-${outcome.result!.pageCount}';
        }
      }
      entry.errorMessage = outcome.error;
      _explicitMixedOutputChoice = false;
    });
  }

  void _moveEntry(int index, int delta) {
    final target = index + delta;
    if (target < 0 || target >= _entries.length) return;
    setState(() {
      final item = _entries.removeAt(index);
      _entries.insert(target, item);
    });
  }

  void _removeEntry(int index) {
    setState(() {
      final removed = _entries.removeAt(index);
      removed.pageRangeController.dispose();
      PdfToolHelpers.zeroizeSingleBuffer(
        _volatilePasswords.remove(removed.input.inputId),
      );
      _explicitMixedOutputChoice = false;
    });
  }

  bool get _hasEncryptedInputs =>
      _entries.any((e) => e.inspection?.isEncrypted == true);

  bool get _isMixedEncryption {
    final inspected = _entries
        .map((e) => e.inspection)
        .whereType<PdfInspectionResult>()
        .toList(growable: false);
    if (inspected.length != _entries.length || inspected.isEmpty) {
      return false;
    }
    final encrypted = inspected.where((i) => i.isEncrypted).toList();
    if (encrypted.isEmpty) return false;
    if (encrypted.length < inspected.length) return true;
    return encrypted.map((i) => i.encryptionScheme).toSet().length > 1;
  }

  bool get _allEncryptedAreOwner {
    final encrypted = _entries
        .map((e) => e.inspection)
        .whereType<PdfInspectionResult>()
        .where((i) => i.isEncrypted)
        .toList(growable: false);
    return encrypted.isNotEmpty &&
        encrypted.every((i) => i.authRole == AuthRole.owner);
  }

  SecurityDecision _evaluateSecurity() {
    if (_entries.any((e) => e.inspection == null)) {
      return const SecurityDeny(FailureCategory.invalidInputOrRange);
    }
    final contexts = [
      for (final e in _entries)
        e.inspection!.toSecurityContext(
          requiresOwnerDecryptOutput: !_isMixedEncryption &&
              _outputEncryptionPolicy ==
                  OutputEncryptionPolicy.decryptOwnerAuthorized,
        ),
    ];
    return PdfSecurityPolicy.evaluateMerge(
      inputs: contexts,
      explicitOutputChoiceMade: _explicitMixedOutputChoice,
    );
  }

  Map<String, List<int>>? _buildAdvancedSelection() {
    if (!_advancedPageSelection) return const {};
    final map = <String, List<int>>{};
    for (final entry in _entries) {
      final pages = entry.inspection?.pageCount ?? 0;
      final selected = PdfToolHelpers.expandPageSelection(
        entry.pageRangeController.text,
        pages,
      );
      if (selected == null || selected.isEmpty) {
        return null;
      }
      map[entry.input.inputId] = selected;
    }
    return map;
  }

  bool get _canSubmit {
    if (_busy || _entries.length < 2) return false;
    if (_namingController.text.trim().isEmpty) return false;
    if (_evaluateSecurity() is SecurityDeny) return false;
    if (_advancedPageSelection && _buildAdvancedSelection() == null) {
      return false;
    }
    return true;
  }

  Future<void> _submit() async {
    final selectedMap = _buildAdvancedSelection();
    if (!_canSubmit || selectedMap == null) return;

    setState(() {
      _busy = true;
      _statusError = null;
    });

    final requiredRole = !_hasEncryptedInputs
        ? AuthRole.unencrypted
        : _entries.any((e) => e.inspection?.authRole == AuthRole.owner)
            ? AuthRole.owner
            : AuthRole.user;

    final request = OperationRequest(
      jobId: PdfToolHelpers.nextJobId(OperationType.merge),
      operationType: OperationType.merge,
      inputs: _entries.map((e) => e.input).toList(growable: false),
      params: MergeParams(
        advancedPageSelection: _advancedPageSelection,
        selectedPagesByInput: selectedMap,
        explicitMixedOutputChoice: _explicitMixedOutputChoice,
      ),
      metadataPolicy: _metadataPolicy,
      outputEncryptionPolicy: _outputEncryptionPolicy,
      outputDestination: const StagingOutputDestination(),
      namingPattern: _namingController.text.trim(),
      requiredAuthRole: requiredRole,
    );

    try {
      await PdfToolHelpers.submitAndOpenProgress(
        context: context,
        jobController: widget.jobController,
        shellClient: widget.shellClient,
        request: request,
        volatilePasswords: _volatilePasswords,
      );
    } catch (_) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        setState(() {
          _statusError = l10n.text('mergeEnqueueFailedError');
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final securityDecision = _entries.isEmpty ? null : _evaluateSecurity();
    final isMixed = _isMixedEncryption;
    final allEncryptedOwner = _allEncryptedAreOwner;
    final canDecrypt = _hasEncryptedInputs && allEncryptedOwner;

    return Scaffold(
      appBar: AppBar(
        title: Text(UiLabels.operationTitle(OperationType.merge, l10n: l10n)),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            FilledButton.icon(
              key: const ValueKey<String>('merge_add_pdfs_button'),
              onPressed: _busy ? null : _pickPdfs,
              icon: const Icon(Icons.add),
              label: Text(l10n.text('mergeAddPdfsAction')),
            ),
            const SizedBox(height: 12),
            if (_entries.isEmpty)
              Card(
                child: Padding(
                  padding: const EdgeInsetsDirectional.all(16),
                  child: Text(l10n.text('mergeEmptyPrompt')),
                ),
              )
            else ...[
              SwitchListTile(
                key: const ValueKey<String>('merge_advanced_mode_switch'),
                title: Text(l10n.text('mergeAdvancedSelectionTitle')),
                subtitle: Text(l10n.text('mergeAdvancedSelectionSubtitle')),
                value: _advancedPageSelection,
                onChanged: (value) {
                  setState(() {
                    _advancedPageSelection = value;
                  });
                },
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < _entries.length; i++)
                _buildEntryTile(i, isMixed, l10n),
            ],
            if (_entries.length == 1)
              Padding(
                padding: const EdgeInsetsDirectional.only(bottom: 12),
                child: Text(
                  l10n.text('mergeNeedOneMorePrompt'),
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            const SizedBox(height: 8),
            MetadataEncryptionCard(
              metadataPolicy: _metadataPolicy,
              onMetadataPolicyChanged: (policy) {
                setState(() {
                  _metadataPolicy = policy;
                });
              },
              showMergePreserveNote: true,
              hasEncryptedInputs: _hasEncryptedInputs,
              canOwnerDecryptOutput: canDecrypt,
              outputEncryptionPolicy: _outputEncryptionPolicy,
              onOutputEncryptionPolicyChanged: (policy) {
                setState(() {
                  _outputEncryptionPolicy = policy;
                });
              },
              isMixedEncryptionMerge: isMixed,
              explicitMixedOutputChoice: _explicitMixedOutputChoice,
              onExplicitMixedOutputChoiceChanged: (chosen) {
                setState(() {
                  _explicitMixedOutputChoice = chosen;
                });
              },
              mixedInputsAllOwnerAuthenticated: allEncryptedOwner,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _namingController,
              decoration: InputDecoration(
                labelText: l10n.text('outputFilenamePatternLabel'),
                helperText: l10n.text('mergeNamingHelper'),
              ),
              onChanged: (_) => setState(() {}),
            ),
            if (securityDecision is SecurityDeny && _entries.length >= 2) ...[
              const SizedBox(height: 12),
              _SecurityNoticeBanner(category: securityDecision.category),
            ],
            if (_statusError != null) ...[
              const SizedBox(height: 12),
              Text(
                _statusError!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 20),
            FilledButton.icon(
              key: const ValueKey<String>('merge_submit_button'),
              onPressed: _canSubmit ? _submit : null,
              icon: const Icon(Icons.merge_type),
              label: Text(l10n.text('mergeSubmitAction')),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEntryTile(int index, bool isMixed, AppLocalizations l10n) {
    final entry = _entries[index];
    final inspection = entry.inspection;
    final sanitizedName = NamingPolicy.sanitizeSegment(entry.input.displayName);

    final singleDecision = inspection == null
        ? null
        : PdfSecurityPolicy.evaluate(
            operation: PdfOperationKind.merge,
            context: inspection.toSecurityContext(),
          );
    final needsOwnerForMixed = isMixed &&
        inspection != null &&
        inspection.isEncrypted &&
        inspection.authRole != AuthRole.owner;
    final needsAuth = (inspection != null &&
            inspection.isEncrypted &&
            inspection.authRole == AuthRole.none) ||
        singleDecision is SecurityDeny ||
        needsOwnerForMixed;

    final subtitleParts = <String>[
      UiLabels.formatBytes(entry.input.sizeBytes),
      if (inspection != null && inspection.pageCount > 0)
        l10n.pageCountLabel(inspection.pageCount),
      if (inspection != null && inspection.isEncrypted)
        l10n.encryptedStatusLabel(
          UiLabels.authRoleLabel(inspection.authRole, l10n: l10n),
        ),
    ];

    final pageValid = !_advancedPageSelection ||
        (inspection != null &&
            PdfToolHelpers.expandPageSelection(
                  entry.pageRangeController.text,
                  inspection.pageCount,
                ) !=
                null);

    return FileOrderTile(
      key: ValueKey<String>(entry.input.inputId),
      itemId: entry.input.inputId,
      index: index,
      totalCount: _entries.length,
      title: sanitizedName,
      subtitle: subtitleParts.join(' • '),
      onMoveEarlier: index > 0 ? () => _moveEntry(index, -1) : null,
      onMoveLater:
          index < _entries.length - 1 ? () => _moveEntry(index, 1) : null,
      onRemove: () => _removeEntry(index),
      extraActions: [
        if (needsAuth)
          FilledButton.tonalIcon(
            key: ValueKey<String>('unlock_merge_${entry.input.inputId}'),
            onPressed: () => _authenticateEntry(
              entry,
              requiresOwnerPassword: needsOwnerForMixed ||
                  (singleDecision is SecurityDeny &&
                      singleDecision.category ==
                          FailureCategory.ownerPasswordRequired),
            ),
            icon: const Icon(Icons.lock_open),
            label: Text(
              needsOwnerForMixed
                  ? l10n.text('ownerUnlockAction')
                  : l10n.unlockAction,
            ),
          ),
      ],
      footer: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (entry.errorMessage != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(bottom: 6),
              child: Text(
                entry.errorMessage!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          if (_advancedPageSelection &&
              inspection != null &&
              inspection.pageCount > 0)
            TextField(
              key: ValueKey<String>('merge_pages_${entry.input.inputId}'),
              controller: entry.pageRangeController,
              decoration: InputDecoration(
                labelText: l10n.format('mergePagesFieldLabel', {
                  'max': inspection.pageCount,
                }),
                hintText: l10n.text('mergePagesFieldHint'),
                errorText:
                    pageValid ? null : l10n.text('mergePagesInvalidError'),
              ),
              onChanged: (_) => setState(() {}),
            ),
        ],
      ),
    );
  }
}

class _SecurityNoticeBanner extends StatelessWidget {
  const _SecurityNoticeBanner({required this.category});

  final FailureCategory category;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final message = switch (category) {
      FailureCategory.invalidPassword =>
        l10n.text('mergeUnlockEncryptedBanner'),
      FailureCategory.ownerPasswordRequired =>
        l10n.text('mergeOwnerRequiredBanner'),
      FailureCategory.ownerRoleUnverifiable =>
        l10n.text('mergeOwnerUnverifiableBanner'),
      _ => l10n.text('mergeSecurityBlockedBanner'),
    };

    return Container(
      padding: const EdgeInsetsDirectional.all(12),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        message,
        style: TextStyle(color: scheme.onErrorContainer),
      ),
    );
  }
}
