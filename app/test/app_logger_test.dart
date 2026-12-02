import 'dart:io';

import 'package:clip_relay/core/app_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('app-logger-test');
  });

  tearDown(() => tmp.delete(recursive: true));

  test('memory ring buffer caps entries at maxMemoryEntries', () {
    final logger = AppLogger(maxMemoryEntries: 3);
    addTearDown(logger.dispose);

    logger.debug('t', 'm1');
    logger.info('t', 'm2');
    logger.warn('t', 'm3');
    logger.error('t', 'm4');
    logger.info('t', 'm5');

    expect(logger.entries.map((e) => e.message).toList(), ['m3', 'm4', 'm5']);
    expect(logger.errorCount, 1);
    expect(logger.warnOrErrorCount, 2);
  });

  test('writes to disk, rotates app.log to app.1.log, exports, and clears', () async {
    final logDir = Directory(p.join(tmp.path, 'logs'));
    final exportDir = Directory(p.join(tmp.path, 'export'));
    final logger = AppLogger(logDir: logDir, maxMemoryEntries: 20, maxFileBytes: 180);
    addTearDown(logger.dispose);

    for (var i = 0; i < 6; i++) {
      logger.info('disk', 'entry-$i ${'x' * 50}');
    }
    await logger.flush();

    final primary = File(p.join(logDir.path, 'app.log'));
    final rotated = File(p.join(logDir.path, 'app.1.log'));
    expect(primary.existsSync(), isTrue);
    expect(rotated.existsSync(), isTrue);

    final exported = await logger.exportText(header: {
      'appVersion': '1.0.0',
      'url': 'https://relay.example/file?sig=secret',
    });
    expect(exported, contains('# appVersion: 1.0.0'));
    expect(exported, contains('# url: https://relay.example/file?<redacted>'));
    expect(exported, isNot(contains('sig=secret')));
    expect(exported, contains('entry-5'));

    final exportFile = await logger.writeExportFile(exportDir, header: {'build': 'test'});
    expect(exportFile.existsSync(), isTrue);
    expect(exportFile.readAsStringSync(), contains('# build: test'));
    expect(exportFile.readAsStringSync(), contains('entry-5'));

    await logger.clear();
    expect(logger.entries, isEmpty);
    expect(primary.existsSync(), isFalse);
    expect(rotated.existsSync(), isFalse);
  });

  test('redact strips URL queries, bind URI secrets, and secret keys', () {
    expect(
      AppLogger.redact('PUT https://storage.example/bucket/block?sig=secret&exp=123 failed'),
      'PUT https://storage.example/bucket/block?<redacted> failed',
    );

    final redactedBind = AppLogger.redact(
      'uri=cliprelay://bind?v=1&s=https://a&t=bt_secret&d=pc1&f=0123&p=pair_secret',
    );
    expect(redactedBind, contains('v=1'));
    expect(redactedBind, contains('s=https://a'));
    expect(redactedBind, contains('d=pc1'));
    expect(redactedBind, contains('f=0123'));
    expect(redactedBind, contains('t=<redacted>'));
    expect(redactedBind, contains('p=<redacted>'));
    expect(redactedBind, isNot(contains('bt_secret')));
    expect(redactedBind, isNot(contains('pair_secret')));

    final secretSamples = [
      '{"licenseKey":"LIC-SECRET-123","pairingSecret":"PAIR-456","bindToken":"BT-789","x25519Private":[1,2,3],"authorization":"Bearer JWT-ABC"}',
      'licenseKey=LIC-KV pairingSecret=PAIR-KV bindToken=BT-KV x25519Private=PRIV-KV authorization: Bearer JWT-KV',
    ];
    for (final sample in secretSamples) {
      final out = AppLogger.redact(sample);
      expect(out, isNot(contains('LIC-')));
      expect(out, isNot(contains('PAIR-')));
      expect(out, isNot(contains('BT-')));
      expect(out, isNot(contains('PRIV-KV')));
      expect(out, isNot(contains('[1,2,3]')));
      expect(out, isNot(contains('JWT-')));
      expect(out, contains('<redacted>'));
    }

    final logger = AppLogger(maxMemoryEntries: 10);
    addTearDown(logger.dispose);
    logger.warn(
      'net',
      'GET https://s3.example/0?sig=topsecret',
      error: Exception('authorization: Bearer tok_xyz'),
    );
    expect(logger.entries.single.message, 'GET https://s3.example/0?<redacted>');
    expect(logger.entries.single.error, isNot(contains('tok_xyz')));
  });

  testWidgets('logging during widget build notifies safely on next frame', (tester) async {
    final logger = AppLogger(maxMemoryEntries: 10);
    addTearDown(logger.dispose);
    var logged = false;

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: ListenableBuilder(
          listenable: logger,
          builder: (context, _) {
            if (!logged) {
              logged = true;
              logger.error('crash', 'boom');
            }
            return Text(logger.entries.map((e) => e.message).join('|'));
          },
        ),
      ),
    );
    expect(tester.takeException(), isNull);

    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('boom'), findsOneWidget);
  });

  test('exportText headers and redact scrub secrets and balanced query URLs', () async {
    final logger = AppLogger(maxMemoryEntries: 10);
    addTearDown(logger.dispose);

    final exported = await logger.exportText(header: {
      'authorization': 'Bearer secret_tok',
      'licenseKey': 'LIC_123',
      'note': 'cliprelay://bind/?v=1&d=pc(1)&t=tok1&p=pair1',
    });
    expect(exported, contains('# authorization: <redacted>'));
    expect(exported, contains('# licenseKey: <redacted>'));
    expect(exported, contains('# note: cliprelay://bind/?v=1&d=pc(1)&t=<redacted>&p=<redacted>'));
    expect(exported, isNot(contains('secret_tok')));
    expect(exported, isNot(contains('LIC_123')));
    expect(exported, isNot(contains('tok1')));
    expect(exported, isNot(contains('pair1')));

    expect(
      AppLogger.redact('https://s3.example/b?filename=a(1).pdf&X-Amz-Signature=SIG'),
      'https://s3.example/b?<redacted>',
    );
    expect(AppLogger.redact('Authorization: Basic dXNlcjpwYXNz'), 'Authorization: <redacted>');
    expect(AppLogger.redact('fileKey: abc123'), 'fileKey: <redacted>');
  });

  test('concurrent log, rotation, and exportText completes without PathNotFoundException', () async {
    final logDir = Directory(p.join(tmp.path, 'concurrent'));
    final logger = AppLogger(logDir: logDir, maxMemoryEntries: 100, maxFileBytes: 120);
    addTearDown(logger.dispose);

    final exports = <Future<String>>[];
    for (var i = 0; i < 40; i++) {
      logger.info('race', 'entry-$i ${'z' * 40}');
      if (i.isEven) {
        exports.add(logger.exportText());
      }
    }
    exports.add(logger.exportText());

    final snapshots = await Future.wait(exports);
    await logger.flush();

    expect(snapshots, isNotEmpty);
    expect(snapshots.last, contains('entry-39'));
    expect(File(p.join(logDir.path, 'app.log')).existsSync(), isTrue);
    expect(File(p.join(logDir.path, 'app.1.log')).existsSync(), isTrue);
  });
}
