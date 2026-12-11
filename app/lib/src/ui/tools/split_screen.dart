import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/metadata_encryption_card.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/pdf_input_auth_helper.dart';

/// Split PDF tool screen (Tool 2 — ADR-002, ADR-005, ADR-007).
///
/// Supports `byPageRanges`, `singlePages`, and `everyNPages`, ZIP vs SAF
/// directory packaging, 1-page PDF inline blocking, custom `{page}`/`{part}`
/// naming validation, and owner-unlocked encryption preservation.
class SplitScreen extends StatefulWidget {
  const SplitScreen({
    super.key,
    required this.jobController,
    required this.gatekeeper,
    required this.shellClient,
  });

  final JobQueueController jobController;
  final PdfGatekeeperGateway gatekeeper;
  final PlatformShellClient shellClient;

  @override
  State<SplitScreen> createState() => _SplitScreenState();
}

class _SplitScreenState extends State<SplitScreen> {
  final Map<String, Uint8List> _volatilePasswords = <String, Uint8List>{};
  final TextEditingController _rangesController =
      TextEditingController(text: '1-1');
  final TextEditingController _intervalController =
      TextEditingController(text: '2');
  final TextEditingController _namingController =
      TextEditingController(text: '{name}_part_{part}');

  InputReference? _input;
  PdfInspectionResult? _inspection;
  SplitMethod _splitMethod = SplitMethod.byPageRanges;
  MultiFilePackaging _packaging = MultiFilePackaging.zipArchive;
  MetadataPolicy _metadataPolicy = MetadataPolicy.preserve;
  OutputEncryptionPolicy _outputEncryptionPolicy =
      OutputEncryptionPolicy.preserveSource;

  bool _busy = false;
  String? _statusError;

  @override
  void dispose() {
    PdfToolHelpers.zeroizePasswordMap(_volatilePasswords);
    _rangesController.dispose();
    _intervalController.dispose();
    _namingController.dispose();
    super.dispose();
  }

  Future<void> _pickPdf() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _statusError = null;
    });

    try {
      final picked = await widget.shellClient.pickDocuments(
        mimeTypes: const ['application/pdf'],
        allowMultiple: false,
      );
      if (picked.isEmpty || !mounted) return;

      final input = picked.first;
      PdfToolHelpers.zeroizePasswordMap(_volatilePasswords);
      final inspected = await PdfToolHelpers.inspectInput(
        widget.gatekeeper,
        input,
        l10n: l10n,
      );
      if (!mounted) return;

      setState(() {
        _input = input;
        _inspection = inspected.result;
        _statusError = inspected.error;
        _outputEncryptionPolicy = OutputEncryptionPolicy.preserveSource;
        if (inspected.result != null && inspected.result!.pageCount > 1) {
          _rangesController.text = '1-${inspected.result!.pageCount}';
        }
      });

      if (inspected.result != null &&
          inspected.result!.isEncrypted &&
          inspected.result!.authRole == AuthRole.none &&
          mounted) {
        await _authenticate(requiresOwnerPassword: false);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _statusError = l10n.text('splitInspectFailedError');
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

  Future<void> _authenticate({required bool requiresOwnerPassword}) async {
    final input = _input;
    if (input == null) return;
    final outcome = await PdfToolHelpers.promptAndAuthenticate(
      context: context,
      gatekeeper: widget.gatekeeper,
      shellClient: widget.shellClient,
      input: input,
      volatilePasswords: _volatilePasswords,
      requiresOwnerPassword: requiresOwnerPassword,
    );
    if (!mounted) return;
    setState(() {
      if (outcome.result != null) {
        _inspection = outcome.result;
        if (outcome.result!.pageCount > 1) {
          _rangesController.text = '1-${outcome.result!.pageCount}';
        }
      }
      _statusError = outcome.error;
    });
  }

  bool get _isSinglePageBlocked =>
      _inspection != null &&
      _inspection!.authRole != AuthRole.none &&
      _inspection!.pageCount <= 1;

  String? get _namingErrorKey => NamingPolicy.validateCustomPattern(
        operationType: OperationType.split,
        pattern: _namingController.text,
        splitMethod: _splitMethod,
      );

  List<({int startPage1Based, int endPage1Based})>? get _parsedRanges {
    final pageCount = _inspection?.pageCount ?? 0;
    return PdfToolHelpers.parsePageRanges(_rangesController.text, pageCount);
  }

  int? get _parsedInterval {
    final pageCount = _inspection?.pageCount ?? 0;
    final n = int.tryParse(_intervalController.text.trim());
    if (n == null || n < 1 || (pageCount > 1 && n >= pageCount)) {
      return null;
    }
    return n;
  }

  SecurityDecision? _evaluateSecurity() {
    final inspection = _inspection;
    if (inspection == null) return null;
    return PdfSecurityPolicy.evaluate(
      operation: PdfOperationKind.split,
      context: inspection.toSecurityContext(
        requiresOwnerDecryptOutput: _outputEncryptionPolicy ==
            OutputEncryptionPolicy.decryptOwnerAuthorized,
      ),
    );
  }

  bool get _canSubmit {
    if (_busy || _input == null || _inspection == null) return false;
    if (_isSinglePageBlocked) return false;
    if (_namingErrorKey != null) return false;
    final decision = _evaluateSecurity();
    if (decision is! SecurityAllow) return false;

    return switch (_splitMethod) {
      SplitMethod.byPageRanges => _parsedRanges != null,
      SplitMethod.singlePages => true,
      SplitMethod.everyNPages => _parsedInterval != null,
    };
  }

  Future<void> _submit() async {
    final input = _input;
    final inspection = _inspection;
    if (!_canSubmit || input == null || inspection == null) return;

    setState(() {
      _busy = true;
      _statusError = null;
    });

    final params = switch (_splitMethod) {
      SplitMethod.byPageRanges => SplitParams(
          method: SplitMethod.byPageRanges,
          pageRanges: _parsedRanges ?? const [],
          packaging: _packaging,
        ),
      SplitMethod.singlePages => SplitParams(
          method: SplitMethod.singlePages,
          packaging: _packaging,
        ),
      SplitMethod.everyNPages => SplitParams(
          method: SplitMethod.everyNPages,
          intervalN: _parsedInterval,
          packaging: _packaging,
        ),
    };

    final request = OperationRequest(
      jobId: PdfToolHelpers.nextJobId(OperationType.split),
      operationType: OperationType.split,
      inputs: [input],
      params: params,
      metadataPolicy: _metadataPolicy,
      outputEncryptionPolicy: _outputEncryptionPolicy,
      outputDestination: const StagingOutputDestination(),
      namingPattern: _namingController.text.trim(),
      requiredAuthRole:
          inspection.isEncrypted ? inspection.authRole : AuthRole.unencrypted,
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
          _statusError = l10n.text('splitEnqueueFailedError');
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
    final scheme = Theme.of(context).colorScheme;
    final inspection = _inspection;
    final securityDecision = _evaluateSecurity();
    final namingKey = _namingErrorKey;

    return Scaffold(
      appBar: AppBar(
        title: Text(UiLabels.operationTitle(OperationType.split, l10n: l10n)),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            FilledButton.icon(
              key: const ValueKey<String>('split_pick_pdf_button'),
              onPressed: _busy ? null : _pickPdf,
              icon: const Icon(Icons.picture_as_pdf_outlined),
              label: Text(
                _input == null
                    ? l10n.text('selectPdfFileAction')
                    : l10n.text('changePdfFileAction'),
              ),
            ),
            if (_input != null) ...[
              const SizedBox(height: 12),
              Card(
                child: ListTile(
                  leading: const Icon(Icons.description_outlined),
                  title: Text(
                    NamingPolicy.sanitizeSegment(_input!.displayName),
                  ),
                  subtitle: Text(
                    [
                      UiLabels.formatBytes(_input!.sizeBytes),
                      if (inspection != null && inspection.pageCount > 0)
                        l10n.pageCountLabel(inspection.pageCount),
                      if (inspection != null && inspection.isEncrypted)
                        l10n.encryptedStatusLabel(
                          UiLabels.authRoleLabel(
                            inspection.authRole,
                            l10n: l10n,
                          ),
                        ),
                    ].join(' • '),
                  ),
                  trailing: (securityDecision is SecurityDeny &&
                          securityDecision.category !=
                              FailureCategory.ownerRoleUnverifiable)
                      ? FilledButton.tonal(
                          key: const ValueKey<String>('split_unlock_button'),
                          onPressed: () => _authenticate(
                            requiresOwnerPassword: securityDecision.category ==
                                FailureCategory.ownerPasswordRequired,
                          ),
                          child: Text(l10n.unlockAction),
                        )
                      : null,
                ),
              ),
            ],
            if (_isSinglePageBlocked) ...[
              const SizedBox(height: 12),
              Container(
                key: const ValueKey<String>('split_single_page_block'),
                padding: const EdgeInsetsDirectional.all(12),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  l10n.text('splitSinglePageError'),
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsetsDirectional.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.text('splitMethodTitle'),
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ChoiceChip(
                          key: const ValueKey<String>('split_method_ranges'),
                          label: Text(l10n.text('splitMethodRanges')),
                          selected: _splitMethod == SplitMethod.byPageRanges,
                          onSelected: (_) {
                            setState(() {
                              _splitMethod = SplitMethod.byPageRanges;
                            });
                          },
                        ),
                        ChoiceChip(
                          key: const ValueKey<String>('split_method_single'),
                          label: Text(l10n.text('splitMethodSingle')),
                          selected: _splitMethod == SplitMethod.singlePages,
                          onSelected: (_) {
                            setState(() {
                              _splitMethod = SplitMethod.singlePages;
                            });
                          },
                        ),
                        ChoiceChip(
                          key: const ValueKey<String>('split_method_every_n'),
                          label: Text(l10n.text('splitMethodEveryN')),
                          selected: _splitMethod == SplitMethod.everyNPages,
                          onSelected: (_) {
                            setState(() {
                              _splitMethod = SplitMethod.everyNPages;
                            });
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (_splitMethod == SplitMethod.byPageRanges)
                      TextField(
                        key: const ValueKey<String>('split_ranges_field'),
                        controller: _rangesController,
                        decoration: InputDecoration(
                          labelText: l10n.text('splitRangesFieldLabel'),
                          hintText: l10n.text('splitRangesFieldHint'),
                          errorText: (inspection != null &&
                                  inspection.pageCount > 1 &&
                                  _parsedRanges == null)
                              ? l10n.text('splitRangesInvalidError')
                              : null,
                        ),
                        onChanged: (_) => setState(() {}),
                      ),
                    if (_splitMethod == SplitMethod.everyNPages)
                      TextField(
                        key: const ValueKey<String>('split_interval_field'),
                        controller: _intervalController,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: l10n.text('splitIntervalFieldLabel'),
                          errorText: (inspection != null &&
                                  inspection.pageCount > 1 &&
                                  _parsedInterval == null)
                              ? l10n.format('splitIntervalInvalidError', {
                                  'max': inspection.pageCount - 1,
                                })
                              : null,
                        ),
                        onChanged: (_) => setState(() {}),
                      ),
                    const SizedBox(height: 12),
                    Text(
                      l10n.text('splitPackagingTitle'),
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ChoiceChip(
                          key: const ValueKey<String>('split_pkg_zip'),
                          label: Text(l10n.text('packagingZipLabel')),
                          selected: _packaging == MultiFilePackaging.zipArchive,
                          onSelected: (_) {
                            setState(() {
                              _packaging = MultiFilePackaging.zipArchive;
                            });
                          },
                        ),
                        ChoiceChip(
                          key: const ValueKey<String>('split_pkg_folder'),
                          label: Text(l10n.text('packagingSafFolderLabel')),
                          selected:
                              _packaging == MultiFilePackaging.safDirectory,
                          onSelected: (_) {
                            setState(() {
                              _packaging = MultiFilePackaging.safDirectory;
                            });
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const ValueKey<String>('split_naming_field'),
                      controller: _namingController,
                      decoration: InputDecoration(
                        labelText: l10n.text('outputNamingPatternLabel'),
                        helperText: _splitMethod == SplitMethod.singlePages
                            ? l10n.text('splitNamingHelperSingle')
                            : l10n.text('splitNamingHelperPart'),
                        errorText: namingKey != null
                            ? UiLabels.namingValidationMessage(
                                namingKey,
                                l10n: l10n,
                              )
                            : null,
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            MetadataEncryptionCard(
              metadataPolicy: _metadataPolicy,
              onMetadataPolicyChanged: (policy) {
                setState(() {
                  _metadataPolicy = policy;
                });
              },
              hasEncryptedInputs: inspection?.isEncrypted == true,
              canOwnerDecryptOutput: inspection?.isEncrypted == true &&
                  inspection?.authRole == AuthRole.owner,
              outputEncryptionPolicy: _outputEncryptionPolicy,
              onOutputEncryptionPolicyChanged: (policy) {
                setState(() {
                  _outputEncryptionPolicy = policy;
                });
              },
            ),
            if (_statusError != null) ...[
              const SizedBox(height: 12),
              Text(
                _statusError!,
                style: TextStyle(color: scheme.error),
              ),
            ],
            const SizedBox(height: 20),
            FilledButton.icon(
              key: const ValueKey<String>('split_submit_button'),
              onPressed: _canSubmit ? _submit : null,
              icon: const Icon(Icons.call_split),
              label: Text(
                UiLabels.operationTitle(OperationType.split, l10n: l10n),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
