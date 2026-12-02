import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'app/app_controller.dart';
import 'core/app_logger.dart';
import 'core/binding.dart';
import 'core/config.dart';
import 'core/store.dart';
import 'core/update.dart';
import 'platform/share_intake.dart';
import 'transfer/background_transport.dart';
import 'ui/app.dart';

void main() {
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      final previousOnError = FlutterError.onError;
      var handlingFlutterError = false;
      FlutterError.onError = (details) {
        if (handlingFlutterError) return;
        handlingFlutterError = true;
        try {
          AppLogger.instance.error(
            'crash',
            'FlutterError: ${details.exceptionAsString()}',
            error: details.exception,
            stackTrace: details.stack,
          );
          previousOnError?.call(details);
        } finally {
          handlingFlutterError = false;
        }
      };
      PlatformDispatcher.instance.onError = (error, stack) {
        AppLogger.instance.error('crash', 'PlatformDispatcher error', error: error, stackTrace: stack);
        return false;
      };

      final support = await getApplicationSupportDirectory();
      await AppLogger.instance.attachDirectory(Directory('${support.path}/logs'));

      final links = DeepLinks()..attach();
      final store = SecureKeyValueStore();
      final appVersion = (await PackageInfo.fromPlatform()).version;
      final config = AppConfig.fromEnvironment(appVersion: appVersion);
      final platform = Platform.isIOS ? 'ios' : 'android';
      final temp = (await getTemporaryDirectory()).path;

      AppLogger.instance.info('app', 'startup platform=$platform version=$appVersion release=$kReleaseMode');

      final controller = AppController(
        binding: BindingService(config: config, store: store, platform: platform),
        store: store,
        transport: BackgroundBlockTransport(requireHttps: kReleaseMode),
        workDir: Directory('$temp/relay'),
        supportDir: Directory('${support.path}/relay_cache'),
      );
      final update = UpdateService(config: config, store: store, workDir: Directory('$temp/update'), platform: platform);
      final share = ShareIntake();
      runApp(ClipRelayApp(controller: controller, share: share, links: links, update: update));

      try {
        await controller.init();
      } catch (error, stack) {
        AppLogger.instance.error('app', 'controller.init failed', error: error, stackTrace: stack);
      }
      try {
        await share.start();
      } catch (error, stack) {
        AppLogger.instance.error('app', 'share.start failed', error: error, stackTrace: stack);
      }
    },
    (error, stack) {
      AppLogger.instance.error('crash', 'Uncaught zone error', error: error, stackTrace: stack);
    },
  );
}
