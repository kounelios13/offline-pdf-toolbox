import 'dart:io';

import 'package:image/image.dart' as img;
import 'package:pdfrx_engine/pdfrx_engine.dart';

/// Wave-1 CLI helper: renders page 0 of each input PDF at fixed dimensions into PNG
/// for exact pixel/SSIM comparison.
Future<void> main(List<String> args) async {
  if (args.length < 4 || args.length.isOdd) {
    stderr.writeln('Usage: dart render_pages.dart <width> <height> [<in.pdf> <out.png>]...');
    exit(64);
  }
  final width = double.parse(args[0]);
  final height = double.parse(args[1]);
  await pdfrxInitialize();

  for (var i = 2; i < args.length; i += 2) {
    final pdfPath = args[i];
    final outPath = args[i + 1];
    final doc = await PdfDocument.openFile(pdfPath);
    try {
      final pageImg = await doc.pages.first.render(
        fullWidth: width,
        fullHeight: height,
      );
      if (pageImg == null) {
        throw StateError('Failed to render $pdfPath');
      }
      try {
        final encoded = img.encodePng(pageImg.createImageNF());
        await File(outPath).writeAsBytes(encoded);
      } finally {
        pageImg.dispose();
      }
    } finally {
      await doc.dispose();
    }
  }
}
