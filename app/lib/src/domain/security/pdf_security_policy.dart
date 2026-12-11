import 'package:offline_pdf_toolbox/src/domain/models/operation_models.dart';

/// Verified authentication state returned by a [PdfEngine] gatekeeper.
enum AuthRole {
  unencrypted,
  none,
  user,
  owner,
  unknown,
}

/// Cryptographic handler detected inside the PDF `/Encrypt` dictionary.
enum EncryptionScheme {
  none,
  rc4_40,
  rc4_128,
  aes128,
  aes256R5,
  aes256R6,
  unsupported,
}

/// ISO 32000 `/P` permission flags parsed from an encrypted PDF.
class PdfPermissions {
  const PdfPermissions({
    required this.canPrint,
    required this.canModifyContents,
    required this.canCopyOrExtract,
    required this.canModifyAnnotations,
    required this.canFillForms,
    required this.canExtractForAccessibility,
    required this.canAssembleDocument,
    required this.canPrintHighQuality,
  });

  const PdfPermissions.allAllowed()
      : canPrint = true,
        canModifyContents = true,
        canCopyOrExtract = true,
        canModifyAnnotations = true,
        canFillForms = true,
        canExtractForAccessibility = true,
        canAssembleDocument = true,
        canPrintHighQuality = true;

  const PdfPermissions.allRestricted()
      : canPrint = false,
        canModifyContents = false,
        canCopyOrExtract = false,
        canModifyAnnotations = false,
        canFillForms = false,
        canExtractForAccessibility = false,
        canAssembleDocument = false,
        canPrintHighQuality = false;

  final bool canPrint;
  final bool canModifyContents;
  final bool canCopyOrExtract;
  final bool canModifyAnnotations;
  final bool canFillForms;
  final bool canExtractForAccessibility;
  final bool canAssembleDocument;
  final bool canPrintHighQuality;
}

/// Granular operations evaluated by [PdfSecurityPolicy] (Section 7 / ADR-002).
enum PdfOperationKind {
  imagesToPdf,
  inspect,
  renderThumbnail,
  merge,
  split,
  organizeStructure,
  organizeExtract,
  pdfToImages,
  compress,
}

sealed class SecurityDecision {
  const SecurityDecision();
}

final class SecurityAllow extends SecurityDecision {
  const SecurityAllow();
}

final class SecurityDeny extends SecurityDecision {
  const SecurityDeny(this.category);

  final FailureCategory category;
}

/// Snapshot of an inspected input evaluated by [PdfSecurityPolicy].
class PdfSecurityContext {
  const PdfSecurityContext({
    required this.isEncrypted,
    required this.encryptionScheme,
    required this.authRole,
    required this.permissions,
    this.requiresOwnerDecryptOutput = false,
    this.mixedMergeProtectionChosen = false,
    this.outputEncryptionPolicy,
  });

  final bool isEncrypted;
  final EncryptionScheme encryptionScheme;
  final AuthRole authRole;
  final PdfPermissions permissions;
  final bool requiresOwnerDecryptOutput;
  final bool mixedMergeProtectionChosen;
  final OutputEncryptionPolicy? outputEncryptionPolicy;
}

/// Fail-closed application security policy (Section 7 & ADR-002).
///
/// Lives outside all PDF engine adapters so authorization never depends on a
/// third-party library's ability to mutate a restricted PDF.
abstract final class PdfSecurityPolicy {
  static SecurityDecision evaluate({
    required PdfOperationKind operation,
    required PdfSecurityContext context,
  }) {
    if (operation == PdfOperationKind.imagesToPdf) {
      return const SecurityAllow();
    }

    if (context.encryptionScheme == EncryptionScheme.unsupported) {
      return const SecurityDeny(FailureCategory.unsupportedFeature);
    }

    if (operation == PdfOperationKind.inspect ||
        operation == PdfOperationKind.renderThumbnail) {
      if (context.isEncrypted && context.authRole == AuthRole.none) {
        return const SecurityDeny(FailureCategory.invalidPassword);
      }
      return const SecurityAllow();
    }

    if (!context.isEncrypted || context.authRole == AuthRole.unencrypted) {
      if (context.requiresOwnerDecryptOutput) {
        return const SecurityDeny(FailureCategory.invalidInputOrRange);
      }
      return const SecurityAllow();
    }

    if (context.authRole == AuthRole.none) {
      return const SecurityDeny(FailureCategory.invalidPassword);
    }

    if (context.authRole == AuthRole.unknown) {
      return const SecurityDeny(FailureCategory.ownerRoleUnverifiable);
    }

    if (context.authRole == AuthRole.owner) {
      return const SecurityAllow();
    }

    // AuthRole.user: fail closed if owner-only decrypt toggle was requested or
    // if required ISO /P flags are absent.
    if (context.requiresOwnerDecryptOutput) {
      return const SecurityDeny(FailureCategory.ownerPasswordRequired);
    }

    final p = context.permissions;
    final hasRequiredFlags = switch (operation) {
      PdfOperationKind.merge => p.canAssembleDocument,
      PdfOperationKind.split => p.canAssembleDocument && p.canCopyOrExtract,
      PdfOperationKind.organizeStructure => p.canAssembleDocument,
      PdfOperationKind.organizeExtract =>
        p.canAssembleDocument && p.canCopyOrExtract,
      PdfOperationKind.pdfToImages => p.canCopyOrExtract,
      PdfOperationKind.compress => p.canModifyContents,
      PdfOperationKind.imagesToPdf ||
      PdfOperationKind.inspect ||
      PdfOperationKind.renderThumbnail =>
        true,
    };

    if (!hasRequiredFlags) {
      return const SecurityDeny(FailureCategory.ownerPasswordRequired);
    }

    // PDF-emitting operations under preserveSource require verified OWNER
    // credentials to re-apply source encryption (ADR-002 §4.2).
    if (context.outputEncryptionPolicy ==
            OutputEncryptionPolicy.preserveSource &&
        (operation == PdfOperationKind.merge ||
            operation == PdfOperationKind.split ||
            operation == PdfOperationKind.organizeStructure ||
            operation == PdfOperationKind.organizeExtract ||
            operation == PdfOperationKind.compress)) {
      return const SecurityDeny(FailureCategory.ownerPasswordRequired);
    }
    return const SecurityAllow();
  }

  /// Evaluates a multi-document Merge operation (ADR-002 mixed-encryption rule).
  ///
  /// Mixed-encryption merges (combining unencrypted + encrypted, or differently
  /// encrypted inputs) are refused unless every encrypted input is
  /// `AuthRole.owner`-authenticated and [explicitOutputChoiceMade] is true.
  static SecurityDecision evaluateMerge({
    required List<PdfSecurityContext> inputs,
    required bool explicitOutputChoiceMade,
  }) {
    if (inputs.isEmpty) {
      return const SecurityDeny(FailureCategory.invalidInputOrRange);
    }

    for (final ctx in inputs) {
      final singleDecision = evaluate(
        operation: PdfOperationKind.merge,
        context: ctx,
      );
      if (singleDecision is SecurityDeny) {
        return singleDecision;
      }
    }

    final encryptedCount = inputs.where((c) => c.isEncrypted).length;
    final hasMixedEncryption =
        encryptedCount > 0 && encryptedCount < inputs.length;
    final distinctSchemes = inputs
        .where((c) => c.isEncrypted)
        .map((c) => c.encryptionScheme)
        .toSet();

    if (hasMixedEncryption || distinctSchemes.length > 1) {
      final allEncryptedAreOwner = inputs
          .where((c) => c.isEncrypted)
          .every((c) => c.authRole == AuthRole.owner);
      if (!allEncryptedAreOwner) {
        final hasUnknown = inputs.any((c) => c.authRole == AuthRole.unknown);
        return SecurityDeny(
          hasUnknown
              ? FailureCategory.ownerRoleUnverifiable
              : FailureCategory.ownerPasswordRequired,
        );
      }
      if (!explicitOutputChoiceMade) {
        return const SecurityDeny(FailureCategory.ownerPasswordRequired);
      }
    }

    return const SecurityAllow();
  }
}
