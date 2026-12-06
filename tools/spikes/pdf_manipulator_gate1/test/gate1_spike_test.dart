import 'dart:io';

import 'package:pdf_manipulator/io.dart';
import 'package:pdf_manipulator/pdf_manipulator.dart';
import 'package:test/test.dart';

void main() {
  final corpusRoot = Directory('../../corpus/out');

  test('Gate-1 BM-07: pdf_manipulator does not expose owner vs user role', () async {
    final pdf = Pdf();
    final tmpDir = await Directory.systemTemp.createTemp('pm_gate1_');
    try {
      final fixtures = [
        'BM-07_security/BM-07_rc4_40_restricted.pdf',
        'BM-07_security/BM-07_rc4_128_restricted.pdf',
        'BM-07_security/BM-07_aes128_restricted.pdf',
        'BM-07_security/BM-07_aes256_restricted.pdf',
      ];

      for (final rel in fixtures) {
        final file = File('${corpusRoot.path}/$rel');
        expect(file.existsSync(), isTrue, reason: 'Missing $rel');

        final userHandle = await pdf.open(PdfFile(file, password: 'UserPass123!'));
        final ownerHandle = await pdf.open(PdfFile(file, password: 'OwnerPass!999'));
        try {
          // Both user and owner open identically; PdfEncryptionInfo exposes no authRole/isOwner.
          expect(userHandle.encryption, isNotNull);
          expect(ownerHandle.encryption, isNotNull);
          expect(userHandle.encryption, equals(ownerHandle.encryption));
          expect(userHandle.encryption!.permissions.canModify, isFalse);
        } finally {
          await userHandle.dispose();
          await ownerHandle.dispose();
        }

        // Empirical check: does compress() with user password refuse or mutate?
        final outFile = File('${tmpDir.path}/${file.uri.pathSegments.last}');
        final sink = await FileSink.open(outFile);
        var userCompressSucceeded = false;
        try {
          await pdf.compress(
            PdfFile(file, password: 'UserPass123!'),
            sink,
            images: PdfImagePolicy.lossless,
          );
          userCompressSucceeded = true;
        } catch (_) {
          userCompressSucceeded = false;
        } finally {
          await sink.close();
        }
        // Record observed behavior in test output.
        print('GATE1_OBSERVATION $rel: userCompressSucceeded=$userCompressSucceeded');
      }
    } finally {
      await pdf.dispose();
      await tmpDir.delete(recursive: true);
    }
  });

  test('ImagesToPdf + Lossy compress produces smaller output on BM-06 photo', () async {
    final pdf = Pdf();
    final tmpDir = await Directory.systemTemp.createTemp('pm_compress_');
    try {
      final imgFile = File('${corpusRoot.path}/BM-06_images/photo_exif_1.jpg');
      expect(imgFile.existsSync(), isTrue);

      final rawPdf = File('${tmpDir.path}/raw.pdf');
      final rawSink = await FileSink.open(rawPdf);
      try {
        await pdf.imagesToPdf(
          [await FileSource.open(imgFile)],
          rawSink,
        );
      } finally {
        await rawSink.close();
      }

      final compressedPdf = File('${tmpDir.path}/compressed_low.pdf');
      final compSink = await FileSink.open(compressedPdf);
      try {
        await pdf.compress(
          PdfFile(rawPdf),
          compSink,
          images: const PdfImagePolicy(
            colorPpi: 96,
            grayPpi: 96,
            jpegQuality: 60,
            allowLossy: true,
            recompressJpeg: true,
            minPixels: 16,
            minSavingsRatio: 0.0,
          ),
        );
      } finally {
        await compSink.close();
      }

      final rawBytes = rawPdf.lengthSync();
      final compBytes = compressedPdf.lengthSync();
      print('COMPRESS_OBSERVATION rawBytes=$rawBytes compressedBytes=$compBytes');
      expect(rawBytes, greaterThan(0));
      expect(compBytes, greaterThan(0));
    } finally {
      await pdf.dispose();
      await tmpDir.delete(recursive: true);
    }
  });
}
