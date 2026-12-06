import 'package:offline_pdf_toolbox/src/domain/models/operation_models.dart';

/// Path-traversal, BiDi-override, Zip-Slip, and custom pattern validator
/// (Section 4, ADR-004, ADR-005).
abstract final class NamingPolicy {
  static const int maxSegmentLength = 120;

  static final RegExp _controlAndBidiRegex = RegExp(
    r'[\x00-\x1F\x7F\u200E\u200F\u202A-\u202E\u2066-\u2069]',
  );

  /// Sanitizes untrusted `{name}`, `{part}`, or SAF `DISPLAY_NAME` segments.
  static String sanitizeSegment(
    String raw, {
    String fallback = 'document',
  }) {
    var cleaned = raw.replaceAll(_controlAndBidiRegex, '');
    cleaned = cleaned.replaceAll('/', '_').replaceAll(r'\', '_');
    // Collapse any traversal segments (`..`).
    while (cleaned.contains('..')) {
      cleaned = cleaned.replaceAll('..', '_');
    }
    cleaned = cleaned.trim();
    // Strip leading dots so hidden files or `.` / `..` cannot sneak through.
    cleaned = cleaned.replaceFirst(RegExp(r'^\.+'), '');
    if (cleaned.isEmpty) {
      return fallback;
    }
    if (cleaned.length > maxSegmentLength) {
      cleaned = cleaned.substring(0, maxSegmentLength).trim();
    }
    return cleaned.isEmpty ? fallback : cleaned;
  }

  /// Validates that a custom multi-file naming pattern includes the required
  /// `{page}` or `{part}` placeholder (ADR-005).
  static String? validateCustomPattern({
    required OperationType operationType,
    required String pattern,
    SplitMethod? splitMethod,
  }) {
    final trimmed = pattern.trim();
    if (trimmed.isEmpty) {
      return 'namingPatternEmpty';
    }
    if (operationType == OperationType.pdfToImages &&
        !trimmed.contains('{page}')) {
      return 'namingPatternMissingPageToken';
    }
    if (operationType == OperationType.split) {
      if (splitMethod == SplitMethod.singlePages &&
          !trimmed.contains('{page}') &&
          !trimmed.contains('{part}')) {
        return 'namingPatternMissingPageToken';
      }
      if ((splitMethod == SplitMethod.byPageRanges ||
              splitMethod == SplitMethod.everyNPages) &&
          !trimmed.contains('{part}')) {
        return 'namingPatternMissingPartToken';
      }
    }
    return null;
  }

  /// Renders a deterministic filename with zero-padded indices and `_1`/`_2`
  /// collision deduplication against [existingFilenames].
  static String renderUniqueFilename({
    required String pattern,
    required String baseName,
    required String extensionWithDot,
    int? pageNumber1Based,
    int? partNumber1Based,
    int padWidth = 3,
    Set<String> existingFilenames = const {},
  }) {
    final safeBase = sanitizeSegment(baseName);
    final paddedPage = (pageNumber1Based ?? 1).toString().padLeft(padWidth, '0');
    final paddedPart = (partNumber1Based ?? 1).toString().padLeft(padWidth, '0');

    var stem = pattern
        .replaceAll('{name}', safeBase)
        .replaceAll('{page}', paddedPage)
        .replaceAll('{part}', paddedPart);
    stem = sanitizeSegment(stem);

    final ext = extensionWithDot.startsWith('.')
        ? extensionWithDot
        : '.$extensionWithDot';
    if (stem.toLowerCase().endsWith(ext.toLowerCase())) {
      stem = stem.substring(0, stem.length - ext.length);
    }

    var candidate = '$stem$ext';
    var suffix = 1;
    while (existingFilenames.contains(candidate)) {
      candidate = '${stem}_$suffix$ext';
      suffix++;
    }
    return candidate;
  }

  /// Ensures a flat ZIP entry name contains no directory separators or traversal.
  static bool isValidFlatZipEntryName(String entryName) {
    if (entryName.isEmpty ||
        entryName.contains('/') ||
        entryName.contains(r'\') ||
        entryName.contains('..') ||
        _controlAndBidiRegex.hasMatch(entryName)) {
      return false;
    }
    return entryName != '.' && entryName != '..';
  }

  /// Verifies normalized path containment under [stagingRoot].
  static bool isWithinStagingRoot(String stagingRoot, String candidatePath) {
    final rootNorm = _normalizePosix(stagingRoot);
    final candNorm = _normalizePosix(candidatePath);
    if (rootNorm == '/' || rootNorm.isEmpty) {
      return false;
    }
    final prefix = rootNorm.endsWith('/') ? rootNorm : '$rootNorm/';
    return candNorm.startsWith(prefix);
  }

  static String _normalizePosix(String path) {
    final parts = <String>[];
    for (final segment in path.replaceAll(r'\', '/').split('/')) {
      if (segment.isEmpty || segment == '.') {
        continue;
      }
      if (segment == '..') {
        if (parts.isNotEmpty) {
          parts.removeLast();
        }
        continue;
      }
      parts.add(segment);
    }
    return '/${parts.join('/')}';
  }
}

/// Validates incoming URIs against ADR-004 IPC boundaries.
abstract final class UriBoundaryValidator {
  static bool isAllowedInputUri(
    String uriString, {
    required String ownFileProviderAuthority,
  }) {
    final parsed = Uri.tryParse(uriString);
    if (parsed == null) {
      return false;
    }
    if (parsed.scheme.toLowerCase() != 'content') {
      return false;
    }
    if (parsed.authority.toLowerCase() ==
        ownFileProviderAuthority.toLowerCase()) {
      return false;
    }
    return true;
  }
}
