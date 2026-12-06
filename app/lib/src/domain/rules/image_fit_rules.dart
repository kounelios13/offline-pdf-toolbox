import 'dart:math' as math;
import 'dart:typed_data';

import 'package:offline_pdf_toolbox/src/domain/models/operation_models.dart';

enum DetectedImageFormat {
  jpeg,
  png,
  webp,
  tiffUnsupported,
  bmpUnsupported,
  unknownUnsupported,
}

class PdfPageSizePt {
  const PdfPageSizePt(this.widthPt, this.heightPt);

  final double widthPt;
  final double heightPt;
}

class ResolvedQualitySettings {
  const ResolvedQualitySettings({
    required this.dpi,
    required this.quality,
  });

  final int dpi;
  final int quality;
}

/// Deterministic geometry, EXIF orientation, magic-byte sniffing, preset
/// bounds, rotation, and Greek numeric parsing rules (ADR-005 & ADR-007).
abstract final class ImageFitRules {
  static const double fitImageBaseDpi = 150.0;
  static const double maxPdfPageEdgePt = 14400.0;
  static const int minCustomDpi = 72;
  static const int maxCustomDpi = 600;
  static const int minCustomQuality = 10;
  static const int maxCustomQuality = 100;
  static const int maxDecodedEdgePx = 8192;
  static const int maxDecodedTotalPixels = 50000000;

  static DetectedImageFormat detectFormatByMagicBytes(Uint8List header) {
    if (header.length >= 3 &&
        header[0] == 0xFF &&
        header[1] == 0xD8 &&
        header[2] == 0xFF) {
      return DetectedImageFormat.jpeg;
    }
    if (header.length >= 8 &&
        header[0] == 0x89 &&
        header[1] == 0x50 &&
        header[2] == 0x4E &&
        header[3] == 0x47 &&
        header[4] == 0x0D &&
        header[5] == 0x0A &&
        header[6] == 0x1A &&
        header[7] == 0x0A) {
      return DetectedImageFormat.png;
    }
    if (header.length >= 12 &&
        header[0] == 0x52 && // 'R'
        header[1] == 0x49 && // 'I'
        header[2] == 0x46 && // 'F'
        header[3] == 0x46 && // 'F'
        header[8] == 0x57 && // 'W'
        header[9] == 0x45 && // 'E'
        header[10] == 0x42 && // 'B'
        header[11] == 0x50) {
      return DetectedImageFormat.webp;
    }
    if (header.length >= 4 &&
        ((header[0] == 0x49 &&
                header[1] == 0x49 &&
                header[2] == 0x2A &&
                header[3] == 0x00) ||
            (header[0] == 0x4D &&
                header[1] == 0x4D &&
                header[2] == 0x00 &&
                header[3] == 0x2A))) {
      return DetectedImageFormat.tiffUnsupported;
    }
    if (header.length >= 2 && header[0] == 0x42 && header[1] == 0x4D) {
      return DetectedImageFormat.bmpUnsupported;
    }
    return DetectedImageFormat.unknownUnsupported;
  }

  static bool isSupportedImageFormat(DetectedImageFormat format) =>
      format == DetectedImageFormat.jpeg ||
      format == DetectedImageFormat.png ||
      format == DetectedImageFormat.webp;

  /// Swaps width/height when EXIF Orientation tag is 5, 6, 7, or 8.
  static ({int widthPx, int heightPx}) applyExifOrientationDimensions({
    required int rawWidthPx,
    required int rawHeightPx,
    required int exifOrientation,
  }) {
    if (exifOrientation >= 5 && exifOrientation <= 8) {
      return (widthPx: rawHeightPx, heightPx: rawWidthPx);
    }
    return (widthPx: rawWidthPx, heightPx: rawHeightPx);
  }

  /// Validates pixel-bomb limits (`<= 8,192 px` edge and `<= 50 MP` total).
  static bool isWithinPixelBombBounds({
    required int widthPx,
    required int heightPx,
  }) {
    if (widthPx <= 0 || heightPx <= 0) {
      return false;
    }
    if (widthPx > maxDecodedEdgePx || heightPx > maxDecodedEdgePx) {
      return false;
    }
    return widthPx * heightPx <= maxDecodedTotalPixels;
  }

  /// Computes Fit Image PDF MediaBox points (`pt = px * 72 / 150`), clamped
  /// proportionally so `max(widthPt, heightPt) <= 14,400 pt`.
  static PdfPageSizePt computeFitImagePageSizePt({
    required int rawWidthPx,
    required int rawHeightPx,
    int exifOrientation = 1,
  }) {
    final oriented = applyExifOrientationDimensions(
      rawWidthPx: rawWidthPx,
      rawHeightPx: rawHeightPx,
      exifOrientation: exifOrientation,
    );
    var widthPt = oriented.widthPx * 72.0 / fitImageBaseDpi;
    var heightPt = oriented.heightPx * 72.0 / fitImageBaseDpi;

    final maxEdge = math.max(widthPt, heightPt);
    if (maxEdge > maxPdfPageEdgePt && maxEdge > 0) {
      final scale = maxPdfPageEdgePt / maxEdge;
      widthPt *= scale;
      heightPt *= scale;
    }
    return PdfPageSizePt(widthPt, heightPt);
  }

  /// Resolves quality presets and validates Custom bounds (`72–600 DPI`, `Q 10–100`).
  static ResolvedQualitySettings? resolvePreset({
    required QualityPreset preset,
    int? customDpi,
    int? customQuality,
  }) {
    return switch (preset) {
      QualityPreset.low => const ResolvedQualitySettings(dpi: 96, quality: 60),
      QualityPreset.medium =>
        const ResolvedQualitySettings(dpi: 150, quality: 80),
      QualityPreset.high =>
        const ResolvedQualitySettings(dpi: 300, quality: 92),
      QualityPreset.custom => (customDpi != null &&
              customQuality != null &&
              customDpi >= minCustomDpi &&
              customDpi <= maxCustomDpi &&
              customQuality >= minCustomQuality &&
              customQuality <= maxCustomQuality)
          ? ResolvedQualitySettings(dpi: customDpi, quality: customQuality)
          : null,
    };
  }

  /// Accumulates PDF `/Rotate` modulo 360 (`0, 90, 180, 270`).
  static int accumulateRotationDegrees({
    required int existingRotation,
    required int deltaDegrees,
  }) {
    return ((existingRotation + deltaDegrees) % 360 + 360) % 360;
  }

  /// Natural case-insensitive filename comparator (`img2.jpg` < `img10.jpg`).
  static int compareNaturalFilenames(String a, String b) {
    final tokenRegex = RegExp(r'(\d+|\D+)');
    final aTokens = tokenRegex
        .allMatches(a.toLowerCase())
        .map((m) => m.group(0)!)
        .toList();
    final bTokens = tokenRegex
        .allMatches(b.toLowerCase())
        .map((m) => m.group(0)!)
        .toList();

    final count = math.min(aTokens.length, bTokens.length);
    for (var i = 0; i < count; i++) {
      final ta = aTokens[i];
      final tb = bTokens[i];
      final na = int.tryParse(ta);
      final nb = int.tryParse(tb);
      if (na != null && nb != null) {
        final cmp = na.compareTo(nb);
        if (cmp != 0) {
          return cmp;
        }
      } else {
        final cmp = ta.compareTo(tb);
        if (cmp != 0) {
          return cmp;
        }
      }
    }
    return aTokens.length.compareTo(bTokens.length);
  }

  /// Parses decimal numbers accepting both `.` and Greek `,` (ADR-007).
  static double? parseLocalizedDecimal(String input) {
    final normalized = input.trim().replaceAll(',', '.');
    if (normalized.isEmpty) {
      return null;
    }
    return double.tryParse(normalized);
  }
}
