import 'dart:io';

import 'package:flutter/services.dart';

class PlatformDiagnostics {
  const PlatformDiagnostics._();

  static const _channel = MethodChannel('cliprelay/platform');

  static Future<Map<String, Object?>> inspectEnvironment() async {
    try {
      final result = await _channel.invokeMethod<Map<Object?, Object?>>('inspectEnvironment');
      if (result == null) {
        return {'platform': Platform.operatingSystem, 'nativeBridgeAvailable': false};
      }
      return {
        for (final entry in result.entries)
          if (entry.key is String) entry.key as String: entry.value,
        'nativeBridgeAvailable': true,
      };
    } on MissingPluginException {
      return {'platform': Platform.operatingSystem, 'nativeBridgeAvailable': false};
    } on PlatformException catch (error) {
      return {
        'platform': Platform.operatingSystem,
        'nativeBridgeAvailable': false,
        'error': error.message ?? error.code,
      };
    }
  }

  static Future<int> cleanupSharedContainer() async {
    try {
      return await _channel.invokeMethod<int>('cleanupSharedContainer') ?? 0;
    } on MissingPluginException {
      return 0;
    } on PlatformException {
      return 0;
    }
  }

  static Future<List<String>> consumeShareErrors() async {
    try {
      final result = await _channel.invokeMethod<List<Object?>>('consumeShareErrors');
      if (result == null) return const [];
      return [
        for (final item in result)
          if (item is String && item.isNotEmpty) item,
      ];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  static Future<List<Map<String, Object?>>> consumeAndroidShares() async {
    try {
      final result = await _channel.invokeMethod<List<Object?>>('consumeAndroidShares');
      if (result == null) return const [];
      return [
        for (final item in result)
          if (item is Map)
            {
              for (final entry in item.entries)
                if (entry.key is String) entry.key as String: entry.value,
            },
      ];
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }
}
