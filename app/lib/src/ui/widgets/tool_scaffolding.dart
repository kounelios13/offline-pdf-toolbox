import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';

/// Lifecycle-safe `FLAG_SECURE` tracker ensuring every `setSecureScreen(true)`
/// is balanced by `setSecureScreen(false)` even if `dispose()` races with an
/// in-flight platform call or an enable call throws (ADR-002, ADR-007).
class SecureScreenTracker {
  SecureScreenTracker(this._shellClient);

  final PlatformShellClient _shellClient;
  bool _enabled = false;
  bool _inFlight = false;
  bool _disposed = false;

  bool get isEnabled => _enabled;

  Future<void> setEnabled(bool enabled) async {
    if (_disposed || _enabled == enabled) return;
    _enabled = enabled;
    _inFlight = true;
    try {
      await _shellClient.setSecureScreen(enabled: enabled);
    } catch (_) {
      if (!_disposed) {
        _enabled = !enabled;
      }
      return;
    } finally {
      _inFlight = false;
    }
    if (_disposed && enabled) {
      _enabled = false;
      try {
        await _shellClient.setSecureScreen(enabled: false);
      } catch (_) {
        // Best-effort release during teardown.
      }
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_enabled && !_inFlight) {
      _enabled = false;
      unawaited(
        _shellClient.setSecureScreen(enabled: false).catchError((Object _) {}),
      );
    }
  }
}

/// Shared static notice / error banner without `liveRegion: true` misuse
/// (ADR-007).
class ToolNoticeCard extends StatelessWidget {
  const ToolNoticeCard({
    super.key,
    required this.message,
    this.isError = false,
  });

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      color:
          isError ? colorScheme.errorContainer : colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(12),
        child: Text(
          message,
          style: TextStyle(
            color: isError
                ? colorScheme.onErrorContainer
                : colorScheme.onSecondaryContainer,
          ),
        ),
      ),
    );
  }
}

/// Shared single-PDF picker row for Tools 5 and 6.
class ToolPdfPickerRow extends StatelessWidget {
  const ToolPdfPickerRow({
    super.key,
    required this.selectedPdf,
    required this.isBusy,
    required this.onPickPdf,
  });

  final InputReference? selectedPdf;
  final bool isBusy;
  final VoidCallback onPickPdf;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final pdf = selectedPdf;

    return Wrap(
      spacing: 12,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: FilledButton.tonalIcon(
            onPressed: isBusy ? null : onPickPdf,
            icon: const Icon(Icons.picture_as_pdf_outlined),
            label: Text(
              pdf == null ? l10n.selectPdfButton : l10n.changePdfButton,
            ),
          ),
        ),
        Text(
          pdf == null ? l10n.noPdfSelected : pdf.displayName,
          style: theme.textTheme.bodyMedium,
        ),
      ],
    );
  }
}

/// Shared inline PDF unlock prompt with IME/Autofill hardening (ADR-002).
class ToolPasswordPrompt extends StatelessWidget {
  const ToolPasswordPrompt({
    super.key,
    required this.controller,
    required this.isBusy,
    required this.onUnlock,
  });

  final TextEditingController controller;
  final bool isBusy;
  final VoidCallback onUnlock;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Wrap(
      spacing: 12,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: TextField(
            controller: controller,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            autofillHints: null,
            decoration: InputDecoration(
              labelText: l10n.pdfPasswordLabel,
              border: const OutlineInputBorder(),
            ),
          ),
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: FilledButton(
            onPressed: isBusy ? null : onUnlock,
            child: Text(l10n.unlockPdfButton),
          ),
        ),
      ],
    );
  }
}

/// Validated Custom DPI (`72–600`) and Quality (`10–100`) helper shared by
/// Tools 4 and 5 (ADR-005).
abstract final class CustomQualityValidation {
  static int? parseDpi(QualityPreset preset, String rawText) {
    if (preset != QualityPreset.custom) return null;
    final value = int.tryParse(rawText.trim());
    if (value == null ||
        value < ImageFitRules.minCustomDpi ||
        value > ImageFitRules.maxCustomDpi) {
      return null;
    }
    return value;
  }

  static int? parseQuality(QualityPreset preset, String rawText) {
    if (preset != QualityPreset.custom) return null;
    final value = int.tryParse(rawText.trim());
    if (value == null ||
        value < ImageFitRules.minCustomQuality ||
        value > ImageFitRules.maxCustomQuality) {
      return null;
    }
    return value;
  }

  static String? dpiErrorText(
    QualityPreset preset,
    String rawText, {
    AppLocalizations? l10n,
  }) {
    if (preset != QualityPreset.custom) return null;
    if (parseDpi(preset, rawText) == null) {
      final strings = l10n ?? AppLocalizations.forLocale(null);
      return strings.format('dpiRangeError', {
        'min': ImageFitRules.minCustomDpi,
        'max': ImageFitRules.maxCustomDpi,
      });
    }
    return null;
  }

  static String? qualityErrorText(
    QualityPreset preset,
    String rawText, {
    AppLocalizations? l10n,
  }) {
    if (preset != QualityPreset.custom) return null;
    if (parseQuality(preset, rawText) == null) {
      final strings = l10n ?? AppLocalizations.forLocale(null);
      return strings.format('qualityRangeError', {
        'min': ImageFitRules.minCustomQuality,
        'max': ImageFitRules.maxCustomQuality,
      });
    }
    return null;
  }

  static String presetLabel(
    QualityPreset preset, {
    bool includeDetails = true,
    AppLocalizations? l10n,
  }) {
    final strings = l10n ?? AppLocalizations.forLocale(null);
    if (!includeDetails) {
      return switch (preset) {
        QualityPreset.low => strings.text('presetLow'),
        QualityPreset.medium => strings.text('presetMedium'),
        QualityPreset.high => strings.text('presetHigh'),
        QualityPreset.custom => strings.text('presetCustom'),
      };
    }
    return switch (preset) {
      QualityPreset.low => strings.text('presetLowDetails'),
      QualityPreset.medium => strings.text('presetMediumDetails'),
      QualityPreset.high => strings.text('presetHighDetails'),
      QualityPreset.custom => strings.text('presetCustom'),
    };
  }
}

/// Shared Custom DPI (`72–600`) and Quality (`10–100`) input fields for Tools 4
/// and 5. Stacks vertically at large font scales or narrow widths to prevent
/// label/error clipping at 200% font scale (ADR-007).
class CustomQualityFields extends StatelessWidget {
  const CustomQualityFields({
    super.key,
    required this.dpiController,
    required this.qualityController,
    required this.dpiErrorText,
    required this.qualityErrorText,
    required this.onChanged,
  });

  final TextEditingController dpiController;
  final TextEditingController qualityController;
  final String? dpiErrorText;
  final String? qualityErrorText;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);

    final dpiField = TextField(
      controller: dpiController,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(
        labelText: l10n.format('dpiFieldLabel', {
          'min': ImageFitRules.minCustomDpi,
          'max': ImageFitRules.maxCustomDpi,
        }),
        errorText: dpiErrorText,
        border: const OutlineInputBorder(),
      ),
      onChanged: (_) => onChanged(),
    );

    final qualityField = TextField(
      controller: qualityController,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(
        labelText: l10n.format('qualityFieldLabel', {
          'min': ImageFitRules.minCustomQuality,
          'max': ImageFitRules.maxCustomQuality,
        }),
        errorText: qualityErrorText,
        border: const OutlineInputBorder(),
      ),
      onChanged: (_) => onChanged(),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final stackVertically = textScale > 1.3 || constraints.maxWidth < 380;
        if (stackVertically) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              dpiField,
              const SizedBox(height: 12),
              qualityField,
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: dpiField),
            const SizedBox(width: 12),
            Expanded(child: qualityField),
          ],
        );
      },
    );
  }
}

/// Shared quality preset `ChoiceChip` selector for Tools 4–6.
class ToolQualityPresetSection extends StatelessWidget {
  const ToolQualityPresetSection({
    super.key,
    required this.title,
    required this.presets,
    required this.selectedPreset,
    required this.onSelected,
    this.includeDetails = true,
  });

  final String title;
  final List<QualityPreset> presets;
  final QualityPreset selectedPreset;
  final ValueChanged<QualityPreset> onSelected;
  final bool includeDetails;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final preset in presets)
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: ChoiceChip(
                  label: Text(
                    CustomQualityValidation.presetLabel(
                      preset,
                      includeDetails: includeDetails,
                      l10n: l10n,
                    ),
                  ),
                  selected: selectedPreset == preset,
                  onSelected: (_) => onSelected(preset),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// Shared metadata policy `ChoiceChip` selector for Tools 4–6.
class ToolMetadataPolicySection extends StatelessWidget {
  const ToolMetadataPolicySection({
    super.key,
    required this.title,
    required this.selectedPolicy,
    required this.onSelected,
    this.removeLabel,
    this.preserveLabel,
    this.removeHelperText,
    this.preserveHelperText,
  });

  final String title;
  final MetadataPolicy selectedPolicy;
  final ValueChanged<MetadataPolicy> onSelected;
  final String? removeLabel;
  final String? preserveLabel;
  final String? removeHelperText;
  final String? preserveHelperText;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final helper = selectedPolicy == MetadataPolicy.remove
        ? removeHelperText
        : preserveHelperText;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: ChoiceChip(
                label: Text(
                  removeLabel ?? l10n.text('toolMetadataRemoveDefaultLabel'),
                ),
                selected: selectedPolicy == MetadataPolicy.remove,
                onSelected: (_) => onSelected(MetadataPolicy.remove),
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: ChoiceChip(
                label: Text(
                  preserveLabel ??
                      l10n.text('toolMetadataPreserveDefaultLabel'),
                ),
                selected: selectedPolicy == MetadataPolicy.preserve,
                onSelected: (_) => onSelected(MetadataPolicy.preserve),
              ),
            ),
          ],
        ),
        if (helper != null) ...[
          const SizedBox(height: 6),
          Text(helper, style: theme.textTheme.bodySmall),
        ],
      ],
    );
  }
}

/// Outcome returned by [ToolPdfAuthHelper.authenticateInput].
class ToolPdfAuthResult {
  const ToolPdfAuthResult({
    this.inspection,
    this.volatilePasswordBytes,
    this.failureCategory,
    this.isAuthPrompt = false,
    this.authMessage,
    this.errorMessage,
  });

  final PdfInspectionResult? inspection;
  final Uint8List? volatilePasswordBytes;
  final FailureCategory? failureCategory;
  final bool isAuthPrompt;
  final String? authMessage;
  final String? errorMessage;
}

/// Shared authentication and volatile-credential submission helper for Tools 5
/// and 6 (ADR-002, ADR-007).
abstract final class ToolPdfAuthHelper {
  static Future<ToolPdfAuthResult> authenticateInput({
    required PdfEngine gatekeeper,
    required InputReference input,
    required PdfOperationKind operation,
    required TextEditingController passwordController,
    required SecureScreenTracker secureScreenTracker,
    required AppLocalizations l10n,
    required bool useEnteredPassword,
  }) async {
    OperationCredentials? credentials;
    try {
      if (useEnteredPassword) {
        credentials = InlineSecretHelper.takeCredentialsFromController(
          inputId: input.inputId,
          controller: passwordController,
        );
      }

      final source = StagedFileSource(
        inputId: input.inputId,
        stagedPath: input.contentUri,
        sha256: '',
        sizeBytes: input.sizeBytes,
      );
      final outcome = await gatekeeper.authenticate(source, credentials);

      switch (outcome) {
        case EngineError<PdfInspectionResult>(:final failure):
          final isAuthPrompt =
              failure.category == FailureCategory.invalidPassword ||
                  failure.category == FailureCategory.ownerPasswordRequired ||
                  failure.requiresReauth;
          if (isAuthPrompt) {
            await secureScreenTracker.setEnabled(true);
          }
          final msg = securityMessage(
            failure.category,
            operation: operation,
            l10n: l10n,
          );
          return ToolPdfAuthResult(
            failureCategory: failure.category,
            isAuthPrompt: isAuthPrompt,
            authMessage: isAuthPrompt ? msg : null,
            errorMessage: isAuthPrompt ? null : msg,
          );
        case EngineSuccess<PdfInspectionResult>(:final value):
          Uint8List? volatileCopy;
          if (value.isEncrypted && value.authRole != AuthRole.none) {
            final pw = credentials?.passwordFor(input.inputId);
            if (pw != null) {
              volatileCopy = Uint8List.fromList(pw);
            }
          }
          await secureScreenTracker.setEnabled(value.isEncrypted);
          return ToolPdfAuthResult(
            inspection: value,
            volatilePasswordBytes: volatileCopy,
          );
      }
    } finally {
      passwordController.clear();
      credentials?.zeroize();
    }
  }

  static Future<void> enqueueWithVolatilePassword({
    required JobQueueController jobController,
    required OperationRequest request,
    required String inputId,
    required bool isEncrypted,
    required Uint8List? volatilePasswordBytes,
    required VoidCallback clearVolatilePassword,
    required TextEditingController passwordController,
  }) async {
    OperationCredentials? credentials;
    try {
      if (isEncrypted && volatilePasswordBytes != null) {
        credentials = OperationCredentials({inputId: volatilePasswordBytes});
      }
      await jobController.enqueue(request, credentials: credentials);
      clearVolatilePassword();
    } finally {
      passwordController.clear();
      credentials?.zeroize();
    }
  }

  static String securityMessage(
    FailureCategory category, {
    required PdfOperationKind operation,
    required AppLocalizations l10n,
  }) =>
      switch (category) {
        FailureCategory.invalidPassword =>
          l10n.text('toolSecurityInvalidPassword'),
        FailureCategory.ownerPasswordRequired =>
          operation == PdfOperationKind.compress
              ? l10n.text('toolSecurityOwnerCompress')
              : l10n.text('toolSecurityOwnerExtract'),
        FailureCategory.ownerRoleUnverifiable =>
          l10n.text('toolSecurityOwnerUnverifiable'),
        FailureCategory.unsupportedFeature =>
          l10n.text('toolSecurityUnsupportedScheme'),
        _ => operation == PdfOperationKind.compress
            ? l10n.text('toolSecurityGenericCompressBlocked')
            : l10n.text('toolSecurityGenericExtractBlocked'),
      };
}

/// Helper to build transient [OperationCredentials] from a password
/// [TextEditingController] while immediately clearing the controller and
/// zeroizing intermediate UTF-8 bytes in `finally` (ADR-002).
abstract final class InlineSecretHelper {
  static OperationCredentials? takeCredentialsFromController({
    required String inputId,
    required TextEditingController controller,
  }) {
    final text = controller.text;
    if (text.isEmpty) {
      return null;
    }
    final passwordBytes = utf8.encode(text);
    try {
      return OperationCredentials(<String, Uint8List>{inputId: passwordBytes});
    } finally {
      passwordBytes.fillRange(0, passwordBytes.length, 0);
      controller.clear();
    }
  }

  static void zeroizeBuffer(Uint8List? buffer) {
    if (buffer == null) return;
    buffer.fillRange(0, buffer.length, 0);
  }
}
