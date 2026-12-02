import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../transfer/payload_io.dart';
import 'app_logger.dart';
import 'config.dart';
import 'store.dart';

int compareVersions(String a, String b) {
  List<int> parts(String v) => v.split(RegExp(r'[-+]')).first.split('.').map((s) => int.tryParse(s) ?? 0).toList();
  final x = parts(a), y = parts(b);
  for (var i = 0; i < 3; i++) {
    final d = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
    if (d != 0) return d.sign;
  }
  return 0;
}

class UpdateAsset {
  const UpdateAsset({required this.name, required this.size, required this.sha256, required this.url});

  final String name;
  final int size;
  final String? sha256;
  final Uri url;
}

class UpdateInfo {
  const UpdateInfo({required this.version, required this.notes, required this.asset});

  final String version;
  final String notes;
  final UpdateAsset asset;
}

class UpdateException implements Exception {
  const UpdateException(this.message);

  final String message;

  @override
  String toString() => message;
}

class UpdateCancelled implements Exception {}

class UpdateService {
  UpdateService({
    required this.config,
    required this.store,
    required this.workDir,
    required this.platform,
    http.Client? client,
    DateTime Function()? now,
  })  : _client = client ?? http.Client(),
        _now = now ?? DateTime.now;

  static const ignoredKey = 'update.ignoredVersion';
  static const checkedKey = 'update.lastCheck';
  static const autoInterval = Duration(hours: 24);
  static final RegExp _sha256Hex = RegExp(r'^[0-9a-fA-F]{64}$');

  final AppConfig config;
  final KeyValueStore store;
  final Directory workDir;
  final String platform;
  final http.Client _client;
  final DateTime Function() _now;

  String get currentVersion => config.appVersion;

  Uri _requireBase() {
    if (config.licenseServerUrl.trim().isEmpty) {
      throw const UpdateException('未配置更新服务器');
    }
    try {
      return config.serverUri(config.licenseServerUrl);
    } on ConfigException catch (error) {
      throw UpdateException(error.message);
    }
  }

  Uri? get _base {
    if (config.licenseServerUrl.trim().isEmpty) return null;
    try {
      return config.serverUri(config.licenseServerUrl);
    } on ConfigException {
      return null;
    }
  }

  Uri? _endpoint(String path) {
    final base = _base;
    return base == null ? null : Uri.parse('$base/mobile/update/$path');
  }

  Uri? get sourceUrl => _endpoint('source.json');

  Future<UpdateInfo?> check({bool manual = false}) async {
    final Uri base;
    try {
      base = _requireBase();
    } on UpdateException catch (error) {
      AppLogger.instance.warn('update', 'check aborted: ${error.message}');
      rethrow;
    }
    final endpoint = Uri.parse('$base/mobile/update/latest');
    if (!manual) {
      final last = DateTime.tryParse(await store.read(checkedKey) ?? '');
      if (last != null && _now().difference(last) < autoInterval) {
        AppLogger.instance.debug('update', 'auto check skipped within interval');
        return null;
      }
    }
    AppLogger.instance.info('update', 'check start manual=$manual current=$currentVersion platform=$platform url=$endpoint');
    final http.Response response;
    try {
      response = await _client.get(endpoint).timeout(const Duration(seconds: 20));
    } on Exception catch (error, st) {
      AppLogger.instance.error('update', 'check request failed url=$endpoint', error: error, stackTrace: st);
      throw const UpdateException('无法连接更新服务器');
    }
    if (response.statusCode != 200) {
      AppLogger.instance.warn('update', 'check failed status=${response.statusCode} url=$endpoint');
      throw UpdateException('检查更新失败（HTTP ${response.statusCode}）');
    }
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException catch (error) {
      AppLogger.instance.error('update', 'check invalid json url=$endpoint', error: error);
      throw const UpdateException('更新信息格式错误');
    }
    await store.write(checkedKey, _now().toIso8601String());
    if (json is! Map) {
      AppLogger.instance.error('update', 'check non-map response url=$endpoint');
      throw const UpdateException('更新信息格式错误');
    }
    final version = json['version'], asset = json[platform], notes = json['notes'];
    if (version is! String || compareVersions(version, currentVersion) <= 0 || asset is! Map) {
      AppLogger.instance.info('update', 'check decision up_to_date current=$currentVersion remote=$version hasAsset=${asset is Map}');
      return null;
    }
    if (!manual && await store.read(ignoredKey) == version) {
      AppLogger.instance.info('update', 'check decision ignored version=$version');
      return null;
    }
    final url = asset['url'], name = asset['name'], size = asset['size'], sha = asset['sha256'];
    if (url is! String ||
        !url.startsWith('/mobile/update/download/') ||
        name is! String ||
        size is! int ||
        size <= 0 ||
        sha is! String ||
        !_sha256Hex.hasMatch(sha)) {
      AppLogger.instance.error('update', 'check malformed asset version=$version');
      throw const UpdateException('更新信息格式错误');
    }
    final safeName = safeFileName(name, 0);
    AppLogger.instance.info('update', 'check decision available current=$currentVersion remote=$version asset=$safeName size=$size');
    return UpdateInfo(
      version: version,
      notes: notes is String ? notes : '',
      asset: UpdateAsset(name: safeName, size: size, sha256: sha.toLowerCase(), url: Uri.parse('$base$url')),
    );
  }

  Future<void> ignore(String version) {
    AppLogger.instance.info('update', 'ignore version=$version');
    return store.write(ignoredKey, version);
  }

  Future<File> download(UpdateAsset asset, {void Function(double fraction)? onProgress, bool Function()? cancelled}) async {
    final requireHttps = kReleaseMode || config.requireTrustRoots;
    if (requireHttps && asset.url.scheme != 'https') {
      throw const UpdateException('正式版本必须使用 HTTPS 下载更新');
    }
    if (asset.size <= 0) {
      throw const UpdateException('更新信息格式错误');
    }
    final safeName = safeFileName(asset.name, 0);
    AppLogger.instance.info('update', 'download start name=$safeName size=${asset.size} url=${asset.url}');
    if (await workDir.exists()) await workDir.delete(recursive: true);
    await workDir.create(recursive: true);
    final target = File(p.join(workDir.path, safeName));
    if (!p.isWithin(workDir.path, target.path)) {
      throw const UpdateException('更新文件名无效');
    }
    final abort = Completer<void>();
    void triggerAbort() {
      if (!abort.isCompleted) abort.complete();
    }
    http.StreamedResponse? response;
    var currentUrl = asset.url;
    try {
      for (var hop = 0; hop <= 5; hop++) {
        if (cancelled?.call() ?? false) throw UpdateCancelled();
        if (requireHttps && currentUrl.scheme != 'https') {
          throw const UpdateException('正式版本必须使用 HTTPS 下载更新');
        }
        final request = http.AbortableRequest('GET', currentUrl, abortTrigger: abort.future)
          ..followRedirects = false;
        var timedOut = false;
        final sendFuture = _client.send(request);
        unawaited(sendFuture.then<void>((res) {
          if (timedOut) unawaited(res.stream.listen(null, onError: (_, _) {}).cancel());
        }, onError: (_, _) {}));
        final res = await sendFuture.timeout(
          const Duration(seconds: 30),
          onTimeout: () {
            timedOut = true;
            triggerAbort();
            throw TimeoutException('download request timed out');
          },
        );
        if (const [301, 302, 303, 307, 308].contains(res.statusCode)) {
          final location = res.headers['location'];
          await res.stream.listen(null, onError: (_, _) {}).cancel();
          if (location == null || location.isEmpty || hop == 5) {
            throw const UpdateException('下载重定向失败，请重试');
          }
          currentUrl = currentUrl.resolve(location);
          continue;
        }
        response = res;
        break;
      }
    } on UpdateCancelled {
      triggerAbort();
      rethrow;
    } on UpdateException {
      triggerAbort();
      rethrow;
    } on Exception catch (error, st) {
      triggerAbort();
      AppLogger.instance.error('update', 'download request failed name=$safeName url=$currentUrl', error: error, stackTrace: st);
      throw const UpdateException('下载失败，请检查网络后重试');
    }
    if (response == null) {
      throw const UpdateException('下载失败，请检查网络后重试');
    }
    if (response.statusCode != 200) {
      await response.stream.listen(null, onError: (_, _) {}).cancel();
      AppLogger.instance.warn('update', 'download failed status=${response.statusCode} name=$safeName url=$currentUrl');
      throw UpdateException('下载失败（HTTP ${response.statusCode}）');
    }
    final digest = _DigestSink();
    final hasher = sha256.startChunkedConversion(digest);
    IOSink? sink;
    var streamConsumed = false;
    var received = 0;
    try {
      sink = target.openWrite();
      streamConsumed = true;
      await for (final chunk in response.stream.timeout(const Duration(seconds: 60))) {
        if (cancelled?.call() ?? false) {
          triggerAbort();
          throw UpdateCancelled();
        }
        if (received + chunk.length > asset.size) {
          triggerAbort();
          throw const UpdateException('安装包大小超出预期');
        }
        sink.add(chunk);
        hasher.add(chunk);
        received += chunk.length;
        onProgress?.call((received / asset.size).clamp(0, 1));
      }
      final openSink = sink;
      sink = null;
      await openSink.close();
    } on UpdateCancelled {
      try {
        await sink?.close();
      } catch (_) {}
      if (await target.exists()) await target.delete();
      AppLogger.instance.info('update', 'download cancelled name=$safeName bytes=$received');
      rethrow;
    } on UpdateException {
      try {
        await sink?.close();
      } catch (_) {}
      if (await target.exists()) await target.delete();
      AppLogger.instance.error('update', 'download oversized name=$safeName bytes=$received expected=${asset.size}');
      rethrow;
    } on Exception catch (error, st) {
      triggerAbort();
      if (!streamConsumed) {
        unawaited(response.stream.listen(null, onError: (_, _) {}).cancel());
      }
      try {
        await sink?.close();
      } catch (_) {}
      if (await target.exists()) await target.delete();
      AppLogger.instance.error('update', 'download interrupted name=$safeName bytes=$received', error: error, stackTrace: st);
      throw const UpdateException('下载中断，请重试');
    }
    hasher.close();
    if (received != asset.size || (asset.sha256 != null && digest.value.toString() != asset.sha256)) {
      if (await target.exists()) await target.delete();
      AppLogger.instance.error('update', 'download checksum mismatch name=$safeName received=$received expected=${asset.size}');
      throw const UpdateException('安装包校验失败，请重试');
    }
    AppLogger.instance.info('update', 'download complete name=$safeName bytes=$received');
    return target;
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
