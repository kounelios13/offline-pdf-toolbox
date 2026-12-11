import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/tool_scaffolding.dart';

/// Tool 6: Compress PDF (`Lossless` vs `Lossy`, `Low`/`Medium`/`High` presets,
/// localized decimal target size MB, owner-only decrypt toggle, and metadata
/// sanitization per ADR-002, ADR-005 & ADR-007).
class CompressScreen extends StatefulWidget {
  const CompressScreen({
    super.key,
    required this.jobController,
    required this.gatekeeper,
    required this.shellClient,
    this.onJobEnqueued,
  });

  final JobQueueController jobController;
  final PdfEngine gatekeeper;
  final PlatformShellClient shellClient;
  final ValueChanged<String>? onJobEnqueued;

  @override
  State<CompressScreen> createState() => _CompressScreenState();
}

class _CompressScreenState extends State<CompressScreen> {
  static int _jobSequence = 0;
  static const int _bytesPerMegabyte = 1024 * 1024;
  static const List<QualityPreset> _compressPresets = [
    QualityPreset.low,
    QualityPreset.medium,
    QualityPreset.high,
  ];

  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _targetSizeMbController = TextEditingController();

  late final SecureScreenTracker _secureScreenTracker;
  InputReference? _selectedPdf;
  PdfInspectionResult? _inspection;
  SecurityDecision? _securityDecision;
  Uint8List? _volatilePasswordBytes;
  bool _needsPasswordEntry = false;

  CompressionMode _mode = CompressionMode.lossy;
  QualityPreset _preset = QualityPreset.medium;
  MetadataPolicy _metadataPolicy = MetadataPolicy.remove;
  OutputEncryptionPolicy _outputEncryptionPolicy =
      OutputEncryptionPolicy.preserveSource;

  bool _isBusy = false;
  String? _authMessage;
  String? _statusMessage;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _secureScreenTracker = SecureScreenTracker(widget.shellClient);
  }

  @override
  void dispose() {
    _clearVolatilePassword();
    _passwordController.clear();
    _passwordController.dispose();
    _targetSizeMbController.dispose();
    _secureScreenTracker.dispose();
    super.dispose();
  }

  void _clearVolatilePassword() {
    InlineSecretHelper.zeroizeBuffer(_volatilePasswordBytes);
    _volatilePasswordBytes = null;
  }

  bool get _canToggleOwnerDecrypt =>
      _inspection != null &&
      _inspection!.isEncrypted &&
      _inspection!.authRole == AuthRole.owner;

  OutputEncryptionPolicy get _effectiveEncryptionPolicy =>
      _canToggleOwnerDecrypt
          ? _outputEncryptionPolicy
          : OutputEncryptionPolicy.preserveSource;

  ({int? bytes, String? errorText}) _targetSizeValidation(
      AppLocalizations l10n) {
    if (_mode == CompressionMode.lossless) {
      return (bytes: null, errorText: null);
    }
    final raw = _targetSizeMbController.text.trim();
    if (raw.isEmpty) {
      return (bytes: null, errorText: null);
    }
    final mb = ImageFitRules.parseLocalizedDecimal(raw);
    if (mb == null || !mb.isFinite || mb <= 0) {
      return (
        bytes: null,
        errorText: l10n.text('compressInvalidTargetSizeError'),
      );
    }
    final bytes = (mb * _bytesPerMegabyte).round();
    if (bytes <= 0) {
      return (
        bytes: null,
        errorText: l10n.text('compressTargetSizeTooSmallError'),
      );
    }
    return (bytes: bytes, errorText: null);
  }

  bool get _isAuthorized => _securityDecision is SecurityAllow;

  bool _canSubmit(AppLocalizations l10n) =>
      _selectedPdf != null &&
      _inspection != null &&
      _isAuthorized &&
      _targetSizeValidation(l10n).errorText == null &&
      !_isBusy;

  void _reevaluatePolicy() {
    final inspection = _inspection;
    if (inspection == null) return;
    _securityDecision = PdfSecurityPolicy.evaluate(
      operation: PdfOperationKind.compress,
      context: inspection.toSecurityContext(
        requiresOwnerDecryptOutput: _effectiveEncryptionPolicy ==
            OutputEncryptionPolicy.decryptOwnerAuthorized,
      ),
    );
  }

  Future<void> _pickPdf() async {
    if (_isBusy) return;
    setState(() {
      _isBusy = true;
      _errorMessage = null;
      _statusMessage = null;
      _authMessage = null;
    });

    try {
      final picked = await widget.shellClient.pickDocuments(
        mimeTypes: const ['application/pdf'],
        allowMultiple: false,
      );
      if (!mounted || picked.isEmpty) return;

      _clearVolatilePassword();
      _passwordController.clear();
      setState(() {
        _selectedPdf = picked.first;
        _inspection = null;
        _securityDecision = null;
        _needsPasswordEntry = false;
        _outputEncryptionPolicy = OutputEncryptionPolicy.preserveSource;
      });
      await _authenticateInput(useEnteredPassword: false);
    } catch (_) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        _errorMessage = l10n.text('readPdfFailedError');
      });
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
        });
      }
    }
  }

  Future<void> _unlockWithPassword() async {
    if (_isBusy || _selectedPdf == null) return;
    setState(() {
      _isBusy = true;
      _errorMessage = null;
      _statusMessage = null;
    });
    try {
      await _authenticateInput(useEnteredPassword: true);
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
        });
      }
    }
  }

  Future<void> _authenticateInput({required bool useEnteredPassword}) async {
    final input = _selectedPdf;
    if (input == null) return;
    final l10n = AppLocalizations.of(context);

    final authResult = await ToolPdfAuthHelper.authenticateInput(
      gatekeeper: widget.gatekeeper,
      input: input,
      operation: PdfOperationKind.compress,
      passwordController: _passwordController,
      secureScreenTracker: _secureScreenTracker,
      l10n: l10n,
      useEnteredPassword: useEnteredPassword,
    );
    if (!mounted) {
      InlineSecretHelper.zeroizeBuffer(authResult.volatilePasswordBytes);
      return;
    }

    final inspection = authResult.inspection;
    if (inspection == null) {
      _clearVolatilePassword();
      setState(() {
        _inspection = null;
        _securityDecision = authResult.failureCategory != null
            ? SecurityDeny(authResult.failureCategory!)
            : null;
        if (authResult.isAuthPrompt) {
          _needsPasswordEntry = true;
          _authMessage = authResult.authMessage;
        } else {
          _errorMessage = authResult.errorMessage;
        }
      });
      return;
    }

    _clearVolatilePassword();
    _volatilePasswordBytes = authResult.volatilePasswordBytes;

    setState(() {
      _inspection = inspection;
      if (inspection.authRole != AuthRole.owner) {
        _outputEncryptionPolicy = OutputEncryptionPolicy.preserveSource;
      }
      _reevaluatePolicy();
      final decision = _securityDecision!;
      switch (decision) {
        case SecurityAllow():
          _needsPasswordEntry = false;
          _authMessage = inspection.isEncrypted
              ? l10n.format('toolAuthUnlockedSummary', {
                  'role': UiLabels.authRoleLabel(
                    inspection.authRole,
                    l10n: l10n,
                  ),
                  'pages': inspection.pageCount,
                })
              : l10n.format('toolAuthReadySummary', {
                  'pages': inspection.pageCount,
                });
        case SecurityDeny(:final category):
          _needsPasswordEntry = category == FailureCategory.invalidPassword ||
              category == FailureCategory.ownerPasswordRequired;
          _authMessage = ToolPdfAuthHelper.securityMessage(
            category,
            operation: PdfOperationKind.compress,
            l10n: l10n,
          );
      }
    });
  }

  Future<void> _enqueueJob() async {
    final l10n = AppLocalizations.of(context);
    final input = _selectedPdf;
    final inspection = _inspection;
    if (input == null || inspection == null || !_canSubmit(l10n)) return;

    setState(() {
      _isBusy = true;
      _errorMessage = null;
      _statusMessage = null;
    });

    try {
      _jobSequence++;
      final jobId =
          'compress_${DateTime.now().microsecondsSinceEpoch}_$_jobSequence';
      final request = OperationRequest(
        jobId: jobId,
        operationType: OperationType.compress,
        inputs: [input],
        params: CompressParams(
          mode: _mode,
          preset: _preset,
          targetSizeBytes: _targetSizeValidation(l10n).bytes,
        ),
        metadataPolicy: _metadataPolicy,
        outputEncryptionPolicy: _effectiveEncryptionPolicy,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}_compressed.pdf',
        requiredAuthRole: inspection.authRole,
      );

      await ToolPdfAuthHelper.enqueueWithVolatilePassword(
        jobController: widget.jobController,
        request: request,
        inputId: input.inputId,
        isEncrypted: inspection.isEncrypted,
        volatilePasswordBytes: _volatilePasswordBytes,
        clearVolatilePassword: _clearVolatilePassword,
        passwordController: _passwordController,
      );
      if (!mounted) return;
      setState(() {
        _statusMessage =
            l10n.format('compressEnqueueSuccess', {'jobId': jobId});
      });
      widget.onJobEnqueued?.call(jobId);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _errorMessage = l10n.text('compressEnqueueError');
      });
    } finally {
      if (mounted) {
        setState(() {
          _isBusy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final targetValidation = _targetSizeValidation(l10n);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          UiLabels.operationTitle(OperationType.compress, l10n: l10n),
        ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            ToolPdfPickerRow(
              selectedPdf: _selectedPdf,
              isBusy: _isBusy,
              onPickPdf: _pickPdf,
            ),
            if (_authMessage != null) ...[
              const SizedBox(height: 12),
              ToolNoticeCard(
                message: _authMessage!,
                isError: _securityDecision is SecurityDeny,
              ),
            ],
            if (_needsPasswordEntry) ...[
              const SizedBox(height: 12),
              ToolPasswordPrompt(
                controller: _passwordController,
                isBusy: _isBusy,
                onUnlock: _unlockWithPassword,
              ),
            ],
            const SizedBox(height: 16),
            _buildModeSection(theme, l10n),
            const SizedBox(height: 16),
            ToolQualityPresetSection(
              title: l10n.text('compressPresetTitle'),
              presets: _compressPresets,
              selectedPreset: _preset,
              onSelected: (preset) => setState(() => _preset = preset),
              includeDetails: false,
            ),
            const SizedBox(height: 16),
            _buildTargetSizeSection(targetValidation.errorText, l10n),
            if (_canToggleOwnerDecrypt) ...[
              const SizedBox(height: 16),
              _buildOwnerDecryptSection(l10n),
            ],
            const SizedBox(height: 16),
            ToolMetadataPolicySection(
              title: l10n.text('compressMetadataTitle'),
              selectedPolicy: _metadataPolicy,
              onSelected: (policy) => setState(() => _metadataPolicy = policy),
              removeHelperText: l10n.text('compressMetadataRemoveHelper'),
              preserveHelperText: l10n.text('compressMetadataPreserveHelper'),
            ),
            if (_errorMessage != null) ...[
              const SizedBox(height: 12),
              ToolNoticeCard(message: _errorMessage!, isError: true),
            ],
            if (_statusMessage != null) ...[
              const SizedBox(height: 12),
              ToolNoticeCard(message: _statusMessage!),
            ],
            const SizedBox(height: 16),
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: FilledButton.icon(
                onPressed: _canSubmit(l10n) ? _enqueueJob : null,
                icon: const Icon(Icons.compress),
                label: Text(
                  _isBusy
                      ? l10n.text('processingLabel')
                      : UiLabels.operationTitle(
                          OperationType.compress,
                          l10n: l10n,
                        ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModeSection(ThemeData theme, AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.text('compressModeTitle'),
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: ChoiceChip(
                label: Text(l10n.text('compressModeLossy')),
                selected: _mode == CompressionMode.lossy,
                onSelected: (_) => setState(() {
                  _mode = CompressionMode.lossy;
                }),
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: ChoiceChip(
                label: Text(l10n.text('compressModeLossless')),
                selected: _mode == CompressionMode.lossless,
                onSelected: (_) => setState(() {
                  _mode = CompressionMode.lossless;
                }),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildTargetSizeSection(String? errorText, AppLocalizations l10n) {
    final isLossless = _mode == CompressionMode.lossless;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _targetSizeMbController,
          enabled: !isLossless,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(
            labelText: l10n.text('compressTargetSizeLabel'),
            hintText: l10n.text('compressTargetSizeHint'),
            errorText: errorText,
            border: const OutlineInputBorder(),
          ),
          onChanged: (_) => setState(() {}),
        ),
        if (isLossless) ...[
          const SizedBox(height: 8),
          ToolNoticeCard(
            message: l10n.text('compressLosslessDisabledNotice'),
          ),
        ],
      ],
    );
  }

  Widget _buildOwnerDecryptSection(AppLocalizations l10n) {
    final decryptEnabled = _outputEncryptionPolicy ==
        OutputEncryptionPolicy.decryptOwnerAuthorized;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(l10n.text('compressOwnerDecryptTitle')),
          subtitle: Text(
            decryptEnabled
                ? l10n.text('compressOwnerDecryptEnabledSubtitle')
                : l10n.text('outputPreserveSourceSubtitle'),
          ),
          value: decryptEnabled,
          onChanged: (enabled) {
            setState(() {
              _outputEncryptionPolicy = enabled
                  ? OutputEncryptionPolicy.decryptOwnerAuthorized
                  : OutputEncryptionPolicy.preserveSource;
              _reevaluatePolicy();
            });
          },
        ),
        if (decryptEnabled)
          ToolNoticeCard(
            message: l10n.text('compressEncryptedPurgeNotice'),
          ),
      ],
    );
  }
}
