import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:path/path.dart' as p;
import 'package:relay_crypto/relay_crypto.dart';

import '../core/app_logger.dart';
import '../core/binding.dart';
import '../core/models.dart';
import '../core/relay_api.dart';
import '../core/store.dart';
import '../transfer/block_transport.dart';
import '../transfer/payload_io.dart';
import '../transfer/receive_service.dart';
import '../transfer/send_service.dart';

class Transfer {
  Transfer({required this.id, required this.title, required this.outgoing});

  final String id;
  final String title;
  final bool outgoing;
  final CancelToken cancel = CancelToken();
  TransferProgress? progress;
  Object? error;
  bool finished = false;
}

class ItemView {
  const ItemView({required this.item, this.opened, this.error});

  final RelayItem item;
  final OpenedItem? opened;
  final Object? error;

  bool get undecryptable => error is UndecryptableException;
}

class AppController extends ChangeNotifier {
  AppController({
    required this.binding,
    required this.store,
    required this.transport,
    required this.workDir,
    Directory? supportDir,
    AppLogger? logger,
    DateTime Function()? clock,
  })  : _cacheRoot = supportDir ?? workDir,
        _logger = logger ?? AppLogger.instance,
        _clock = clock ?? DateTime.now;

  static const pickedKey = 'relay.picked';
  static const cachedReceivedKey = 'relay.received_index';
  static const prefsKey = 'relay.prefs';

  final BindingService binding;
  final KeyValueStore store;
  final BlockTransport transport;
  final Directory workDir;
  final Directory _cacheRoot;
  final AppLogger _logger;
  final DateTime Function() _clock;

  DeviceCredentials? credentials;
  bool ready = false;
  bool refreshing = false;
  String? notice;
  int noticeSeq = 0;
  bool noticeIsError = false;
  ThemeMode themeMode = ThemeMode.system;
  String defaultExpiresIn = '24h';
  bool defaultDeleteAfterPickup = false;
  List<TrustedDevice> devices = const [];
  List<ItemView> items = const [];
  Map<String, OutboxJob> outbox = const {};
  final Map<String, Transfer> transfers = {};
  final Map<String, ReceivedContent> received = {};
  Set<String> picked = {};
  Set<String> _serverListedIds = {};
  final Map<String, OpenedItem> _opened = {};
  final Map<String, ItemView> _cachedViews = {};
  final Map<String, Map<String, dynamic>> _receivedIndex = {};
  final Map<String, Future<SendResult>> _inflightResumes = {};
  final Map<String, Future<ReceivedContent>> _inflightReceives = {};
  RelayApi? _api;
  Future<void>? _refreshing;
  bool _refreshQueued = false;
  int _sessionEpoch = 0;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  Directory get _receivedRoot => Directory(p.join(_cacheRoot.path, 'received'));
  Directory get _outboxRoot => Directory(p.join(_cacheRoot.path, 'outbox'));

  bool get bound => credentials != null;
  RelayApi get api => _api ??= binding.apiFor(credentials!);

  List<TrustedDevice> get otherUsableDevices => [
        for (final d in devices)
          if (d.device.deviceId != credentials?.deviceId && d.usable && d.device.hasKeys) d,
      ];

  List<TrustedDevice> get changedDevices => [
        for (final d in devices)
          if (d.trust == TrustState.changed) d,
      ];

  SendService get _sender => SendService(
        api: api,
        me: credentials!,
        transport: transport,
        workDir: workDir,
        outboxDir: _outboxRoot,
        store: store,
        recipients: recipients,
      );

  ReceiveService get _receiver => ReceiveService(
        api: api,
        me: credentials!,
        transport: transport,
        workDir: workDir,
        receivedRoot: _receivedRoot,
      );

  void _setNotice(String message, {bool isError = true}) {
    notice = message;
    noticeIsError = isError;
    noticeSeq++;
  }

  ThemeMode _parseThemeMode(String? value) => switch (value) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };

  Future<void> updatePrefs({ThemeMode? themeMode, String? defaultExpiresIn, bool? defaultDeleteAfterPickup}) async {
    if (themeMode != null) this.themeMode = themeMode;
    if (defaultExpiresIn != null) this.defaultExpiresIn = defaultExpiresIn;
    if (defaultDeleteAfterPickup != null) this.defaultDeleteAfterPickup = defaultDeleteAfterPickup;
    await store.writeJson(prefsKey, {
      'themeMode': this.themeMode.name,
      'defaultExpiresIn': this.defaultExpiresIn,
      'defaultDeleteAfterPickup': this.defaultDeleteAfterPickup,
    });
    _logger.info(
      'app',
      'prefs updated theme=${this.themeMode.name} expires=${this.defaultExpiresIn} dap=${this.defaultDeleteAfterPickup}',
    );
    notifyListeners();
  }

  Future<void> init() async {
    _logger.info('app', 'init start');
    try {
      for (final name in const ['picked', 'inbox', 'exports', 'shared_staging']) {
        final dir = Directory(p.join(workDir.path, name));
        if (await dir.exists()) await dir.delete(recursive: true);
      }

      final prefsJson = await store.readJson(prefsKey);
      if (prefsJson is Map) {
        themeMode = _parseThemeMode(prefsJson['themeMode'] as String?);
        final expires = prefsJson['defaultExpiresIn'];
        if (expires is String && expires.isNotEmpty) defaultExpiresIn = expires;
        final dap = prefsJson['defaultDeleteAfterPickup'];
        if (dap is bool) defaultDeleteAfterPickup = dap;
      }

      credentials = await binding.load();
      final pickedJson = await store.readJson(pickedKey);
      if (pickedJson is List) picked = pickedJson.cast<String>().toSet();

      if (credentials != null) {
        await _loadReceivedCache();
        outbox = await _sender.pendingJobs();
      }
      final removedOrphans = await _cleanOrphanReceivedDirs();
      _logger.info(
        'app',
        'init complete bound=$bound cachedReceived=${received.length} outbox=${outbox.length} removedOrphans=$removedOrphans',
      );
    } catch (error, st) {
      _logger.error('app', 'init failed', error: error, stackTrace: st);
      _setNotice('读取本地数据失败：$error');
    }
    ready = true;
    notifyListeners();
    if (bound) unawaited(refresh());
  }

  Future<void> _loadReceivedCache() async {
    received.clear();
    _cachedViews.clear();
    _receivedIndex.clear();
    final raw = await store.readJson(cachedReceivedKey);
    if (raw is! Map) return;
    final now = _clock();
    var dirty = false;
    for (final entry in raw.entries) {
      final id = entry.key;
      final value = entry.value;
      if (id is! String || value is! Map) {
        dirty = true;
        continue;
      }
      final map = value.cast<String, dynamic>();
      try {
        final ownerDeviceId = map['deviceId'];
        if (ownerDeviceId != null && ownerDeviceId != credentials!.deviceId) {
          dirty = true;
          continue;
        }
        final retainedUntil = DateTime.parse(map['retainedUntil'] as String);
        if (!retainedUntil.isAfter(now)) {
          dirty = true;
          continue;
        }
        final itemJson = (map['item'] as Map).cast<String, dynamic>();
        final manifestJson = (map['manifest'] as Map).cast<String, dynamic>();
        final item = RelayItem.fromJson(itemJson);
        final manifest = Manifest.fromJson(manifestJson);
        final rawFiles = (map['files'] as List? ?? const []);
        final files = <ReceivedFile>[];
        var filesValid = true;
        for (final f in rawFiles) {
          final fm = (f as Map).cast<String, dynamic>();
          final path = fm['path'] as String;
          if (!await File(path).exists()) {
            filesValid = false;
            break;
          }
          files.add(ReceivedFile(
            path: path,
            name: fm['name'] as String,
            mime: fm['mime'] as String? ?? 'application/octet-stream',
            size: fm['size'] as int,
          ));
        }
        if (!filesValid) {
          dirty = true;
          continue;
        }
        final kind = map['kind'] as String? ?? manifest.kind;
        final text = map['text'] as String?;
        received[id] = ReceivedContent(kind: kind, text: text, files: files);
        _cachedViews[id] = ItemView(
          item: item,
          opened: OpenedItem(
            item: item,
            manifest: manifest,
            fileKey: Uint8List(0),
            salt: Uint8List(0),
            plaintextSize: item.plaintextSize,
          ),
        );
        _receivedIndex[id] = map;
      } catch (_) {
        dirty = true;
      }
    }
    if (dirty) {
      if (_receivedIndex.isEmpty) {
        await store.delete(cachedReceivedKey);
      } else {
        await store.writeJson(cachedReceivedKey, _receivedIndex);
      }
    }
    if (_cachedViews.isNotEmpty) {
      items = _cachedViews.values.toList()..sort((a, b) => b.item.createdAt.compareTo(a.item.createdAt));
    }
  }

  Future<int> _cleanOrphanReceivedDirs() async {
    var removed = 0;
    if (await _receivedRoot.exists()) {
      await for (final entity in _receivedRoot.list()) {
        final name = p.basename(entity.path);
        if (entity is Directory) {
          if (!received.containsKey(name)) {
            await entity.delete(recursive: true);
            removed++;
          }
        } else {
          await entity.delete();
          removed++;
        }
      }
    }
    final legacyReceived = Directory(p.join(workDir.path, 'received'));
    if (p.normalize(_receivedRoot.path) != p.normalize(legacyReceived.path) && await legacyReceived.exists()) {
      await legacyReceived.delete(recursive: true);
      removed++;
    }
    return removed;
  }

  DateTime _retainedUntilFor(RelayItem item, DateTime now) {
    if (item.deleteAfterPickup) {
      final minRetain = now.add(const Duration(hours: 24));
      final maxRetain = now.add(const Duration(days: 7));
      if (item.expiresAt.isBefore(minRetain)) return minRetain;
      if (item.expiresAt.isAfter(maxRetain)) return maxRetain;
      return item.expiresAt;
    }
    return item.expiresAt;
  }

  Map<String, Object?> _itemToJson(RelayItem item) => {
        'itemId': item.itemId,
        'pickupCode': item.pickupCode,
        'senderDeviceId': item.senderDeviceId,
        'plaintextSize': item.plaintextSize,
        'sizeBytes': item.sizeBytes,
        'blockCount': item.blockCount,
        'inline': item.inline,
        'deleteAfterPickup': item.deleteAfterPickup,
        'expiresAt': item.expiresAt.toUtc().toIso8601String(),
        'createdAt': item.createdAt.toUtc().toIso8601String(),
        'pickedAt': item.pickedAt?.toUtc().toIso8601String(),
        'header': item.header,
        'signature': item.signature,
        'decryptable': item.decryptable,
      };

  Future<void> _persistReceived(ItemView view, ReceivedContent content) async {
    final item = view.item;
    final opened = view.opened!;
    final manifest = opened.manifest;
    final retainedUntil = _retainedUntilFor(item, _clock());
    final filesJson = <Map<String, Object?>>[];
    for (var i = 0; i < content.files.length; i++) {
      final file = content.files[i];
      final sha = i < manifest.entries.length ? manifest.entries[i].sha256 : '';
      filesJson.add({
        'name': file.name,
        'mime': file.mime,
        'size': file.size,
        'sha256': sha,
        'path': file.path,
      });
    }
    _receivedIndex[item.itemId] = {
      'deviceId': credentials!.deviceId,
      'kind': content.kind,
      'text': content.text,
      'files': filesJson,
      'expiresAt': item.expiresAt.toUtc().toIso8601String(),
      'retainedUntil': retainedUntil.toUtc().toIso8601String(),
      'item': _itemToJson(item),
      'manifest': manifest.toJson(),
    };
    _cachedViews[item.itemId] = view;
    await store.writeJson(cachedReceivedKey, _receivedIndex);
  }

  Future<void> _removeReceivedIndex(String itemId) async {
    _cachedViews.remove(itemId);
    if (_receivedIndex.remove(itemId) != null) {
      if (_receivedIndex.isEmpty) {
        await store.delete(cachedReceivedKey);
      } else {
        await store.writeJson(cachedReceivedKey, _receivedIndex);
      }
    }
  }

  bool _isTransferActive(String id) {
    final t = transfers[id];
    return t != null && t.error == null && !t.finished;
  }

  Future<int> computeCacheBytes() async {
    var total = 0;
    final dirs = [
      _receivedRoot,
      Directory(p.join(workDir.path, 'inbox')),
      Directory(p.join(workDir.path, 'picked')),
      Directory(p.join(workDir.path, 'exports')),
    ];
    for (final dir in dirs) {
      if (!await dir.exists()) continue;
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } on FileSystemException catch (_) {}
        }
      }
    }
    return total;
  }

  Future<void> clearLocalCache() async {
    final dirs = [
      _receivedRoot,
      Directory(p.join(workDir.path, 'picked')),
      Directory(p.join(workDir.path, 'exports')),
    ];
    for (final dir in dirs) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
    final inboxDir = Directory(p.join(workDir.path, 'inbox'));
    if (await inboxDir.exists()) {
      await for (final entity in inboxDir.list()) {
        final id = p.basename(entity.path);
        if (_isTransferActive('recv-$id')) continue;
        await entity.delete(recursive: true);
      }
    }
    received.clear();
    _cachedViews.clear();
    _receivedIndex.clear();
    _opened.removeWhere((id, _) => !_serverListedIds.contains(id));
    items = items.where((v) => _serverListedIds.contains(v.item.itemId)).toList();
    await store.delete(cachedReceivedKey);
    _logger.info('app', 'local cache cleared');
    notifyListeners();
  }

  void _setCredentials(DeviceCredentials? value) {
    _sessionEpoch++;
    _api?.close();
    _api = null;
    credentials = value;
    devices = const [];
    items = const [];
    outbox = const {};
    picked = {};
    _serverListedIds = {};
    _opened.clear();
    received.clear();
    _cachedViews.clear();
    _receivedIndex.clear();
    _inflightResumes.clear();
    _inflightReceives.clear();
  }

  Future<void> bindWithUri(String uri, String deviceName) async {
    _logger.info('app', 'bindWithUri start');
    final creds = await binding.bindWithUri(uri, deviceName: deviceName);
    await store.delete(pickedKey);
    await store.delete(cachedReceivedKey);
    await store.delete(SendService.outboxKey);
    _setCredentials(creds);
    notice = null;
    noticeIsError = false;
    _logger.info('app', 'bindWithUri success device=${creds.deviceId}');
    notifyListeners();
    unawaited(refresh());
  }

  Future<void> bindWithLicenseKey(String licenseKey, String deviceName) async {
    _logger.info('app', 'bindWithLicenseKey start');
    final creds = await binding.bindWithLicenseKey(licenseKey, deviceName: deviceName);
    await store.delete(pickedKey);
    await store.delete(cachedReceivedKey);
    await store.delete(SendService.outboxKey);
    _setCredentials(creds);
    notice = null;
    noticeIsError = false;
    _logger.info('app', 'bindWithLicenseKey success device=${creds.deviceId}');
    notifyListeners();
    unawaited(refresh());
  }

  Future<void> unbind({String? reason}) async {
    _logger.info('app', 'unbind start device=${credentials?.deviceId} reason=${reason ?? 'user'}');
    for (final transfer in transfers.values) {
      transfer.cancel.cancel();
    }
    transfers.clear();
    final oldReceivedRoot = _receivedRoot;
    final oldOutboxRoot = _outboxRoot;
    final oldWorkDir = workDir;
    _setCredentials(null);
    if (reason != null) {
      _setNotice(reason, isError: true);
    } else {
      notice = null;
      noticeIsError = false;
    }
    notifyListeners();
    await binding.reset();
    await store.delete(SendService.outboxKey);
    await store.delete(pickedKey);
    await store.delete(cachedReceivedKey);
    final dirs = <String>{
      p.normalize(oldReceivedRoot.path),
      p.normalize(oldOutboxRoot.path),
      p.normalize(p.join(oldWorkDir.path, 'outbox')),
      p.normalize(p.join(oldWorkDir.path, 'inbox')),
      p.normalize(p.join(oldWorkDir.path, 'received')),
      p.normalize(p.join(oldWorkDir.path, 'picked')),
      p.normalize(p.join(oldWorkDir.path, 'exports')),
      p.normalize(p.join(oldWorkDir.path, 'shared_staging')),
    };
    for (final path in dirs) {
      final dir = Directory(path);
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } on FileSystemException catch (_) {}
    }
  }

  Future<bool> _handleAuthError(Object error, {int? epoch}) async {
    if ((epoch != null && _sessionEpoch != epoch) || credentials == null) return false;
    if (error is RelayApiException && (error.code == 'device_inactive' || error.code == 'unauthorized')) {
      _logger.warn('app', 'auth error detected code=${error.code}, triggering unbind');
      await unbind(reason: error.code == 'device_inactive' ? '此设备已被释放，请在电脑端重新扫码绑定' : '设备未授权，请在电脑端重新扫码绑定');
      return true;
    }
    return false;
  }

  Future<void> refresh() {
    if (_refreshing != null) {
      _refreshQueued = true;
      return _refreshing!;
    }
    _refreshing = _refreshLoop().whenComplete(() => _refreshing = null);
    return _refreshing!;
  }

  Future<void> _refreshLoop() async {
    do {
      _refreshQueued = false;
      await _refresh();
    } while (_refreshQueued && credentials != null);
  }

  Future<void> _refresh() async {
    final epoch = _sessionEpoch;
    final me = credentials;
    if (me == null) return;
    _logger.debug('app', 'refresh start device=${me.deviceId}');
    refreshing = true;
    notifyListeners();
    try {
      if (me.shouldRefresh(_clock())) {
        try {
          final refreshed = await binding.refresh(me, shouldPersist: () => _sessionEpoch == epoch);
          if (_sessionEpoch != epoch || credentials == null) return;
          credentials = refreshed;
        } on BindException catch (error) {
          if (_sessionEpoch != epoch || credentials == null) return;
          _logger.warn('app', 'entitlement refresh rejected', error: error);
          _setNotice(error.message);
        }
      }
      await _loadDevices();
      if (_sessionEpoch != epoch || credentials == null) return;
      final list = await api.listItems();
      if (_sessionEpoch != epoch || credentials == null) return;
      final pending = await _sender.pendingJobs();
      if (_sessionEpoch != epoch || credentials == null) return;
      outbox = pending;
      final views = <ItemView>[];
      for (final item in list) {
        views.add(await _view(item));
        if (_sessionEpoch != epoch || credentials == null) return;
      }
      final now = _clock();
      final expiredIds = <String>[];
      for (final entry in _receivedIndex.entries) {
        final retainedUntil = DateTime.tryParse(entry.value['retainedUntil'] as String? ?? '');
        if (retainedUntil == null || !retainedUntil.isAfter(now)) {
          expiredIds.add(entry.key);
        }
      }
      if (expiredIds.isNotEmpty) {
        for (final id in expiredIds) {
          _receivedIndex.remove(id);
          _cachedViews.remove(id);
          received.remove(id);
        }
        if (_receivedIndex.isEmpty) {
          await store.delete(cachedReceivedKey);
        } else {
          await store.writeJson(cachedReceivedKey, _receivedIndex);
        }
        if (_sessionEpoch != epoch || credentials == null) return;
        for (final id in expiredIds) {
          try {
            await _receiver.clearReceived(id);
          } catch (_) {}
          if (_sessionEpoch != epoch || credentials == null) return;
        }
      }
      final listed = {for (final item in list) item.itemId};
      _serverListedIds = listed;
      final retained = <ItemView>[];
      final seen = <String>{...listed};
      for (final v in items) {
        final id = v.item.itemId;
        if (!seen.contains(id) && received.containsKey(id)) {
          retained.add(v);
          seen.add(id);
        }
      }
      for (final entry in _cachedViews.entries) {
        if (!seen.contains(entry.key) && received.containsKey(entry.key)) {
          retained.add(entry.value);
          seen.add(entry.key);
        }
      }
      items = [...views, ...retained];
      _opened.removeWhere((id, _) => !listed.contains(id) && !received.containsKey(id));
      final validPicked = picked.intersection({..._serverListedIds, ...received.keys});
      if (validPicked.length != picked.length) {
        picked = validPicked;
        await store.writeJson(pickedKey, picked.toList());
        if (_sessionEpoch != epoch || credentials == null) return;
      }
      if (notice != null && notice!.startsWith('刷新失败')) {
        notice = null;
        noticeIsError = false;
      }
      _logger.debug('app', 'refresh complete devices=${devices.length} serverItems=${views.length} retained=${retained.length} outbox=${outbox.length}');
    } catch (error, st) {
      if (_sessionEpoch != epoch || credentials == null) return;
      if (!await _handleAuthError(error, epoch: epoch)) {
        _logger.warn('app', 'refresh failed', error: error, stackTrace: st);
        _setNotice('刷新失败：$error');
      }
    } finally {
      refreshing = false;
      notifyListeners();
    }
  }

  Future<ItemView> _view(RelayItem item) async {
    final cached = _opened[item.itemId];
    if (cached != null) {
      final senderTrusted = item.senderDeviceId == credentials?.deviceId || _senderKey(item.senderDeviceId) != null;
      if (senderTrusted && cached.item.signature == item.signature) {
        return ItemView(item: item, opened: cached);
      }
      _opened.remove(item.itemId);
    }
    try {
      final opened = await _receiver.open(item, _senderKey);
      _opened[item.itemId] = opened;
      return ItemView(item: item, opened: opened);
    } catch (error) {
      return ItemView(item: item, error: error);
    }
  }

  Future<List<TrustedDevice>> _loadDevices() async {
    final epoch = _sessionEpoch;
    final me = credentials;
    if (me == null) return const [];
    final remote = await api.listDevices();
    if (_sessionEpoch != epoch || credentials == null) return const [];
    final reconciled = await binding.reconcile(me, remote, shouldPersist: () => _sessionEpoch == epoch);
    if (_sessionEpoch != epoch || credentials == null) return const [];
    devices = reconciled;
    return devices;
  }

  List<int>? _senderKey(String deviceId) {
    final match = devices.where((d) => d.device.deviceId == deviceId && d.usable && d.device.hasKeys).firstOrNull;
    return match == null ? null : base64UrlDecodeNoPad(match.device.ed25519PublicKey!);
  }

  Future<List<RelayDevice>> recipients() async {
    final list = await _loadDevices();
    final me = credentials;
    if (me == null) throw const TransferCancelled();
    final usable = [for (final d in list) if (d.usable && d.device.hasKeys) d.device];
    if (!usable.any((d) => d.deviceId == me.deviceId)) {
      throw const TransferException('服务器上的本机公钥与本地不一致，请解除绑定后重新扫码');
    }
    return usable;
  }

  Future<void> trustDevice(RelayDevice device) async {
    final epoch = _sessionEpoch;
    if (credentials == null) return;
    _logger.info('app', 'trustDevice device=${device.deviceId}');
    await binding.trustCurrentKey(device);
    if (_sessionEpoch != epoch || credentials == null) return;
    _opened.clear();
    await refresh();
  }

  String deviceName(String deviceId) {
    if (deviceId == credentials?.deviceId) return '本机';
    return devices.where((d) => d.device.deviceId == deviceId).firstOrNull?.device.displayName ?? '已移除的设备';
  }

  void _progress(Transfer transfer, TransferProgress progress) {
    transfer.progress = progress;
    final now = DateTime.now();
    if (now.difference(_lastNotify) > const Duration(milliseconds: 120) || progress.done == progress.total) {
      _lastNotify = now;
      notifyListeners();
    }
  }

  Future<T> _run<T>(Transfer transfer, Future<T> Function() body, {required int epoch}) async {
    transfers[transfer.id] = transfer;
    notifyListeners();
    try {
      final result = await body();
      transfer.finished = true;
      transfers.remove(transfer.id);
      return result;
    } catch (error) {
      transfer.error = error;
      if (error is TransferCancelled || _sessionEpoch != epoch) {
        transfers.remove(transfer.id);
      } else if (await _handleAuthError(error, epoch: epoch)) {
        transfers.remove(transfer.id);
      }
      rethrow;
    } finally {
      notifyListeners();
    }
  }

  void dismissTransfer(String id) {
    transfers.remove(id);
    notifyListeners();
  }

  Future<SendResult> send(SendDraft draft, {required String title}) {
    final epoch = _sessionEpoch;
    if (credentials == null) return Future<SendResult>.error(const TransferCancelled());
    _logger.info('app', 'send start kind=${draft.kind} entries=${draft.entries.length}');
    final beforeOutbox = outbox.keys.toSet();
    final transfer = Transfer(id: 'send-${DateTime.now().microsecondsSinceEpoch}', title: title, outgoing: true);
    return _run(transfer, () async {
      try {
        final result = await _sender.send(draft, onProgress: (p) => _progress(transfer, p), cancel: transfer.cancel);
        if (_sessionEpoch != epoch || credentials == null) throw const TransferCancelled();
        _logger.info('app', 'send complete item=${result.itemId} code=${result.pickupCode}');
        unawaited(refresh());
        return result;
      } catch (_) {
        if (_sessionEpoch == epoch && credentials != null) {
          final jobs = await _sender.pendingJobs();
          if (_sessionEpoch == epoch && credentials != null) {
            outbox = jobs;
            if (outbox.keys.any((id) => !beforeOutbox.contains(id))) {
              transfers.remove(transfer.id);
            }
          }
        }
        rethrow;
      }
    }, epoch: epoch);
  }

  Future<SendResult> sendDiagnosticLog(File logFile) async {
    final entry = await SourceEntry.fromFile(logFile.path);
    return send(
      SendDraft(
        kind: 'files',
        entries: [entry],
        expiresIn: '24h',
        deleteAfterPickup: false,
      ),
      title: '诊断日志',
    );
  }

  Future<SendResult> resumeSend(OutboxJob job) {
    final transferId = 'send-${job.itemId}';
    final inflight = _inflightResumes[transferId];
    if (inflight != null && _isTransferActive(transferId)) return inflight;
    if (_isTransferActive(transferId)) {
      return Future<SendResult>.error(const TransferException('该任务正在发送中'));
    }
    final epoch = _sessionEpoch;
    if (credentials == null) return Future<SendResult>.error(const TransferCancelled());
    _logger.info('app', 'resumeSend start item=${job.itemId}');
    final transfer = Transfer(id: transferId, title: job.summary, outgoing: true);
    Future<SendResult>? self;
    final future = () async {
      try {
        return await _run(transfer, () async {
          var failed = false;
          try {
            final result = await _sender.resume(job, onProgress: (p) => _progress(transfer, p), cancel: transfer.cancel);
            if (_sessionEpoch != epoch || credentials == null) throw const TransferCancelled();
            _logger.info('app', 'resumeSend complete item=${result.itemId}');
            return result;
          } catch (_) {
            failed = true;
            rethrow;
          } finally {
            if (_sessionEpoch == epoch && credentials != null) {
              final jobs = await _sender.pendingJobs();
              if (_sessionEpoch == epoch && credentials != null) {
                outbox = jobs;
                if (failed && outbox.containsKey(job.itemId)) {
                  transfers.remove(transfer.id);
                }
                unawaited(refresh());
              }
            }
          }
        }, epoch: epoch);
      } finally {
        if (identical(_inflightResumes[transferId], self)) {
          _inflightResumes.remove(transferId);
        }
      }
    }();
    self = future;
    _inflightResumes[transferId] = future;
    return future;
  }

  Future<void> discardSend(OutboxJob job) async {
    final epoch = _sessionEpoch;
    if (credentials == null) return;
    _logger.info('app', 'discardSend item=${job.itemId}');
    try {
      await _sender.discard(job.itemId);
    } catch (error) {
      if (_sessionEpoch != epoch || credentials == null) return;
      if (await _handleAuthError(error, epoch: epoch)) return;
      rethrow;
    }
    if (_sessionEpoch != epoch || credentials == null) return;
    final jobs = await _sender.pendingJobs();
    if (_sessionEpoch != epoch || credentials == null) return;
    outbox = jobs;
    notifyListeners();
  }

  Future<ItemView> findByCode(String code) async {
    final epoch = _sessionEpoch;
    if (credentials == null) throw const TransferCancelled();
    try {
      final item = await api.findByCode(code.trim());
      if (_sessionEpoch != epoch || credentials == null) throw const TransferCancelled();
      final view = await _view(item);
      if (_sessionEpoch != epoch || credentials == null) throw const TransferCancelled();
      _serverListedIds.add(item.itemId);
      if (!items.any((v) => v.item.itemId == item.itemId)) items = [view, ...items];
      notifyListeners();
      return view;
    } catch (error) {
      if (_sessionEpoch == epoch && credentials != null) {
        await _handleAuthError(error, epoch: epoch);
      }
      rethrow;
    }
  }

  Future<ReceivedContent> receive(ItemView view) {
    final opened = view.opened;
    if (opened == null) return Future<ReceivedContent>.error(view.error ?? const UndecryptableException());
    final item = opened.item;
    final transferId = 'recv-${item.itemId}';
    final inflight = _inflightReceives[transferId];
    if (inflight != null && _isTransferActive(transferId)) return inflight;
    if (_isTransferActive(transferId)) {
      return Future<ReceivedContent>.error(const TransferException('该取件正在下载中'));
    }
    final epoch = _sessionEpoch;
    if (credentials == null) return Future<ReceivedContent>.error(const TransferCancelled());
    _logger.info('app', 'receive start item=${item.itemId} kind=${opened.manifest.kind}');
    final transfer = Transfer(id: transferId, title: item.pickupCode, outgoing: false);
    Future<ReceivedContent>? self;
    final future = () async {
      try {
        return await _run(transfer, () async {
          final content = await _receiver.download(opened, onProgress: (p) => _progress(transfer, p), cancel: transfer.cancel);
          if (_sessionEpoch != epoch || credentials == null) throw const TransferCancelled();
          received[item.itemId] = content;
          picked.add(item.itemId);
          await store.writeJson(pickedKey, picked.toList());
          if (_sessionEpoch != epoch || credentials == null) throw const TransferCancelled();
          await _persistReceived(view, content);
          if (_sessionEpoch != epoch || credentials == null) throw const TransferCancelled();
          if (item.senderDeviceId != credentials!.deviceId) {
            try {
              final deleted = await api.ack(item.itemId);
              if (_sessionEpoch == epoch && (deleted || item.deleteAfterPickup)) {
                _serverListedIds.remove(item.itemId);
              }
            } on RelayApiException catch (error) {
              if (_sessionEpoch == epoch && !await _handleAuthError(error, epoch: epoch)) {
                _logger.warn('app', 'ack failed item=${item.itemId} code=${error.code}', error: error);
                _setNotice('取件回执发送失败：$error');
              }
            }
          }
          _logger.info('app', 'receive complete item=${item.itemId} files=${content.files.length}');
          return content;
        }, epoch: epoch);
      } finally {
        if (identical(_inflightReceives[transferId], self)) {
          _inflightReceives.remove(transferId);
        }
      }
    }();
    self = future;
    _inflightReceives[transferId] = future;
    return future;
  }

  Future<void> deleteItem(RelayItem item) async {
    final epoch = _sessionEpoch;
    if (credentials == null) return;
    _logger.info('app', 'deleteItem item=${item.itemId}');
    try {
      await api.deleteItem(item.itemId);
    } on RelayApiException catch (error) {
      if (_sessionEpoch != epoch || credentials == null) return;
      if (await _handleAuthError(error, epoch: epoch)) return;
      if (error.code != 'item_not_found' && error.code != 'item_expired') rethrow;
    }
    if (_sessionEpoch != epoch || credentials == null) return;
    items = items.where((v) => v.item.itemId != item.itemId).toList();
    _opened.remove(item.itemId);
    _serverListedIds.remove(item.itemId);
    received.remove(item.itemId);
    if (picked.remove(item.itemId)) {
      await store.writeJson(pickedKey, picked.toList());
      if (_sessionEpoch != epoch || credentials == null) return;
    }
    await _removeReceivedIndex(item.itemId);
    if (_sessionEpoch != epoch || credentials == null) return;
    await _receiver.clearReceived(item.itemId);
    if (_sessionEpoch != epoch || credentials == null) return;
    notifyListeners();
  }

  void clearNotice() {
    notice = null;
    noticeIsError = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _api?.close();
    super.dispose();
  }
}
