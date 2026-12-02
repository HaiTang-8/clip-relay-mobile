import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart' show RSAPublicKey;
import 'package:relay_crypto/relay_crypto.dart';

import 'app_logger.dart';
import 'config.dart';
import 'license_crypto.dart';
import 'models.dart';
import 'relay_api.dart';
import 'store.dart';

class BindException implements Exception {
  const BindException(this.message);

  final String message;

  @override
  String toString() => message;
}

class DevicePin {
  const DevicePin({required this.fingerprint, this.verified = false});

  factory DevicePin.fromJson(Map<String, dynamic> json) =>
      DevicePin(fingerprint: json['fingerprint'] as String, verified: json['verified'] as bool? ?? false);

  final String fingerprint;
  final bool verified;

  Map<String, Object> toJson() => {'fingerprint': fingerprint, 'verified': verified};
}

enum TrustState { verified, firstUse, changed, noKeys }

class TrustedDevice {
  const TrustedDevice(this.device, this.trust);

  final RelayDevice device;
  final TrustState trust;

  bool get usable => trust == TrustState.verified || trust == TrustState.firstUse;
}

class BindingService {
  BindingService({
    required this.config,
    required this.store,
    required this.platform,
    http.Client Function()? clientFactory,
  }) : _clientFactory = clientFactory ?? http.Client.new;

  static const credentialsKey = 'relay.credentials';
  static const pinsKey = 'relay.pins';

  final AppConfig config;
  final KeyValueStore store;
  final String platform;
  final http.Client Function() _clientFactory;
  Future<void> _pinLock = Future<void>.value();

  Future<T> _withPinLock<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _pinLock = _pinLock.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, st) {
        completer.completeError(error, st);
      }
    });
    return completer.future;
  }

  RSAPublicKey? get _signingKey => config.publicKey.isEmpty ? null : parseRsaPublicKey(config.publicKey);
  RSAPublicKey? get _transportKey => config.transportPublicKey.isEmpty ? null : parseRsaPublicKey(config.transportPublicKey);

  RelayApi api(Uri server, [DeviceIdentity? identity]) => RelayApi(server, client: _clientFactory(), identity: identity);

  RelayApi apiFor(DeviceCredentials credentials) => api(Uri.parse(credentials.serverUrl), DeviceIdentity.of(credentials));

  Future<DeviceCredentials?> load() async {
    final json = await store.readJson(credentialsKey);
    return json is Map ? DeviceCredentials.fromJson(json.cast<String, dynamic>()) : null;
  }

  Future<Map<String, DevicePin>> loadPins() async {
    final json = await store.readJson(pinsKey);
    if (json is! Map) return {};
    return json.map((key, value) => MapEntry(key as String, DevicePin.fromJson((value as Map).cast<String, dynamic>())));
  }

  Future<void> savePins(Map<String, DevicePin> pins) =>
      store.writeJson(pinsKey, pins.map((key, value) => MapEntry(key, value.toJson())));

  Future<void> reset() => _withPinLock(() async {
        await store.delete(credentialsKey);
        await store.delete(pinsKey);
        AppLogger.instance.info('bind', 'credentials and pins reset');
      });

  Future<List<TrustedDevice>> reconcile(
    DeviceCredentials me,
    List<RelayDevice> devices, {
    bool Function()? shouldPersist,
  }) =>
      _withPinLock(() async {
        final pins = await loadPins();
        var dirty = false;
        final result = <TrustedDevice>[];
        for (final device in devices) {
          final fpr = device.fingerprint;
          if (fpr == null) {
            result.add(TrustedDevice(device, TrustState.noKeys));
            continue;
          }
          if (device.deviceId == me.deviceId) {
            final state = fpr == me.fingerprint ? TrustState.verified : TrustState.changed;
            if (state == TrustState.changed) {
              AppLogger.instance.warn('bind', 'own device fingerprint mismatch device=${device.deviceId} remote=$fpr local=${me.fingerprint}');
            }
            result.add(TrustedDevice(device, state));
            continue;
          }
          final pin = pins[device.deviceId];
          if (pin == null) {
            pins[device.deviceId] = DevicePin(fingerprint: fpr);
            dirty = true;
            AppLogger.instance.info('bind', 'pin firstUse device=${device.deviceId} fpr=$fpr');
            result.add(TrustedDevice(device, TrustState.firstUse));
          } else if (pin.fingerprint != fpr) {
            AppLogger.instance.warn('bind', 'fingerprint changed device=${device.deviceId} pinned=${pin.fingerprint} current=$fpr');
            result.add(TrustedDevice(device, TrustState.changed));
          } else {
            result.add(TrustedDevice(device, pin.verified ? TrustState.verified : TrustState.firstUse));
          }
        }
        if (dirty && (shouldPersist == null || shouldPersist())) await savePins(pins);
        return result;
      });

  Future<void> trustCurrentKey(RelayDevice device) => _withPinLock(() async {
        final fpr = device.fingerprint;
        if (fpr == null) return;
        final pins = await loadPins();
        pins[device.deviceId] = DevicePin(fingerprint: fpr, verified: true);
        await savePins(pins);
        AppLogger.instance.info('bind', 'trust updated device=${device.deviceId} fpr=$fpr verified=true');
      });

  String _newDeviceId() => 'm_${base64UrlEncodeNoPad(randomBytes(16))}';

  void _checkLicense(Map<String, dynamic> license, String deviceId) {
    config.assertTrustRoots();
    final key = _signingKey;
    if (key != null) verifyEntitlement(license, key);
    final entitlement = license['entitlement'];
    if (entitlement is! Map || entitlement['deviceId'] != deviceId || entitlement['subscriptionId'] is! String) {
      throw const BindException('授权凭证与本设备不匹配');
    }
    if (entitlement['status'] != 'active') throw const BindException('订阅当前不可用');
    final features = entitlement['features'];
    if (features is! List || !features.contains('relay')) throw const BindException('当前订阅未开通手机互传');
  }

  Map<String, Object?> _deviceFields(String deviceId, String deviceName, DeviceKeys keys) => {
        'deviceId': deviceId,
        'platform': platform,
        'deviceName': deviceName,
        'appVersion': config.appVersion,
        'x25519PublicKey': base64UrlEncodeNoPad(keys.x25519PublicKey),
        'ed25519PublicKey': base64UrlEncodeNoPad(keys.ed25519PublicKey),
      };

  Future<DeviceCredentials> _save(DeviceCredentials credentials, Map<String, DevicePin> pins) => _withPinLock(() async {
        await store.writeJson(credentialsKey, credentials.toJson());
        await savePins(pins);
        return credentials;
      });

  Future<DeviceCredentials> bindWithUri(String uri, {required String deviceName}) async {
    final BindUri parsed;
    try {
      parsed = parseBindUri(uri.trim());
    } on RelayCryptoException {
      AppLogger.instance.warn('bind', 'bind failed via=qr reason=invalid_uri');
      throw const BindException('不是有效的绑定二维码或链接');
    }
    config.assertTrustRoots();
    final server = config.serverUri(parsed.server);
    final keys = await generateDeviceKeys();
    final deviceId = _newDeviceId();
    AppLogger.instance.info('bind', 'bind start via=qr host=${server.host} device=$deviceId issuer=${parsed.deviceId}');
    final client = api(server);
    try {
      final result = await client.license('/mobile/bind', {
        ..._deviceFields(deviceId, deviceName, keys),
        'bindToken': parsed.bindToken,
        'bindProof': await bindProof(base64UrlDecodeNoPad(parsed.pairingSecret), keys.x25519PublicKey, keys.ed25519PublicKey),
      }, _transportKey);
      _checkLicense(result, deviceId);
      final issuerJson = result.remove('issuerDevice');
      final issuer = issuerJson is Map ? RelayDevice.fromJson(issuerJson.cast<String, dynamic>()) : null;
      if (issuer == null || issuer.deviceId != parsed.deviceId || issuer.fingerprint != parsed.fingerprint) {
        AppLogger.instance.warn('bind', 'bind aborted via=qr host=${server.host} device=$deviceId reason=issuer_fingerprint_mismatch');
        throw const BindException('电脑端设备指纹与二维码不一致，已中止绑定。请在电脑端释放本设备后重试');
      }
      final credentials = await _save(
        DeviceCredentials(
          serverUrl: server.toString(),
          deviceId: deviceId,
          deviceName: deviceName,
          platform: platform,
          keys: keys,
          subscriptionId: result['entitlement']['subscriptionId'] as String,
          license: result,
          boundVia: 'qr',
          issuerDeviceId: issuer.deviceId,
        ),
        {issuer.deviceId: DevicePin(fingerprint: issuer.fingerprint!, verified: true)},
      );
      AppLogger.instance.info('bind', 'bind success via=qr host=${server.host} device=$deviceId fpr=${credentials.fingerprint} issuer=${issuer.deviceId}');
      return credentials;
    } catch (error, st) {
      AppLogger.instance.error('bind', 'bind failed via=qr host=${server.host} device=$deviceId', error: error, stackTrace: st);
      rethrow;
    } finally {
      client.close();
    }
  }

  Future<DeviceCredentials> bindWithLicenseKey(String licenseKey, {required String deviceName}) async {
    final key = licenseKey.trim();
    if (key.isEmpty) {
      AppLogger.instance.warn('bind', 'bind failed via=licenseKey reason=empty_key');
      throw const BindException('请输入授权码');
    }
    if (config.licenseServerUrl.isEmpty) {
      AppLogger.instance.warn('bind', 'bind failed via=licenseKey reason=no_server');
      throw const BindException('应用未配置授权服务器，请使用扫码绑定');
    }
    config.assertTrustRoots();
    final server = config.serverUri(config.licenseServerUrl);
    final keys = await generateDeviceKeys();
    final deviceId = _newDeviceId();
    AppLogger.instance.info('bind', 'bind start via=licenseKey host=${server.host} device=$deviceId');
    final client = api(server);
    try {
      final result = await client.license('/activate', {..._deviceFields(deviceId, deviceName, keys), 'licenseKey': key}, _transportKey);
      _checkLicense(result, deviceId);
      final credentials = await _save(
        DeviceCredentials(
          serverUrl: server.toString(),
          deviceId: deviceId,
          deviceName: deviceName,
          platform: platform,
          keys: keys,
          subscriptionId: result['entitlement']['subscriptionId'] as String,
          license: result,
          boundVia: 'licenseKey',
        ),
        {},
      );
      AppLogger.instance.info('bind', 'bind success via=licenseKey host=${server.host} device=$deviceId fpr=${credentials.fingerprint}');
      return credentials;
    } catch (error, st) {
      AppLogger.instance.error('bind', 'bind failed via=licenseKey host=${server.host} device=$deviceId', error: error, stackTrace: st);
      rethrow;
    } finally {
      client.close();
    }
  }

  Future<DeviceCredentials> refresh(DeviceCredentials credentials, {bool Function()? shouldPersist}) async {
    AppLogger.instance.debug('bind', 'entitlement refresh start device=${credentials.deviceId}');
    final client = apiFor(credentials);
    try {
      final license = await client.refreshEntitlement();
      _checkLicense(license, credentials.deviceId);
      final updated = credentials.withLicense(license);
      final newIssuedAt = updated.issuedAt;
      final prevIssuedAt = credentials.issuedAt;
      if (newIssuedAt == null || (prevIssuedAt != null && newIssuedAt.isBefore(prevIssuedAt))) {
        throw const BindException('授权凭证时间异常，已拒绝更新');
      }
      await _withPinLock(() async {
        if (shouldPersist == null || shouldPersist()) {
          await store.writeJson(credentialsKey, updated.toJson());
        }
      });
      AppLogger.instance.info('bind', 'entitlement refresh success device=${credentials.deviceId} status=${updated.entitlement['status']}');
      return updated;
    } catch (error, st) {
      AppLogger.instance.warn('bind', 'entitlement refresh failed device=${credentials.deviceId}', error: error, stackTrace: st);
      rethrow;
    } finally {
      client.close();
    }
  }
}
