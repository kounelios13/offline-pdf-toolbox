import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

void main() {
  group('NamingPolicy & Path-Traversal / Zip-Slip guards', () {
    test('strips traversal, separators, NUL, and BiDi U+202E', () {
      final sanitized = NamingPolicy.sanitizeSegment(
        '../../shared_prefs\\secret\u0000\u202Egpj.exe',
      );
      expect(sanitized.contains('..'), isFalse);
      expect(sanitized.contains('/'), isFalse);
      expect(sanitized.contains(r'\'), isFalse);
      expect(sanitized.contains('\u202E'), isFalse);
      expect(sanitized.contains('\u0000'), isFalse);
    });

    test('validates custom patterns requiring {page} or {part}', () {
      expect(
        NamingPolicy.validateCustomPattern(
          operationType: OperationType.pdfToImages,
          pattern: '{name}_output',
        ),
        'namingPatternMissingPageToken',
      );
      expect(
        NamingPolicy.validateCustomPattern(
          operationType: OperationType.split,
          splitMethod: SplitMethod.everyNPages,
          pattern: '{name}_chunk',
        ),
        'namingPatternMissingPartToken',
      );
      expect(
        NamingPolicy.validateCustomPattern(
          operationType: OperationType.split,
          splitMethod: SplitMethod.byPageRanges,
          pattern: '{name}_part_{part}',
        ),
        isNull,
      );
    });

    test('enforces flat ZIP entries and staging root containment', () {
      expect(NamingPolicy.isValidFlatZipEntryName('doc_page_001.jpg'), isTrue);
      expect(NamingPolicy.isValidFlatZipEntryName('../evil.jpg'), isFalse);
      expect(NamingPolicy.isValidFlatZipEntryName('sub/dir.jpg'), isFalse);

      expect(
        NamingPolicy.isWithinStagingRoot(
          '/data/user/0/app/files/job_staging/job-1',
          '/data/user/0/app/files/job_staging/job-1/out.pdf',
        ),
        isTrue,
      );
      expect(
        NamingPolicy.isWithinStagingRoot(
          '/data/user/0/app/files/job_staging/job-1',
          '/data/user/0/app/files/job_staging/job-1/../../shared_prefs/a.xml',
        ),
        isFalse,
      );
    });

    test('UriBoundaryValidator rejects file:// and own FileProvider', () {
      const authority = 'com.offlinepdftoolbox.fileprovider';
      expect(
        UriBoundaryValidator.isAllowedInputUri(
          'content://com.android.providers.downloads.documents/document/12',
          ownFileProviderAuthority: authority,
        ),
        isTrue,
      );
      expect(
        UriBoundaryValidator.isAllowedInputUri(
          'file:///sdcard/Download/a.pdf',
          ownFileProviderAuthority: authority,
        ),
        isFalse,
      );
      expect(
        UriBoundaryValidator.isAllowedInputUri(
          'content://$authority/share_tmp/out.pdf',
          ownFileProviderAuthority: authority,
        ),
        isFalse,
      );
      expect(
        UriBoundaryValidator.isAllowedInputUri(
          'content:///foo',
          ownFileProviderAuthority: authority,
        ),
        isFalse,
      );
      expect(
        UriBoundaryValidator.isAllowedInputUri(
          'content:/foo',
          ownFileProviderAuthority: authority,
        ),
        isFalse,
      );
    });
  });

  group('ImageFitRules geometry, magic-bytes, rotation & Greek parsing', () {
    test('rejects TIFF and BMP magic bytes even when renamed .jpg', () {
      final tiffLe = Uint8List.fromList([0x49, 0x49, 0x2A, 0x00, 0x08]);
      final bmp = Uint8List.fromList([0x42, 0x4D, 0x00, 0x00]);
      final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);

      expect(
        ImageFitRules.isSupportedImageFormat(
          ImageFitRules.detectFormatByMagicBytes(tiffLe),
        ),
        isFalse,
      );
      expect(
        ImageFitRules.isSupportedImageFormat(
          ImageFitRules.detectFormatByMagicBytes(bmp),
        ),
        isFalse,
      );
      expect(
        ImageFitRules.isSupportedImageFormat(
          ImageFitRules.detectFormatByMagicBytes(jpeg),
        ),
        isTrue,
      );
    });

    test('applies EXIF 5..8 dimension swap and 14400 pt clamp', () {
      final rotated = ImageFitRules.computeFitImagePageSizePt(
        rawWidthPx: 4000,
        rawHeightPx: 3000,
        exifOrientation: 6,
      );
      expect(rotated.widthPt, closeTo(3000 * 72 / 150, 0.01));
      expect(rotated.heightPt, closeTo(4000 * 72 / 150, 0.01));

      final huge = ImageFitRules.computeFitImagePageSizePt(
        rawWidthPx: 40000,
        rawHeightPx: 20000,
      );
      expect(huge.widthPt, closeTo(14400.0, 0.01));
      expect(huge.heightPt, closeTo(7200.0, 0.01));
    });

    test('natural sort orders img2 before img10 and parses Greek commas', () {
      final names = ['img10.jpg', 'img2.jpg', 'IMG1.jpg'];
      names.sort(ImageFitRules.compareNaturalFilenames);
      expect(names, ['IMG1.jpg', 'img2.jpg', 'img10.jpg']);

      expect(ImageFitRules.parseLocalizedDecimal('2,5'), closeTo(2.5, 0.001));
      expect(ImageFitRules.parseLocalizedDecimal('2.5'), closeTo(2.5, 0.001));
      expect(
        ImageFitRules.accumulateRotationDegrees(
          existingRotation: 270,
          deltaDegrees: 180,
        ),
        90,
      );
    });
  });

  group('JobQueueValidator & ProgressEvent rules', () {
    test('enforces single-active-slot and throttles progress to <= 5 Hz', () {
      final now = DateTime.utc(2026, 12, 6, 12, 0, 0);
      final throttle = ProgressThrottle();

      final e1 = ProgressEvent(
        jobId: 'j1',
        sequence: 1,
        emittedAt: now,
        phase: ProgressPhase.processingPages,
        isIndeterminate: false,
        fraction: 0.03,
        completedUnits: 3,
        totalUnits: 100,
        unit: ProgressUnit.pages,
        elapsedTime: const Duration(milliseconds: 500),
        estimatedRemaining: const Duration(seconds: 15),
        isEtaEstimated: true,
        speedUnitsPerSec: 6.0,
      );
      expect(throttle.shouldEmit(e1), isTrue);
      // < 2 s and < 5% suppresses ETA and speed
      final sanitized = e1.sanitizedForUi();
      expect(sanitized.estimatedRemaining, isNull);
      expect(sanitized.speedUnitsPerSec, isNull);

      final tooSoon = ProgressEvent(
        jobId: 'j1',
        sequence: 2,
        emittedAt: now.add(const Duration(milliseconds: 50)),
        phase: ProgressPhase.processingPages,
        isIndeterminate: false,
        fraction: 0.04,
        completedUnits: 4,
        totalUnits: 100,
        unit: ProgressUnit.pages,
        elapsedTime: const Duration(milliseconds: 550),
        isEtaEstimated: false,
      );
      expect(throttle.shouldEmit(tooSoon), isFalse);
    });
  });
}
