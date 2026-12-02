import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

import '../transfer/payload_io.dart';
import 'platform_diagnostics.dart';

class SharedPayload {
  const SharedPayload({this.text, this.files = const []});

  final String? text;
  final List<String> files;

  bool get isEmpty => (text == null || text!.isEmpty) && files.isEmpty;
}

bool _isClipRelayLink(String value) => value.trimLeft().toLowerCase().startsWith('cliprelay:');

String _resolveSharedFilePath(String raw) {
  if (!raw.startsWith('file://')) return raw;
  final direct = raw.substring(7);
  if (direct.isNotEmpty && File(direct).existsSync()) return direct;
  final parsed = Uri.tryParse(raw);
  if (parsed != null && parsed.scheme == 'file') {
    try {
      final decoded = parsed.toFilePath();
      if (decoded.isNotEmpty && (!raw.contains('#') || File(decoded).existsSync())) {
        return decoded;
      }
    } catch (_) {}
  }
  return direct;
}

SharedPayload payloadFromShared(List<SharedMediaFile> media) {
  final texts = <String>[];
  final seenMessages = <String>{};
  final files = <String>[];
  for (final item in media) {
    if (_isClipRelayLink(item.path)) continue;
    switch (item.type) {
      case SharedMediaType.text:
      case SharedMediaType.url:
        if (item.path.isNotEmpty) texts.add(item.path);
      case SharedMediaType.image:
      case SharedMediaType.video:
      case SharedMediaType.file:
        final path = _resolveSharedFilePath(item.path);
        if (path.isNotEmpty) files.add(path);
    }
    final message = item.message;
    if (message != null && message.isNotEmpty && seenMessages.add(message)) {
      texts.add(message);
    }
  }
  return SharedPayload(text: texts.isEmpty ? null : texts.join('\n'), files: files);
}

Future<SharedPayload> stageSharedFiles(SharedPayload payload, Directory stagingRoot) async {
  final stagedPaths = <String>[];
  final stamp = DateTime.now().microsecondsSinceEpoch;
  for (final (index, rawPath) in payload.files.indexed) {
    final source = File(rawPath);
    if (!await source.exists()) continue;
    final dir = Directory(p.join(stagingRoot.path, 'shared_staging', '$stamp', '$index'));
    await dir.create(recursive: true);
    final name = safeFileName(p.basename(rawPath), index);
    final targetPath = p.join(dir.path, name);
    try {
      await source.rename(targetPath);
    } on FileSystemException {
      await source.copy(targetPath);
    }
    stagedPaths.add(targetPath);
  }
  if (payload.files.isEmpty || stagedPaths.isNotEmpty) {
    await PlatformDiagnostics.cleanupSharedContainer();
  }
  return SharedPayload(text: payload.text, files: stagedPaths);
}

class ShareIntake {
  static const _platformChannel = MethodChannel('cliprelay/platform');
  static ShareIntake? _activePlatformHandler;

  final ValueNotifier<SharedPayload?> pending = ValueNotifier(null);
  final ValueNotifier<String?> lastError = ValueNotifier(null);
  StreamSubscription<List<SharedMediaFile>>? _subscription;
  bool _disposed = false;

  void clearError() {
    if (!_disposed) lastError.value = null;
  }

  Future<void> start() async {
    if (!(Platform.isIOS || Platform.isAndroid)) return;
    if (Platform.isAndroid) {
      _activePlatformHandler = this;
      _platformChannel.setMethodCallHandler(_handlePlatformCall);
    }
    _subscription = ReceiveSharingIntent.instance.getMediaStream().listen(
      (media) {
        _accept(media);
        unawaited(pollNativeErrors());
      },
      onError: (Object error) {
        if (!_disposed) lastError.value = '$error';
      },
    );
    try {
      _accept(await ReceiveSharingIntent.instance.getInitialMedia());
    } catch (error) {
      if (!_disposed) lastError.value = '$error';
    }
    await pollNativeErrors();
  }

  Future<Object?> _handlePlatformCall(MethodCall call) async {
    if (_disposed || call.method != 'onAndroidShare') return null;
    final raw = call.arguments;
    if (raw is List) {
      final batches = <Map<String, Object?>>[
        for (final item in raw)
          if (item is Map)
            {
              for (final entry in item.entries)
                if (entry.key is String) entry.key as String: entry.value,
            },
      ];
      final reported = _acceptAndroidBatches(batches);
      unawaited(_drainRemainingNativeErrors(reported));
    }
    return null;
  }

  void _accept(List<SharedMediaFile> media) {
    if (_disposed || media.isEmpty) return;
    try {
      final payload = payloadFromShared(media);
      if (!payload.isEmpty) pending.value = payload;
    } catch (error) {
      if (!_disposed) lastError.value = '$error';
    } finally {
      try {
        unawaited(ReceiveSharingIntent.instance.reset().catchError((Object _) {}));
      } catch (_) {}
    }
  }

  Set<String> _acceptAndroidBatches(List<Map<String, Object?>> batches) {
    if (_disposed || batches.isEmpty) return const {};
    final texts = <String>[];
    final seenTexts = <String>{};
    final files = <String>[];
    final errors = <String>{};
    for (final batch in batches) {
      final text = batch['text'];
      if (text is String && text.isNotEmpty && !_isClipRelayLink(text) && seenTexts.add(text)) {
        texts.add(text);
      }
      final rawFiles = batch['files'];
      if (rawFiles is List) {
        for (final item in rawFiles) {
          if (item is String && item.isNotEmpty && !_isClipRelayLink(item)) {
            final path = _resolveSharedFilePath(item);
            if (path.isNotEmpty) files.add(path);
          }
        }
      }
      final rawErrors = batch['errors'];
      if (rawErrors is List) {
        for (final item in rawErrors) {
          if (item is String && item.isNotEmpty) errors.add(item);
        }
      }
    }
    final payload = SharedPayload(text: texts.isEmpty ? null : texts.join('\n'), files: files);
    if (!payload.isEmpty) pending.value = payload;
    if (errors.isNotEmpty) _appendErrors(errors);
    return errors;
  }

  void _appendErrors(Iterable<String> incoming) {
    if (_disposed) return;
    final merged = <String>{};
    final existing = lastError.value;
    if (existing != null && existing.isNotEmpty) {
      merged.addAll(existing.split('\n').where((line) => line.isNotEmpty));
    }
    final before = merged.length;
    merged.addAll(incoming.where((e) => e.isNotEmpty));
    if (merged.length > before) {
      lastError.value = merged.join('\n');
    }
  }

  Future<void> _drainRemainingNativeErrors(Set<String> alreadyReported) async {
    final errors = await PlatformDiagnostics.consumeShareErrors();
    if (_disposed || errors.isEmpty) return;
    final remaining = [
      for (final err in errors)
        if (!alreadyReported.contains(err)) err,
    ];
    if (remaining.isNotEmpty) _appendErrors(remaining);
  }

  Future<void> pollNativeErrors() async {
    if (_disposed || !Platform.isAndroid) return;
    final batches = await PlatformDiagnostics.consumeAndroidShares();
    if (_disposed) return;
    final reported = _acceptAndroidBatches(batches);
    await _drainRemainingNativeErrors(reported);
  }

  SharedPayload? take() {
    final value = pending.value;
    pending.value = null;
    return value;
  }

  void dispose() {
    _disposed = true;
    if (_activePlatformHandler == this) {
      _activePlatformHandler = null;
      _platformChannel.setMethodCallHandler(null);
    }
    _subscription?.cancel();
    pending.dispose();
    lastError.dispose();
  }
}
