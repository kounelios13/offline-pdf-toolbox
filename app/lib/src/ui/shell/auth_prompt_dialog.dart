import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';

/// Secure password prompt dialog (ADR-002, ADR-007).
///
/// - Disables keyboard personalized learning (`enableIMEPersonalizedLearning: false`),
///   autocorrect, suggestions, and Android Autofill (`autofillHints: null`).
/// - Enables `FLAG_SECURE` via [PlatformShellClient.setSecureScreen] while open,
///   balancing enable/disable calls only when acquired.
/// - Returns transient UTF-8 [Uint8List] bytes that the caller MUST zeroize in a
///   `finally` block.
class AuthPromptDialog extends StatefulWidget {
  const AuthPromptDialog({
    super.key,
    this.documentLabel,
    this.requiresOwnerPassword = false,
    this.errorText,
  });

  final String? documentLabel;
  final bool requiresOwnerPassword;
  final String? errorText;

  /// Opens [AuthPromptDialog] while toggling [PlatformShellClient.setSecureScreen].
  ///
  /// Returns `null` if cancelled, or a transient UTF-8 [Uint8List] buffer that
  /// the caller must zeroize in `finally`.
  static Future<Uint8List?> show(
    BuildContext context, {
    required PlatformShellClient shellClient,
    String? documentLabel,
    bool requiresOwnerPassword = false,
    String? errorText,
  }) async {
    var acquiredSecureScreen = false;
    try {
      await shellClient.setSecureScreen(enabled: true);
      acquiredSecureScreen = true;
      if (!context.mounted) return null;
      return await showDialog<Uint8List>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AuthPromptDialog(
          documentLabel: documentLabel,
          requiresOwnerPassword: requiresOwnerPassword,
          errorText: errorText,
        ),
      );
    } finally {
      if (acquiredSecureScreen) {
        try {
          await shellClient.setSecureScreen(enabled: false);
        } catch (_) {
          // Best-effort FLAG_SECURE release; never mask dialog result.
        }
      }
    }
  }

  @override
  State<AuthPromptDialog> createState() => _AuthPromptDialogState();
}

class _AuthPromptDialogState extends State<AuthPromptDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _obscureText = true;
  String? _validationError;

  @override
  void dispose() {
    _controller.clear();
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _controller.text;
    if (text.isEmpty) {
      final l10n = AppLocalizations.of(context);
      setState(() {
        _validationError = l10n.text('authPasswordEmptyError');
      });
      return;
    }
    late final Uint8List bytes;
    try {
      bytes = utf8.encode(text);
    } finally {
      _controller.clear();
    }
    if (!mounted) {
      bytes.fillRange(0, bytes.length, 0);
      return;
    }
    Navigator.of(context).pop(bytes);
  }

  void _cancel() {
    _controller.clear();
    Navigator.of(context).pop(null);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final title = widget.requiresOwnerPassword
        ? l10n.text('authOwnerTitle')
        : l10n.text('authDocumentTitle');
    final subtitle = widget.requiresOwnerPassword
        ? l10n.text('authOwnerSubtitle')
        : l10n.text('authDocumentSubtitle');

    return AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.documentLabel != null &&
                widget.documentLabel!.trim().isNotEmpty) ...[
              Text(
                widget.documentLabel!,
                style: Theme.of(context).textTheme.labelLarge,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 8),
            ],
            Text(subtitle),
            const SizedBox(height: 12),
            if (widget.errorText != null) ...[
              Text(
                widget.errorText!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: 8),
            ],
            TextField(
              key: const ValueKey<String>('auth_password_field'),
              controller: _controller,
              autofocus: true,
              obscureText: _obscureText,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              autofillHints: null,
              keyboardType: TextInputType.visiblePassword,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: widget.requiresOwnerPassword
                    ? l10n.ownerPasswordLabel
                    : l10n.documentPasswordLabel,
                errorText: _validationError,
                suffixIcon: IconButton(
                  tooltip: _obscureText
                      ? l10n.text('showPasswordTooltip')
                      : l10n.text('hidePasswordTooltip'),
                  icon: Icon(
                    _obscureText ? Icons.visibility : Icons.visibility_off,
                  ),
                  onPressed: () {
                    setState(() {
                      _obscureText = !_obscureText;
                    });
                  },
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _cancel,
          child: Text(l10n.cancelAction),
        ),
        FilledButton(
          key: const ValueKey<String>('auth_unlock_button'),
          onPressed: _submit,
          child: Text(l10n.unlockAction),
        ),
      ],
    );
  }
}
