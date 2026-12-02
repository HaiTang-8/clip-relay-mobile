import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clip_relay/app/app_controller.dart';
import 'package:clip_relay/core/binding.dart';
import 'package:clip_relay/core/config.dart';
import 'package:clip_relay/core/models.dart';
import 'package:clip_relay/core/relay_api.dart';
import 'package:clip_relay/core/store.dart';
import 'package:clip_relay/platform/share_intake.dart';
import 'package:clip_relay/transfer/block_transport.dart';
import 'package:clip_relay/transfer/payload_io.dart';
import 'package:clip_relay/transfer/send_service.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:relay_crypto/relay_crypto.dart';

import 'support/fake_relay.dart';

void main() {
  late FakeRelay relay;
  late Directory tmp;
  late FakeDevice pc;
  late MemoryKeyValueStore store;
  late AppController controller;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('relay-controller');
    relay = FakeRelay();
    pc = FakeDevice(deviceId: 'pc-1', platform: 'darwin', keys: await generateDeviceKeys(), name: 'PC');
    relay.devices[pc.deviceId] = pc;
    relay.bindTokens['bt'] = pc.deviceId;
    store = MemoryKeyValueStore();
    final binding = BindingService(
      config: const AppConfig(licenseServerUrl: '', publicKey: '', transportPublicKey: '', requireTrustRoots: false),
      store: store,
      platform: 'android',
      clientFactory: relay.clientFactory,
    );
    await binding.bindWithUri(
      buildBindUri(BindUri(
        server: 'https://relay.test',
        bindToken: 'bt',
        deviceId: pc.deviceId,
        fingerprint: pc.keys!.fingerprintHex,
        pairingSecret: base64UrlEncodeNoPad(generateFileKey()),
      )),
      deviceName: 'Phone',
    );
    controller = AppController(binding: binding, store: store, transport: MemoryBlockTransport(relay), workDir: Directory('${tmp.path}/work'));
  });

  tearDown(() => tmp.delete(recursive: true));

  Future<String> pcSendsFile({required bool deleteAfterPickup}) async {
    final me = DeviceCredentials(
      serverUrl: 'https://relay.test',
      deviceId: pc.deviceId,
      deviceName: 'PC',
      platform: 'darwin',
      keys: pc.keys!,
      subscriptionId: relay.subscriptionId,
      license: const {'entitlement': <String, dynamic>{}},
      boundVia: 'test',
    );
    final api = RelayApi(Uri.parse(me.serverUrl), client: relay.client, identity: DeviceIdentity.of(me));
    final file = File('${tmp.path}/report.pdf')..writeAsStringSync('pdf body');
    final result = await SendService(
      api: api,
      me: me,
      transport: MemoryBlockTransport(relay),
      workDir: Directory('${tmp.path}/pc'),
      store: MemoryKeyValueStore(),
      recipients: () async => [for (final d in await api.listDevices()) if (d.hasKeys) d],
    ).send(
      SendDraft(kind: 'files', entries: [await SourceEntry.fromFile(file.path)], deleteAfterPickup: deleteAfterPickup),
      onProgress: (_) {},
      cancel: CancelToken(),
    );
    return result.itemId;
  }

  test('init removes plaintext left over from a previous session', () async {
    final stale = File('${tmp.path}/work/received/old/secret.txt')..createSync(recursive: true);
    final picked = File('${tmp.path}/work/picked/1/a.bin')..createSync(recursive: true);
    await controller.init();
    expect(stale.existsSync(), isFalse);
    expect(picked.existsSync(), isFalse);
    expect(controller.bound, isTrue);
  });

  test('delete-after-pickup item stays reachable on the picking device until dismissed', () async {
    final itemId = await pcSendsFile(deleteAfterPickup: true);
    await controller.init();
    await controller.refresh();
    final view = controller.items.singleWhere((v) => v.item.itemId == itemId);

    final content = await controller.receive(view);
    expect(relay.items[itemId]!.status, 'deleted');
    expect(File(content.files.single.path).readAsStringSync(), 'pdf body');

    await controller.refresh();
    expect(controller.items.map((v) => v.item.itemId), contains(itemId));
    expect(controller.received[itemId], isNotNull);

    await controller.deleteItem(view.item);
    expect(controller.items.map((v) => v.item.itemId), isNot(contains(itemId)));
    expect(File(content.files.single.path).existsSync(), isFalse);
  });

  test('safeFileName cannot escape the target directory and caps length', () {
    expect(safeFileName('../../etc/passwd', 0), 'passwd');
    expect(safeFileName(r'..\..\evil.txt', 0), 'evil.txt');
    expect(safeFileName('..', 1), 'file-2');
    expect(safeFileName('...', 0), 'file-1');
    expect(safeFileName('/', 0), 'file-1');
    expect(safeFileName(r'\', 0), 'file-1');
    expect(safeFileName('///', 2), 'file-3');
    expect(safeFileName('a\u0000b', 0), 'a_b');
    final long = safeFileName('${'文' * 300}.pdf', 0);
    expect(long.endsWith('.pdf'), isTrue);
    expect(long.length, lessThan(80));
  });

  test('shared bind links are not loaded as send content', () {
    final payload = payloadFromShared([
      SharedMediaFile(path: 'cliprelay://bind?v=1&s=x', type: SharedMediaType.url),
      SharedMediaFile(path: 'hello', type: SharedMediaType.text),
    ]);
    expect(payload.text, 'hello');
  });

  test('cached received item survives restart while expired and orphan files are pruned', () async {
    final supportDir = Directory('${tmp.path}/support');
    final workDir = Directory('${tmp.path}/work');
    final now = DateTime.utc(2026, 6, 1, 12);
    final binding = BindingService(
      config: const AppConfig(licenseServerUrl: '', publicKey: '', transportPublicKey: '', requireTrustRoots: false),
      store: store,
      platform: 'android',
      clientFactory: relay.clientFactory,
    );
    final first = AppController(
      binding: binding,
      store: store,
      transport: MemoryBlockTransport(relay),
      workDir: workDir,
      supportDir: supportDir,
      clock: () => now,
    );
    addTearDown(first.dispose);

    final itemId = await pcSendsFile(deleteAfterPickup: true);
    await first.init();
    await first.refresh();
    final view = first.items.singleWhere((v) => v.item.itemId == itemId);
    final received = await first.receive(view);
    expect(relay.items[itemId]!.status, 'deleted');
    expect(File(received.files.single.path).existsSync(), isTrue);

    final expiredFile = File('${supportDir.path}/received/expired-item/stale.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('expired');
    final orphanFile = File('${supportDir.path}/received/orphan-item/unindexed.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('orphan');
    final strayFile = File('${supportDir.path}/received/stray.bin')
      ..createSync(recursive: true)
      ..writeAsStringSync('stray');

    final index = Map<String, dynamic>.from(await store.readJson(AppController.cachedReceivedKey) as Map);
    index['expired-item'] = {
      ...Map<String, dynamic>.from(index[itemId] as Map),
      'retainedUntil': now.subtract(const Duration(minutes: 1)).toUtc().toIso8601String(),
      'files': [
        {'name': 'stale.txt', 'mime': 'text/plain', 'size': 7, 'sha256': '', 'path': expiredFile.path},
      ],
    };
    await store.writeJson(AppController.cachedReceivedKey, index);

    final restarted = AppController(
      binding: binding,
      store: store,
      transport: MemoryBlockTransport(relay),
      workDir: workDir,
      supportDir: supportDir,
      clock: () => now,
    );
    addTearDown(restarted.dispose);
    await restarted.init();
    await restarted.refresh();

    expect(restarted.received[itemId], isNotNull);
    expect(File(restarted.received[itemId]!.files.single.path).readAsStringSync(), 'pdf body');
    expect(restarted.items.map((v) => v.item.itemId), contains(itemId));
    expect(expiredFile.existsSync(), isFalse);
    expect(orphanFile.existsSync(), isFalse);
    expect(strayFile.existsSync(), isFalse);
    final cleanedIndex = await store.readJson(AppController.cachedReceivedKey) as Map;
    expect(cleanedIndex.containsKey(itemId), isTrue);
    expect(cleanedIndex.containsKey('expired-item'), isFalse);
  });

  test('concurrent refresh queues a follow-up pass instead of dropping updates', () async {
    final firstListStarted = Completer<void>();
    final releaseFirstList = Completer<void>();
    var listCalls = 0;

    final interceptingBinding = BindingService(
      config: const AppConfig(licenseServerUrl: '', publicKey: '', transportPublicKey: '', requireTrustRoots: false),
      store: store,
      platform: 'android',
      clientFactory: () => MockClient((request) async {
        final forwarded = http.Request(request.method, request.url)
          ..headers.addAll(request.headers)
          ..bodyBytes = request.bodyBytes;
        final response = await http.Response.fromStream(await relay.client.send(forwarded));
        if (request.method == 'GET' && request.url.path == '/relay/items') {
          listCalls++;
          if (listCalls == 1) {
            firstListStarted.complete();
            await releaseFirstList.future;
          }
        }
        return response;
      }),
    );

    final concurrentController = AppController(
      binding: interceptingBinding,
      store: store,
      transport: MemoryBlockTransport(relay),
      workDir: Directory('${tmp.path}/work-concurrent'),
    );
    addTearDown(concurrentController.dispose);
    concurrentController.credentials = await interceptingBinding.load();

    final firstRefresh = concurrentController.refresh();
    await firstListStarted.future;

    final itemId = await pcSendsFile(deleteAfterPickup: false);
    final queuedRefresh = concurrentController.refresh();
    releaseFirstList.complete();

    await Future.wait([firstRefresh, queuedRefresh]);
    expect(listCalls, 2);
    expect(concurrentController.items.map((v) => v.item.itemId), contains(itemId));
  });

  test('trustDevice upgrades device to verified and updatePrefs persists across restart', () async {
    final pc2 = FakeDevice(deviceId: 'pc-2', platform: 'win32', keys: await generateDeviceKeys(), name: 'Studio');
    relay.devices[pc2.deviceId] = pc2;

    await controller.init();
    await controller.refresh();
    TrustState trustOf(AppController c, String id) => c.devices.firstWhere((d) => d.device.deviceId == id).trust;

    expect(trustOf(controller, pc2.deviceId), TrustState.firstUse);
    await controller.trustDevice(RelayDevice.fromJson(pc2.toJson()));
    expect(trustOf(controller, pc2.deviceId), TrustState.verified);

    await controller.updatePrefs(
      themeMode: ThemeMode.dark,
      defaultExpiresIn: '7d',
      defaultDeleteAfterPickup: true,
    );
    expect(controller.themeMode, ThemeMode.dark);
    expect(controller.defaultExpiresIn, '7d');
    expect(controller.defaultDeleteAfterPickup, isTrue);

    final restarted = AppController(
      binding: controller.binding,
      store: store,
      transport: MemoryBlockTransport(relay),
      workDir: Directory('${tmp.path}/work'),
    );
    addTearDown(restarted.dispose);
    await restarted.init();
    await restarted.refresh();

    expect(restarted.themeMode, ThemeMode.dark);
    expect(restarted.defaultExpiresIn, '7d');
    expect(restarted.defaultDeleteAfterPickup, isTrue);
    expect(trustOf(restarted, pc2.deviceId), TrustState.verified);
  });

  test('failed block upload refreshes controller outbox immediately', () async {
    final transport = MemoryBlockTransport(relay)..failUploads[0] = 10;
    final failingController = AppController(
      binding: controller.binding,
      store: store,
      transport: transport,
      workDir: Directory('${tmp.path}/work-outbox'),
    );
    addTearDown(failingController.dispose);
    await failingController.init();
    await failingController.refresh();

    final payload = Uint8List(inlineMaxBytes + 4096);
    await expectLater(
      failingController.send(
        SendDraft(kind: 'files', entries: [SourceEntry.bytes(payload, name: 'big.bin', mime: 'application/octet-stream')]),
        title: '1 个文件',
      ),
      throwsA(isA<TransferException>()),
    );
    expect(failingController.outbox, hasLength(1));
  });

  test('validateItemId, RelayItem.fromJson, and CreatedItem.fromJson reject invalid IDs', () {
    expect(() => validateItemId('../..'), throwsFormatException);
    expect(() => validateItemId('a/b'), throwsFormatException);
    expect(() => validateItemId(''), throwsFormatException);
    expect(validateItemId('ri_valid-01'), 'ri_valid-01');

    final nowIso = DateTime.now().toUtc().toIso8601String();
    expect(
      () => RelayItem.fromJson({
        'itemId': '../..',
        'pickupCode': '123456',
        'senderDeviceId': 'pc-1',
        'plaintextSize': 10,
        'sizeBytes': 20,
        'expiresAt': nowIso,
        'createdAt': nowIso,
      }),
      throwsFormatException,
    );
    expect(
      () => CreatedItem.fromJson({
        'itemId': '../..',
        'pickupCode': '123456',
        'inline': true,
        'blocks': const [],
      }),
      throwsFormatException,
    );
  });

  test('sender key change invalidates cached opened item on next refresh', () async {
    final itemId = await pcSendsFile(deleteAfterPickup: false);
    await controller.init();
    await controller.refresh();

    final before = controller.items.singleWhere((v) => v.item.itemId == itemId);
    expect(before.opened, isNotNull);
    expect(before.error, isNull);

    pc.keys = await generateDeviceKeys();
    await controller.refresh();

    final after = controller.items.singleWhere((v) => v.item.itemId == itemId);
    expect(controller.changedDevices.map((d) => d.device.deviceId), contains(pc.deviceId));
    expect(after.opened, isNull);
    expect(after.error, isA<TransferException>());
    await expectLater(controller.receive(after), throwsA(isA<TransferException>()));
  });

  test('in-session delete-after-pickup receive and clearLocalCache remove server-deleted item, and deleteItem is idempotent', () async {
    final dapId = await pcSendsFile(deleteAfterPickup: true);
    final keepId = await pcSendsFile(deleteAfterPickup: false);
    await controller.init();
    await controller.refresh();

    final dapView = controller.items.singleWhere((v) => v.item.itemId == dapId);
    final keepView = controller.items.singleWhere((v) => v.item.itemId == keepId);
    final content = await controller.receive(dapView);
    expect(relay.items[dapId]!.status, 'deleted');
    expect(controller.items.map((v) => v.item.itemId), contains(dapId));

    await controller.clearLocalCache();
    expect(controller.items.map((v) => v.item.itemId), isNot(contains(dapId)));
    expect(controller.items.map((v) => v.item.itemId), contains(keepId));
    expect(controller.received, isEmpty);
    expect(File(content.files.single.path).existsSync(), isFalse);

    relay.items[keepId]!.status = 'deleted';
    await controller.deleteItem(keepView.item);
    expect(controller.items.map((v) => v.item.itemId), isNot(contains(keepId)));

    final expiredId = await pcSendsFile(deleteAfterPickup: false);
    final expiredBinding = BindingService(
      config: const AppConfig(licenseServerUrl: '', publicKey: '', transportPublicKey: '', requireTrustRoots: false),
      store: store,
      platform: 'android',
      clientFactory: () => MockClient((request) async {
        if (request.method == 'DELETE' && request.url.path == '/relay/items/$expiredId') {
          return http.Response(
            jsonEncode({'code': 'item_expired', 'message': 'item_expired'}),
            410,
            headers: {'content-type': 'application/json'},
          );
        }
        final forwarded = http.Request(request.method, request.url)
          ..headers.addAll(request.headers)
          ..bodyBytes = request.bodyBytes;
        return http.Response.fromStream(await relay.client.send(forwarded));
      }),
    );
    final expiredController = AppController(
      binding: expiredBinding,
      store: store,
      transport: MemoryBlockTransport(relay),
      workDir: Directory('${tmp.path}/work-expired'),
    );
    addTearDown(expiredController.dispose);
    await expiredController.init();
    await expiredController.refresh();
    final expiredView = expiredController.items.singleWhere((v) => v.item.itemId == expiredId);

    await expiredController.deleteItem(expiredView.item);
    expect(expiredController.items.map((v) => v.item.itemId), isNot(contains(expiredId)));
  });

  test('unbind racing in-flight refresh does not resurrect credentials or pins', () async {
    final pc2 = FakeDevice(deviceId: 'pc-2', platform: 'win32', keys: await generateDeviceKeys(), name: 'Studio');
    relay.devices[pc2.deviceId] = pc2;

    final entitlementStarted = Completer<void>();
    final releaseEntitlement = Completer<void>();
    final entitlementBinding = BindingService(
      config: const AppConfig(licenseServerUrl: '', publicKey: '', transportPublicKey: '', requireTrustRoots: false),
      store: store,
      platform: 'android',
      clientFactory: () => MockClient((request) async {
        final forwarded = http.Request(request.method, request.url)
          ..headers.addAll(request.headers)
          ..bodyBytes = request.bodyBytes;
        final response = await http.Response.fromStream(await relay.client.send(forwarded));
        if (request.method == 'POST' && request.url.path == '/relay/entitlement' && !entitlementStarted.isCompleted) {
          entitlementStarted.complete();
          await releaseEntitlement.future;
        }
        return response;
      }),
    );
    final racingController = AppController(
      binding: entitlementBinding,
      store: store,
      transport: MemoryBlockTransport(relay),
      workDir: Directory('${tmp.path}/work-race-entitlement'),
      clock: () => DateTime.now().toUtc().add(const Duration(hours: 18)),
    );
    addTearDown(racingController.dispose);
    racingController.credentials = await entitlementBinding.load();

    final firstRefresh = racingController.refresh();
    await entitlementStarted.future;
    await racingController.unbind();
    releaseEntitlement.complete();
    await firstRefresh;

    expect(racingController.bound, isFalse);
    expect(racingController.credentials, isNull);
    expect(await store.readJson(BindingService.credentialsKey), isNull);
    expect(await store.readJson(BindingService.pinsKey), isNull);

    relay.bindTokens['bt-race-2'] = pc.deviceId;
    final devicesStarted = Completer<void>();
    final releaseDevices = Completer<void>();
    final devicesBinding = BindingService(
      config: const AppConfig(licenseServerUrl: '', publicKey: '', transportPublicKey: '', requireTrustRoots: false),
      store: store,
      platform: 'android',
      clientFactory: () => MockClient((request) async {
        final forwarded = http.Request(request.method, request.url)
          ..headers.addAll(request.headers)
          ..bodyBytes = request.bodyBytes;
        final response = await http.Response.fromStream(await relay.client.send(forwarded));
        if (request.method == 'GET' && request.url.path == '/relay/devices' && !devicesStarted.isCompleted) {
          devicesStarted.complete();
          await releaseDevices.future;
        }
        return response;
      }),
    );
    await devicesBinding.bindWithUri(
      buildBindUri(BindUri(
        server: 'https://relay.test',
        bindToken: 'bt-race-2',
        deviceId: pc.deviceId,
        fingerprint: pc.keys!.fingerprintHex,
        pairingSecret: base64UrlEncodeNoPad(generateFileKey()),
      )),
      deviceName: 'Phone',
    );
    final devicesController = AppController(
      binding: devicesBinding,
      store: store,
      transport: MemoryBlockTransport(relay),
      workDir: Directory('${tmp.path}/work-race-devices'),
    );
    addTearDown(devicesController.dispose);
    devicesController.credentials = await devicesBinding.load();

    final secondRefresh = devicesController.refresh();
    await devicesStarted.future;
    await devicesController.unbind();
    releaseDevices.complete();
    await secondRefresh;

    expect(devicesController.bound, isFalse);
    expect(devicesController.credentials, isNull);
    expect(devicesController.devices, isEmpty);
    expect(await store.readJson(BindingService.credentialsKey), isNull);
    expect(await store.readJson(BindingService.pinsKey), isNull);
  });

  test('payloadFromShared deduplicates messages, ignores uppercase bind links, and preserves % and # paths', () {
    final existing = File('${tmp.path}/50%#2.pdf')..writeAsStringSync('ok');
    final payload = payloadFromShared([
      SharedMediaFile(path: 'CLIPRELAY://bind?v=1&s=x', type: SharedMediaType.url),
      SharedMediaFile(path: 'file:///tmp/100%#1.pdf', type: SharedMediaType.file, message: 'shared caption'),
      SharedMediaFile(path: 'file://${existing.path}', type: SharedMediaType.file, message: 'shared caption'),
    ]);
    expect(payload.text, 'shared caption');
    expect(payload.files, ['/tmp/100%#1.pdf', existing.path]);
  });
}
