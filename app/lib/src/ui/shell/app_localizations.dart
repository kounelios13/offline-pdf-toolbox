import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// First-party localization bundle backed by the keys in `lib/l10n/app_en.arb`
/// and `lib/l10n/app_el.arb` (ADR-007).
///
/// Works with `MaterialApp.localizationsDelegates` and falls back to English
/// when `Localizations` is not mounted above a standalone widget in tests.
class AppLocalizations {
  const AppLocalizations(this.locale);

  final Locale locale;

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('el'),
  ];

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations) ??
        const AppLocalizations(Locale('en'));
  }

  static AppLocalizations forLocale(Locale? locale) {
    if (locale != null && locale.languageCode == 'el') {
      return const AppLocalizations(Locale('el'));
    }
    return const AppLocalizations(Locale('en'));
  }

  bool get isGreek => locale.languageCode == 'el';

  Map<String, String> get _strings => isGreek ? _elStrings : _enStrings;

  String text(String key) => _strings[key] ?? _enStrings[key] ?? '';

  String? maybeText(String key) => _strings[key] ?? _enStrings[key];

  String get appTitle => text('appTitle');
  String get pdfToolsHeading => text('pdfToolsHeading');
  String get sessionJobsHeading => text('sessionJobsHeading');
  String get settingsTitle => text('settingsTitle');
  String get moveEarlier => text('moveEarlier');
  String get moveLater => text('moveLater');
  String get removeItem => text('removeItem');
  String get pdfPasswordLabel => text('pdfPasswordLabel');
  String get ownerPasswordLabel => text('ownerPasswordLabel');
  String get documentPasswordLabel => text('documentPasswordLabel');
  String get unlockPdfButton => text('unlockPdfButton');
  String get selectPdfButton => text('selectPdfButton');
  String get changePdfButton => text('changePdfButton');
  String get noPdfSelected => text('noPdfSelected');
  String get cancelAction => text('cancelAction');
  String get unlockAction => text('unlockAction');
  String get resumeAction => text('resumeAction');
  String get resultsAction => text('resultsAction');
  String get progressAction => text('progressAction');
  String get openAction => text('openAction');
  String get shareAction => text('shareAction');
  String get saveAction => text('saveAction');
  String get savedAction => text('savedAction');
  String get discardTempOutputAction => text('discardTempOutputAction');
  String get cancelJobAction => text('cancelJobAction');
  String get backAction => text('backAction');
  String get enterPasswordAndResumeAction =>
      text('enterPasswordAndResumeAction');
  String get viewResultsAction => text('viewResultsAction');
  String get durationHourShort => text('durationHourShort');
  String get durationMinuteShort => text('durationMinuteShort');
  String get durationSecondShort => text('durationSecondShort');
  String get warnGenericNotice => text('warnGenericNotice');
  String get errGenericFailure => text('errGenericFailure');
  String get namingPatternInvalid => text('namingPatternInvalid');

  String movedItemAnnouncement(String title, int position, int total) =>
      text('movedItemAnnouncement')
          .replaceAll('{title}', title)
          .replaceAll('{position}', '$position')
          .replaceAll('{total}', '$total');

  String removedItemAnnouncement(String title) =>
      text('removedItemAnnouncement').replaceAll('{title}', title);

  String format(String key, Map<String, Object?> args) {
    var result = text(key);
    for (final entry in args.entries) {
      result = result.replaceAll('{${entry.key}}', '${entry.value ?? ''}');
    }
    return result;
  }

  String pageCountLabel(int count) => count == 1
      ? format('pageCountLabelOne', {'count': count})
      : format('pageCountLabel', {'count': count});

  String organizeOutputPagesLabel(int count) => count == 1
      ? format('organizeOutputPagesCountOne', {'count': count})
      : format('organizeOutputPagesCount', {'count': count});

  String resultsScreenTitle(String operationTitle) =>
      format('resultsScreenTitle', {'operation': operationTitle});

  String encryptedStatusLabel(String role) =>
      format('encryptedStatusLabel', {'role': role});

  String orderTileSemanticLabel(String title, int position, int total) =>
      format('orderTileSemanticLabel', {
        'title': title,
        'position': position,
        'total': total,
      });

  String jobStartedAnnouncement(String title) =>
      format('jobStartedAnnouncement', {'title': title});

  String jobCompletedAnnouncement(String title) =>
      format('jobCompletedAnnouncement', {'title': title});

  String jobFailedAnnouncement(String title) =>
      format('jobFailedAnnouncement', {'title': title});

  String jobCancelledAnnouncement(String title) =>
      format('jobCancelledAnnouncement', {'title': title});

  String jobInterruptedAnnouncement(String title) =>
      format('jobInterruptedAnnouncement', {'title': title});

  static const Map<String, String> _enStrings = <String, String>{
    'appTitle': 'Offline PDF Toolbox',
    'pdfToolsHeading': 'PDF Tools',
    'sessionJobsHeading': 'Session Jobs',
    'settingsTitle': 'Settings',
    'opMergeTitle': 'Merge PDF',
    'opMergeSubtitle': 'Combine multiple PDFs or selected pages',
    'opSplitTitle': 'Split PDF',
    'opSplitSubtitle': 'Extract ranges, single pages, or intervals',
    'opOrganizeTitle': 'Organize PDF',
    'opOrganizeSubtitle': 'Reorder, rotate, duplicate, or extract pages',
    'opImagesToPdfTitle': 'Images to PDF',
    'opImagesToPdfSubtitle': 'Build a PDF from JPEG, PNG, or WebP images',
    'opPdfToImagesTitle': 'PDF to Images',
    'opPdfToImagesSubtitle': 'Export PDF pages to JPEG, PNG, or WebP',
    'opCompressTitle': 'Compress PDF',
    'opCompressSubtitle': 'Reduce PDF size losslessly or via presets',
    'opInspectTitle': 'Inspect PDF',
    'opInspectSubtitle': 'Inspect PDF structure and permissions',
    'statusAwaitingAuth': 'Authentication required',
    'statusQueued': 'Queued',
    'statusRunning': 'Running',
    'statusCancelling': 'Cancelling...',
    'statusCompleted': 'Completed',
    'statusFailed': 'Failed',
    'statusCancelled': 'Cancelled',
    'statusInterrupted': 'Interrupted',
    'phaseValidatingInputs': 'Validating inputs',
    'phaseAuthenticating': 'Authenticating document',
    'phaseStagingInputs': 'Preparing input files',
    'phaseProcessingPages': 'Processing pages',
    'phaseCompressing': 'Compressing document',
    'phaseEncodingImages': 'Encoding images',
    'phaseRewritingMetadata': 'Rewriting metadata',
    'phaseReencryptingOutput': 'Applying output encryption',
    'phaseFinalizingOutput': 'Finalizing output',
    'unitPages': 'pages',
    'unitImages': 'images',
    'unitBytes': 'bytes',
    'unitSteps': 'steps',
    'durationHourShort': 'h',
    'durationMinuteShort': 'm',
    'durationSecondShort': 's',
    'moveEarlier': 'Move Earlier',
    'moveLater': 'Move Later',
    'removeItem': 'Remove',
    'movedItemAnnouncement': 'Moved {title} to position {position} of {total}.',
    'removedItemAnnouncement': 'Removed {title}.',
    'pdfPasswordLabel': 'PDF Password',
    'ownerPasswordLabel': 'Owner password',
    'documentPasswordLabel': 'Document password',
    'unlockPdfButton': 'Unlock PDF',
    'selectPdfButton': 'Select PDF',
    'changePdfButton': 'Change PDF',
    'noPdfSelected': 'No PDF selected',
    'cancelAction': 'Cancel',
    'unlockAction': 'Unlock',
    'resumeAction': 'Resume',
    'resultsAction': 'Results',
    'resultsScreenTitle': '{operation} Results',
    'progressAction': 'Progress',
    'openAction': 'Open',
    'shareAction': 'Share',
    'saveAction': 'Save',
    'savedAction': 'Saved',
    'discardTempOutputAction': 'Discard temporary output',
    'cancelJobAction': 'Cancel Job',
    'backAction': 'Back',
    'enterPasswordAndResumeAction': 'Enter Password & Resume',
    'viewResultsAction': 'View Results',
    'namingPatternEmpty': 'Enter an output naming pattern.',
    'namingPatternMissingPageToken': 'Multi-file pattern must include {page}.',
    'namingPatternMissingPartToken': 'Multi-part pattern must include {part}.',
    'namingPatternInvalid': 'Invalid naming pattern.',
    'warnNonReductionOutput': 'Output file is not smaller than the original.',
    'warnImageDownsampled':
        'One or more images exceeded pixel limits and were scaled.',
    'warnMetadataPartialStrip':
        'Metadata stripped; visible annotations and content remain.',
    'warnTargetSizeNotReached':
        'Target file size could not be reached without exceeding quality limits.',
    'warnCompressedLargerThanOriginal':
        'Compressed output is larger than the original file. You can keep the original instead.',
    'warnNonReductionSkipped': 'Output was kept without size reduction.',
    'warnGenericNotice': 'Operation completed with a notice.',
    'errGenericFailure': 'Operation could not be completed.',
    'errInvalidPasswordWhat': 'Incorrect password.',
    'errInvalidPasswordCause': 'The entered password does not match this PDF.',
    'errInvalidPasswordAction': 'Check the password and try unlocking again.',
    'errOwnerPasswordRequiredWhat': 'Owner password required.',
    'errOwnerPasswordRequiredCause':
        'Document restrictions forbid this action with a user password alone.',
    'errOwnerPasswordRequiredAction':
        'Enter the PDF owner password to authorize this operation.',
    'errOwnerRoleUnverifiableWhat': 'Unable to verify owner authorization.',
    'errOwnerRoleUnverifiableCause':
        'The active gatekeeper could not distinguish owner vs. user access.',
    'errOwnerRoleUnverifiableAction':
        'Cannot proceed safely without verified owner authorization.',
    'errUriAccessDeniedWhat': 'File access denied or expired.',
    'errUriAccessDeniedCause':
        'Android storage permission for the selected file is no longer valid.',
    'errUriAccessDeniedAction': 'Re-select the input file and try again.',
    'errInvalidInputWhat': 'Invalid input or page range.',
    'errInvalidInputCause':
        'The file may be damaged or the selected page range is out of bounds.',
    'errInvalidInputAction': 'Verify the input document and parameters.',
    'errInvalidInputWhatCause':
        'The file may be damaged or the selected page range is out of bounds.',
    'errInvalidInputWhatAction': 'Verify the input document and parameters.',
    'errUnsupportedFeatureWhat': 'Unsupported PDF feature.',
    'errUnsupportedFeatureCause':
        'This file uses an unsupported encryption handler or format.',
    'errUnsupportedFeatureAction':
        'Choose a standard JPEG, PNG, WebP, or supported PDF.',
    'errUnsupportedSourceWhat': 'Unsupported file source.',
    'errUnsupportedSourceCause':
        'Only Android Storage Access Framework (content://) files are allowed.',
    'errUnsupportedSourceAction': 'Select the file via the system file picker.',
    'errUnsupportedOperationWhat': 'Unsupported operation.',
    'errUnsupportedOperationCause':
        'The selected operation is not supported for this input.',
    'errUnsupportedOperationAction':
        'Choose a supported MVP PDF tool and try again.',
    'errBackgroundWorkerRequiredWhat': 'Background execution required.',
    'errBackgroundWorkerRequiredCause':
        'This operation must run via the background job queue.',
    'errBackgroundWorkerRequiredAction':
        'Start the operation from the tool screen.',
    'errDocumentSessionClosedWhat': 'Document preview session expired.',
    'errDocumentSessionClosedCause':
        'The active PDF session was closed before the request completed.',
    'errDocumentSessionClosedAction':
        'Re-select the PDF to reopen its session.',
    'errNoStagedArtifactsWhat': 'No staged output files found.',
    'errNoStagedArtifactsCause':
        'Temporary staged outputs may have expired or been discarded.',
    'errNoStagedArtifactsAction':
        'Run the operation again to regenerate the output.',
    'errMultiFileRequiresFolderUri': 'Folder selection required.',
    'errMultiFileRequiresFolderUriCause':
        'Saving multiple output files requires choosing a destination folder.',
    'errMultiFileRequiresFolderUriAction':
        'Select a destination folder via the system folder picker.',
    'errInsufficientStorageWhat': 'Insufficient internal storage.',
    'errInsufficientStorageCause':
        'Not enough free space is available to stage temporary outputs.',
    'errInsufficientStorageAction':
        'Free device storage or clear temporary outputs in Settings.',
    'errOutOfMemoryWhat': 'Out of memory while processing.',
    'errOutOfMemoryCause':
        'The page or image dimensions exceeded available memory.',
    'errOutOfMemoryAction':
        'Try a lower preset or process fewer pages at once.',
    'errBackgroundRestrictedWhat': 'Background processing was interrupted.',
    'errBackgroundRestrictedCause':
        'Android restricted or stopped the background worker.',
    'errBackgroundRestrictedAction':
        'Resume the job from the home screen when ready.',
    'errJobCancelledWhat': 'Job cancelled.',
    'errJobCancelledCause': 'The operation was cancelled before completion.',
    'errJobCancelledAction': 'Start a new operation if still needed.',
    'errJobDispatchWhat': 'Failed to start background job.',
    'errJobDispatchCause': 'The background queue rejected or failed to start.',
    'errJobDispatchAction': 'Try running the operation again.',
    'errSecurityBlockedWhat': 'Action blocked by PDF security policy.',
    'errSecurityBlockedCause':
        'Document permissions do not allow this operation with the current authentication.',
    'errSecurityBlockedAction':
        'Unlock with the PDF owner password or verify document permissions.',
    'errEmptyInputs': 'No input files provided.',
    'errEmptyInputsCause':
        'At least one valid input file is required to run this operation.',
    'errEmptyInputsAction': 'Select the required input files and try again.',
    'errMergeRequiresInputs': 'At least two PDFs are required to merge.',
    'errMergeRequiresInputsCause':
        'Merge requires two or more valid PDF input documents.',
    'errMergeRequiresInputsAction':
        'Add at least two PDF files before merging.',
    'errMergeMixedEncryptionRequiresChoice':
        'Explicit output protection choice required.',
    'errMergeMixedEncryptionRequiresChoiceCause':
        'Combining encrypted and unencrypted PDFs requires owner authentication and an explicit output choice.',
    'errMergeMixedEncryptionRequiresChoiceAction':
        'Authenticate all encrypted inputs as owner and choose whether to preserve or remove encryption.',
    'errUnsupportedEncryptionScheme': 'Unsupported PDF encryption.',
    'errUnsupportedEncryptionSchemeCause':
        'This PDF uses an encryption scheme that is not supported.',
    'errUnsupportedEncryptionSchemeAction':
        'Use a PDF with standard RC4 or AES encryption.',
    'errDecryptPolicyRequiresEncryptedInput':
        'Encrypted input required to decrypt output.',
    'errDecryptPolicyRequiresEncryptedInputCause':
        'Owner decryption was requested for a document that is not encrypted.',
    'errDecryptPolicyRequiresEncryptedInputAction':
        'Keep the default output protection setting and try again.',
    'errInvalidPageRange': 'Invalid page range.',
    'errInvalidPageRangeCause':
        'One or more selected page numbers are outside the document page count.',
    'errInvalidPageRangeAction':
        'Enter valid 1-based page numbers within the document bounds.',
    'errInvalidSplitInterval': 'Invalid split interval.',
    'errInvalidSplitIntervalCause':
        'The interval must be at least 1 and smaller than the total page count.',
    'errInvalidSplitIntervalAction':
        'Enter a valid page interval and try again.',
    'errSplitRequiresMultiplePages': 'PDF cannot be split.',
    'errSplitRequiresMultiplePagesCause': 'The selected PDF has only one page.',
    'errSplitRequiresMultiplePagesAction': 'Select a multi-page PDF to split.',
    'errOrganizeRequiresAtLeastOnePage': 'At least one page must remain.',
    'errOrganizeRequiresAtLeastOnePageCause':
        'Organizing a PDF cannot delete every page in the document.',
    'errOrganizeRequiresAtLeastOnePageAction':
        'Keep at least one page in the output list.',
    'errOutputDirectoryUnavailable': 'Temporary output folder unavailable.',
    'errOutputDirectoryUnavailableCause':
        'The staging folder could not be created or accessed.',
    'errOutputDirectoryUnavailableAction':
        'Check available storage and try again.',
    'errInvalidOutputFilename': 'Invalid output naming pattern.',
    'errInvalidOutputFilenameCause':
        'The output pattern is empty, unsafe, or missing required placeholders.',
    'errInvalidOutputFilenameAction':
        'Provide a safe filename pattern including {page} or {part} where required.',
    'errInvalidCustomDpi': 'Invalid custom DPI.',
    'errInvalidCustomDpiCause': 'Custom DPI must be between 72 and 600.',
    'errInvalidCustomDpiAction': 'Enter a DPI value from 72 to 600.',
    'errInvalidCustomQuality': 'Invalid custom quality.',
    'errInvalidCustomQualityCause':
        'Custom quality must be between 10 and 100.',
    'errInvalidCustomQualityAction': 'Enter a quality value from 10 to 100.',
    'errUnsupportedImageFormatWhat': 'Unsupported image format.',
    'errUnsupportedImageFormatCause':
        'Only JPEG, PNG, and WebP images are supported (TIFF and BMP are not supported).',
    'errUnsupportedImageFormatAction':
        'Remove unsupported files and select JPEG, PNG, or WebP images.',
    'errImagePixelLimitWhat': 'Image exceeds pixel limits.',
    'errImagePixelLimitCause':
        'The image exceeds the 8,192 px edge or 50 MP safety limit.',
    'errImagePixelLimitAction':
        'Choose a smaller image or resize it before importing.',
    'errCompressFailedWhat': 'Compression failed.',
    'errCompressFailedCause':
        'The PDF could not be re-encoded with the selected compression settings.',
    'errCompressFailedAction':
        'Try Lossless mode or a different quality preset.',
    'errInternalWhat': 'Unexpected processing error.',
    'errInternalCause': 'An internal error prevented completion.',
    'errInternalAction': 'Try again or verify the input PDF.',
    'isolatedRenderBindFailed': 'Unable to start isolated PDF renderer.',
    'isolatedRenderBindFailedCause':
        'The isolated rendering service could not be bound.',
    'isolatedRenderBindFailedAction': 'Retry the operation or restart the app.',
    'isolatedRenderBindTimeout': 'PDF renderer startup timed out.',
    'isolatedRenderBindTimeoutCause':
        'The isolated rendering service took too long to respond.',
    'isolatedRenderBindTimeoutAction':
        'Try again when the device is less busy.',
    'isolatedRenderServiceDisconnected':
        'Isolated PDF renderer stopped unexpectedly.',
    'isolatedRenderServiceDisconnectedCause':
        'The sandboxed rendering process disconnected during processing.',
    'isolatedRenderServiceDisconnectedAction':
        'Retry the operation or use a lower preset.',
    'isolatedRenderInvalidInputFile': 'Unreadable PDF input.',
    'isolatedRenderInvalidInputFileCause':
        'The staged PDF file could not be opened for rendering.',
    'isolatedRenderInvalidInputFileAction':
        'Re-select the PDF file and try again.',
    'isolatedRenderInvalidPageIndex': 'Invalid page index.',
    'isolatedRenderInvalidPageIndexCause':
        'The requested page index is outside the document page count.',
    'isolatedRenderInvalidPageIndexAction':
        'Reload the document and try again.',
    'isolatedRenderInvalidMaxEdge': 'Invalid thumbnail size.',
    'isolatedRenderInvalidMaxEdgeCause':
        'The requested thumbnail resolution is outside allowed bounds.',
    'isolatedRenderInvalidMaxEdgeAction': 'Retry loading the document preview.',
    'isolatedRenderInvalidCustomDpi': 'Invalid custom DPI.',
    'isolatedRenderInvalidCustomDpiCause':
        'Custom DPI must be between 72 and 600.',
    'isolatedRenderInvalidCustomDpiAction': 'Enter a DPI value from 72 to 600.',
    'isolatedRenderInvalidCustomQuality': 'Invalid custom quality.',
    'isolatedRenderInvalidCustomQualityCause':
        'Custom quality must be between 10 and 100.',
    'isolatedRenderInvalidCustomQualityAction':
        'Enter a quality value from 10 to 100.',
    'isolatedRenderPageFailed': 'Failed to render PDF page.',
    'isolatedRenderPageFailedCause':
        'A PDF page could not be decoded or encoded cleanly.',
    'isolatedRenderPageFailedAction':
        'Verify the PDF is valid or try a lower DPI preset.',
    'isolatedRenderInvalidOrEmptyPdf': 'Empty or invalid PDF document.',
    'isolatedRenderInvalidOrEmptyPdfCause':
        'The PDF has no pages or could not be parsed.',
    'isolatedRenderInvalidOrEmptyPdfAction':
        'Verify the file is a valid non-empty PDF.',
    'isolatedRenderPathContainmentViolation': 'Unsafe output path rejected.',
    'isolatedRenderPathContainmentViolationCause':
        'An output filename resolved outside the protected staging directory.',
    'isolatedRenderPathContainmentViolationAction':
        'Adjust the output filename pattern and try again.',
    'closeAction': 'Close',
    'ownerUnlockAction': 'Owner Unlock',
    'pageCountLabelOne': '1 page',
    'pageCountLabel': '{count} pages',
    'encryptedStatusLabel': 'Encrypted ({role})',
    'authRoleOwnerLabel': 'owner',
    'authRoleUserLabel': 'user',
    'authRoleNoneLabel': 'locked',
    'authRoleUnencryptedLabel': 'unencrypted',
    'authRoleUnknownLabel': 'unknown',
    'selectPdfFileAction': 'Select PDF File',
    'changePdfFileAction': 'Change PDF File',
    'outputFilenamePatternLabel': 'Output filename pattern',
    'outputNamingPatternLabel': 'Output naming pattern',
    'outputFilenamePatternTitleCaseLabel': 'Output Filename Pattern',
    'packagingZipLabel': 'ZIP archive',
    'packagingSafFolderLabel': 'Folder (SAF tree)',
    'packagingSafShortLabel': 'SAF folder',
    'processingLabel': 'Processing...',
    'inspectPdfFailedError': 'Unable to inspect selected PDF.',
    'loadPdfFailedError': 'Failed to load selected PDF.',
    'readPdfFailedError': 'Could not read selected PDF.',
    'orderTileSemanticLabel': '{title}, item {position} of {total}',
    'authPasswordEmptyError': 'Enter a password to continue.',
    'authOwnerTitle': 'Owner password required',
    'authDocumentTitle': 'Unlock encrypted PDF',
    'authOwnerSubtitle':
        'This PDF restricts the selected action. Enter the owner password to authorize.',
    'authDocumentSubtitle':
        'Enter the password to open and inspect this document.',
    'showPasswordTooltip': 'Show password',
    'hidePasswordTooltip': 'Hide password',
    'settingsStatsError': 'Unable to read temporary storage statistics.',
    'settingsClearedStagingMessage': 'Cleared {size} of temporary outputs.',
    'settingsClearError': 'Could not clear temporary outputs.',
    'settingsThirdPartyNoticesTitle': 'Third-Party Notices & Licenses',
    'settingsNoticePdfium':
        'PDFium (BSD-3-Clause) with FreeType (FTL), IJG JPEG, and ICU components.',
    'settingsNoticePdfbox': 'Apache PDFBox-Android (Apache License 2.0).',
    'settingsNoticeRust': 'Rust PDF processing crates (MIT / Apache-2.0).',
    'settingsNoticeFlutter': 'Flutter & Dart SDKs (BSD-3-Clause).',
    'settingsAllLicensesAction': 'All Licenses',
    'settingsOfflineBadgeTitle': '100% Offline Privacy',
    'settingsOfflineBadgeBody':
        'No internet permission, no cloud uploads, no ads, and no analytics. Files stay on your device.',
    'settingsRetentionTitle': 'Temporary Output Retention',
    'settingsRetentionRuleStandard':
        '• Completed unsaved outputs from unencrypted PDFs or still-encrypted PDFs are retained for {hours} hours, then deleted automatically.',
    'settingsRetentionRulePurgeOnExit':
        '• Unencrypted outputs derived from encrypted PDFs (such as images or owner-decrypted copies) are purged when the app session ends.',
    'settingsRetentionRuleProtected':
        '• Active, queued, and interrupted jobs are protected during manual cleanup.',
    'settingsStagedOutputsTitle': 'Staged Temporary Outputs',
    'settingsCalculating': 'Calculating...',
    'settingsRefreshStatsTooltip': 'Refresh storage stats',
    'settingsClearing': 'Clearing...',
    'settingsClearTempOutputsAction': 'Clear temporary outputs',
    'settingsLicensesTitle': 'Open-Source Licenses & Notices',
    'settingsLicensesSubtitle': 'PDFium, PDFBox-Android, Rust, Flutter',
    'jobStartedAnnouncement': '{title} started.',
    'jobCompletedAnnouncement': '{title} completed.',
    'jobFailedAnnouncement': '{title} failed.',
    'jobCancelledAnnouncement': '{title} cancelled.',
    'jobInterruptedAnnouncement': '{title} interrupted.',
    'jobStatusTitle': 'Job Status',
    'jobNotInQueueMessage': 'Job is no longer in the session queue.',
    'progressElapsedLabel': 'Elapsed: {duration}',
    'progressEtaLabel': 'ETA: {duration}',
    'progressEtaEstimatedLabel': '~ETA: {duration}',
    'progressSpeedLabel': 'Speed: {speed} {unit}/s',
    'failureNextStepLabel': 'Next step: {action}',
    'resultsNoViewerError': 'No installed viewer could open this file.',
    'resultsOpenError': 'Unable to open staged output.',
    'resultsShareLaunchError': 'Could not launch share sheet.',
    'resultsShareError': 'Unable to share staged output.',
    'resultsSavedSuccess': 'Saved to selected destination.',
    'resultsSaveError': 'Failed to save output to the chosen destination.',
    'resultsDiscardError': 'Could not discard temporary files.',
    'resultsUnavailableMessage': 'No completed output available for this job.',
    'resultsNoticesTitle': 'Notices',
    'resultsOutputFilesTitle': 'Output Files ({count})',
    'resultsRetentionSaved': 'Saved to your chosen storage location.',
    'resultsRetentionPurgeOnExit':
        'Session-only retention: unencrypted derivative of an encrypted PDF will be purged when the app closes.',
    'resultsRetentionTemporary':
        'Temporary staging: unsaved output is retained for 24 hours, then automatically deleted.',
    'resultsCompletedAndSaved': 'Completed & Saved',
    'resultsReadyToSave': 'Ready to Open, Share, or Save',
    'resultsDurationEngineSummary': 'Duration: {duration} • Engine: {engine}',
    'resultsSizeComparisonTitle': 'Size Comparison',
    'resultsOriginalSize': 'Original: {size}',
    'resultsOutputSize': 'Output: {size}',
    'resultsSavedPercent': 'Saved: {percent}%',
    'resultsNonReductionNotice':
        'No size reduction: the output is the same size or larger than the original (for example, already compressed or Lossless mode). You may keep the original file instead of saving.',
    'resultsMetadataRemovedVerified': 'Supported metadata removed (verified)',
    'resultsMetadataRemovalRequested': 'Metadata removal requested',
    'resultsMetadataPreservedFirstInput':
        'Metadata preserved from first input PDF',
    'resultsMetadataPreserved': 'Metadata preserved',
    'resultsMetadataRemovedDetail':
        'Stripped Info, XMP, PieceInfo, thumbnails, and image EXIF/GPS via non-incremental rewrite. Visible page text and annotations are not redacted.',
    'resultsMetadataPreservedDetail':
        'Document Info and XMP properties were kept according to your selection.',
    'artifactPdfEncrypted': 'PDF encrypted',
    'artifactUnencrypted': 'Unencrypted',
    'metadataPolicyTitle': 'Metadata Policy',
    'preserveMetadataLabel': 'Preserve metadata',
    'removeMetadataLabel': 'Remove metadata',
    'metadataMergePreserveNote':
        'Merge Preserve inherits Document Info and XMP metadata from the first input PDF in the list.',
    'metadataRemoveDetailNote':
        'Performs a full non-incremental rewrite stripping Info, XMP, PieceInfo, and thumbnails. Visible text and annotations are not redacted.',
    'outputProtectionTitle': 'Output Protection',
    'removeEncryptionOnOutputLabel': 'Remove encryption on output',
    'outputDecryptEnabledSubtitle':
        'Owner-authorized: output will be saved unencrypted (session-only retention if unsaved).',
    'outputPreserveSourceSubtitle':
        'Default: preserves source encryption and /P permissions.',
    'outputProtectionPreservedNote':
        'Source encryption and PDF restrictions will be preserved on output.',
    'mixedEncryptionBlockedMessage':
        'Mixed encryption detected: combining encrypted and unencrypted (or differently encrypted) PDFs requires owner authentication on every encrypted input.',
    'mixedEncryptionPromptMessage':
        'Mixed encryption detected. Choose how the merged PDF should be protected:',
    'mixedPreservePrimaryLabel': 'Preserve primary encryption',
    'mixedOutputUnencryptedLabel': 'Output unencrypted PDF',
    'mergeLoadFailedError': 'Failed to load one or more selected PDFs.',
    'mergeEnqueueFailedError': 'Failed to enqueue merge job.',
    'mergeAddPdfsAction': 'Add PDF Files',
    'mergeEmptyPrompt': 'Select at least 2 PDFs to combine them.',
    'mergeAdvancedSelectionTitle': 'Advanced page-level selection',
    'mergeAdvancedSelectionSubtitle':
        'Choose specific page ranges from each PDF before merging.',
    'mergeNeedOneMorePrompt': 'Add at least one more PDF to merge.',
    'mergeNamingHelper': 'Supports {name} from first PDF',
    'mergeSubmitAction': 'Merge PDFs',
    'mergePagesFieldLabel': 'Pages (1–{max})',
    'mergePagesFieldHint': 'e.g. 1-3, 5',
    'mergePagesInvalidError': 'Enter valid page ranges.',
    'mergeUnlockEncryptedBanner': 'Unlock encrypted PDFs above before merging.',
    'mergeOwnerRequiredBanner':
        'Owner password or explicit mixed-encryption output choice is required before merging.',
    'mergeOwnerUnverifiableBanner':
        'Owner role could not be verified for one or more PDFs.',
    'mergeSecurityBlockedBanner':
        'Security policy prevents merging with current authentication.',
    'splitInspectFailedError': 'Failed to inspect selected PDF.',
    'splitEnqueueFailedError': 'Failed to enqueue split job.',
    'splitSinglePageError':
        'This PDF has only 1 page and cannot be split into multiple parts.',
    'splitMethodTitle': 'Split Method',
    'splitMethodRanges': 'Page ranges',
    'splitMethodSingle': 'Single pages',
    'splitMethodEveryN': 'Every N pages',
    'splitRangesFieldLabel': 'Page ranges (1-based)',
    'splitRangesFieldHint': 'e.g. 1-3, 4-6',
    'splitRangesInvalidError': 'Enter valid comma-separated page ranges.',
    'splitIntervalFieldLabel': 'Pages per split part',
    'splitIntervalInvalidError': 'Enter an interval between 1 and {max}.',
    'splitPackagingTitle': 'Multi-file Output Packaging',
    'splitNamingHelperSingle': 'Must include {page} or {part}',
    'splitNamingHelperPart': 'Must include {part}',
    'organizeLastPageError':
        'Cannot delete the last remaining page. At least 1 page is required.',
    'organizeEnqueueFailedError': 'Failed to enqueue organize job.',
    'organizeOutputPagesCountOne': '1 output page',
    'organizeOutputPagesCount': '{count} output pages',
    'organizeExtractOnlyTitle': 'Extract pages mode',
    'organizeExtractOnlySubtitle':
        'Requires copy/extract permission or owner authorization.',
    'organizeNamingHelper': 'Supports {name}',
    'organizeApplyAction': 'Apply Page Changes',
    'organizePageSemanticLabel':
        'Page {page}, position {position} of {total}, rotation {rotation} degrees',
    'organizePageTitle': 'Page {page}',
    'organizePageSubtitle':
        'Position {position} of {total} • Rotation {rotation}°',
    'organizeRotateCcwTooltip': 'Rotate 90° counter-clockwise',
    'organizeRotateCwTooltip': 'Rotate 90° clockwise',
    'organizeDuplicateTooltip': 'Duplicate page',
    'organizeDeleteDisabledTooltip': 'Delete page (at least 1 page required)',
    'organizeDeleteTooltip': 'Delete page',
    'organizePageBadge': 'P{page}',
    'dpiRangeError': 'Enter DPI between {min} and {max}.',
    'qualityRangeError': 'Enter quality between {min} and {max}.',
    'presetLow': 'Low',
    'presetMedium': 'Medium',
    'presetHigh': 'High',
    'presetCustom': 'Custom',
    'presetLowDetails': 'Low (96 DPI / Q60)',
    'presetMediumDetails': 'Medium (150 DPI / Q80)',
    'presetHighDetails': 'High (300 DPI / Q92)',
    'dpiFieldLabel': 'DPI ({min}–{max})',
    'qualityFieldLabel': 'Quality ({min}–{max})',
    'toolMetadataRemoveDefaultLabel': 'Remove Metadata',
    'toolMetadataPreserveDefaultLabel': 'Preserve Metadata',
    'imagesReadFailedError': 'Could not read selected images.',
    'imagesEnqueueSuccess': 'Images to PDF job queued ({jobId}).',
    'imagesEnqueueError': 'Failed to queue Images to PDF job.',
    'qualityPresetTitle': 'Quality Preset',
    'imagesMetadataTitle': 'Image Metadata Policy',
    'imagesMetadataRemoveExifLabel': 'Remove EXIF / GPS (Default)',
    'imagesMetadataRemoveHelper':
        'Camera EXIF and GPS tags are stripped from embedded images. Visible pixel content is unchanged.',
    'imagesMetadataPreserveHelper':
        'Supported metadata fields are retained where encoding permits.',
    'queueingLabel': 'Queueing...',
    'createPdfAction': 'Create PDF',
    'selectImagesAction': 'Select Images',
    'addMoreImagesAction': 'Add More Images',
    'imagesSelectedCount': '{count} selected (JPEG, PNG, WebP)',
    'imagesEmptyPrompt':
        'Pick JPEG, PNG, or WebP images. Newly added files are sorted naturally (e.g. img2 before img10).',
    'imagesFitImageDisclosure':
        'Fit Image scaling: pages match each image aspect ratio at 150 DPI (clamped proportionally to max 14,400 pt), normalize EXIF orientation (1–8), composite PNG/WebP transparency onto white, and enforce an 8,192 px / 50 MP pixel-bomb cap.',
    'pdfToImagesEncryptedNotice':
        'Encrypted PDF notice: Exported images are unencrypted derivatives and are purged automatically from staging when your session ends (ADR-004).',
    'pdfToImagesPatternHelper': 'Supports {name} and requires {page}.',
    'pdfToImagesMetadataTitle': 'Output Image Metadata',
    'pdfToImagesEnqueueSuccess': 'PDF to Images job queued ({jobId}).',
    'pdfToImagesEnqueueError': 'Failed to queue PDF to Images job.',
    'convertToImagesAction': 'Convert to Images',
    'outputFormatTitle': 'Output Format',
    'multiImagePackagingTitle': 'Multi-Image Packaging',
    'toolAuthUnlockedSummary': 'Unlocked ({role}) — {pages} pages.',
    'toolAuthReadySummary': 'Ready — {pages} pages.',
    'toolSecurityInvalidPassword':
        'Password required or incorrect. Enter the password to unlock.',
    'toolSecurityOwnerExtract':
        'Image extraction is restricted. Enter the owner password to proceed.',
    'toolSecurityOwnerCompress':
        'Compression requires owner authorization for this restricted PDF. Enter the owner password.',
    'toolSecurityOwnerUnverifiable':
        'Cannot verify owner permissions for this PDF (fail-closed).',
    'toolSecurityUnsupportedScheme': 'Unsupported PDF encryption scheme.',
    'toolSecurityGenericExtractBlocked':
        'PDF cannot be exported due to security or access restrictions.',
    'toolSecurityGenericCompressBlocked':
        'PDF cannot be compressed due to security or access restrictions.',
    'compressInvalidTargetSizeError':
        'Enter a positive size in MB (e.g. 2.5 or 2,5).',
    'compressTargetSizeTooSmallError': 'Target size is too small.',
    'compressEnqueueSuccess': 'Compress job queued ({jobId}).',
    'compressEnqueueError': 'Failed to queue Compress job.',
    'compressPresetTitle': 'Compression Preset',
    'compressMetadataTitle': 'PDF Metadata Policy',
    'compressMetadataRemoveHelper':
        'Performs a full non-incremental rewrite stripping /Info, XMP, /PieceInfo, and /Thumb. Visible content and annotations are not redacted.',
    'compressMetadataPreserveHelper':
        'Retains document /Info and XMP metadata.',
    'compressModeTitle': 'Compression Mode',
    'compressModeLossy': 'Lossy',
    'compressModeLossless': 'Lossless',
    'compressTargetSizeLabel': 'Target file size (MB, optional)',
    'compressTargetSizeHint': 'e.g. 2.5 or 2,5',
    'compressLosslessDisabledNotice':
        'Target file size is disabled in Lossless mode because embedded images are never recompressed (SSIM = 1.00).',
    'compressOwnerDecryptTitle':
        'Remove encryption from output (owner-authorized)',
    'compressOwnerDecryptEnabledSubtitle': 'Output PDF will be unencrypted.',
    'compressEncryptedPurgeNotice':
        'Encrypted PDF notice: Decrypted output derived from an encrypted PDF is purged automatically when your session ends (ADR-004).',
  };

  static const Map<String, String> _elStrings = <String, String>{
    'appTitle': 'Offline PDF Toolbox',
    'pdfToolsHeading': 'Εργαλεία PDF',
    'sessionJobsHeading': 'Εργασίες συνεδρίας',
    'settingsTitle': 'Ρυθμίσεις',
    'opMergeTitle': 'Συγχώνευση PDF',
    'opMergeSubtitle': 'Συνδυασμός πολλαπλών PDF ή επιλεγμένων σελίδων',
    'opSplitTitle': 'Διαίρεση PDF',
    'opSplitSubtitle':
        'Εξαγωγή εύρους σελίδων, μεμονωμένων σελίδων ή διαστημάτων',
    'opOrganizeTitle': 'Οργάνωση PDF',
    'opOrganizeSubtitle': 'Αναδιάταξη, περιστροφή, αντιγραφή ή εξαγωγή σελίδων',
    'opImagesToPdfTitle': 'Εικόνες σε PDF',
    'opImagesToPdfSubtitle': 'Δημιουργία PDF από εικόνες JPEG, PNG ή WebP',
    'opPdfToImagesTitle': 'PDF σε Εικόνες',
    'opPdfToImagesSubtitle': 'Εξαγωγή σελίδων PDF σε JPEG, PNG ή WebP',
    'opCompressTitle': 'Συμπίεση PDF',
    'opCompressSubtitle': 'Μείωση μεγέθους PDF χωρίς απώλειες ή με προεπιλογές',
    'opInspectTitle': 'Έλεγχος PDF',
    'opInspectSubtitle': 'Έλεγχος δομής και δικαιωμάτων PDF',
    'statusAwaitingAuth': 'Απαιτείται έλεγχος ταυτότητας',
    'statusQueued': 'Σε αναμονή',
    'statusRunning': 'Σε εξέλιξη',
    'statusCancelling': 'Ακύρωση...',
    'statusCompleted': 'Ολοκληρώθηκε',
    'statusFailed': 'Απέτυχε',
    'statusCancelled': 'Ακυρώθηκε',
    'statusInterrupted': 'Διακόπηκε',
    'phaseValidatingInputs': 'Επικύρωση εισόδων',
    'phaseAuthenticating': 'Έλεγχος ταυτότητας εγγράφου',
    'phaseStagingInputs': 'Προετοιμασία αρχείων εισόδου',
    'phaseProcessingPages': 'Επεξεργασία σελίδων',
    'phaseCompressing': 'Συμπίεση εγγράφου',
    'phaseEncodingImages': 'Κωδικοποίηση εικόνων',
    'phaseRewritingMetadata': 'Επανεγγραφή μεταδεδομένων',
    'phaseReencryptingOutput': 'Εφαρμογή κρυπτογράφησης εξόδου',
    'phaseFinalizingOutput': 'Οριστικοποίηση εξόδου',
    'unitPages': 'σελίδες',
    'unitImages': 'εικόνες',
    'unitBytes': 'bytes',
    'unitSteps': 'βήματα',
    'durationHourShort': 'ώ',
    'durationMinuteShort': 'λ',
    'durationSecondShort': 'δ',
    'moveEarlier': 'Μετακίνηση νωρίτερα',
    'moveLater': 'Μετακίνηση αργότερα',
    'removeItem': 'Αφαίρεση',
    'movedItemAnnouncement':
        'Μετακινήθηκε το {title} στη θέση {position} από {total}.',
    'removedItemAnnouncement': 'Αφαιρέθηκε το {title}.',
    'pdfPasswordLabel': 'Κωδικός PDF',
    'ownerPasswordLabel': 'Κωδικός κατόχου',
    'documentPasswordLabel': 'Κωδικός εγγράφου',
    'unlockPdfButton': 'Ξεκλείδωμα PDF',
    'selectPdfButton': 'Επιλογή PDF',
    'changePdfButton': 'Αλλαγή PDF',
    'noPdfSelected': 'Δεν επιλέχθηκε PDF',
    'cancelAction': 'Άκυρο',
    'unlockAction': 'Ξεκλείδωμα',
    'resumeAction': 'Συνέχιση',
    'resultsAction': 'Αποτελέσματα',
    'resultsScreenTitle': 'Αποτελέσματα: {operation}',
    'progressAction': 'Πρόοδος',
    'openAction': 'Άνοιγμα',
    'shareAction': 'Κοινοποίηση',
    'saveAction': 'Αποθήκευση',
    'savedAction': 'Αποθηκεύτηκε',
    'discardTempOutputAction': 'Απόρριψη προσωρινής εξόδου',
    'cancelJobAction': 'Ακύρωση εργασίας',
    'backAction': 'Πίσω',
    'enterPasswordAndResumeAction': 'Εισαγωγή κωδικού & συνέχιση',
    'viewResultsAction': 'Προβολή αποτελεσμάτων',
    'namingPatternEmpty': 'Εισαγάγετε μοτίβο ονόματος αρχείου εξόδου.',
    'namingPatternMissingPageToken':
        'Το μοτίβο πολλαπλών αρχείων πρέπει να περιλαμβάνει {page}.',
    'namingPatternMissingPartToken':
        'Το μοτίβο πολλαπλών τμημάτων πρέπει να περιλαμβάνει {part}.',
    'namingPatternInvalid': 'Μη έγκυρο μοτίβο ονόματος αρχείου.',
    'warnNonReductionOutput':
        'Το αρχείο εξόδου δεν είναι μικρότερο από το αρχικό.',
    'warnImageDownsampled':
        'Μία ή περισσότερες εικόνες ξεπέρασαν τα όρια pixel και προσαρμόστηκαν.',
    'warnMetadataPartialStrip':
        'Τα μεταδεδομένα αφαιρέθηκαν· οι ορατές σημειώσεις και το περιεχόμενο παραμένουν.',
    'warnTargetSizeNotReached':
        'Δεν επιτεύχθηκε το επιθυμητό μέγεθος αρχείου εντός των ορίων ποιότητας.',
    'warnCompressedLargerThanOriginal':
        'Το συμπιεσμένο αρχείο είναι μεγαλύτερο από το αρχικό. Μπορείτε να διατηρήσετε το αρχικό.',
    'warnNonReductionSkipped': 'Η έξοδος διατηρήθηκε χωρίς μείωση μεγέθους.',
    'warnGenericNotice': 'Η λειτουργία ολοκληρώθηκε με μια επισήμανση.',
    'errGenericFailure': 'Δεν ήταν δυνατή η ολοκλήρωση της λειτουργίας.',
    'errInvalidPasswordWhat': 'Λανθασμένος κωδικός.',
    'errInvalidPasswordCause':
        'Ο κωδικός που εισαγάγατε δεν αντιστοιχεί σε αυτό το PDF.',
    'errInvalidPasswordAction':
        'Ελέγξτε τον κωδικό και δοκιμάστε ξανά το ξεκλείδωμα.',
    'errOwnerPasswordRequiredWhat': 'Απαιτείται κωδικός κατόχου.',
    'errOwnerPasswordRequiredCause':
        'Οι περιορισμοί του εγγράφου απαγορεύουν αυτήν την ενέργεια μόνο με κωδικό χρήστη.',
    'errOwnerPasswordRequiredAction':
        'Εισαγάγετε τον κωδικό κατόχου του PDF για να εξουσιοδοτήσετε αυτή τη λειτουργία.',
    'errOwnerRoleUnverifiableWhat': 'Αδυναμία επαλήθευσης δικαιωμάτων κατόχου.',
    'errOwnerRoleUnverifiableCause':
        'Ο ελεγκτής ασφαλείας δεν μπόρεσε να διακρίνει πρόσβαση κατόχου από χρήστη.',
    'errOwnerRoleUnverifiableAction':
        'Δεν είναι δυνατή η ασφαλής συνέχιση χωρίς επαληθευμένη εξουσιοδότηση κατόχου.',
    'errUriAccessDeniedWhat': 'Απορρίφθηκε ή έληξε η πρόσβαση στο αρχείο.',
    'errUriAccessDeniedCause':
        'Η άδεια αποθήκευσης Android για το επιλεγμένο αρχείο δεν ισχύει πλέον.',
    'errUriAccessDeniedAction':
        'Επιλέξτε ξανά το αρχείο εισόδου και δοκιμάστε πάλι.',
    'errInvalidInputWhat': 'Μη έγκυρη είσοδος ή εύρος σελίδων.',
    'errInvalidInputCause':
        'Το αρχείο ενδέχεται να είναι κατεστραμμένο ή το εύρος σελίδων εκτός ορίων.',
    'errInvalidInputAction': 'Ελέγξτε το έγγραφο εισόδου και τις παραμέτρους.',
    'errInvalidInputWhatCause':
        'Το αρχείο ενδέχεται να είναι κατεστραμμένο ή το εύρος σελίδων εκτός ορίων.',
    'errInvalidInputWhatAction':
        'Ελέγξτε το έγγραφο εισόδου και τις παραμέτρους.',
    'errUnsupportedFeatureWhat': 'Μη υποστηριζόμενη δυνατότητα PDF.',
    'errUnsupportedFeatureCause':
        'Αυτό το αρχείο χρησιμοποιεί μη υποστηριζόμενο σχήμα κρυπτογράφησης ή μορφή.',
    'errUnsupportedFeatureAction':
        'Επιλέξτε τυπικό JPEG, PNG, WebP ή υποστηριζόμενο PDF.',
    'errUnsupportedSourceWhat': 'Μη υποστηριζόμενη πηγή αρχείου.',
    'errUnsupportedSourceCause':
        'Επιτρέπονται μόνο αρχεία από το Android Storage Access Framework (content://).',
    'errUnsupportedSourceAction':
        'Επιλέξτε το αρχείο μέσω του επιλογέα αρχείων συστήματος.',
    'errUnsupportedOperationWhat': 'Μη υποστηριζόμενη λειτουργία.',
    'errUnsupportedOperationCause':
        'Η επιλεγμένη λειτουργία δεν υποστηρίζεται για αυτήν την είσοδο.',
    'errUnsupportedOperationAction':
        'Επιλέξτε ένα υποστηριζόμενο εργαλείο PDF και δοκιμάστε ξανά.',
    'errBackgroundWorkerRequiredWhat': 'Απαιτείται εκτέλεση στο παρασκήνιο.',
    'errBackgroundWorkerRequiredCause':
        'Αυτή η λειτουργία πρέπει να εκτελεστεί μέσω της ουράς εργασιών παρασκηνίου.',
    'errBackgroundWorkerRequiredAction':
        'Ξεκινήστε τη λειτουργία από την οθόνη του εργαλείου.',
    'errDocumentSessionClosedWhat': 'Η συνεδρία προεπισκόπησης εγγράφου έληξε.',
    'errDocumentSessionClosedCause':
        'Η ενεργή συνεδρία PDF έκλεισε πριν ολοκληρωθεί το αίτημα.',
    'errDocumentSessionClosedAction':
        'Επιλέξτε ξανά το PDF για να ανοίξει νέα συνεδρία.',
    'errNoStagedArtifactsWhat': 'Δεν βρέθηκαν προσωρινά αρχεία εξόδου.',
    'errNoStagedArtifactsCause':
        'Τα προσωρινά αρχεία ενδέχεται να έληξαν ή να απορρίφθηκαν.',
    'errNoStagedArtifactsAction':
        'Εκτελέστε ξανά τη λειτουργία για να δημιουργηθεί η έξοδος.',
    'errMultiFileRequiresFolderUri': 'Απαιτείται επιλογή φακέλου.',
    'errMultiFileRequiresFolderUriCause':
        'Η αποθήκευση πολλαπλών αρχείων εξόδου απαιτεί επιλογή φακέλου προορισμού.',
    'errMultiFileRequiresFolderUriAction':
        'Επιλέξτε φάκελο προορισμού μέσω του επιλογέα φακέλων συστήματος.',
    'errInsufficientStorageWhat': 'Ανεπαρκής εσωτερικός χώρος αποθήκευσης.',
    'errInsufficientStorageCause':
        'Δεν υπάρχει αρκετός ελεύθερος χώρος για την προσωρινή αποθήκευση εξόδων.',
    'errInsufficientStorageAction':
        'Απελευθερώστε χώρο στη συσκευή ή καθαρίστε τα προσωρινά αρχεία στις Ρυθμίσεις.',
    'errOutOfMemoryWhat': 'Ανεπάρκεια μνήμης κατά την επεξεργασία.',
    'errOutOfMemoryCause':
        'Οι διαστάσεις σελίδας ή εικόνας ξεπέρασαν τη διαθέσιμη μνήμη.',
    'errOutOfMemoryAction':
        'Δοκιμάστε χαμηλότερη προεπιλογή ή επεξεργαστείτε λιγότερες σελίδες.',
    'errBackgroundRestrictedWhat': 'Η επεξεργασία στο παρασκήνιο διακόπηκε.',
    'errBackgroundRestrictedCause':
        'Το Android περιόρισε ή σταμάτησε την εργασία παρασκηνίου.',
    'errBackgroundRestrictedAction':
        'Συνεχίστε την εργασία από την αρχική οθόνη όταν είστε έτοιμοι.',
    'errJobCancelledWhat': 'Η εργασία ακυρώθηκε.',
    'errJobCancelledCause': 'Η λειτουργία ακυρώθηκε πριν ολοκληρωθεί.',
    'errJobCancelledAction': 'Ξεκινήστε μια νέα λειτουργία αν χρειάζεται.',
    'errJobDispatchWhat': 'Αποτυχία εκκίνησης εργασίας παρασκηνίου.',
    'errJobDispatchCause':
        'Η ουρά παρασκηνίου απέρριψε ή απέτυχε να ξεκινήσει την εργασία.',
    'errJobDispatchAction': 'Δοκιμάστε να εκτελέσετε ξανά τη λειτουργία.',
    'errSecurityBlockedWhat':
        'Η ενέργεια αποκλείστηκε από την πολιτική ασφαλείας PDF.',
    'errSecurityBlockedCause':
        'Τα δικαιώματα εγγράφου δεν επιτρέπουν αυτή τη λειτουργία με τον τρέχοντα έλεγχο ταυτότητας.',
    'errSecurityBlockedAction':
        'Ξεκλειδώστε με τον κωδικό κατόχου του PDF ή ελέγξτε τα δικαιώματα.',
    'errEmptyInputs': 'Δεν δόθηκαν αρχεία εισόδου.',
    'errEmptyInputsCause': 'Απαιτείται τουλάχιστον ένα έγκυρο αρχείο εισόδου.',
    'errEmptyInputsAction':
        'Επιλέξτε τα απαιτούμενα αρχεία εισόδου και δοκιμάστε ξανά.',
    'errMergeRequiresInputs': 'Απαιτούνται τουλάχιστον δύο PDF για συγχώνευση.',
    'errMergeRequiresInputsCause':
        'Η συγχώνευση απαιτεί δύο ή περισσότερα έγκυρα έγγραφα PDF.',
    'errMergeRequiresInputsAction':
        'Προσθέστε τουλάχιστον δύο αρχεία PDF πριν τη συγχώνευση.',
    'errMergeMixedEncryptionRequiresChoice':
        'Απαιτείται ρητή επιλογή προστασίας εξόδου.',
    'errMergeMixedEncryptionRequiresChoiceCause':
        'Ο συνδυασμός κρυπτογραφημένων και μη κρυπτογραφημένων PDF απαιτεί κωδικό κατόχου και ρητή επιλογή εξόδου.',
    'errMergeMixedEncryptionRequiresChoiceAction':
        'Εξουσιοδοτήστε όλες τις κρυπτογραφημένες εισόδους ως κάτοχος και επιλέξτε διατήρηση ή αφαίρεση κρυπτογράφησης.',
    'errUnsupportedEncryptionScheme': 'Μη υποστηριζόμενη κρυπτογράφηση PDF.',
    'errUnsupportedEncryptionSchemeCause':
        'Αυτό το PDF χρησιμοποιεί σχήμα κρυπτογράφησης που δεν υποστηρίζεται.',
    'errUnsupportedEncryptionSchemeAction':
        'Χρησιμοποιήστε PDF με τυπική κρυπτογράφηση RC4 ή AES.',
    'errDecryptPolicyRequiresEncryptedInput':
        'Απαιτείται κρυπτογραφημένη είσοδος για αποκρυπτογράφηση.',
    'errDecryptPolicyRequiresEncryptedInputCause':
        'Ζητήθηκε αποκρυπτογράφηση κατόχου για έγγραφο που δεν είναι κρυπτογραφημένο.',
    'errDecryptPolicyRequiresEncryptedInputAction':
        'Διατηρήστε την προεπιλεγμένη ρύθμιση προστασίας εξόδου και δοκιμάστε ξανά.',
    'errInvalidPageRange': 'Μη έγκυρο εύρος σελίδων.',
    'errInvalidPageRangeCause':
        'Μία ή περισσότερες επιλεγμένες σελίδες βρίσκονται εκτός του πλήθους σελίδων του εγγράφου.',
    'errInvalidPageRangeAction':
        'Εισαγάγετε έγκυρους αριθμούς σελίδων εντός των ορίων του εγγράφου.',
    'errInvalidSplitInterval': 'Μη έγκυρο διάστημα διαίρεσης.',
    'errInvalidSplitIntervalCause':
        'Το διάστημα πρέπει να είναι τουλάχιστον 1 και μικρότερο από το σύνολο σελίδων.',
    'errInvalidSplitIntervalAction':
        'Εισαγάγετε έγκυρο διάστημα σελίδων και δοκιμάστε ξανά.',
    'errSplitRequiresMultiplePages': 'Το PDF δεν μπορεί να διαιρεθεί.',
    'errSplitRequiresMultiplePagesCause':
        'Το επιλεγμένο PDF έχει μόνο μία σελίδα.',
    'errSplitRequiresMultiplePagesAction':
        'Επιλέξτε ένα PDF πολλαπλών σελίδων για διαίρεση.',
    'errOrganizeRequiresAtLeastOnePage':
        'Πρέπει να παραμείνει τουλάχιστον μία σελίδα.',
    'errOrganizeRequiresAtLeastOnePageCause':
        'Η οργάνωση PDF δεν επιτρέπει τη διαγραφή όλων των σελίδων.',
    'errOrganizeRequiresAtLeastOnePageAction':
        'Διατηρήστε τουλάχιστον μία σελίδα στη λίστα εξόδου.',
    'errOutputDirectoryUnavailable':
        'Ο προσωρινός φάκελος εξόδου δεν είναι διαθέσιμος.',
    'errOutputDirectoryUnavailableCause':
        'Δεν ήταν δυνατή η δημιουργία ή πρόσβαση στον φάκελο προσωρινής αποθήκευσης.',
    'errOutputDirectoryUnavailableAction':
        'Ελέγξτε τον διαθέσιμο χώρο και δοκιμάστε ξανά.',
    'errInvalidOutputFilename': 'Μη έγκυρο μοτίβο ονόματος αρχείου εξόδου.',
    'errInvalidOutputFilenameCause':
        'Το μοτίβο εξόδου είναι κενό, μη ασφαλές ή λείπουν απαιτούμενες παράμετροι.',
    'errInvalidOutputFilenameAction':
        'Δώστε ένα ασφαλές μοτίβο ονόματος που περιλαμβάνει {page} ή {part} όπου απαιτείται.',
    'errInvalidCustomDpi': 'Μη έγκυρη προσαρμοσμένη ανάλυση DPI.',
    'errInvalidCustomDpiCause':
        'Η προσαρμοσμένη τιμή DPI πρέπει να είναι από 72 έως 600.',
    'errInvalidCustomDpiAction': 'Εισαγάγετε τιμή DPI από 72 έως 600.',
    'errInvalidCustomQuality': 'Μη έγκυρη προσαρμοσμένη ποιότητα.',
    'errInvalidCustomQualityCause':
        'Η προσαρμοσμένη ποιότητα πρέπει να είναι από 10 έως 100.',
    'errInvalidCustomQualityAction':
        'Εισαγάγετε τιμή ποιότητας από 10 έως 100.',
    'errUnsupportedImageFormatWhat': 'Μη υποστηριζόμενη μορφή εικόνας.',
    'errUnsupportedImageFormatCause':
        'Υποστηρίζονται μόνο εικόνες JPEG, PNG και WebP (όχι TIFF ή BMP).',
    'errUnsupportedImageFormatAction':
        'Αφαιρέστε τα μη υποστηριζόμενα αρχεία και επιλέξτε JPEG, PNG ή WebP.',
    'errImagePixelLimitWhat': 'Η εικόνα υπερβαίνει τα όρια pixel.',
    'errImagePixelLimitCause':
        'Η εικόνα ξεπερνά το όριο ασφαλείας των 8.192 px ανά πλευρά ή 50 MP.',
    'errImagePixelLimitAction':
        'Επιλέξτε μικρότερη εικόνα ή αλλάξτε το μέγεθός της πριν την εισαγωγή.',
    'errCompressFailedWhat': 'Αποτυχία συμπίεσης.',
    'errCompressFailedCause':
        'Δεν ήταν δυνατή η επανακωδικοποίηση του PDF με τις επιλεγμένες ρυθμίσεις.',
    'errCompressFailedAction':
        'Δοκιμάστε τη λειτουργία Χωρίς απώλειες ή διαφορετική προεπιλογή ποιότητας.',
    'errInternalWhat': 'Απρόσμενο σφάλμα επεξεργασίας.',
    'errInternalCause': 'Ένα εσωτερικό σφάλμα εμπόδισε την ολοκλήρωση.',
    'errInternalAction': 'Δοκιμάστε ξανά ή ελέγξτε το αρχείο PDF.',
    'isolatedRenderBindFailed': 'Αδυναμία εκκίνησης απομονωμένου renderer PDF.',
    'isolatedRenderBindFailedCause':
        'Δεν ήταν δυνατή η σύνδεση με την απομονωμένη υπηρεσία απόδοσης.',
    'isolatedRenderBindFailedAction':
        'Επαναλάβετε τη λειτουργία ή επανεκκινήστε την εφαρμογή.',
    'isolatedRenderBindTimeout':
        'Έληξε το χρονικό όριο εκκίνησης του renderer PDF.',
    'isolatedRenderBindTimeoutCause':
        'Η απομονωμένη υπηρεσία απόδοσης καθυστέρησε να ανταποκριθεί.',
    'isolatedRenderBindTimeoutAction':
        'Δοκιμάστε ξανά όταν η συσκευή δεν είναι επιβαρυμένη.',
    'isolatedRenderServiceDisconnected':
        'Ο απομονωμένος renderer PDF σταμάτησε απρόσμενα.',
    'isolatedRenderServiceDisconnectedCause':
        'Η απομονωμένη διεργασία απόδοσης αποσυνδέθηκε κατά την επεξεργασία.',
    'isolatedRenderServiceDisconnectedAction':
        'Επαναλάβετε τη λειτουργία ή επιλέξτε χαμηλότερη προεπιλογή.',
    'isolatedRenderInvalidInputFile': 'Μη αναγνώσιμο αρχείο εισόδου PDF.',
    'isolatedRenderInvalidInputFileCause':
        'Δεν ήταν δυνατό το άνοιγμα του προσωρινού PDF για απόδοση.',
    'isolatedRenderInvalidInputFileAction':
        'Επιλέξτε ξανά το αρχείο PDF και δοκιμάστε πάλι.',
    'isolatedRenderInvalidPageIndex': 'Μη έγκυρος δείκτης σελίδας.',
    'isolatedRenderInvalidPageIndexCause':
        'Η ζητούμενη σελίδα είναι εκτός των ορίων του εγγράφου.',
    'isolatedRenderInvalidPageIndexAction':
        'Επαναφορτώστε το έγγραφο και δοκιμάστε ξανά.',
    'isolatedRenderInvalidMaxEdge': 'Μη έγκυρο μέγεθος μικρογραφίας.',
    'isolatedRenderInvalidMaxEdgeCause':
        'Η ζητούμενη ανάλυση μικρογραφίας είναι εκτός επιτρεπτών ορίων.',
    'isolatedRenderInvalidMaxEdgeAction':
        'Επαναλάβετε τη φόρτωση της προεπισκόπησης.',
    'isolatedRenderInvalidCustomDpi': 'Μη έγκυρη προσαρμοσμένη ανάλυση DPI.',
    'isolatedRenderInvalidCustomDpiCause':
        'Η προσαρμοσμένη τιμή DPI πρέπει να είναι από 72 έως 600.',
    'isolatedRenderInvalidCustomDpiAction':
        'Εισαγάγετε τιμή DPI από 72 έως 600.',
    'isolatedRenderInvalidCustomQuality': 'Μη έγκυρη προσαρμοσμένη ποιότητα.',
    'isolatedRenderInvalidCustomQualityCause':
        'Η προσαρμοσμένη ποιότητα πρέπει να είναι από 10 έως 100.',
    'isolatedRenderInvalidCustomQualityAction':
        'Εισαγάγετε τιμή ποιότητας από 10 έως 100.',
    'isolatedRenderPageFailed': 'Αποτυχία απόδοσης σελίδας PDF.',
    'isolatedRenderPageFailedCause':
        'Μια σελίδα PDF δεν μπόρεσε να αποκωδικοποιηθεί ή να κωδικοποιηθεί.',
    'isolatedRenderPageFailedAction':
        'Ελέγξτε αν το PDF είναι έγκυρο ή δοκιμάστε χαμηλότερη προεπιλογή DPI.',
    'isolatedRenderInvalidOrEmptyPdf': 'Κενό ή μη έγκυρο έγγραφο PDF.',
    'isolatedRenderInvalidOrEmptyPdfCause':
        'Το PDF δεν έχει σελίδες ή δεν μπορεί να αναλυθεί.',
    'isolatedRenderInvalidOrEmptyPdfAction':
        'Επιβεβαιώστε ότι το αρχείο είναι έγκυρο και μη κενό PDF.',
    'isolatedRenderPathContainmentViolation':
        'Απορρίφθηκε μη ασφαλής διαδρομή εξόδου.',
    'isolatedRenderPathContainmentViolationCause':
        'Ένα όνομα αρχείου εξόδου επιλύθηκε εκτός του προστατευμένου φακέλου.',
    'isolatedRenderPathContainmentViolationAction':
        'Προσαρμόστε το μοτίβο ονόματος αρχείου εξόδου και δοκιμάστε ξανά.',
    'closeAction': 'Κλείσιμο',
    'ownerUnlockAction': 'Ξεκλείδωμα κατόχου',
    'pageCountLabelOne': '1 σελίδα',
    'pageCountLabel': '{count} σελίδες',
    'encryptedStatusLabel': 'Κρυπτογραφημένο ({role})',
    'authRoleOwnerLabel': 'κάτοχος',
    'authRoleUserLabel': 'χρήστης',
    'authRoleNoneLabel': 'κλειδωμένο',
    'authRoleUnencryptedLabel': 'μη κρυπτογραφημένο',
    'authRoleUnknownLabel': 'άγνωστο',
    'selectPdfFileAction': 'Επιλογή αρχείου PDF',
    'changePdfFileAction': 'Αλλαγή αρχείου PDF',
    'outputFilenamePatternLabel': 'Μοτίβο ονόματος αρχείου εξόδου',
    'outputNamingPatternLabel': 'Μοτίβο ονομασίας εξόδου',
    'outputFilenamePatternTitleCaseLabel': 'Μοτίβο ονόματος αρχείου εξόδου',
    'packagingZipLabel': 'Αρχείο ZIP',
    'packagingSafFolderLabel': 'Φάκελος (δέντρο SAF)',
    'packagingSafShortLabel': 'Φάκελος SAF',
    'processingLabel': 'Επεξεργασία...',
    'inspectPdfFailedError': 'Αδυναμία ελέγχου του επιλεγμένου PDF.',
    'loadPdfFailedError': 'Αποτυχία φόρτωσης του επιλεγμένου PDF.',
    'readPdfFailedError': 'Δεν ήταν δυνατή η ανάγνωση του επιλεγμένου PDF.',
    'orderTileSemanticLabel': '{title}, στοιχείο {position} από {total}',
    'authPasswordEmptyError': 'Εισαγάγετε κωδικό για να συνεχίσετε.',
    'authOwnerTitle': 'Απαιτείται κωδικός κατόχου',
    'authDocumentTitle': 'Ξεκλείδωμα κρυπτογραφημένου PDF',
    'authOwnerSubtitle':
        'Αυτό το PDF περιορίζει την επιλεγμένη ενέργεια. Εισαγάγετε τον κωδικό κατόχου για εξουσιοδότηση.',
    'authDocumentSubtitle':
        'Εισαγάγετε τον κωδικό για άνοιγμα και έλεγχο του εγγράφου.',
    'showPasswordTooltip': 'Εμφάνιση κωδικού',
    'hidePasswordTooltip': 'Απόκρυψη κωδικού',
    'settingsStatsError': 'Αδυναμία ανάγνωσης στατιστικών προσωρινού χώρου.',
    'settingsClearedStagingMessage':
        'Καθαρίστηκαν {size} προσωρινών αρχείων εξόδου.',
    'settingsClearError':
        'Δεν ήταν δυνατός ο καθαρισμός των προσωρινών αρχείων εξόδου.',
    'settingsThirdPartyNoticesTitle': 'Ειδοποιήσεις & Άδειες Τρίτων',
    'settingsNoticePdfium':
        'PDFium (BSD-3-Clause) με στοιχεία FreeType (FTL), IJG JPEG και ICU.',
    'settingsNoticePdfbox': 'Apache PDFBox-Android (Άδεια Apache 2.0).',
    'settingsNoticeRust':
        'Βιβλιοθήκες επεξεργασίας PDF σε Rust (MIT / Apache-2.0).',
    'settingsNoticeFlutter': 'SDKs Flutter & Dart (BSD-3-Clause).',
    'settingsAllLicensesAction': 'Όλες οι άδειες',
    'settingsOfflineBadgeTitle': '100% Ιδιωτικότητα εκτός σύνδεσης',
    'settingsOfflineBadgeBody':
        'Χωρίς άδεια διαδικτύου, χωρίς μεταφορτώσεις στο cloud, χωρίς διαφημίσεις και χωρίς αναλυτικά στοιχεία. Τα αρχεία παραμένουν στη συσκευή σας.',
    'settingsRetentionTitle': 'Διατήρηση προσωρινών εξόδων',
    'settingsRetentionRuleStandard':
        '• Οι ολοκληρωμένες μη αποθηκευμένες έξοδοι από μη κρυπτογραφημένα ή κρυπτογραφημένα PDF διατηρούνται για {hours} ώρες και έπειτα διαγράφονται αυτόματα.',
    'settingsRetentionRulePurgeOnExit':
        '• Οι μη κρυπτογραφημένες έξοδοι που προέρχονται από κρυπτογραφημένα PDF (όπως εικόνες ή αντίγραφα αποκρυπτογραφημένα από τον κάτοχο) διαγράφονται μόλις λήξει η συνεδρία.',
    'settingsRetentionRuleProtected':
        '• Οι ενεργές, σε αναμονή και διακοπείσες εργασίες προστατεύονται κατά τον χειροκίνητο καθαρισμό.',
    'settingsStagedOutputsTitle': 'Προσωρινά αρχεία εξόδου',
    'settingsCalculating': 'Υπολογισμός...',
    'settingsRefreshStatsTooltip': 'Ανανέωση στατιστικών χώρου',
    'settingsClearing': 'Καθαρισμός...',
    'settingsClearTempOutputsAction': 'Καθαρισμός προσωρινών εξόδων',
    'settingsLicensesTitle': 'Άδειες Ανοικτού Κώδικα & Ειδοποιήσεις',
    'settingsLicensesSubtitle': 'PDFium, PDFBox-Android, Rust, Flutter',
    'jobStartedAnnouncement': 'Ξεκίνησε: {title}.',
    'jobCompletedAnnouncement': 'Ολοκληρώθηκε: {title}.',
    'jobFailedAnnouncement': 'Απέτυχε: {title}.',
    'jobCancelledAnnouncement': 'Ακυρώθηκε: {title}.',
    'jobInterruptedAnnouncement': 'Διακόπηκε: {title}.',
    'jobStatusTitle': 'Κατάσταση εργασίας',
    'jobNotInQueueMessage':
        'Η εργασία δεν βρίσκεται πλέον στην ουρά συνεδρίας.',
    'progressElapsedLabel': 'Διάρκεια: {duration}',
    'progressEtaLabel': 'Υπολειπόμενος χρόνος: {duration}',
    'progressEtaEstimatedLabel': '~Υπολειπόμενος χρόνος: {duration}',
    'progressSpeedLabel': 'Ταχύτητα: {speed} {unit}/δ',
    'failureNextStepLabel': 'Επόμενο βήμα: {action}',
    'resultsNoViewerError':
        'Καμία εγκατεστημένη εφαρμογή δεν μπόρεσε να ανοίξει αυτό το αρχείο.',
    'resultsOpenError': 'Αδυναμία ανοίγματος του προσωρινού αρχείου εξόδου.',
    'resultsShareLaunchError':
        'Δεν ήταν δυνατή η εκκίνηση του μενού κοινοποίησης.',
    'resultsShareError': 'Αδυναμία κοινοποίησης του προσωρινού αρχείου εξόδου.',
    'resultsSavedSuccess': 'Αποθηκεύτηκε στον επιλεγμένο προορισμό.',
    'resultsSaveError': 'Αποτυχία αποθήκευσης στον επιλεγμένο προορισμό.',
    'resultsDiscardError': 'Δεν ήταν δυνατή η απόρριψη των προσωρινών αρχείων.',
    'resultsUnavailableMessage':
        'Δεν υπάρχει διαθέσιμη ολοκληρωμένη έξοδος για αυτή την εργασία.',
    'resultsNoticesTitle': 'Επισημάνσεις',
    'resultsOutputFilesTitle': 'Αρχεία εξόδου ({count})',
    'resultsRetentionSaved':
        'Αποθηκεύτηκε στην επιλεγμένη τοποθεσία αποθήκευσης.',
    'resultsRetentionPurgeOnExit':
        'Διατήρηση μόνο για τη συνεδρία: το μη κρυπτογραφημένο παράγωγο ενός κρυπτογραφημένου PDF θα διαγραφεί μόλις κλείσει η εφαρμογή.',
    'resultsRetentionTemporary':
        'Προσωρινή αποθήκευση: η μη αποθηκευμένη έξοδος διατηρείται για 24 ώρες και έπειτα διαγράφεται αυτόματα.',
    'resultsCompletedAndSaved': 'Ολοκληρώθηκε & Αποθηκεύτηκε',
    'resultsReadyToSave': 'Έτοιμο για άνοιγμα, κοινοποίηση ή αποθήκευση',
    'resultsDurationEngineSummary': 'Διάρκεια: {duration} • Μηχανή: {engine}',
    'resultsSizeComparisonTitle': 'Σύγκριση μεγέθους',
    'resultsOriginalSize': 'Αρχικό: {size}',
    'resultsOutputSize': 'Έξοδος: {size}',
    'resultsSavedPercent': 'Εξοικονόμηση: {percent}%',
    'resultsNonReductionNotice':
        'Χωρίς μείωση μεγέθους: η έξοδος έχει ίδιο ή μεγαλύτερο μέγεθος από το αρχικό (π.χ. ήδη συμπιεσμένο ή λειτουργία Χωρίς απώλειες). Μπορείτε να διατηρήσετε το αρχικό αρχείο αντί να αποθηκεύσετε.',
    'resultsMetadataRemovedVerified':
        'Τα υποστηριζόμενα μεταδεδομένα αφαιρέθηκαν (επαληθευμένο)',
    'resultsMetadataRemovalRequested': 'Ζητήθηκε αφαίρεση μεταδεδομένων',
    'resultsMetadataPreservedFirstInput':
        'Διατήρηση μεταδεδομένων από το πρώτο αρχείο PDF εισόδου',
    'resultsMetadataPreserved': 'Διατήρηση μεταδεδομένων',
    'resultsMetadataRemovedDetail':
        'Αφαιρέθηκαν Info, XMP, PieceInfo, μικρογραφίες και EXIF/GPS εικόνων μέσω πλήρους επανεγγραφής. Το ορατό κείμενο και οι σημειώσεις δεν διαγράφονται.',
    'resultsMetadataPreservedDetail':
        'Οι ιδιότητες Document Info και XMP διατηρήθηκαν σύμφωνα με την επιλογή σας.',
    'artifactPdfEncrypted': 'Κρυπτογραφημένο PDF',
    'artifactUnencrypted': 'Μη κρυπτογραφημένο',
    'metadataPolicyTitle': 'Πολιτική μεταδεδομένων',
    'preserveMetadataLabel': 'Διατήρηση μεταδεδομένων',
    'removeMetadataLabel': 'Αφαίρεση μεταδεδομένων',
    'metadataMergePreserveNote':
        'Η διατήρηση κατά τη συγχώνευση κληρονομεί τα Document Info και XMP από το πρώτο PDF της λίστας.',
    'metadataRemoveDetailNote':
        'Εκτελεί πλήρη μη αυξητική επανεγγραφή αφαιρώντας Info, XMP, PieceInfo και μικρογραφίες. Το ορατό κείμενο και οι σημειώσεις δεν διαγράφονται.',
    'outputProtectionTitle': 'Προστασία εξόδου',
    'removeEncryptionOnOutputLabel': 'Αφαίρεση κρυπτογράφησης στην έξοδο',
    'outputDecryptEnabledSubtitle':
        'Εξουσιοδότηση κατόχου: η έξοδος θα αποθηκευτεί χωρίς κρυπτογράφηση (διατήρηση μόνο για τη συνεδρία αν δεν αποθηκευτεί).',
    'outputPreserveSourceSubtitle':
        'Προεπιλογή: διατηρεί την αρχική κρυπτογράφηση και τα δικαιώματα /P.',
    'outputProtectionPreservedNote':
        'Η αρχική κρυπτογράφηση και οι περιορισμοί PDF θα διατηρηθούν στην έξοδο.',
    'mixedEncryptionBlockedMessage':
        'Εντοπίστηκε μικτή κρυπτογράφηση: ο συνδυασμός κρυπτογραφημένων και μη κρυπτογραφημένων (ή διαφορετικά κρυπτογραφημένων) PDF απαιτεί έλεγχο ταυτότητας κατόχου σε κάθε κρυπτογραφημένη είσοδο.',
    'mixedEncryptionPromptMessage':
        'Εντοπίστηκε μικτή κρυπτογράφηση. Επιλέξτε πώς θα προστατεύεται το συγχωνευμένο PDF:',
    'mixedPreservePrimaryLabel': 'Διατήρηση κύριας κρυπτογράφησης',
    'mixedOutputUnencryptedLabel': 'Έξοδος μη κρυπτογραφημένου PDF',
    'mergeLoadFailedError':
        'Αποτυχία φόρτωσης ενός ή περισσότερων επιλεγμένων PDF.',
    'mergeEnqueueFailedError':
        'Αποτυχία προσθήκης της εργασίας συγχώνευσης στην ουρά.',
    'mergeAddPdfsAction': 'Προσθήκη αρχείων PDF',
    'mergeEmptyPrompt':
        'Επιλέξτε τουλάχιστον 2 αρχεία PDF για να τα συνδυάσετε.',
    'mergeAdvancedSelectionTitle': 'Προχωρημένη επιλογή ανά σελίδα',
    'mergeAdvancedSelectionSubtitle':
        'Επιλέξτε συγκεκριμένα εύρη σελίδων από κάθε PDF πριν τη συγχώνευση.',
    'mergeNeedOneMorePrompt':
        'Προσθέστε τουλάχιστον ένα ακόμη PDF για συγχώνευση.',
    'mergeNamingHelper': 'Υποστηρίζει {name} από το πρώτο PDF',
    'mergeSubmitAction': 'Συγχώνευση PDF',
    'mergePagesFieldLabel': 'Σελίδες (1–{max})',
    'mergePagesFieldHint': 'π.χ. 1-3, 5',
    'mergePagesInvalidError': 'Εισαγάγετε έγκυρα εύρη σελίδων.',
    'mergeUnlockEncryptedBanner':
        'Ξεκλειδώστε τα παραπάνω κρυπτογραφημένα PDF πριν τη συγχώνευση.',
    'mergeOwnerRequiredBanner':
        'Απαιτείται κωδικός κατόχου ή ρητή επιλογή προστασίας μικτής κρυπτογράφησης πριν τη συγχώνευση.',
    'mergeOwnerUnverifiableBanner':
        'Δεν ήταν δυνατή η επαλήθευση δικαιωμάτων κατόχου για ένα ή περισσότερα PDF.',
    'mergeSecurityBlockedBanner':
        'Η πολιτική ασφαλείας εμποδίζει τη συγχώνευση με τον τρέχοντα έλεγχο ταυτότητας.',
    'splitInspectFailedError': 'Αποτυχία ελέγχου του επιλεγμένου PDF.',
    'splitEnqueueFailedError':
        'Αποτυχία προσθήκης της εργασίας διαίρεσης στην ουρά.',
    'splitSinglePageError':
        'Αυτό το PDF έχει μόνο 1 σελίδα και δεν μπορεί να διαιρεθεί σε πολλαπλά μέρη.',
    'splitMethodTitle': 'Μέθοδος διαίρεσης',
    'splitMethodRanges': 'Εύρη σελίδων',
    'splitMethodSingle': 'Μεμονωμένες σελίδες',
    'splitMethodEveryN': 'Κάθε N σελίδες',
    'splitRangesFieldLabel': 'Εύρη σελίδων (από 1)',
    'splitRangesFieldHint': 'π.χ. 1-3, 4-6',
    'splitRangesInvalidError':
        'Εισαγάγετε έγκυρα εύρη σελίδων διαχωρισμένα με κόμμα.',
    'splitIntervalFieldLabel': 'Σελίδες ανά τμήμα',
    'splitIntervalInvalidError': 'Εισαγάγετε διάστημα από 1 έως {max}.',
    'splitPackagingTitle': 'Συσκευασία πολλαπλών αρχείων εξόδου',
    'splitNamingHelperSingle': 'Πρέπει να περιλαμβάνει {page} ή {part}',
    'splitNamingHelperPart': 'Πρέπει να περιλαμβάνει {part}',
    'organizeLastPageError':
        'Δεν είναι δυνατή η διαγραφή της τελευταίας σελίδας. Απαιτείται τουλάχιστον 1 σελίδα.',
    'organizeEnqueueFailedError':
        'Αποτυχία προσθήκης της εργασίας οργάνωσης στην ουρά.',
    'organizeOutputPagesCountOne': '1 σελίδα εξόδου',
    'organizeOutputPagesCount': '{count} σελίδες εξόδου',
    'organizeExtractOnlyTitle': 'Λειτουργία εξαγωγής σελίδων',
    'organizeExtractOnlySubtitle':
        'Απαιτεί δικαίωμα αντιγραφής/εξαγωγής ή εξουσιοδότηση κατόχου.',
    'organizeNamingHelper': 'Υποστηρίζει {name}',
    'organizeApplyAction': 'Εφαρμογή αλλαγών σελίδων',
    'organizePageSemanticLabel':
        'Σελίδα {page}, θέση {position} από {total}, περιστροφή {rotation} μοίρες',
    'organizePageTitle': 'Σελίδα {page}',
    'organizePageSubtitle':
        'Θέση {position} από {total} • Περιστροφή {rotation}°',
    'organizeRotateCcwTooltip': 'Περιστροφή 90° αριστερόστροφα',
    'organizeRotateCwTooltip': 'Περιστροφή 90° δεξιόστροφα',
    'organizeDuplicateTooltip': 'Αντιγραφή σελίδας',
    'organizeDeleteDisabledTooltip':
        'Διαγραφή σελίδας (απαιτείται τουλάχιστον 1 σελίδα)',
    'organizeDeleteTooltip': 'Διαγραφή σελίδας',
    'organizePageBadge': 'Σ{page}',
    'dpiRangeError': 'Εισαγάγετε DPI μεταξύ {min} και {max}.',
    'qualityRangeError': 'Εισαγάγετε ποιότητα μεταξύ {min} και {max}.',
    'presetLow': 'Χαμηλή',
    'presetMedium': 'Μεσαία',
    'presetHigh': 'Υψηλή',
    'presetCustom': 'Προσαρμοσμένη',
    'presetLowDetails': 'Χαμηλή (96 DPI / Q60)',
    'presetMediumDetails': 'Μεσαία (150 DPI / Q80)',
    'presetHighDetails': 'Υψηλή (300 DPI / Q92)',
    'dpiFieldLabel': 'DPI ({min}–{max})',
    'qualityFieldLabel': 'Ποιότητα ({min}–{max})',
    'toolMetadataRemoveDefaultLabel': 'Αφαίρεση μεταδεδομένων',
    'toolMetadataPreserveDefaultLabel': 'Διατήρηση μεταδεδομένων',
    'imagesReadFailedError':
        'Δεν ήταν δυνατή η ανάγνωση των επιλεγμένων εικόνων.',
    'imagesEnqueueSuccess':
        'Η εργασία Εικόνες σε PDF προστέθηκε στην ουρά ({jobId}).',
    'imagesEnqueueError':
        'Αποτυχία προσθήκης της εργασίας Εικόνες σε PDF στην ουρά.',
    'qualityPresetTitle': 'Προεπιλογή ποιότητας',
    'imagesMetadataTitle': 'Πολιτική μεταδεδομένων εικόνας',
    'imagesMetadataRemoveExifLabel': 'Αφαίρεση EXIF / GPS (Προεπιλογή)',
    'imagesMetadataRemoveHelper':
        'Οι ετικέτες EXIF και GPS κάμερας αφαιρούνται από τις ενσωματωμένες εικόνες. Το ορατό περιεχόμενο pixel δεν αλλάζει.',
    'imagesMetadataPreserveHelper':
        'Τα υποστηριζόμενα πεδία μεταδεδομένων διατηρούνται όπου το επιτρέπει η κωδικοποίηση.',
    'queueingLabel': 'Προσθήκη στην ουρά...',
    'createPdfAction': 'Δημιουργία PDF',
    'selectImagesAction': 'Επιλογή εικόνων',
    'addMoreImagesAction': 'Προσθήκη περισσότερων εικόνων',
    'imagesSelectedCount': '{count} επιλεγμένες (JPEG, PNG, WebP)',
    'imagesEmptyPrompt':
        'Επιλέξτε εικόνες JPEG, PNG ή WebP. Τα νέα αρχεία ταξινομούνται με φυσική σειρά (π.χ. img2 πριν από img10).',
    'imagesFitImageDisclosure':
        'Κλιμάκωση Fit Image: οι σελίδες προσαρμόζονται στην αναλογία κάθε εικόνας στα 150 DPI (με όριο έως 14.400 pt), κανονικοποιούν τον προσανατολισμό EXIF (1–8), συνθέτουν τη διαφάνεια PNG/WebP σε λευκό φόντο και επιβάλλουν όριο 8.192 px / 50 MP.',
    'pdfToImagesEncryptedNotice':
        'Ειδοποίηση κρυπτογραφημένου PDF: Οι εξαγόμενες εικόνες είναι μη κρυπτογραφημένα παράγωγα και διαγράφονται αυτόματα από τον προσωρινό χώρο όταν λήξει η συνεδρία σας (ADR-004).',
    'pdfToImagesPatternHelper': 'Υποστηρίζει {name} και απαιτεί {page}.',
    'pdfToImagesMetadataTitle': 'Μεταδεδομένα εικόνων εξόδου',
    'pdfToImagesEnqueueSuccess':
        'Η εργασία PDF σε Εικόνες προστέθηκε στην ουρά ({jobId}).',
    'pdfToImagesEnqueueError':
        'Αποτυχία προσθήκης της εργασίας PDF σε Εικόνες στην ουρά.',
    'convertToImagesAction': 'Μετατροπή σε εικόνες',
    'outputFormatTitle': 'Μορφή εξόδου',
    'multiImagePackagingTitle': 'Συσκευασία πολλαπλών εικόνων',
    'toolAuthUnlockedSummary': 'Ξεκλειδώθηκε ({role}) — {pages} σελίδες.',
    'toolAuthReadySummary': 'Έτοιμο — {pages} σελίδες.',
    'toolSecurityInvalidPassword':
        'Απαιτείται κωδικός ή ο κωδικός είναι λανθασμένος. Εισαγάγετε τον κωδικό για ξεκλείδωμα.',
    'toolSecurityOwnerExtract':
        'Η εξαγωγή εικόνων είναι περιορισμένη. Εισαγάγετε τον κωδικό κατόχου για να συνεχίσετε.',
    'toolSecurityOwnerCompress':
        'Η συμπίεση απαιτεί εξουσιοδότηση κατόχου για αυτό το περιορισμένο PDF. Εισαγάγετε τον κωδικό κατόχου.',
    'toolSecurityOwnerUnverifiable':
        'Αδυναμία επαλήθευσης δικαιωμάτων κατόχου για αυτό το PDF (ασφαλής αποκλεισμός).',
    'toolSecurityUnsupportedScheme':
        'Μη υποστηριζόμενο σχήμα κρυπτογράφησης PDF.',
    'toolSecurityGenericExtractBlocked':
        'Δεν είναι δυνατή η εξαγωγή του PDF λόγω περιορισμών ασφαλείας ή πρόσβασης.',
    'toolSecurityGenericCompressBlocked':
        'Δεν είναι δυνατή η συμπίεση του PDF λόγω περιορισμών ασφαλείας ή πρόσβασης.',
    'compressInvalidTargetSizeError':
        'Εισαγάγετε θετικό μέγεθος σε MB (π.χ. 2,5 ή 2.5).',
    'compressTargetSizeTooSmallError': 'Το επιθυμητό μέγεθος είναι πολύ μικρό.',
    'compressEnqueueSuccess':
        'Η εργασία Συμπίεση PDF προστέθηκε στην ουρά ({jobId}).',
    'compressEnqueueError':
        'Αποτυχία προσθήκης της εργασίας Συμπίεση PDF στην ουρά.',
    'compressPresetTitle': 'Προεπιλογή συμπίεσης',
    'compressMetadataTitle': 'Πολιτική μεταδεδομένων PDF',
    'compressMetadataRemoveHelper':
        'Εκτελεί πλήρη μη αυξητική επανεγγραφή αφαιρώντας /Info, XMP, /PieceInfo και /Thumb. Το ορατό περιεχόμενο και οι σημειώσεις δεν διαγράφονται.',
    'compressMetadataPreserveHelper':
        'Διατηρεί τα μεταδεδομένα /Info και XMP του εγγράφου.',
    'compressModeTitle': 'Λειτουργία συμπίεσης',
    'compressModeLossy': 'Με απώλειες',
    'compressModeLossless': 'Χωρίς απώλειες',
    'compressTargetSizeLabel': 'Επιθυμητό μέγεθος αρχείου (MB, προαιρετικό)',
    'compressTargetSizeHint': 'π.χ. 2,5 ή 2.5',
    'compressLosslessDisabledNotice':
        'Το επιθυμητό μέγεθος αρχείου απενεργοποιείται στη λειτουργία Χωρίς απώλειες επειδή οι ενσωματωμένες εικόνες δεν επανασυμπιέζονται ποτέ (SSIM = 1,00).',
    'compressOwnerDecryptTitle':
        'Αφαίρεση κρυπτογράφησης από την έξοδο (εξουσιοδότηση κατόχου)',
    'compressOwnerDecryptEnabledSubtitle':
        'Το PDF εξόδου θα είναι χωρίς κρυπτογράφηση.',
    'compressEncryptedPurgeNotice':
        'Ειδοποίηση κρυπτογραφημένου PDF: Η αποκρυπτογραφημένη έξοδος που προέρχεται από κρυπτογραφημένο PDF διαγράφεται αυτόματα όταν λήξει η συνεδρία σας (ADR-004).',
  };
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) =>
      locale.languageCode == 'en' || locale.languageCode == 'el';

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(
      AppLocalizations.forLocale(locale),
    );
  }

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}
