import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';

/// Accessible non-drag reorderable item tile (ADR-007).
///
/// Provides explicit `Move Earlier` and `Move Later` `>= 48dp` controls,
/// [Semantics] custom actions + `container: true` grouping, explicit reorder
/// TalkBack announcements, and a stable [ValueKey] keyed by [itemId] to
/// preserve focus across reorder mutations.
class FileOrderTile extends StatelessWidget {
  const FileOrderTile({
    super.key,
    required this.itemId,
    required this.index,
    required this.totalCount,
    required this.title,
    this.subtitle,
    this.leading,
    this.onMoveEarlier,
    this.onMoveLater,
    this.onRemove,
    this.extraActions = const [],
    this.footer,
  });

  final String itemId;
  final int index;
  final int totalCount;
  final String title;
  final String? subtitle;
  final Widget? leading;
  final VoidCallback? onMoveEarlier;
  final VoidCallback? onMoveLater;
  final VoidCallback? onRemove;
  final List<Widget> extraActions;
  final Widget? footer;

  void _announce(BuildContext context, String message) {
    final view = View.of(context);
    final direction = Directionality.of(context);
    unawaited(SemanticsService.sendAnnouncement(view, message, direction));
  }

  void _handleMoveEarlier(BuildContext context) {
    final callback = onMoveEarlier;
    if (callback == null) return;
    final l10n = AppLocalizations.of(context);
    final targetPosition = index; // 0-based (index - 1) + 1
    callback();
    _announce(
        context, l10n.movedItemAnnouncement(title, targetPosition, totalCount));
  }

  void _handleMoveLater(BuildContext context) {
    final callback = onMoveLater;
    if (callback == null) return;
    final l10n = AppLocalizations.of(context);
    final targetPosition = index + 2; // 0-based (index + 1) + 1
    callback();
    _announce(
        context, l10n.movedItemAnnouncement(title, targetPosition, totalCount));
  }

  void _handleRemove(BuildContext context) {
    final callback = onRemove;
    if (callback == null) return;
    final l10n = AppLocalizations.of(context);
    callback();
    _announce(context, l10n.removedItemAnnouncement(title));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final canMoveEarlier = index > 0 && onMoveEarlier != null;
    final canMoveLater = index < totalCount - 1 && onMoveLater != null;

    final customActions = <CustomSemanticsAction, VoidCallback>{
      if (canMoveEarlier)
        CustomSemanticsAction(label: l10n.moveEarlier): () =>
            _handleMoveEarlier(context),
      if (canMoveLater)
        CustomSemanticsAction(label: l10n.moveLater): () =>
            _handleMoveLater(context),
      if (onRemove != null)
        CustomSemanticsAction(label: l10n.removeItem): () =>
            _handleRemove(context),
    };

    return Semantics(
      key: ValueKey<String>('order_tile_$itemId'),
      container: true,
      customSemanticsActions: customActions,
      label: l10n.orderTileSemanticLabel(title, index + 1, totalCount),
      child: Card(
        margin: const EdgeInsetsDirectional.only(bottom: 10),
        child: Padding(
          padding: const EdgeInsetsDirectional.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (leading != null) ...[
                    leading!,
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        if (subtitle != null) ...[
                          const SizedBox(height: 2),
                          Text(
                            subtitle!,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  IconButton(
                    key: ValueKey<String>('move_earlier_$itemId'),
                    tooltip: l10n.moveEarlier,
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    onPressed: canMoveEarlier
                        ? () => _handleMoveEarlier(context)
                        : null,
                    icon: const Icon(Icons.arrow_upward),
                  ),
                  IconButton(
                    key: ValueKey<String>('move_later_$itemId'),
                    tooltip: l10n.moveLater,
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    onPressed:
                        canMoveLater ? () => _handleMoveLater(context) : null,
                    icon: const Icon(Icons.arrow_downward),
                  ),
                  ...extraActions,
                  if (onRemove != null)
                    IconButton(
                      key: ValueKey<String>('remove_item_$itemId'),
                      tooltip: l10n.removeItem,
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      onPressed: () => _handleRemove(context),
                      icon: const Icon(Icons.delete_outline),
                    ),
                ],
              ),
              if (footer != null) ...[
                const SizedBox(height: 8),
                footer!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}
