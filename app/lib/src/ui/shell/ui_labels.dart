import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';

/// UI-layer localization and formatting helpers for typed domain enums and
/// failure/validation keys (ADR-007).
///
/// Adapters and engines emit typed keys only; human-readable localized strings
/// live in [AppLocalizations] / `.arb` bundles without coupling engines to UI
/// prose. Never returns raw internal key names.
abstract final class UiLabels {
  static AppLocalizations _resolveL10n({
    Locale? locale,
    AppLocalizations? l10n,
  }) =>
      l10n ?? AppLocalizations.forLocale(locale);

  static String operationTitle(
    OperationType type, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    return switch (type) {
      OperationType.merge => strings.text('opMergeTitle'),
      OperationType.split => strings.text('opSplitTitle'),
      OperationType.organize => strings.text('opOrganizeTitle'),
      OperationType.imagesToPdf => strings.text('opImagesToPdfTitle'),
      OperationType.pdfToImages => strings.text('opPdfToImagesTitle'),
      OperationType.compress => strings.text('opCompressTitle'),
      OperationType.inspect => strings.text('opInspectTitle'),
    };
  }

  static String operationSubtitle(
    OperationType type, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    return switch (type) {
      OperationType.merge => strings.text('opMergeSubtitle'),
      OperationType.split => strings.text('opSplitSubtitle'),
      OperationType.organize => strings.text('opOrganizeSubtitle'),
      OperationType.imagesToPdf => strings.text('opImagesToPdfSubtitle'),
      OperationType.pdfToImages => strings.text('opPdfToImagesSubtitle'),
      OperationType.compress => strings.text('opCompressSubtitle'),
      OperationType.inspect => strings.text('opInspectSubtitle'),
    };
  }

  static IconData operationIcon(OperationType type) => switch (type) {
        OperationType.merge => Icons.merge_type,
        OperationType.split => Icons.call_split,
        OperationType.organize => Icons.dashboard_customize_outlined,
        OperationType.imagesToPdf => Icons.photo_library_outlined,
        OperationType.pdfToImages => Icons.image_outlined,
        OperationType.compress => Icons.compress,
        OperationType.inspect => Icons.search,
      };

  static String jobStatusLabel(
    JobStatus status, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    return switch (status) {
      JobStatus.awaitingAuth => strings.text('statusAwaitingAuth'),
      JobStatus.queued => strings.text('statusQueued'),
      JobStatus.running => strings.text('statusRunning'),
      JobStatus.cancelling => strings.text('statusCancelling'),
      JobStatus.completed => strings.text('statusCompleted'),
      JobStatus.failed => strings.text('statusFailed'),
      JobStatus.cancelled => strings.text('statusCancelled'),
      JobStatus.interrupted => strings.text('statusInterrupted'),
    };
  }

  static String progressPhaseLabel(
    ProgressPhase phase, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    return switch (phase) {
      ProgressPhase.validatingInputs => strings.text('phaseValidatingInputs'),
      ProgressPhase.authenticating => strings.text('phaseAuthenticating'),
      ProgressPhase.stagingInputs => strings.text('phaseStagingInputs'),
      ProgressPhase.processingPages => strings.text('phaseProcessingPages'),
      ProgressPhase.compressing => strings.text('phaseCompressing'),
      ProgressPhase.encodingImages => strings.text('phaseEncodingImages'),
      ProgressPhase.rewritingMetadata => strings.text('phaseRewritingMetadata'),
      ProgressPhase.reencryptingOutput =>
        strings.text('phaseReencryptingOutput'),
      ProgressPhase.finalizingOutput => strings.text('phaseFinalizingOutput'),
    };
  }

  static String progressUnitLabel(
    ProgressUnit unit, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    return switch (unit) {
      ProgressUnit.pages => strings.text('unitPages'),
      ProgressUnit.images => strings.text('unitImages'),
      ProgressUnit.bytes => strings.text('unitBytes'),
      ProgressUnit.steps => strings.text('unitSteps'),
    };
  }

  static String namingValidationMessage(
    String key, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    return switch (key) {
      'namingPatternEmpty' => strings.text('namingPatternEmpty'),
      'namingPatternMissingPageToken' =>
        strings.text('namingPatternMissingPageToken'),
      'namingPatternMissingPartToken' =>
        strings.text('namingPatternMissingPartToken'),
      _ => strings.namingPatternInvalid,
    };
  }

  static String resolveFailureKey(
    String key, {
    Map<String, String> args = const {},
    FailureCategory? fallbackCategory,
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    final template = _lookupFailureTemplate(key, strings) ??
        _fallbackByCategory(fallbackCategory, strings) ??
        strings.errGenericFailure;
    var resolved = template;
    for (final entry in args.entries) {
      resolved = resolved.replaceAll('{${entry.key}}', entry.value);
    }
    return resolved;
  }

  static String resolveThrownError(
    Object error, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    if (error is OperationFailure) {
      return resolveFailureKey(
        error.whatHappenedKey,
        args: error.messageArgs,
        fallbackCategory: error.category,
        locale: locale,
        l10n: l10n,
      );
    }
    return resolveFailureKey(
      'errJobDispatchWhat',
      locale: locale,
      l10n: l10n,
    );
  }

  static String authRoleLabel(
    AuthRole role, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    return switch (role) {
      AuthRole.owner => strings.text('authRoleOwnerLabel'),
      AuthRole.user => strings.text('authRoleUserLabel'),
      AuthRole.none => strings.text('authRoleNoneLabel'),
      AuthRole.unencrypted => strings.text('authRoleUnencryptedLabel'),
      AuthRole.unknown => strings.text('authRoleUnknownLabel'),
    };
  }

  static String warningKeyMessage(
    String key, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    return switch (key) {
      'warnNonReductionOutput' => strings.text('warnNonReductionOutput'),
      'warnImageDownsampled' => strings.text('warnImageDownsampled'),
      'warnMetadataPartialStrip' => strings.text('warnMetadataPartialStrip'),
      'warnTargetSizeNotReached' => strings.text('warnTargetSizeNotReached'),
      'warnCompressedLargerThanOriginal' =>
        strings.text('warnCompressedLargerThanOriginal'),
      'warnNonReductionSkipped' => strings.text('warnNonReductionSkipped'),
      _ => strings.warnGenericNotice,
    };
  }

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unitIndex = 0;
    while (value >= 1024 && unitIndex < units.length - 1) {
      value /= 1024;
      unitIndex++;
    }
    final decimals = unitIndex == 0 ? 0 : 1;
    return '${value.toStringAsFixed(decimals)} ${units[unitIndex]}';
  }

  static String formatDuration(
    Duration duration, {
    Locale? locale,
    AppLocalizations? l10n,
  }) {
    final strings = _resolveL10n(locale: locale, l10n: l10n);
    final totalSeconds = duration.inSeconds.clamp(0, 86400 * 7);
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    final h = strings.durationHourShort;
    final m = strings.durationMinuteShort;
    final s = strings.durationSecondShort;
    if (hours > 0) {
      return '$hours$h $minutes$m $seconds$s';
    }
    if (minutes > 0) {
      return '$minutes$m $seconds$s';
    }
    return '$seconds$s';
  }

  static String? _lookupFailureTemplate(String key, AppLocalizations strings) {
    if (!_knownFailureKeys.contains(key)) {
      return null;
    }
    return strings.maybeText(key);
  }

  static String? _fallbackByCategory(
    FailureCategory? category,
    AppLocalizations strings,
  ) =>
      switch (category) {
        FailureCategory.invalidPassword =>
          strings.text('errInvalidPasswordWhat'),
        FailureCategory.ownerPasswordRequired =>
          strings.text('errOwnerPasswordRequiredWhat'),
        FailureCategory.ownerRoleUnverifiable =>
          strings.text('errOwnerRoleUnverifiableWhat'),
        FailureCategory.uriAccessDeniedOrExpired =>
          strings.text('errUriAccessDeniedWhat'),
        FailureCategory.invalidInputOrRange =>
          strings.text('errInvalidInputWhat'),
        FailureCategory.unsupportedFeature =>
          strings.text('errUnsupportedFeatureWhat'),
        FailureCategory.insufficientStorage =>
          strings.text('errInsufficientStorageWhat'),
        FailureCategory.outOfMemory => strings.text('errOutOfMemoryWhat'),
        FailureCategory.backgroundExecutionRestricted =>
          strings.text('errBackgroundRestrictedWhat'),
        FailureCategory.cancelled => strings.text('errJobCancelledWhat'),
        FailureCategory.internalError => strings.text('errInternalWhat'),
        null => null,
      };

  static const Set<String> _knownFailureKeys = <String>{
    'errInvalidPasswordWhat',
    'errInvalidPasswordCause',
    'errInvalidPasswordAction',
    'errOwnerPasswordRequiredWhat',
    'errOwnerPasswordRequiredCause',
    'errOwnerPasswordRequiredAction',
    'errOwnerRoleUnverifiableWhat',
    'errOwnerRoleUnverifiableCause',
    'errOwnerRoleUnverifiableAction',
    'errUriAccessDeniedWhat',
    'errUriAccessDeniedCause',
    'errUriAccessDeniedAction',
    'errInvalidInputWhat',
    'errInvalidInputCause',
    'errInvalidInputAction',
    'errInvalidInputWhatCause',
    'errInvalidInputWhatAction',
    'errUnsupportedFeatureWhat',
    'errUnsupportedFeatureCause',
    'errUnsupportedFeatureAction',
    'errUnsupportedSourceWhat',
    'errUnsupportedSourceCause',
    'errUnsupportedSourceAction',
    'errUnsupportedOperationWhat',
    'errUnsupportedOperationCause',
    'errUnsupportedOperationAction',
    'errBackgroundWorkerRequiredWhat',
    'errBackgroundWorkerRequiredCause',
    'errBackgroundWorkerRequiredAction',
    'errDocumentSessionClosedWhat',
    'errDocumentSessionClosedCause',
    'errDocumentSessionClosedAction',
    'errNoStagedArtifactsWhat',
    'errNoStagedArtifactsCause',
    'errNoStagedArtifactsAction',
    'errMultiFileRequiresFolderUri',
    'errMultiFileRequiresFolderUriCause',
    'errMultiFileRequiresFolderUriAction',
    'errInsufficientStorageWhat',
    'errInsufficientStorageCause',
    'errInsufficientStorageAction',
    'errOutOfMemoryWhat',
    'errOutOfMemoryCause',
    'errOutOfMemoryAction',
    'errBackgroundRestrictedWhat',
    'errBackgroundRestrictedCause',
    'errBackgroundRestrictedAction',
    'errJobCancelledWhat',
    'errJobCancelledCause',
    'errJobCancelledAction',
    'errJobDispatchWhat',
    'errJobDispatchCause',
    'errJobDispatchAction',
    'errSecurityBlockedWhat',
    'errSecurityBlockedCause',
    'errSecurityBlockedAction',
    'errEmptyInputs',
    'errEmptyInputsCause',
    'errEmptyInputsAction',
    'errMergeRequiresInputs',
    'errMergeRequiresInputsCause',
    'errMergeRequiresInputsAction',
    'errMergeMixedEncryptionRequiresChoice',
    'errMergeMixedEncryptionRequiresChoiceCause',
    'errMergeMixedEncryptionRequiresChoiceAction',
    'errUnsupportedEncryptionScheme',
    'errUnsupportedEncryptionSchemeCause',
    'errUnsupportedEncryptionSchemeAction',
    'errDecryptPolicyRequiresEncryptedInput',
    'errDecryptPolicyRequiresEncryptedInputCause',
    'errDecryptPolicyRequiresEncryptedInputAction',
    'errInvalidPageRange',
    'errInvalidPageRangeCause',
    'errInvalidPageRangeAction',
    'errInvalidSplitInterval',
    'errInvalidSplitIntervalCause',
    'errInvalidSplitIntervalAction',
    'errSplitRequiresMultiplePages',
    'errSplitRequiresMultiplePagesCause',
    'errSplitRequiresMultiplePagesAction',
    'errOrganizeRequiresAtLeastOnePage',
    'errOrganizeRequiresAtLeastOnePageCause',
    'errOrganizeRequiresAtLeastOnePageAction',
    'errOutputDirectoryUnavailable',
    'errOutputDirectoryUnavailableCause',
    'errOutputDirectoryUnavailableAction',
    'errInvalidOutputFilename',
    'errInvalidOutputFilenameCause',
    'errInvalidOutputFilenameAction',
    'errInvalidCustomDpi',
    'errInvalidCustomDpiCause',
    'errInvalidCustomDpiAction',
    'errInvalidCustomQuality',
    'errInvalidCustomQualityCause',
    'errInvalidCustomQualityAction',
    'errUnsupportedImageFormatWhat',
    'errUnsupportedImageFormatCause',
    'errUnsupportedImageFormatAction',
    'errImagePixelLimitWhat',
    'errImagePixelLimitCause',
    'errImagePixelLimitAction',
    'errCompressFailedWhat',
    'errCompressFailedCause',
    'errCompressFailedAction',
    'errInternalWhat',
    'errInternalCause',
    'errInternalAction',
    'isolatedRenderBindFailed',
    'isolatedRenderBindFailedCause',
    'isolatedRenderBindFailedAction',
    'isolatedRenderBindTimeout',
    'isolatedRenderBindTimeoutCause',
    'isolatedRenderBindTimeoutAction',
    'isolatedRenderServiceDisconnected',
    'isolatedRenderServiceDisconnectedCause',
    'isolatedRenderServiceDisconnectedAction',
    'isolatedRenderInvalidInputFile',
    'isolatedRenderInvalidInputFileCause',
    'isolatedRenderInvalidInputFileAction',
    'isolatedRenderInvalidPageIndex',
    'isolatedRenderInvalidPageIndexCause',
    'isolatedRenderInvalidPageIndexAction',
    'isolatedRenderInvalidMaxEdge',
    'isolatedRenderInvalidMaxEdgeCause',
    'isolatedRenderInvalidMaxEdgeAction',
    'isolatedRenderInvalidCustomDpi',
    'isolatedRenderInvalidCustomDpiCause',
    'isolatedRenderInvalidCustomDpiAction',
    'isolatedRenderInvalidCustomQuality',
    'isolatedRenderInvalidCustomQualityCause',
    'isolatedRenderInvalidCustomQualityAction',
    'isolatedRenderPageFailed',
    'isolatedRenderPageFailedCause',
    'isolatedRenderPageFailedAction',
    'isolatedRenderInvalidOrEmptyPdf',
    'isolatedRenderInvalidOrEmptyPdfCause',
    'isolatedRenderInvalidOrEmptyPdfAction',
    'isolatedRenderPathContainmentViolation',
    'isolatedRenderPathContainmentViolationCause',
    'isolatedRenderPathContainmentViolationAction',
  };
}
