import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/tool_scaffolding.dart';

/// Tool 5: PDF to Images (`JPEG` / `PNG` / `WebP`, quality presets + Custom
/// bounds, ZIP/SAF folder packaging, `{page}` pattern validation, and
/// `PdfSecurityPolicy` / ADR-004 session-end purge notice).
class PdfToImagesScreen extends StatefulWidget {
  const PdfToImagesScreen({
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
  State<PdfToImagesScreen> createState() => _PdfToImagesScreenState();
}

class _PdfToImagesScreenState extends State<PdfToImagesScreen> {
  static int _jobSequence = 0;

  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _dpiController =
      TextEditingController(text: '150');
  final TextEditingController _qualityController =
      TextEditingController(text: '80');
  final TextEditingController _patternController =
      TextEditingController(text: '{name}_page_{page}');

  late final SecureScreenTracker _secureScreenTracker;
  InputReference? _selectedPdf;
  PdfInspectionResult? _inspection;
  SecurityDecision? _securityDecision;
  Uint8List? _volatilePasswordBytes;
  bool _isEncryptedInput = false;
  bool _needsPasswordEntry = false;

  ImageOutputFormat _format = ImageOutputFormat.jpeg;
  QualityPreset _preset = QualityPreset.medium;
  MultiFilePackaging _packaging = MultiFilePackaging.zipArchive;
  MetadataPolicy _metadataPolicy = MetadataPolicy.remove;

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
    _dpiController.dispose();
    _qualityController.dispose();
    _patternController.dispose();
    _secureScreenTracker.dispose();
    super.dispose();
  }

  void _clearVolatilePassword() {
    InlineSecretHelper.zeroizeBuffer(_volatilePasswordBytes);
    _volatilePasswordBytes = null;
  }

  int? get _parsedCustomDpi =>
      CustomQualityValidation.parseDpi(_preset, _dpiController.text);

  int? get _parsedCustomQuality =>
      CustomQualityValidation.parseQuality(_preset, _qualityController.text);

  String? _dpiErrorText(AppLocalizations l10n) =>
      CustomQualityValidation.dpiErrorText(
        _preset,
        _dpiController.text,
        l10n: l10n,
      );

  String? _qualityErrorText(AppLocalizations l10n) =>
      CustomQualityValidation.qualityErrorText(
        _preset,
        _qualityController.text,
        l10n: l10n,
      );

  String? _patternErrorText(AppLocalizations l10n) {
    final code = NamingPolicy.validateCustomPattern(
      operationType: OperationType.pdfToImages,
      pattern: _patternController.text,
    );
    if (code == null) return null;
    return UiLabels.namingValidationMessage(code, l10n: l10n);
  }

  bool get _hasValidQualitySettings =>
      ImageFitRules.resolvePreset(
        preset: _preset,
        customDpi: _parsedCustomDpi,
        customQuality: _parsedCustomQuality,
      ) !=
      null;

  bool get _isAuthorized => _securityDecision is SecurityAllow;

  bool get _canSubmit =>
      _selectedPdf != null &&
      _inspection != null &&
      _isAuthorized &&
      _hasValidQualitySettings &&
      NamingPolicy.validateCustomPattern(
            operationType: OperationType.pdfToImages,
            pattern: _patternController.text,
          ) ==
          null &&
      !_isBusy;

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
        _isEncryptedInput = false;
        _needsPasswordEntry = false;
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
      operation: PdfOperationKind.pdfToImages,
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
          _isEncryptedInput = true;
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

    final decision = PdfSecurityPolicy.evaluate(
      operation: PdfOperationKind.pdfToImages,
      context: inspection.toSecurityContext(),
    );
    setState(() {
      _inspection = inspection;
      _isEncryptedInput = inspection.isEncrypted;
      _securityDecision = decision;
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
            operation: PdfOperationKind.pdfToImages,
            l10n: l10n,
          );
      }
    });
  }

  Future<void> _enqueueJob() async {
    final input = _selectedPdf;
    final inspection = _inspection;
    if (input == null || inspection == null || !_canSubmit) return;
    final l10n = AppLocalizations.of(context);

    setState(() {
      _isBusy = true;
      _errorMessage = null;
      _statusMessage = null;
    });

    try {
      _jobSequence++;
      final jobId =
          'pdf2img_${DateTime.now().microsecondsSinceEpoch}_$_jobSequence';
      final request = OperationRequest(
        jobId: jobId,
        operationType: OperationType.pdfToImages,
        inputs: [input],
        params: PdfToImagesParams(
          format: _format,
          preset: _preset,
          packaging: _packaging,
          customDpi: _parsedCustomDpi,
          customQuality: _parsedCustomQuality,
        ),
        metadataPolicy: _metadataPolicy,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: _patternController.text.trim(),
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
            l10n.format('pdfToImagesEnqueueSuccess', {'jobId': jobId});
      });
      widget.onJobEnqueued?.call(jobId);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _errorMessage = l10n.text('pdfToImagesEnqueueError');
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

    return Scaffold(
      appBar: AppBar(
          title: Text(
              UiLabels.operationTitle(OperationType.pdfToImages, l10n: l10n))),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            ToolPdfPickerRow(
              selectedPdf: _selectedPdf,
              isBusy: _isBusy,
              onPickPdf: _pickPdf,
            ),
            if (_isEncryptedInput) ...[
              const SizedBox(height: 12),
              ToolNoticeCard(
                message: l10n.text('pdfToImagesEncryptedNotice'),
              ),
            ],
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
            _buildFormatSection(theme, l10n),
            const SizedBox(height: 16),
            ToolQualityPresetSection(
              title: l10n.text('qualityPresetTitle'),
              presets: QualityPreset.values,
              selectedPreset: _preset,
              onSelected: (preset) => setState(() => _preset = preset),
            ),
            if (_preset == QualityPreset.custom) ...[
              const SizedBox(height: 12),
              CustomQualityFields(
                dpiController: _dpiController,
                qualityController: _qualityController,
                dpiErrorText: _dpiErrorText(l10n),
                qualityErrorText: _qualityErrorText(l10n),
                onChanged: () => setState(() {}),
              ),
            ],
            const SizedBox(height: 16),
            _buildPackagingSection(theme, l10n),
            const SizedBox(height: 16),
            TextField(
              controller: _patternController,
              decoration: InputDecoration(
                labelText: l10n.text('outputFilenamePatternTitleCaseLabel'),
                helperText: l10n.text('pdfToImagesPatternHelper'),
                errorText: _patternErrorText(l10n),
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 16),
            ToolMetadataPolicySection(
              title: l10n.text('pdfToImagesMetadataTitle'),
              selectedPolicy: _metadataPolicy,
              onSelected: (policy) => setState(() => _metadataPolicy = policy),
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
                onPressed: _canSubmit ? _enqueueJob : null,
                icon: const Icon(Icons.image_outlined),
                label: Text(
                  _isBusy
                      ? l10n.text('processingLabel')
                      : l10n.text('convertToImagesAction'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFormatSection(ThemeData theme, AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(l10n.text('outputFormatTitle'),
            style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final format in ImageOutputFormat.values)
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: ChoiceChip(
                  label: Text(format.name.toUpperCase()),
                  selected: _format == format,
                  onSelected: (_) => setState(() => _format = format),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildPackagingSection(ThemeData theme, AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.text('multiImagePackagingTitle'),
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
                label: Text(l10n.text('packagingZipLabel')),
                selected: _packaging == MultiFilePackaging.zipArchive,
                onSelected: (_) => setState(
                  () => _packaging = MultiFilePackaging.zipArchive,
                ),
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: ChoiceChip(
                label: Text(l10n.text('packagingSafShortLabel')),
                selected: _packaging == MultiFilePackaging.safDirectory,
                onSelected: (_) => setState(
                  () => _packaging = MultiFilePackaging.safDirectory,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
