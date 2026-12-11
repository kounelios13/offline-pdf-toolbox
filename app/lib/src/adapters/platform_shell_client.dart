import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:offline_pdf_toolbox/src/domain/domain.dart';

/// Storage statistics returned by [PlatformShellClient.getStagingStats].
class StagingStats {
  const StagingStats({
    required this.totalBytes,
    required this.retentionHours,
  });

  final int totalBytes;
  final int retentionHours;
}

/// Artifact descriptor passed to [PlatformShellClient.openArtifact] and
/// [PlatformShellClient.shareArtifacts].
class ShareArtifactRef {
  const ShareArtifactRef({
    required this.stagedPath,
    required this.filename,
    required this.mimeType,
  });

  final String stagedPath;
  final String filename;
  final String mimeType;

  Map<String, String> toMap() => {
        'stagedPath': stagedPath,
        'filename':
            NamingPolicy.sanitizeSegment(filename, fallback: 'document'),
        'mimeType': mimeType,
      };
}

/// Platform UI/SAF/Share/Security bridge over `com.offlinepdftoolbox/platform_shell`.
///
/// Injectable interface so widget and controller tests can mock SAF picking,
/// Open/Share intents, `FLAG_SECURE`, and staging telemetry cleanly.
abstract interface class PlatformShellClient {
  Future<List<InputReference>> pickDocuments({
    required List<String> mimeTypes,
    required bool allowMultiple,
  });

  Future<String?> pickSaveDestination({
    required String suggestedFilename,
    required String mimeType,
    required bool isDirectoryTree,
  });

  Future<bool> openArtifact(ShareArtifactRef artifact);

  Future<bool> shareArtifacts(List<ShareArtifactRef> artifacts);

  Future<void> setSecureScreen({required bool enabled});

  Future<StagingStats> getStagingStats();

  Future<int> clearManualStaging({List<String> protectedJobIds = const []});
}

/// Production [MethodChannel] implementation backed by Android `MainActivity`.
///
/// Validates incoming SAF `content://` URIs, sanitizes returned display names,
/// and reference-counts `FLAG_SECURE` transitions so overlapping screens and
/// dialogs (e.g., `AuthPromptDialog` over `OrganizeScreen`) never drop screen
/// protection prematurely.
class MethodChannelPlatformShellClient implements PlatformShellClient {
  MethodChannelPlatformShellClient({
    MethodChannel? channel,
    String ownFileProviderAuthority = 'com.offlinepdftoolbox.fileprovider',
  })  : _channel = channel ?? const MethodChannel(channelName),
        _ownFileProviderAuthority = ownFileProviderAuthority;

  static const String channelName = 'com.offlinepdftoolbox/platform_shell';

  final MethodChannel _channel;
  final String _ownFileProviderAuthority;
  int _secureScreenRefCount = 0;
  Future<void> _secureScreenQueue = Future<void>.value();

  @visibleForTesting
  int get secureScreenRefCount => _secureScreenRefCount;

  @override
  Future<List<InputReference>> pickDocuments({
    required List<String> mimeTypes,
    required bool allowMultiple,
  }) async {
    final raw = await _channel.invokeMethod<List<Object?>>(
      'pickDocuments',
      <String, Object?>{
        'mimeTypes': mimeTypes,
        'allowMultiple': allowMultiple,
      },
    );
    if (raw == null) {
      return const [];
    }
    final results = <InputReference>[];
    for (final item in raw) {
      if (item is! Map<Object?, Object?>) continue;
      final contentUri = (item['contentUri'] as String?)?.trim() ?? '';
      if (!UriBoundaryValidator.isAllowedInputUri(
        contentUri,
        ownFileProviderAuthority: _ownFileProviderAuthority,
      )) {
        continue;
      }

      final rawName = (item['displayName'] as String?) ?? 'document.pdf';
      final sanitizedName = NamingPolicy.sanitizeSegment(
        rawName,
        fallback: 'document.pdf',
      );
      final rawInputId = (item['inputId'] as String?)?.trim() ?? '';
      final rawSize = (item['sizeBytes'] as num?)?.toInt() ?? 0;

      results.add(
        InputReference(
          inputId: rawInputId.isNotEmpty ? rawInputId : contentUri,
          contentUri: contentUri,
          displayName: sanitizedName,
          mimeType: (item['mimeType'] as String?) ?? 'application/octet-stream',
          sizeBytes: rawSize < 0 ? 0 : rawSize,
        ),
      );
    }
    return results;
  }

  @override
  Future<String?> pickSaveDestination({
    required String suggestedFilename,
    required String mimeType,
    required bool isDirectoryTree,
  }) async {
    final safeSuggested = NamingPolicy.sanitizeSegment(
      suggestedFilename,
      fallback: 'output',
    );
    final uri = await _channel.invokeMethod<String>(
      'pickSaveDestination',
      <String, Object?>{
        'suggestedFilename': safeSuggested,
        'mimeType': mimeType,
        'isDirectoryTree': isDirectoryTree,
      },
    );
    if (uri == null || uri.trim().isEmpty) {
      return null;
    }
    if (!UriBoundaryValidator.isAllowedInputUri(
      uri,
      ownFileProviderAuthority: _ownFileProviderAuthority,
    )) {
      return null;
    }
    return uri;
  }

  @override
  Future<bool> openArtifact(ShareArtifactRef artifact) async {
    final ok = await _channel.invokeMethod<bool>(
      'openArtifact',
      artifact.toMap(),
    );
    return ok ?? false;
  }

  @override
  Future<bool> shareArtifacts(List<ShareArtifactRef> artifacts) async {
    final ok = await _channel.invokeMethod<bool>(
      'shareArtifacts',
      <String, Object?>{
        'artifacts': artifacts.map((a) => a.toMap()).toList(),
      },
    );
    return ok ?? false;
  }

  @override
  Future<void> setSecureScreen({required bool enabled}) {
    final next = _secureScreenQueue.then(
      (_) => _setSecureScreenSerialized(enabled: enabled),
    );
    _secureScreenQueue = next.catchError((Object _) {});
    return next;
  }

  Future<void> _setSecureScreenSerialized({required bool enabled}) async {
    if (enabled) {
      _secureScreenRefCount += 1;
      if (_secureScreenRefCount == 1) {
        try {
          await _channel.invokeMethod<void>(
            'setSecureScreen',
            const <String, Object?>{'enabled': true},
          );
        } catch (_) {
          _secureScreenRefCount -= 1;
          rethrow;
        }
      }
      return;
    }

    if (_secureScreenRefCount <= 0) {
      _secureScreenRefCount = 0;
      return;
    }
    _secureScreenRefCount -= 1;
    if (_secureScreenRefCount == 0) {
      try {
        await _channel.invokeMethod<void>(
          'setSecureScreen',
          const <String, Object?>{'enabled': false},
        );
      } catch (_) {
        _secureScreenRefCount += 1;
        rethrow;
      }
    }
  }

  @override
  Future<StagingStats> getStagingStats() async {
    final raw = await _channel.invokeMapMethod<String, Object?>(
      'getStagingStats',
    );
    return StagingStats(
      totalBytes: (raw?['totalBytes'] as num?)?.toInt() ?? 0,
      retentionHours: (raw?['retentionHours'] as num?)?.toInt() ?? 24,
    );
  }

  @override
  Future<int> clearManualStaging({
    List<String> protectedJobIds = const [],
  }) async {
    final freed = await _channel.invokeMethod<int>(
      'clearManualStaging',
      <String, Object?>{'protectedJobIds': protectedJobIds},
    );
    return freed ?? 0;
  }
}
