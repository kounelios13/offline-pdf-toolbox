import 'dart:io';

import 'package:pdfrx_engine/pdfrx_engine.dart';
import 'package:test/test.dart';

void main() {
  final corpusRoot = Directory('../../corpus/out');

  test('pdfrx_engine renders BM-01, rejects ADV-01 cleanly, and inspects BM-07', () async {
    await pdfrxInitialize();

    final bm01 = File('${corpusRoot.path}/BM-01_baseline_10pp.pdf');
    expect(bm01.existsSync(), isTrue);
    final doc = await PdfDocument.openFile(bm01.path);
    try {
      expect(doc.pages.length, 10);
      final sw = Stopwatch()..start();
      final page = doc.pages.first;
      final img = await page.render(
        fullWidth: page.width * (150.0 / 72.0),
        fullHeight: page.height * (150.0 / 72.0),
      );
      sw.stop();
      expect(img, isNotNull);
      print('PDFRX_RENDER_BM01 width=${img!.width} height=${img.height} ms=${sw.elapsedMilliseconds}');
      img.dispose();
    } finally {
      await doc.dispose();
    }

    // ADV-01 malformed XRef must fail cleanly without native crash
    final adv01 = File('${corpusRoot.path}/adversarial/ADV-01_malformed_xref.pdf');
    await expectLater(
      () => PdfDocument.openFile(adv01.path),
      throwsA(anything),
    );

    // BM-07 AES-256 user vs owner permissions observation:
    // Empirically confirms pdfrx_engine 0.10.0 has BOTH:
    //   1) No user-vs-owner distinction (FPDF_GetDocPermissions returns identical raw /P).
    //   2) Bitmask bug in PdfPermissions (allowsCopying checks bit 4/Print instead of bit 16/Extract).
    final aes256 = File('${corpusRoot.path}/BM-07_security/BM-07_aes256_restricted.pdf');
    final userDoc = await PdfDocument.openFile(
      aes256.path,
      passwordProvider: () => 'UserPass123!',
    );
    final ownerDoc = await PdfDocument.openFile(
      aes256.path,
      passwordProvider: () => 'OwnerPass!999',
    );
    try {
      print(
        'PDFRX_BM07_USER perms=${userDoc.permissions?.permissions} '
        'rev=${userDoc.permissions?.securityHandlerRevision} '
        'allowsCopying=${userDoc.permissions?.allowsCopying} '
        'allowsPrinting=${userDoc.permissions?.allowsPrinting}',
      );
      print(
        'PDFRX_BM07_OWNER perms=${ownerDoc.permissions?.permissions} '
        'rev=${ownerDoc.permissions?.securityHandlerRevision}',
      );
      expect(userDoc.permissions!.permissions, equals(4294965956));
      expect(ownerDoc.permissions!.permissions, equals(4294967292));
      // Bit 16 (0x10, ISO Table 22 Copy/Extract) is 0 under user auth, even though pdfrx's buggy getter reads bit 4!
      expect(userDoc.permissions!.permissions & 16, equals(0));
    } finally {
      await userDoc.dispose();
      await ownerDoc.dispose();
    }
  });
}
