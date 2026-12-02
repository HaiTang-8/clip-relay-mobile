import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:path/path.dart' as p;

enum LogLevel { debug, info, warn, error }

class LogEntry {
  const LogEntry({
    required this.timestamp,
    required this.level,
    required this.tag,
    required this.message,
    this.error,
    this.stackTrace,
  });

  final DateTime timestamp;
  final LogLevel level;
  final String tag;
  final String message;
  final String? error;
  final String? stackTrace;

  String format({bool includeStack = true}) {
    final buf = StringBuffer()
      ..write(timestamp.toUtc().toIso8601String())
      ..write(' [')
      ..write(level.name.toUpperCase())
      ..write('][')
      ..write(tag)
      ..write('] ')
      ..write(message);
    if (error != null && error!.isNotEmpty) {
      buf
        ..write(' | error: ')
        ..write(error);
    }
    if (includeStack && stackTrace != null && stackTrace!.isNotEmpty) {
      buf
        ..write('\n')
        ..write(stackTrace!.trimRight());
    }
    return buf.toString();
  }
}

class AppLogger extends ChangeNotifier {
  AppLogger({Directory? logDir, int maxMemoryEntries = 500, int maxFileBytes = 1024 * 1024})
      : _maxMemoryEntries = maxMemoryEntries,
        _maxFileBytes = maxFileBytes {
    if (logDir != null) {
      _logDir = logDir;
      _enqueue(() => _ensureDir(logDir));
    }
  }

  static final AppLogger instance = AppLogger();

  static final RegExp _secretKeyNamePattern = RegExp(
    r'^(?:licenseKey|pairingSecret|x25519Private(?:Key)?|ed25519Private(?:Key)?|bindToken|authorization|fileKey|wrappedKey|bindProof|responseKey|x-relay-signature)$',
    caseSensitive: false,
  );
  static final RegExp _bindUriPattern = RegExp(r'cliprelay://[^\s"<>]*', caseSensitive: false);
  static final RegExp _bindSecretParamPattern = RegExp(r'([?&#])(t|p)=[^&#]*', caseSensitive: false);
  static final RegExp _httpUrlQueryPattern = RegExp(r'(https?://[^\s"<>?#]+)\?[^\s"<>]*', caseSensitive: false);
  static final RegExp _jsonSecretStringPattern = RegExp(
    r'"(licenseKey|pairingSecret|x25519Private(?:Key)?|ed25519Private(?:Key)?|bindToken|authorization|fileKey|wrappedKey|bindProof|responseKey|x-relay-signature)"\s*:\s*"(?:\\.|[^"\\])*"',
    caseSensitive: false,
  );
  static final RegExp _jsonSecretArrayPattern = RegExp(
    r'"(licenseKey|pairingSecret|x25519Private(?:Key)?|ed25519Private(?:Key)?|bindToken|authorization|fileKey|wrappedKey|bindProof|responseKey|x-relay-signature)"\s*:\s*\[[^\]]*\]',
    caseSensitive: false,
  );
  static final RegExp _kvSecretPattern = RegExp(
    r'''(?<![A-Za-z0-9_"])(licenseKey|pairingSecret|x25519Private(?:Key)?|ed25519Private(?:Key)?|bindToken|authorization|fileKey|wrappedKey|bindProof|responseKey|x-relay-signature)\s*([:=])\s*(?:(?:Bearer|Basic|Digest|Token)\s+)?(?:"(?:\\.|[^"\\])*"|'[^']*'|\[[^\]]*\]|[^\s,;}\]]+)''',
    caseSensitive: false,
  );

  static (String, String) _splitTrailingPunctuation(String raw) {
    var end = raw.length;
    while (end > 0) {
      final ch = raw[end - 1];
      if (ch == ',' || ch == ';' || ch == '.' || ch == "'") {
        end--;
      } else if (ch == ')') {
        final sub = raw.substring(0, end);
        if ('('.allMatches(sub).length < ')'.allMatches(sub).length) {
          end--;
        } else {
          break;
        }
      } else if (ch == ']') {
        final sub = raw.substring(0, end);
        if ('['.allMatches(sub).length < ']'.allMatches(sub).length) {
          end--;
        } else {
          break;
        }
      } else {
        break;
      }
    }
    return (raw.substring(0, end), raw.substring(end));
  }

  static String redact(String input) {
    if (input.isEmpty) return input;
    var out = input.replaceAllMapped(_bindUriPattern, (match) {
      final (url, trailing) = _splitTrailingPunctuation(match[0]!);
      return '${url.replaceAllMapped(_bindSecretParamPattern, (m) => '${m[1]}${m[2]}=<redacted>')}$trailing';
    });
    out = out.replaceAllMapped(_httpUrlQueryPattern, (match) {
      final (_, trailing) = _splitTrailingPunctuation(match[0]!);
      return '${match[1]}?<redacted>$trailing';
    });
    out = out.replaceAllMapped(_jsonSecretStringPattern, (m) => '"${m[1]}":"<redacted>"');
    out = out.replaceAllMapped(_jsonSecretArrayPattern, (m) => '"${m[1]}":"<redacted>"');
    out = out.replaceAllMapped(_kvSecretPattern, (m) => '${m[1]}${m[2]}${m[2] == ':' ? ' ' : ''}<redacted>');
    return out;
  }

  final int _maxMemoryEntries;
  final int _maxFileBytes;
  final ListQueue<LogEntry> _entries = ListQueue<LogEntry>();
  final List<String> _bufferedLines = <String>[];
  Directory? _logDir;
  Directory? _lastExportDir;
  Future<void> _writeChain = Future<void>.value();
  bool _diskWriteFailed = false;
  bool _notifyScheduled = false;
  bool _disposed = false;

  SchedulerBinding? _schedulerOrNull() {
    try {
      return SchedulerBinding.instance;
    } catch (_) {
      return null;
    }
  }

  void _notifySafely() {
    if (_disposed || !hasListeners) return;
    final scheduler = _schedulerOrNull();
    if (scheduler == null) {
      super.notifyListeners();
      return;
    }
    if (_notifyScheduled) return;
    _notifyScheduled = true;
    if (scheduler.schedulerPhase != SchedulerPhase.idle) {
      final needsFrame = scheduler.schedulerPhase == SchedulerPhase.postFrameCallbacks;
      scheduler.addPostFrameCallback((_) {
        _notifyScheduled = false;
        if (!_disposed && hasListeners) {
          super.notifyListeners();
        }
      });
      if (needsFrame) scheduler.ensureVisualUpdate();
    } else {
      Future<void>.microtask(() {
        _notifyScheduled = false;
        if (_disposed || !hasListeners) return;
        final phase = _schedulerOrNull()?.schedulerPhase;
        if (phase != null && phase != SchedulerPhase.idle) {
          _notifySafely();
        } else {
          super.notifyListeners();
        }
      });
    }
  }

  List<LogEntry> get entries => List<LogEntry>.unmodifiable(_entries);

  int get errorCount => _entries.where((e) => e.level == LogLevel.error).length;

  int get warnOrErrorCount => _entries.where((e) => e.level == LogLevel.warn || e.level == LogLevel.error).length;

  Future<void> attachDirectory(Directory dir) {
    _logDir = dir;
    final pending = List<String>.of(_bufferedLines);
    _bufferedLines.clear();
    _enqueue(() async {
      await _ensureDir(dir);
      for (final line in pending) {
        await _appendLine(dir, line);
      }
    });
    return _writeChain;
  }

  Future<void> flush() => _writeChain;

  void debug(String tag, String message, {Object? error, StackTrace? stackTrace}) =>
      log(LogLevel.debug, tag, message, error: error, stackTrace: stackTrace);

  void info(String tag, String message, {Object? error, StackTrace? stackTrace}) =>
      log(LogLevel.info, tag, message, error: error, stackTrace: stackTrace);

  void warn(String tag, String message, {Object? error, StackTrace? stackTrace}) =>
      log(LogLevel.warn, tag, message, error: error, stackTrace: stackTrace);

  void error(String tag, String message, {Object? error, StackTrace? stackTrace}) =>
      log(LogLevel.error, tag, message, error: error, stackTrace: stackTrace);

  void log(LogLevel level, String tag, String message, {Object? error, StackTrace? stackTrace}) {
    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: level,
      tag: redact(tag),
      message: redact(message),
      error: error == null ? null : redact(error.toString()),
      stackTrace: stackTrace == null ? null : redact(stackTrace.toString()),
    );
    if (_maxMemoryEntries > 0) {
      if (_entries.length >= _maxMemoryEntries) {
        _entries.removeFirst();
      }
      _entries.addLast(entry);
    }
    final formatted = entry.format();
    final dir = _logDir;
    if (dir != null) {
      _enqueue(() => _appendLine(dir, formatted));
    } else if (_maxMemoryEntries > 0) {
      if (_bufferedLines.length >= _maxMemoryEntries) {
        _bufferedLines.removeAt(0);
      }
      _bufferedLines.add(formatted);
    }
    _notifySafely();
  }

  Future<T> _runSerialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _writeChain = _writeChain.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, st) {
        completer.completeError(error, st);
      }
    });
    return completer.future;
  }

  void _enqueue(Future<void> Function() task) {
    _writeChain = _writeChain.then((_) async {
      try {
        await task();
      } catch (_) {
        _diskWriteFailed = true;
      }
    });
  }

  File _primaryFile(Directory dir) => File(p.join(dir.path, 'app.log'));
  File _rotatedFile(Directory dir) => File(p.join(dir.path, 'app.1.log'));

  Future<void> _ensureDir(Directory dir) async {
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
  }

  Future<void> _appendLine(Directory dir, String line) async {
    await _ensureDir(dir);
    final file = _primaryFile(dir);
    if (await file.exists() && await file.length() >= _maxFileBytes) {
      await file.rename(_rotatedFile(dir).path);
    }
    await file.writeAsString('$line\n', mode: FileMode.append, flush: true);
    _diskWriteFailed = false;
  }

  Future<String> exportText({Map<String, Object?>? header}) => _runSerialized(() async {
        final buf = StringBuffer();
        if (header != null && header.isNotEmpty) {
          for (final entry in header.entries) {
            if (_secretKeyNamePattern.hasMatch(entry.key.trim())) {
              buf.writeln('# ${entry.key}: <redacted>');
            } else {
              buf.writeln(redact('# ${entry.key}: ${entry.value ?? ''}'));
            }
          }
          buf.writeln();
        }
        final dir = _logDir;
        var hasDiskLogs = false;
        var diskContent = '';
        if (dir != null) {
          final diskBuf = StringBuffer();
          for (final file in [_rotatedFile(dir), _primaryFile(dir)]) {
            try {
              if (await file.exists()) {
                final content = await file.readAsString();
                if (content.isNotEmpty) {
                  hasDiskLogs = true;
                  diskBuf.write(content);
                  if (!content.endsWith('\n')) diskBuf.writeln();
                }
              }
            } catch (_) {
              _diskWriteFailed = true;
            }
          }
          diskContent = diskBuf.toString();
          buf.write(diskContent);
        }
        if (!hasDiskLogs) {
          for (final entry in _entries) {
            buf.writeln(entry.format());
          }
        } else if (_diskWriteFailed && _entries.isNotEmpty) {
          final missing = [
            for (final entry in _entries)
              if (!diskContent.contains(entry.format())) entry.format(),
          ];
          if (missing.isNotEmpty) {
            buf.writeln('--- In-Memory Buffer (disk write failed) ---');
            for (final line in missing) {
              buf.writeln(line);
            }
          }
        }
        return buf.toString();
      });

  Future<File> writeExportFile(Directory tempDir, {Map<String, Object?>? header}) async {
    final exportsDir = Directory(p.join(tempDir.path, 'exports'));
    _lastExportDir = exportsDir;
    if (!await exportsDir.exists()) {
      await exportsDir.create(recursive: true);
    }
    final now = DateTime.now().toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts = '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}';
    final file = File(p.join(exportsDir.path, 'clip-relay-diagnostics-$ts.log'));
    final text = await exportText(header: header);
    await file.writeAsString(text, flush: true);
    return file;
  }

  Future<void> clear({Directory? exportRoot}) async {
    _entries.clear();
    _bufferedLines.clear();
    _diskWriteFailed = false;
    final dir = _logDir;
    if (dir != null) {
      await _runSerialized(() async {
        for (final file in [_primaryFile(dir), _rotatedFile(dir)]) {
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {}
        }
      });
    }
    final exportsDir = exportRoot != null ? Directory(p.join(exportRoot.path, 'exports')) : _lastExportDir;
    if (exportsDir != null) {
      try {
        if (await exportsDir.exists()) await exportsDir.delete(recursive: true);
      } catch (_) {}
    }
    _notifySafely();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
