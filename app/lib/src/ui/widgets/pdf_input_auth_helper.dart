import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_dto_mapper.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/auth_prompt_dialog.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/job_progress_screen.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';

/// Shared secret-safe inspection, authentication, range parsing, and
/// job-navigation helpers for PDF tool screens (ADR-002, ADR-005).
abstract final class PdfToolHelpers {
  static int _jobCounter = 0;

  static String nextJobId(OperationType type) {
    _jobCounter += 1;
    final micros = DateTime.now().toUtc().microsecondsSinceEpoch;
    return '${type.name}_${micros}_$_jobCounter';
  }

  static void zeroizePasswordMap(Map<String, Uint8List> map) {
    for (final buffer in map.values) {
      buffer.fillRange(0, buffer.length, 0);
    }
    map.clear();
  }

  static void zeroizeSingleBuffer(Uint8List? buffer) {
    if (buffer == null) return;
    buffer.fillRange(0, buffer.length, 0);
  }

  /// Inspects [input] with an optional [passwordCopy] without persisting
  /// secrets or leaking raw native exception strings.
  static Future<({PdfInspectionResult? result, String? error})> inspectInput(
    PdfGatekeeperGateway gatekeeper,
    InputReference input, {
    Uint8List? passwordBytes,
    AppLocalizations? l10n,
  }) async {
    final strings = l10n ?? AppLocalizations.forLocale(null);
    final copy =
        passwordBytes != null ? Uint8List.fromList(passwordBytes) : null;
    try {
      final dto = await gatekeeper.inspectAndAuthenticate(
        input.contentUri,
        copy,
      );
      return (result: PigeonDtoMapper.inspectionFromDto(dto), error: null);
    } on PlatformException catch (e) {
      return (
        result: null,
        error: _safeErrorForPlatformCode(e.code, l10n: strings),
      );
    } catch (_) {
      return (result: null, error: strings.text('inspectPdfFailedError'));
    } finally {
      zeroizeSingleBuffer(copy);
    }
  }

  /// Prompts the user via [AuthPromptDialog] and re-inspects [input].
  ///
  /// Stores a volatile copy inside [volatilePasswords] only if authentication
  /// succeeds (never on failure), and zeroizes any replaced buffer.
  static Future<({PdfInspectionResult? result, String? error})>
      promptAndAuthenticate({
    required BuildContext context,
    required PdfGatekeeperGateway gatekeeper,
    required PlatformShellClient shellClient,
    required InputReference input,
    required Map<String, Uint8List> volatilePasswords,
    required bool requiresOwnerPassword,
  }) async {
    final l10n = AppLocalizations.of(context);
    final enteredBytes = await AuthPromptDialog.show(
      context,
      shellClient: shellClient,
      documentLabel: NamingPolicy.sanitizeSegment(input.displayName),
      requiresOwnerPassword: requiresOwnerPassword,
    );
    if (enteredBytes == null) {
      return (result: null, error: null);
    }

    try {
      final outcome = await inspectInput(
        gatekeeper,
        input,
        passwordBytes: enteredBytes,
        l10n: l10n,
      );
      final inspection = outcome.result;
      if (inspection == null) {
        return outcome;
      }
      if (inspection.authRole == AuthRole.none) {
        return (
          result: inspection,
          error: UiLabels.resolveFailureKey(
            'errInvalidPasswordWhat',
            l10n: l10n,
          ),
        );
      }
      if (requiresOwnerPassword && inspection.authRole != AuthRole.owner) {
        return (
          result: inspection,
          error: UiLabels.resolveFailureKey(
            'errOwnerPasswordRequiredWhat',
            l10n: l10n,
          ),
        );
      }

      zeroizeSingleBuffer(volatilePasswords[input.inputId]);
      volatilePasswords[input.inputId] = Uint8List.fromList(enteredBytes);
      return (result: inspection, error: null);
    } finally {
      zeroizeSingleBuffer(enteredBytes);
    }
  }

  /// Parses comma-separated 1-based ranges like `"1-3, 5, 7-9"` against [maxPage].
  static List<({int startPage1Based, int endPage1Based})>? parsePageRanges(
    String raw,
    int maxPage,
  ) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || maxPage <= 0) return null;
    final segments = trimmed.split(',');
    final result = <({int startPage1Based, int endPage1Based})>[];

    for (final segment in segments) {
      final token = segment.trim();
      if (token.isEmpty) return null;
      final parts = token.split('-');
      if (parts.length > 2) return null;
      final start = int.tryParse(parts.first.trim());
      final end = parts.length == 2 ? int.tryParse(parts[1].trim()) : start;
      if (start == null || end == null) return null;
      if (start < 1 || end < start || end > maxPage) return null;
      result.add((startPage1Based: start, endPage1Based: end));
    }
    return result.isEmpty ? null : result;
  }

  /// Expands comma-separated 1-based ranges into an ordered list of 1-based
  /// page numbers.
  static List<int>? expandPageSelection(String raw, int maxPage) {
    final ranges = parsePageRanges(raw, maxPage);
    if (ranges == null) return null;
    final pages = <int>[];
    for (final range in ranges) {
      for (var p = range.startPage1Based; p <= range.endPage1Based; p++) {
        pages.add(p);
      }
    }
    return pages;
  }

  /// Builds transient [OperationCredentials] from [volatilePasswords] for the
  /// specified [inputs], submits via [jobController.enqueue], zeroizes all
  /// volatile password buffers in `finally`, and navigates to [JobProgressScreen].
  static Future<void> submitAndOpenProgress({
    required BuildContext context,
    required JobQueueController jobController,
    required PlatformShellClient shellClient,
    required OperationRequest request,
    required Map<String, Uint8List> volatilePasswords,
  }) async {
    OperationCredentials? credentials;
    try {
      final credsMap = <String, Uint8List>{};
      for (final input in request.inputs) {
        final pw = volatilePasswords[input.inputId];
        if (pw != null) {
          credsMap[input.inputId] = Uint8List.fromList(pw);
        }
      }
      if (credsMap.isNotEmpty) {
        credentials = OperationCredentials(credsMap);
        for (final buf in credsMap.values) {
          buf.fillRange(0, buf.length, 0);
        }
      }

      await jobController.enqueue(
        request,
        credentials: credentials,
        requiresInitialAuth: request.requiredAuthRole != AuthRole.unencrypted &&
            credentials == null,
      );
    } finally {
      credentials?.zeroize();
      zeroizePasswordMap(volatilePasswords);
    }

    if (!context.mounted) return;
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => JobProgressScreen(
            jobId: request.jobId,
            jobController: jobController,
            shellClient: shellClient,
          ),
        ),
      ),
    );
  }

  static String _safeErrorForPlatformCode(
    String code, {
    required AppLocalizations l10n,
  }) {
    return switch (code.trim().toLowerCase()) {
      'invalid_password' ||
      'invalidpassword' =>
        UiLabels.resolveFailureKey('errInvalidPasswordWhat', l10n: l10n),
      'owner_password_required' ||
      'ownerpasswordrequired' =>
        UiLabels.resolveFailureKey('errOwnerPasswordRequiredWhat', l10n: l10n),
      'owner_role_unverifiable' ||
      'ownerroleunverifiable' =>
        UiLabels.resolveFailureKey('errOwnerRoleUnverifiableWhat', l10n: l10n),
      'uri_access_denied_or_expired' ||
      'uriaccessdeniedorexpired' ||
      'uri_access_denied' =>
        UiLabels.resolveFailureKey('errUriAccessDeniedWhat', l10n: l10n),
      'unsupported_feature' ||
      'unsupportedfeature' =>
        UiLabels.resolveFailureKey('errUnsupportedFeatureWhat', l10n: l10n),
      _ => UiLabels.resolveFailureKey('errInvalidInputWhat', l10n: l10n),
    };
  }
}
