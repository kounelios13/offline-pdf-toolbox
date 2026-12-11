import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:offline_pdf_toolbox/src/adapters/pigeon_pdf_adapters.dart';
import 'package:offline_pdf_toolbox/src/adapters/platform_shell_client.dart';
import 'package:offline_pdf_toolbox/src/application/job_queue_controller.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_localizations.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/app_theme.dart';
import 'package:offline_pdf_toolbox/src/ui/shell/ui_labels.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/metadata_encryption_card.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/pdf_input_auth_helper.dart';
import 'package:offline_pdf_toolbox/src/ui/widgets/tool_scaffolding.dart';

/// Organize PDF tool screen (Tool 3 — ADR-002, ADR-005, ADR-007).
///
/// Supports session-backed page thumbnails, `Move Earlier` / `Move Later`
/// reordering with `customSemanticsActions`, 90° CW/CCW rotation, duplication,
/// `>= 1` page deletion guard, `extractOnly` toggle, and owner-auth rules.
class OrganizeScreen extends StatefulWidget {
  const OrganizeScreen({
    super.key,
    required this.jobController,
    required this.gatekeeper,
    required this.shellClient,
  });

  final JobQueueController jobController;
  final PdfGatekeeperGateway gatekeeper;
  final PlatformShellClient shellClient;

  @override
  State<OrganizeScreen> createState() => _OrganizeScreenState();
}

class _OrganizePageItem {
  _OrganizePageItem({
    required this.itemId,
    required this.sourcePageIndex0Based,
    this.rotationDeltaDegrees = 0,
  });

  final String itemId;
  final int sourcePageIndex0Based;
  int rotationDeltaDegrees;
}

class _OrganizeScreenState extends State<OrganizeScreen> {
  final Map<String, Uint8List> _volatilePasswords = <String, Uint8List>{};
  final Map<int, String> _thumbnailPathsBySourcePage = <int, String>{};
  final TextEditingController _namingController =
      TextEditingController(text: '{name}_organized.pdf');

  late final SecureScreenTracker _secureScreenTracker;
  InputReference? _input;
  PdfInspectionResult? _inspection;
  String? _sessionId;
  int _nextItemCounter = 0;

  final List<_OrganizePageItem> _pages = <_OrganizePageItem>[];
  bool _extractOnly = false;
  MetadataPolicy _metadataPolicy = MetadataPolicy.preserve;
  OutputEncryptionPolicy _outputEncryptionPolicy =
      OutputEncryptionPolicy.preserveSource;

  bool _busy = false;
  String? _statusError;
  String? _pageInvariantNotice;

  @override
  void initState() {
    super.initState();
    _secureScreenTracker = SecureScreenTracker(widget.shellClient);
  }

  @override
  void dispose() {
    unawaited(_closeCurrentSession());
    _secureScreenTracker.dispose();
    PdfToolHelpers.zeroizePasswordMap(_volatilePasswords);
    _namingController.dispose();
    super.dispose();
  }

  Future<void> _closeCurrentSession() async {
    final activeId = _sessionId;
    _sessionId = null;
    if (activeId != null) {
      try {
        await widget.gatekeeper.closeSession(activeId);
      } catch (_) {
        // Best-effort cleanup of native document session.
      }
    }
  }

  Future<void> _updateSecureScreen(bool enabled) =>
      _secureScreenTracker.setEnabled(enabled);

  Future<void> _pickPdf() async {
    if (_busy) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _statusError = null;
      _pageInvariantNotice = null;
    });

    try {
      final picked = await widget.shellClient.pickDocuments(
        mimeTypes: const ['application/pdf'],
        allowMultiple: false,
      );
      if (picked.isEmpty || !mounted) return;

      await _closeCurrentSession();
      PdfToolHelpers.zeroizePasswordMap(_volatilePasswords);
      _thumbnailPathsBySourcePage.clear();
      _pages.clear();

      final input = picked.first;
      final inspected = await PdfToolHelpers.inspectInput(
        widget.gatekeeper,
        input,
        l10n: l10n,
      );
      if (!mounted) return;

      final inspection = inspected.result;
      setState(() {
        _input = input;
        _inspection = inspection;
        _statusError = inspected.error;
        _outputEncryptionPolicy = OutputEncryptionPolicy.preserveSource;
      });

      if (inspection != null) {
        await _updateSecureScreen(inspection.isEncrypted);
        if (!mounted) return;
        if (inspection.isEncrypted && inspection.authRole == AuthRole.none) {
          await _authenticate(requiresOwnerPassword: false);
        } else {
          await _initializePagesAndSession();
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _statusError = l10n.text('loadPdfFailedError');
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _authenticate({required bool requiresOwnerPassword}) async {
    final input = _input;
    if (input == null) return;

    final outcome = await PdfToolHelpers.promptAndAuthenticate(
      context: context,
      gatekeeper: widget.gatekeeper,
      shellClient: widget.shellClient,
      input: input,
      volatilePasswords: _volatilePasswords,
      requiresOwnerPassword: requiresOwnerPassword,
    );
    if (!mounted) return;
    setState(() {
      if (outcome.result != null) {
        _inspection = outcome.result;
      }
      _statusError = outcome.error;
    });

    if (outcome.result != null && outcome.result!.authRole != AuthRole.none) {
      await _initializePagesAndSession();
    }
  }

  Future<void> _initializePagesAndSession() async {
    final input = _input;
    final inspection = _inspection;
    if (input == null || inspection == null || inspection.pageCount <= 0) {
      return;
    }

    setState(() {
      _pages
        ..clear()
        ..addAll(
          List<_OrganizePageItem>.generate(
            inspection.pageCount,
            (index) => _OrganizePageItem(
              itemId: 'page_${_nextItemCounter++}',
              sourcePageIndex0Based: index,
            ),
          ),
        );
    });

    await _closeCurrentSession();
    final rawPw = _volatilePasswords[input.inputId];
    final pwCopy = rawPw != null ? Uint8List.fromList(rawPw) : null;
    try {
      final sessionId = await widget.gatekeeper.openSession(
        input.contentUri,
        pwCopy,
      );
      if (!mounted) {
        await widget.gatekeeper.closeSession(sessionId);
        return;
      }
      _sessionId = sessionId;

      final maxPagesToWarm = inspection.pageCount.clamp(0, 12);
      for (var i = 0; i < maxPagesToWarm; i++) {
        if (!mounted || _sessionId != sessionId) return;
        try {
          final thumb = await widget.gatekeeper.renderThumbnailToFile(
            sessionId,
            i,
            240,
          );
          final exists = await File(thumb.filePath).exists();
          if (!mounted || _sessionId != sessionId) return;
          if (exists) {
            setState(() {
              _thumbnailPathsBySourcePage[i] = thumb.filePath;
            });
          }
        } catch (_) {
          // Fallback page placeholder renders cleanly if thumbnail fails.
        }
      }
    } catch (_) {
      // Non-fatal: page controls remain functional even without thumbnails.
    } finally {
      PdfToolHelpers.zeroizeSingleBuffer(pwCopy);
    }
  }

  void _announce(String message) {
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        message,
        Directionality.of(context),
      ),
    );
  }

  void _movePage(int index, int delta) {
    final target = index + delta;
    if (target < 0 || target >= _pages.length) return;
    final l10n = AppLocalizations.of(context);
    final item = _pages[index];
    setState(() {
      _pages.removeAt(index);
      _pages.insert(target, item);
      _pageInvariantNotice = null;
    });
    final pageTitle = l10n.format('organizePageTitle', {
      'page': item.sourcePageIndex0Based + 1,
    });
    _announce(
      l10n.movedItemAnnouncement(pageTitle, target + 1, _pages.length),
    );
  }

  void _rotatePage(int index, int deltaDegrees) {
    setState(() {
      final current = _pages[index].rotationDeltaDegrees;
      _pages[index].rotationDeltaDegrees =
          ((current + deltaDegrees) % 360 + 360) % 360;
      _pageInvariantNotice = null;
    });
  }

  void _duplicatePage(int index) {
    setState(() {
      final source = _pages[index];
      _pages.insert(
        index + 1,
        _OrganizePageItem(
          itemId: 'page_${_nextItemCounter++}',
          sourcePageIndex0Based: source.sourcePageIndex0Based,
          rotationDeltaDegrees: source.rotationDeltaDegrees,
        ),
      );
      _pageInvariantNotice = null;
    });
  }

  void _deletePage(int index) {
    final l10n = AppLocalizations.of(context);
    if (_pages.length <= 1) {
      final notice = l10n.text('organizeLastPageError');
      setState(() {
        _pageInvariantNotice = notice;
      });
      _announce(notice);
      return;
    }
    final removed = _pages[index];
    setState(() {
      _pages.removeAt(index);
      _pageInvariantNotice = null;
    });
    final pageTitle = l10n.format('organizePageTitle', {
      'page': removed.sourcePageIndex0Based + 1,
    });
    _announce(l10n.removedItemAnnouncement(pageTitle));
  }

  SecurityDecision? _evaluateSecurity() {
    final inspection = _inspection;
    if (inspection == null) return null;
    return PdfSecurityPolicy.evaluate(
      operation: _extractOnly
          ? PdfOperationKind.organizeExtract
          : PdfOperationKind.organizeStructure,
      context: inspection.toSecurityContext(
        requiresOwnerDecryptOutput: _outputEncryptionPolicy ==
            OutputEncryptionPolicy.decryptOwnerAuthorized,
      ),
    );
  }

  bool get _canSubmit {
    if (_busy || _input == null || _inspection == null) return false;
    if (_pages.isEmpty) return false;
    if (_namingController.text.trim().isEmpty) return false;
    return _evaluateSecurity() is SecurityAllow;
  }

  Future<void> _submit() async {
    final input = _input;
    final inspection = _inspection;
    if (!_canSubmit || input == null || inspection == null) return;

    setState(() {
      _busy = true;
      _statusError = null;
    });

    final request = OperationRequest(
      jobId: PdfToolHelpers.nextJobId(OperationType.organize),
      operationType: OperationType.organize,
      inputs: [input],
      params: OrganizeParams(
        pages: [
          for (final p in _pages)
            OrganizePageSpec(
              sourcePageIndex0Based: p.sourcePageIndex0Based,
              rotationDeltaDegrees: p.rotationDeltaDegrees,
            ),
        ],
        extractOnly: _extractOnly,
      ),
      metadataPolicy: _metadataPolicy,
      outputEncryptionPolicy: _outputEncryptionPolicy,
      outputDestination: const StagingOutputDestination(),
      namingPattern: _namingController.text.trim(),
      requiredAuthRole:
          inspection.isEncrypted ? inspection.authRole : AuthRole.unencrypted,
    );

    try {
      await _closeCurrentSession();
      if (!mounted) return;
      await PdfToolHelpers.submitAndOpenProgress(
        context: context,
        jobController: widget.jobController,
        shellClient: widget.shellClient,
        request: request,
        volatilePasswords: _volatilePasswords,
      );
    } catch (_) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        setState(() {
          _statusError = l10n.text('organizeEnqueueFailedError');
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final inspection = _inspection;
    final securityDecision = _evaluateSecurity();

    return Scaffold(
      appBar: AppBar(
        title: Text(
          UiLabels.operationTitle(OperationType.organize, l10n: l10n),
        ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsetsDirectional.all(16),
          children: [
            FilledButton.icon(
              key: const ValueKey<String>('organize_pick_pdf_button'),
              onPressed: _busy ? null : _pickPdf,
              icon: const Icon(Icons.picture_as_pdf_outlined),
              label: Text(
                _input == null
                    ? l10n.text('selectPdfFileAction')
                    : l10n.text('changePdfFileAction'),
              ),
            ),
            if (_input != null) ...[
              const SizedBox(height: 12),
              Card(
                child: ListTile(
                  leading: const Icon(Icons.description_outlined),
                  title: Text(
                    NamingPolicy.sanitizeSegment(_input!.displayName),
                  ),
                  subtitle: Text(
                    [
                      UiLabels.formatBytes(_input!.sizeBytes),
                      if (inspection != null && inspection.pageCount > 0)
                        l10n.organizeOutputPagesLabel(_pages.length),
                      if (inspection != null && inspection.isEncrypted)
                        l10n.encryptedStatusLabel(
                          UiLabels.authRoleLabel(
                            inspection.authRole,
                            l10n: l10n,
                          ),
                        ),
                    ].join(' • '),
                  ),
                  trailing: (securityDecision is SecurityDeny &&
                          securityDecision.category !=
                              FailureCategory.ownerRoleUnverifiable)
                      ? FilledButton.tonal(
                          key: const ValueKey<String>('organize_unlock_button'),
                          onPressed: () => _authenticate(
                            requiresOwnerPassword: securityDecision.category ==
                                FailureCategory.ownerPasswordRequired,
                          ),
                          child: Text(l10n.unlockAction),
                        )
                      : null,
                ),
              ),
            ],
            if (_pages.isNotEmpty) ...[
              const SizedBox(height: 8),
              SwitchListTile(
                key: const ValueKey<String>('organize_extract_only_switch'),
                title: Text(l10n.text('organizeExtractOnlyTitle')),
                subtitle: Text(l10n.text('organizeExtractOnlySubtitle')),
                value: _extractOnly,
                onChanged: (value) {
                  setState(() {
                    _extractOnly = value;
                  });
                },
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < _pages.length; i++) _buildPageCard(i, l10n),
            ],
            if (_pageInvariantNotice != null) ...[
              const SizedBox(height: 8),
              Container(
                key: const ValueKey<String>('organize_last_page_notice'),
                padding: const EdgeInsetsDirectional.all(12),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  _pageInvariantNotice!,
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
              ),
            ],
            const SizedBox(height: 12),
            MetadataEncryptionCard(
              metadataPolicy: _metadataPolicy,
              onMetadataPolicyChanged: (policy) {
                setState(() {
                  _metadataPolicy = policy;
                });
              },
              hasEncryptedInputs: inspection?.isEncrypted == true,
              canOwnerDecryptOutput: inspection?.isEncrypted == true &&
                  inspection?.authRole == AuthRole.owner,
              outputEncryptionPolicy: _outputEncryptionPolicy,
              onOutputEncryptionPolicyChanged: (policy) {
                setState(() {
                  _outputEncryptionPolicy = policy;
                });
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _namingController,
              decoration: InputDecoration(
                labelText: l10n.text('outputFilenamePatternLabel'),
                helperText: l10n.text('organizeNamingHelper'),
              ),
              onChanged: (_) => setState(() {}),
            ),
            if (_statusError != null) ...[
              const SizedBox(height: 12),
              Text(
                _statusError!,
                style: TextStyle(color: scheme.error),
              ),
            ],
            const SizedBox(height: 20),
            FilledButton.icon(
              key: const ValueKey<String>('organize_submit_button'),
              onPressed: _canSubmit ? _submit : null,
              icon: const Icon(Icons.check),
              label: Text(l10n.text('organizeApplyAction')),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPageCard(int index, AppLocalizations l10n) {
    final item = _pages[index];
    final canMoveEarlier = index > 0;
    final canMoveLater = index < _pages.length - 1;
    final thumbPath = _thumbnailPathsBySourcePage[item.sourcePageIndex0Based];
    final pageNumber1Based = item.sourcePageIndex0Based + 1;

    final customActions = <CustomSemanticsAction, VoidCallback>{
      if (canMoveEarlier)
        CustomSemanticsAction(label: l10n.moveEarlier): () =>
            _movePage(index, -1),
      if (canMoveLater)
        CustomSemanticsAction(label: l10n.moveLater): () => _movePage(index, 1),
    };

    return Semantics(
      key: ValueKey<String>(item.itemId),
      container: true,
      customSemanticsActions: customActions,
      label: l10n.format('organizePageSemanticLabel', {
        'page': pageNumber1Based,
        'position': index + 1,
        'total': _pages.length,
        'rotation': item.rotationDeltaDegrees,
      }),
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
                  _PageThumbnailBox(
                    sourcePage1Based: pageNumber1Based,
                    rotationDegrees: item.rotationDeltaDegrees,
                    thumbPath: thumbPath,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.format('organizePageTitle', {
                            'page': pageNumber1Based,
                          }),
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          l10n.format('organizePageSubtitle', {
                            'position': index + 1,
                            'total': _pages.length,
                            'rotation': item.rotationDeltaDegrees,
                          }),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  IconButton(
                    key: ValueKey<String>('organize_earlier_${item.itemId}'),
                    tooltip: l10n.moveEarlier,
                    onPressed:
                        canMoveEarlier ? () => _movePage(index, -1) : null,
                    icon: const Icon(Icons.arrow_upward),
                  ),
                  IconButton(
                    key: ValueKey<String>('organize_later_${item.itemId}'),
                    tooltip: l10n.moveLater,
                    onPressed: canMoveLater ? () => _movePage(index, 1) : null,
                    icon: const Icon(Icons.arrow_downward),
                  ),
                  IconButton(
                    key: ValueKey<String>('organize_rotate_ccw_${item.itemId}'),
                    tooltip: l10n.text('organizeRotateCcwTooltip'),
                    onPressed: () => _rotatePage(index, -90),
                    // ADR-007: keep rotation icons non-mirrored in RTL.
                    icon: const Directionality(
                      textDirection: TextDirection.ltr,
                      child: Icon(Icons.rotate_left),
                    ),
                  ),
                  IconButton(
                    key: ValueKey<String>('organize_rotate_cw_${item.itemId}'),
                    tooltip: l10n.text('organizeRotateCwTooltip'),
                    onPressed: () => _rotatePage(index, 90),
                    icon: const Directionality(
                      textDirection: TextDirection.ltr,
                      child: Icon(Icons.rotate_right),
                    ),
                  ),
                  IconButton(
                    key: ValueKey<String>('organize_duplicate_${item.itemId}'),
                    tooltip: l10n.text('organizeDuplicateTooltip'),
                    onPressed: () => _duplicatePage(index),
                    icon: const Icon(Icons.content_copy),
                  ),
                  IconButton(
                    key: ValueKey<String>('organize_delete_${item.itemId}'),
                    tooltip: _pages.length <= 1
                        ? l10n.text('organizeDeleteDisabledTooltip')
                        : l10n.text('organizeDeleteTooltip'),
                    onPressed: () => _deletePage(index),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PageThumbnailBox extends StatelessWidget {
  const _PageThumbnailBox({
    required this.sourcePage1Based,
    required this.rotationDegrees,
    required this.thumbPath,
  });

  final int sourcePage1Based;
  final int rotationDegrees;
  final String? thumbPath;

  @override
  Widget build(BuildContext context) {
    final textScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.5);
    final boxWidth = 68.0 * textScale;
    final boxHeight = 88.0 * textScale;

    return SizedBox(
      width: boxWidth,
      height: boxHeight,
      child: Stack(
        fit: StackFit.expand,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: RotatedBox(
                quarterTurns: (rotationDegrees ~/ 90) % 4,
                child: thumbPath != null
                    ? Image.file(
                        File(thumbPath!),
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => _PlaceholderPage(
                          pageNumber: sourcePage1Based,
                        ),
                      )
                    : _PlaceholderPage(pageNumber: sourcePage1Based),
              ),
            ),
          ),
          Align(
            alignment: AlignmentDirectional.bottomStart,
            child: Container(
              constraints: BoxConstraints(maxWidth: boxWidth - 8),
              margin: const EdgeInsetsDirectional.all(4),
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 6,
                vertical: 2,
              ),
              decoration: BoxDecoration(
                color: AppTheme.darkScrim,
                borderRadius: BorderRadius.circular(4),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  AppLocalizations.of(context).format('organizePageBadge', {
                    'page': sourcePage1Based,
                  }),
                  maxLines: 1,
                  softWrap: false,
                  style: const TextStyle(
                    color: AppTheme.lightOnScrim,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PlaceholderPage extends StatelessWidget {
  const _PlaceholderPage({required this.pageNumber});

  final int pageNumber;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Icon(
        Icons.article_outlined,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }
}
