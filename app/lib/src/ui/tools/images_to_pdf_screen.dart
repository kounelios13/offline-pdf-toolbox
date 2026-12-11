import 'dart:async';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/file_order_tile.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/tool_scaffolding.dart';

/// Tool 4: Images to PDF (`Fit Image` at 150 DPI, natural sort, EXIF/alpha
/// normalization, and metadata stripping per ADR-005 & ADR-007).
class ImagesToPdfScreen extends StatefulWidget {
  const ImagesToPdfScreen({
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
  State<ImagesToPdfScreen> createState() => _ImagesToPdfScreenState();
}

class _ImagesToPdfScreenState extends State<ImagesToPdfScreen> {
  static int _jobSequence = 0;

  final List<InputReference> _images = <InputReference>[];
  final TextEditingController _dpiController =
      TextEditingController(text: '150');
  final TextEditingController _qualityController =
      TextEditingController(text: '80');

  QualityPreset _preset = QualityPreset.medium;
  MetadataPolicy _metadataPolicy = MetadataPolicy.remove;
  bool _isPicking = false;
  bool _isSubmitting = false;
  String? _statusMessage;
  String? _errorMessage;

  @override
  void dispose() {
    _dpiController.dispose();
    _qualityController.dispose();
    super.dispose();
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

  bool get _hasValidQualitySettings =>
      ImageFitRules.resolvePreset(
        preset: _preset,
        customDpi: _parsedCustomDpi,
        customQuality: _parsedCustomQuality,
      ) !=
      null;

  Future<void> _pickImages() async {
    if (_isPicking || _isSubmitting) return;
    setState(() {
      _isPicking = true;
      _errorMessage = null;
      _statusMessage = null;
    });
    try {
      final picked = await widget.shellClient.pickDocuments(
        mimeTypes: const ['image/jpeg', 'image/png', 'image/webp'],
        allowMultiple: true,
      );
      if (!mounted || picked.isEmpty) return;

      final existingIds = _images.map((item) => item.inputId).toSet();
      final newlyAdded =
          picked.where((item) => !existingIds.contains(item.inputId)).toList();
      newlyAdded.sort(
        (a, b) => ImageFitRules.compareNaturalFilenames(
          a.displayName,
          b.displayName,
        ),
      );
      setState(() {
        _images.addAll(newlyAdded);
      });
    } catch (_) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        _errorMessage = l10n.text('imagesReadFailedError');
      });
    } finally {
      if (mounted) {
        setState(() {
          _isPicking = false;
        });
      }
    }
  }

  void _moveImage(int index, int delta) {
    final target = index + delta;
    if (target < 0 || target >= _images.length) return;
    setState(() {
      final item = _images.removeAt(index);
      _images.insert(target, item);
      _statusMessage = null;
    });
  }

  void _removeImage(int index) {
    if (index < 0 || index >= _images.length) return;
    setState(() {
      _images.removeAt(index);
      _statusMessage = null;
    });
  }

  Future<void> _enqueueJob() async {
    if (_images.isEmpty || !_hasValidQualitySettings || _isSubmitting) {
      return;
    }

    setState(() {
      _isSubmitting = true;
      _errorMessage = null;
      _statusMessage = null;
    });

    try {
      _jobSequence++;
      final jobId =
          'img2pdf_${DateTime.now().microsecondsSinceEpoch}_$_jobSequence';
      final request = OperationRequest(
        jobId: jobId,
        operationType: OperationType.imagesToPdf,
        inputs: List<InputReference>.unmodifiable(_images),
        params: ImagesToPdfParams(
          preset: _preset,
          customDpi: _parsedCustomDpi,
          customQuality: _parsedCustomQuality,
        ),
        metadataPolicy: _metadataPolicy,
        outputEncryptionPolicy: OutputEncryptionPolicy.preserveSource,
        outputDestination: const StagingOutputDestination(),
        namingPattern: '{name}.pdf',
        requiredAuthRole: AuthRole.unencrypted,
      );

      await widget.jobController.enqueue(request);
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        _statusMessage = l10n.format('imagesEnqueueSuccess', {'jobId': jobId});
      });
      widget.onJobEnqueued?.call(jobId);
    } catch (_) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() {
        _errorMessage = l10n.text('imagesEnqueueError');
      });
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final canSubmit =
        _images.isNotEmpty && _hasValidQualitySettings && !_isSubmitting;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          UiLabels.operationTitle(OperationType.imagesToPdf, l10n: l10n),
        ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            _buildPickHeader(theme, l10n),
            const SizedBox(height: 16),
            _buildImageList(theme, l10n),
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
            ToolMetadataPolicySection(
              title: l10n.text('imagesMetadataTitle'),
              selectedPolicy: _metadataPolicy,
              onSelected: (policy) => setState(() => _metadataPolicy = policy),
              removeLabel: l10n.text('imagesMetadataRemoveExifLabel'),
              preserveLabel: l10n.text('toolMetadataPreserveDefaultLabel'),
              removeHelperText: l10n.text('imagesMetadataRemoveHelper'),
              preserveHelperText: l10n.text('imagesMetadataPreserveHelper'),
            ),
            const SizedBox(height: 12),
            _buildFitImageDisclosure(theme, l10n),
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
                onPressed: canSubmit ? _enqueueJob : null,
                icon: const Icon(Icons.picture_as_pdf),
                label: Text(
                  _isSubmitting
                      ? l10n.text('queueingLabel')
                      : l10n.text('createPdfAction'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPickHeader(ThemeData theme, AppLocalizations l10n) {
    return Wrap(
      spacing: 12,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: FilledButton.tonalIcon(
            onPressed: _isPicking || _isSubmitting ? null : _pickImages,
            icon: const Icon(Icons.add_photo_alternate_outlined),
            label: Text(
              _images.isEmpty
                  ? l10n.text('selectImagesAction')
                  : l10n.text('addMoreImagesAction'),
            ),
          ),
        ),
        Text(
          l10n.format('imagesSelectedCount', {'count': _images.length}),
          style: theme.textTheme.bodyMedium,
        ),
      ],
    );
  }

  Widget _buildImageList(ThemeData theme, AppLocalizations l10n) {
    if (_images.isEmpty) {
      return Card(
        child: Padding(
          padding: const EdgeInsetsDirectional.all(16),
          child: Text(
            l10n.text('imagesEmptyPrompt'),
            style: theme.textTheme.bodyMedium,
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < _images.length; i++)
          FileOrderTile(
            key: ValueKey<String>(_images[i].inputId),
            itemId: _images[i].inputId,
            index: i,
            totalCount: _images.length,
            title: '${i + 1}. ${_images[i].displayName}',
            onMoveEarlier: i > 0 ? () => _moveImage(i, -1) : null,
            onMoveLater: i < _images.length - 1 ? () => _moveImage(i, 1) : null,
            onRemove: () => _removeImage(i),
          ),
      ],
    );
  }

  Widget _buildFitImageDisclosure(ThemeData theme, AppLocalizations l10n) {
    return Card(
      child: Padding(
        padding: const EdgeInsetsDirectional.all(12),
        child: Text(
          l10n.text('imagesFitImageDisclosure'),
          style: theme.textTheme.bodySmall,
        ),
      ),
    );
  }
}
