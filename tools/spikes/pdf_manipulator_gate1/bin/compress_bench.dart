import 'dart:io';

import 'package:pdf_manipulator/io.dart';
import 'package:pdf_manipulator/pdf_manipulator.dart';

/// Wave-1 CLI helper: runs Lossless, High (300/92), Med (150/80), and Low (96/60)
/// compression on an input PDF using pdf_manipulator (pdf_oxide).
Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('Usage: dart compress_bench.dart <input.pdf> <out_dir>');
    exit(64);
  }
  final inputFile = File(args[0]);
  final outDir = Directory(args[1])..createSync(recursive: true);

  final pdf = Pdf();
  try {
    final presets = <String, PdfImagePolicy>{
      'lossless': PdfImagePolicy.lossless,
      'high': const PdfImagePolicy(
        colorPpi: 300,
        grayPpi: 300,
        bilevelPpi: 300,
        downsampleThreshold: 1.05,
        jpegQuality: 92,
        allowLossy: true,
        recompressJpeg: true,
        minPixels: 16,
        minSavingsRatio: 0.0,
      ),
      'medium': const PdfImagePolicy(
        colorPpi: 150,
        grayPpi: 150,
        bilevelPpi: 150,
        downsampleThreshold: 1.05,
        jpegQuality: 80,
        allowLossy: true,
        recompressJpeg: true,
        minPixels: 16,
        minSavingsRatio: 0.0,
      ),
      'low': const PdfImagePolicy(
        colorPpi: 96,
        grayPpi: 96,
        bilevelPpi: 150,
        downsampleThreshold: 1.05,
        jpegQuality: 60,
        allowLossy: true,
        recompressJpeg: true,
        minPixels: 16,
        minSavingsRatio: 0.0,
      ),
    };

    for (final entry in presets.entries) {
      final outFile = File('${outDir.path}/${entry.key}.pdf');
      final sink = await FileSink.open(outFile);
      final sw = Stopwatch()..start();
      try {
        await pdf.compress(
          PdfFile(inputFile),
          sink,
          images: entry.value,
        );
      } finally {
        await sink.close();
      }
      sw.stop();
      print(
        'PRESET=${entry.key} inBytes=${inputFile.lengthSync()} '
        'outBytes=${outFile.lengthSync()} ms=${sw.elapsedMilliseconds}',
      );
    }
  } finally {
    await pdf.dispose();
  }
}
