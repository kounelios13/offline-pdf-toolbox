import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

void main() {
  group('PdfSecurityPolicy Section 7 truth table', () {
    const restrictedOps = [
      PdfOperationKind.merge,
      PdfOperationKind.split,
      PdfOperationKind.organizeStructure,
      PdfOperationKind.organizeExtract,
      PdfOperationKind.pdfToImages,
      PdfOperationKind.compress,
    ];

    test('AuthRole.unknown fails closed on every restricted operation', () {
      for (final op in restrictedOps) {
        final decision = PdfSecurityPolicy.evaluate(
          operation: op,
          context: const PdfSecurityContext(
            isEncrypted: true,
            encryptionScheme: EncryptionScheme.aes256R6,
            authRole: AuthRole.unknown,
            permissions: PdfPermissions.allAllowed(),
          ),
        );
        expect(
          decision,
          isA<SecurityDeny>().having(
            (d) => d.category,
            'category',
            FailureCategory.ownerRoleUnverifiable,
          ),
          reason: 'Expected ownerRoleUnverifiable for $op',
        );
      }
    });

    test('AuthRole.unknown allows inspect and renderThumbnail only', () {
      for (final op in [
        PdfOperationKind.inspect,
        PdfOperationKind.renderThumbnail,
      ]) {
        final decision = PdfSecurityPolicy.evaluate(
          operation: op,
          context: const PdfSecurityContext(
            isEncrypted: true,
            encryptionScheme: EncryptionScheme.aes128,
            authRole: AuthRole.unknown,
            permissions: PdfPermissions.allRestricted(),
          ),
        );
        expect(decision, isA<SecurityAllow>());
      }
    });

    test('AuthRole.user enforces exact ISO /P flag requirements', () {
      // Split requires canAssembleDocument && canCopyOrExtract
      expect(
        PdfSecurityPolicy.evaluate(
          operation: PdfOperationKind.split,
          context: const PdfSecurityContext(
            isEncrypted: true,
            encryptionScheme: EncryptionScheme.aes128,
            authRole: AuthRole.user,
            permissions: PdfPermissions(
              canPrint: true,
              canModifyContents: true,
              canCopyOrExtract: false,
              canModifyAnnotations: true,
              canFillForms: true,
              canExtractForAccessibility: true,
              canAssembleDocument: true,
              canPrintHighQuality: true,
            ),
          ),
        ),
        isA<SecurityDeny>().having(
          (d) => d.category,
          'category',
          FailureCategory.ownerPasswordRequired,
        ),
      );

      // Compress requires canModifyContents
      expect(
        PdfSecurityPolicy.evaluate(
          operation: PdfOperationKind.compress,
          context: const PdfSecurityContext(
            isEncrypted: true,
            encryptionScheme: EncryptionScheme.aes256R5,
            authRole: AuthRole.user,
            permissions: PdfPermissions(
              canPrint: true,
              canModifyContents: false,
              canCopyOrExtract: true,
              canModifyAnnotations: false,
              canFillForms: false,
              canExtractForAccessibility: true,
              canAssembleDocument: true,
              canPrintHighQuality: true,
            ),
          ),
        ),
        isA<SecurityDeny>().having(
          (d) => d.category,
          'category',
          FailureCategory.ownerPasswordRequired,
        ),
      );

      // Allowed when user has required /P flag and no owner-decrypt toggle
      expect(
        PdfSecurityPolicy.evaluate(
          operation: PdfOperationKind.pdfToImages,
          context: const PdfSecurityContext(
            isEncrypted: true,
            encryptionScheme: EncryptionScheme.rc4_128,
            authRole: AuthRole.user,
            permissions: PdfPermissions(
              canPrint: false,
              canModifyContents: false,
              canCopyOrExtract: true,
              canModifyAnnotations: false,
              canFillForms: false,
              canExtractForAccessibility: true,
              canAssembleDocument: false,
              canPrintHighQuality: false,
            ),
          ),
        ),
        isA<SecurityAllow>(),
      );
    });

    test('AuthRole.owner allows all operations even with /P=0', () {
      for (final op in restrictedOps) {
        final decision = PdfSecurityPolicy.evaluate(
          operation: op,
          context: const PdfSecurityContext(
            isEncrypted: true,
            encryptionScheme: EncryptionScheme.aes256R6,
            authRole: AuthRole.owner,
            permissions: PdfPermissions.allRestricted(),
            requiresOwnerDecryptOutput: true,
          ),
        );
        expect(decision, isA<SecurityAllow>());
      }
    });

    test('Mixed-encryption merge refuses without owner auth + explicit choice',
        () {
      const unencrypted = PdfSecurityContext(
        isEncrypted: false,
        encryptionScheme: EncryptionScheme.none,
        authRole: AuthRole.unencrypted,
        permissions: PdfPermissions.allAllowed(),
      );
      const userEncrypted = PdfSecurityContext(
        isEncrypted: true,
        encryptionScheme: EncryptionScheme.aes256R6,
        authRole: AuthRole.user,
        permissions: PdfPermissions.allAllowed(),
      );
      const ownerEncrypted = PdfSecurityContext(
        isEncrypted: true,
        encryptionScheme: EncryptionScheme.aes256R6,
        authRole: AuthRole.owner,
        permissions: PdfPermissions.allRestricted(),
      );

      expect(
        PdfSecurityPolicy.evaluateMerge(
          inputs: const [unencrypted, userEncrypted],
          explicitOutputChoiceMade: true,
        ),
        isA<SecurityDeny>().having(
          (d) => d.category,
          'category',
          FailureCategory.ownerPasswordRequired,
        ),
      );

      expect(
        PdfSecurityPolicy.evaluateMerge(
          inputs: const [unencrypted, ownerEncrypted],
          explicitOutputChoiceMade: false,
        ),
        isA<SecurityDeny>().having(
          (d) => d.category,
          'category',
          FailureCategory.ownerPasswordRequired,
        ),
      );

      expect(
        PdfSecurityPolicy.evaluateMerge(
          inputs: const [unencrypted, ownerEncrypted],
          explicitOutputChoiceMade: true,
        ),
        isA<SecurityAllow>(),
      );
    });
  });

  group('OperationCredentials zeroization', () {
    test('zeroize wipes password bytes and blocks later reads', () {
      final raw = Uint8List.fromList('S3cr3tPass!'.codeUnits);
      final creds = OperationCredentials({'in-1': raw});
      final retrieved = creds.passwordFor('in-1')!;
      expect(retrieved, isNotEmpty);

      creds.zeroize();
      expect(creds.isZeroized, isTrue);
      expect(retrieved.every((b) => b == 0), isTrue);
      expect(() => creds.passwordFor('in-1'), throwsStateError);
    });
  });
}
