import 'package:flutter/material.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';

/// Shared Metadata & Output Encryption configuration card (ADR-002, ADR-005).
///
/// Uses `Wrap` and `SwitchListTile` rather than narrow single-line controls so
/// long localized strings and `200%` font scaling wrap cleanly (ADR-007).
class MetadataEncryptionCard extends StatelessWidget {
  const MetadataEncryptionCard({
    super.key,
    required this.metadataPolicy,
    required this.onMetadataPolicyChanged,
    this.showMergePreserveNote = false,
    this.hasEncryptedInputs = false,
    this.canOwnerDecryptOutput = false,
    this.outputEncryptionPolicy = OutputEncryptionPolicy.preserveSource,
    this.onOutputEncryptionPolicyChanged,
    this.isMixedEncryptionMerge = false,
    this.explicitMixedOutputChoice = false,
    this.onExplicitMixedOutputChoiceChanged,
    this.mixedInputsAllOwnerAuthenticated = false,
  });

  final MetadataPolicy metadataPolicy;
  final ValueChanged<MetadataPolicy> onMetadataPolicyChanged;
  final bool showMergePreserveNote;
  final bool hasEncryptedInputs;
  final bool canOwnerDecryptOutput;
  final OutputEncryptionPolicy outputEncryptionPolicy;
  final ValueChanged<OutputEncryptionPolicy>? onOutputEncryptionPolicyChanged;
  final bool isMixedEncryptionMerge;
  final bool explicitMixedOutputChoice;
  final ValueChanged<bool>? onExplicitMixedOutputChoiceChanged;
  final bool mixedInputsAllOwnerAuthenticated;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Card(
      child: Padding(
        padding: const EdgeInsetsDirectional.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.text('metadataPolicyTitle'),
                style: textTheme.titleMedium),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  key: const ValueKey<String>('metadata_preserve_chip'),
                  label: Text(l10n.text('preserveMetadataLabel')),
                  selected: metadataPolicy == MetadataPolicy.preserve,
                  onSelected: (_) =>
                      onMetadataPolicyChanged(MetadataPolicy.preserve),
                ),
                ChoiceChip(
                  key: const ValueKey<String>('metadata_remove_chip'),
                  label: Text(l10n.text('removeMetadataLabel')),
                  selected: metadataPolicy == MetadataPolicy.remove,
                  onSelected: (_) =>
                      onMetadataPolicyChanged(MetadataPolicy.remove),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (metadataPolicy == MetadataPolicy.preserve &&
                showMergePreserveNote)
              Text(
                l10n.text('metadataMergePreserveNote'),
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              )
            else if (metadataPolicy == MetadataPolicy.remove)
              Text(
                l10n.text('metadataRemoveDetailNote'),
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            if (hasEncryptedInputs) ...[
              const Divider(height: 24),
              Text(
                l10n.text('outputProtectionTitle'),
                style: textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              if (isMixedEncryptionMerge)
                _MixedEncryptionSection(
                  allOwnerAuthenticated: mixedInputsAllOwnerAuthenticated,
                  outputEncryptionPolicy: outputEncryptionPolicy,
                  onOutputEncryptionPolicyChanged:
                      onOutputEncryptionPolicyChanged,
                  explicitMixedOutputChoice: explicitMixedOutputChoice,
                  onExplicitMixedOutputChoiceChanged:
                      onExplicitMixedOutputChoiceChanged,
                )
              else if (canOwnerDecryptOutput &&
                  onOutputEncryptionPolicyChanged != null)
                SwitchListTile(
                  key: const ValueKey<String>('owner_decrypt_output_switch'),
                  contentPadding: EdgeInsetsDirectional.zero,
                  title: Text(l10n.text('removeEncryptionOnOutputLabel')),
                  subtitle: Text(
                    outputEncryptionPolicy ==
                            OutputEncryptionPolicy.decryptOwnerAuthorized
                        ? l10n.text('outputDecryptEnabledSubtitle')
                        : l10n.text('outputPreserveSourceSubtitle'),
                  ),
                  value: outputEncryptionPolicy ==
                      OutputEncryptionPolicy.decryptOwnerAuthorized,
                  onChanged: (decrypt) {
                    onOutputEncryptionPolicyChanged!(
                      decrypt
                          ? OutputEncryptionPolicy.decryptOwnerAuthorized
                          : OutputEncryptionPolicy.preserveSource,
                    );
                  },
                )
              else
                Text(
                  l10n.text('outputProtectionPreservedNote'),
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _MixedEncryptionSection extends StatelessWidget {
  const _MixedEncryptionSection({
    required this.allOwnerAuthenticated,
    required this.outputEncryptionPolicy,
    required this.onOutputEncryptionPolicyChanged,
    required this.explicitMixedOutputChoice,
    required this.onExplicitMixedOutputChoiceChanged,
  });

  final bool allOwnerAuthenticated;
  final OutputEncryptionPolicy outputEncryptionPolicy;
  final ValueChanged<OutputEncryptionPolicy>? onOutputEncryptionPolicyChanged;
  final bool explicitMixedOutputChoice;
  final ValueChanged<bool>? onExplicitMixedOutputChoiceChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    if (!allOwnerAuthenticated) {
      return Container(
        key: const ValueKey<String>('mixed_encryption_blocked_banner'),
        padding: const EdgeInsetsDirectional.all(12),
        decoration: BoxDecoration(
          color: scheme.errorContainer,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          l10n.text('mixedEncryptionBlockedMessage'),
          style: TextStyle(color: scheme.onErrorContainer),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsetsDirectional.all(12),
          decoration: BoxDecoration(
            color: scheme.tertiaryContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            l10n.text('mixedEncryptionPromptMessage'),
            style: TextStyle(color: scheme.onTertiaryContainer),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ChoiceChip(
              key: const ValueKey<String>('mixed_preserve_chip'),
              label: Text(l10n.text('mixedPreservePrimaryLabel')),
              selected: explicitMixedOutputChoice &&
                  outputEncryptionPolicy ==
                      OutputEncryptionPolicy.preserveSource,
              onSelected: (_) {
                onOutputEncryptionPolicyChanged?.call(
                  OutputEncryptionPolicy.preserveSource,
                );
                onExplicitMixedOutputChoiceChanged?.call(true);
              },
            ),
            ChoiceChip(
              key: const ValueKey<String>('mixed_decrypt_chip'),
              label: Text(l10n.text('mixedOutputUnencryptedLabel')),
              selected: explicitMixedOutputChoice &&
                  outputEncryptionPolicy ==
                      OutputEncryptionPolicy.decryptOwnerAuthorized,
              onSelected: (_) {
                onOutputEncryptionPolicyChanged?.call(
                  OutputEncryptionPolicy.decryptOwnerAuthorized,
                );
                onExplicitMixedOutputChoiceChanged?.call(true);
              },
            ),
          ],
        ),
      ],
    );
  }
}
