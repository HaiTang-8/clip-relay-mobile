import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_ui/shadcn_ui.dart';

import '../app/app_controller.dart';
import '../core/app_logger.dart';
import '../platform/media.dart';
import '../platform/platform_diagnostics.dart';
import '../transfer/block_transport.dart';
import '../transfer/payload_io.dart';
import '../transfer/send_service.dart';
import 'app.dart';
import 'format.dart';
import 'widgets.dart';

class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({super.key, required this.controller, this.onSentToPc});

  final AppController controller;
  final ValueChanged<SendResult>? onSentToPc;

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<DiagnosticsPage> {
  final _search = TextEditingController();
  Map<String, Object?> _env = const {};
  int? _cacheBytes;
  bool _loading = true;
  bool _exporting = false;
  bool _sending = false;
  bool _cleaningShared = false;
  String _filter = 'all';

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _search.addListener(() {
      if (mounted) setState(() {});
    });
    _loadHealth();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _loadHealth() async {
    setState(() => _loading = true);
    try {
      final results = await Future.wait<Object?>([
        PlatformDiagnostics.inspectEnvironment(),
        controller.computeCacheBytes(),
      ]);
      if (!mounted) return;
      setState(() {
        _env = (results[0] as Map<String, Object?>?) ?? const {};
        _cacheBytes = results[1] as int?;
      });
    } catch (error, st) {
      AppLogger.instance.warn('diagnostics', 'inspectEnvironment failed', error: error, stackTrace: st);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String get _buildMode => kReleaseMode ? 'Release' : (kProfileMode ? 'Profile' : 'Debug');

  Map<String, Object?> _exportHeader() {
    final config = controller.binding.config;
    final me = controller.credentials;
    final header = <String, Object?>{
      'appVersion': config.appVersion,
      'platform': Platform.operatingSystem,
      'buildMode': _buildMode,
      'licenseServerUrl': config.licenseServerUrl.isEmpty ? '未配置' : config.licenseServerUrl,
      'publicKeyConfigured': config.publicKey.isNotEmpty,
      'transportPublicKeyConfigured': config.transportPublicKey.isNotEmpty,
      'bound': controller.bound,
      'deviceId': me?.deviceId ?? '-',
      'fingerprint': me == null ? '-' : formatFpr(me.fingerprint),
      'activeServerUrl': me?.serverUrl ?? '-',
      'usablePeers': controller.otherUsableDevices.length,
      'changedPeers': controller.changedDevices.length,
      'pendingOutbox': controller.outbox.length,
      'localCacheBytes': _cacheBytes ?? -1,
    };
    for (final entry in _env.entries) {
      header['native.${entry.key}'] = entry.value;
    }
    return header;
  }

  int _asInt(Object? value) => value is int ? value : (value is num ? value.toInt() : 0);

  Future<void> _cleanupShared() async {
    if (_cleaningShared) return;
    setState(() => _cleaningShared = true);
    try {
      final removed = await PlatformDiagnostics.cleanupSharedContainer();
      AppLogger.instance.info('diagnostics', 'cleanupSharedContainer removed=$removed');
      if (mounted) showMessage(context, removed > 0 ? '已清理 $removed 项共享残留' : '没有可清理的共享残留');
      await _loadHealth();
    } catch (error) {
      if (mounted) showMessage(context, '清理失败：$error', destructive: true);
    } finally {
      if (mounted) setState(() => _cleaningShared = false);
    }
  }

  Future<void> _exportFile(BuildContext originContext) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final file = await AppLogger.instance.writeExportFile(controller.workDir, header: _exportHeader());
      final size = await file.length();
      if (!originContext.mounted) return;
      await shareFiles(
        [ReceivedFile(path: file.path, name: p.basename(file.path), mime: 'text/plain', size: size)],
        originContext,
      );
    } catch (error, st) {
      AppLogger.instance.warn('diagnostics', 'export file failed', error: error, stackTrace: st);
      if (mounted) showMessage(context, '导出日志失败：$error', destructive: true);
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _sendToPc() async {
    if (_sending) return;
    setState(() => _sending = true);
    File? tempFile;
    try {
      tempFile = await AppLogger.instance.writeExportFile(controller.workDir, header: _exportHeader());
      final result = await controller.sendDiagnosticLog(tempFile);
      widget.onSentToPc?.call(result);
      if (mounted) await _showPickupCodeDialog(result);
    } on TransferCancelled {
      if (mounted) showMessage(context, '已取消发送');
    } catch (error, st) {
      AppLogger.instance.warn('diagnostics', 'sendDiagnosticLog failed', error: error, stackTrace: st);
      if (mounted) showMessage(context, '发送到电脑失败：$error', destructive: true);
    } finally {
      if (tempFile != null) {
        try {
          if (await tempFile.exists()) await tempFile.delete();
        } on FileSystemException catch (_) {}
      }
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _showPickupCodeDialog(SendResult result) => showShadDialog<void>(
    context: context,
    builder: (context) {
      final theme = ShadTheme.of(context);
      return ShadDialog(
        title: const Text('诊断日志已发送'),
        actions: [
          ShadButton.outline(
            onPressed: () => copyText(context, result.pickupCode, done: '取件码已复制'),
            leading: const Icon(LucideIcons.copy, size: 16),
            child: const Text('复制取件码'),
          ),
          ShadButton(onPressed: () => Navigator.pop(context), child: const Text('完成')),
        ],
        child: SizedBox(
          width: double.infinity,
          child: Column(
            children: [
              Text('电脑端取件码', style: theme.mutedText),
              const SizedBox(height: 8),
              SelectableText(
                result.pickupCode,
                style: theme.textTheme.h1.copyWith(
                  letterSpacing: 6,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.foreground,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 8),
              Text('${formatTime(result.expiresAt)} 过期', style: theme.mutedText.copyWith(fontSize: 13)),
            ],
          ),
        ),
      );
    },
  );

  Future<void> _copyAll() async {
    try {
      final text = await AppLogger.instance.exportText(header: _exportHeader());
      if (mounted) await copyText(context, text, done: '已复制全部日志');
    } catch (error) {
      if (mounted) showMessage(context, '复制失败：$error', destructive: true);
    }
  }

  Future<void> _clearLogs() async {
    final ok = await confirm(
      context,
      title: '清空诊断日志',
      description: '将删除当前内存与本地记录的诊断日志，此操作无法撤销。',
      action: '清空',
      destructive: true,
    );
    if (!ok) return;
    await AppLogger.instance.clear(exportRoot: widget.controller.workDir);
    if (mounted) showMessage(context, '日志已清空');
  }

  Future<void> _showEntryDetail(LogEntry entry) => showShadDialog<void>(
    context: context,
    builder: (context) {
      final theme = ShadTheme.of(context);
      return ShadDialog(
        title: Row(
          children: [
            _LevelBadge(level: entry.level),
            const SizedBox(width: 8),
            Expanded(
              child: Text('[${entry.tag}]', overflow: TextOverflow.ellipsis, style: theme.monoText),
            ),
          ],
        ),
        description: Text(formatDateTime(entry.timestamp)),
        actions: [
          ShadButton.outline(
            onPressed: () => copyText(context, entry.format(), done: '日志详情已复制'),
            leading: const Icon(LucideIcons.copy, size: 16),
            child: const Text('复制'),
          ),
          ShadButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
        ],
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 340),
          child: SingleChildScrollView(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.muted,
                borderRadius: theme.radius,
                border: Border.all(color: theme.colorScheme.border),
              ),
              child: SelectableText(
                entry.format(),
                style: theme.monoText.copyWith(fontSize: 12, height: 1.45, color: theme.colorScheme.foreground),
              ),
            ),
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('诊断与日志'),
        actions: [
          IconButton(
            tooltip: '刷新状态',
            onPressed: _loading ? null : _loadHealth,
            icon: _loading
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(LucideIcons.refreshCw, size: 18),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([controller, AppLogger.instance]),
        builder: (context, _) {
          final config = controller.binding.config;
          final me = controller.credentials;
          final nativePlatform = _env['platform'] as String? ?? Platform.operatingSystem;
          final nativeReady = _env['nativeBridgeAvailable'] == true;
          final canSendToPc = controller.bound && controller.otherUsableDevices.isNotEmpty && !_sending;

          final logger = AppLogger.instance;
          final query = _search.text.trim().toLowerCase();
          final allEntries = logger.entries;
          final filtered = [
            for (final entry in allEntries.reversed)
              if ((_filter == 'all' || entry.level == LogLevel.warn || entry.level == LogLevel.error) &&
                  (query.isEmpty ||
                      entry.tag.toLowerCase().contains(query) ||
                      entry.message.toLowerCase().contains(query) ||
                      (entry.error?.toLowerCase().contains(query) ?? false)))
                entry,
          ];

          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
            children: [
              const SectionTitle('环境与运行状态'),
              ShadCard(
                padding: EdgeInsets.zero,
                child: Column(
                  children: [
                    KeyValueRow(label: '应用版本', value: 'v${config.appVersion} · $_buildMode'),
                    const Divider(height: 1),
                    KeyValueRow(label: '运行平台', value: Platform.operatingSystem),
                    const Divider(height: 1),
                    KeyValueRow(
                      label: '授权服务器',
                      value: config.licenseServerUrl.isEmpty ? '未配置' : config.licenseServerUrl,
                    ),
                    const Divider(height: 1),
                    KeyValueRow(
                      label: '信任公钥',
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        alignment: WrapAlignment.end,
                        children: [
                          _ConfigBadge(label: '授权', ok: config.publicKey.isNotEmpty),
                          _ConfigBadge(label: '传输', ok: config.transportPublicKey.isNotEmpty),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    KeyValueRow(
                      label: '绑定状态',
                      child: controller.bound
                          ? const ShadBadge(child: Text('已绑定'))
                          : const ShadBadge.outline(child: Text('未绑定')),
                    ),
                    if (me != null) ...[
                      const Divider(height: 1),
                      KeyValueRow(
                        label: '设备 ID',
                        value: me.deviceId,
                        monospace: true,
                        onTap: () => copyText(context, me.deviceId, done: '设备 ID 已复制'),
                      ),
                      const Divider(height: 1),
                      KeyValueRow(
                        label: '本机指纹',
                        value: formatFpr(me.fingerprint),
                        monospace: true,
                        onTap: () => copyText(context, me.fingerprint, done: '本机指纹已复制'),
                      ),
                      const Divider(height: 1),
                      KeyValueRow(label: '活动服务器', value: me.serverUrl),
                    ],
                    const Divider(height: 1),
                    KeyValueRow(label: '待续传任务', value: '${controller.outbox.length} 条'),
                    const Divider(height: 1),
                    KeyValueRow(
                      label: '本地缓存',
                      value: _cacheBytes == null ? '计算中…' : formatBytes(_cacheBytes!),
                    ),
                    const Divider(height: 1),
                    ..._buildNativeRows(context, nativePlatform, nativeReady),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              const SectionTitle('日志导出'),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  Builder(
                    builder: (btnContext) => ShadButton(
                      size: ShadButtonSize.sm,
                      onPressed: _exporting ? null : () => _exportFile(btnContext),
                      leading: const Icon(LucideIcons.share, size: 15),
                      child: Text(_exporting ? '正在导出…' : '导出日志文件'),
                    ),
                  ),
                  ShadButton.outline(
                    size: ShadButtonSize.sm,
                    onPressed: canSendToPc ? _sendToPc : null,
                    leading: const Icon(LucideIcons.send, size: 15),
                    child: Text(_sending ? '正在发送…' : '发送到电脑'),
                  ),
                  ShadButton.outline(
                    size: ShadButtonSize.sm,
                    onPressed: _copyAll,
                    leading: const Icon(LucideIcons.copy, size: 15),
                    child: const Text('复制全部'),
                  ),
                  ShadButton.ghost(
                    size: ShadButtonSize.sm,
                    foregroundColor: theme.colorScheme.destructive,
                    hoverForegroundColor: theme.colorScheme.destructive,
                    onPressed: allEntries.isEmpty ? null : _clearLogs,
                    leading: const Icon(LucideIcons.trash2, size: 15),
                    child: const Text('清空'),
                  ),
                ],
              ),
              if (!controller.bound || controller.otherUsableDevices.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    '离线或未绑定时仍可使用「导出日志文件」通过系统分享导出。',
                    style: theme.mutedText.copyWith(fontSize: 12),
                  ),
                ),
              const SizedBox(height: 24),
              SectionTitle(
                '实时日志',
                trailing: Text('${filtered.length} / ${allEntries.length}', style: theme.mutedText.copyWith(fontSize: 12)),
              ),
              ShadTabs<String>(
                value: _filter,
                onChanged: (value) => setState(() => _filter = value),
                tabs: [
                  ShadTab(
                    value: 'all',
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text('全部 (${allEntries.length})', maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  ShadTab(
                    value: 'warn',
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text('警告与错误 (${logger.warnOrErrorCount})', maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ShadInput(
                controller: _search,
                placeholder: const Text('搜索标签或关键词…'),
                leading: Icon(LucideIcons.search, size: 15, color: theme.colorScheme.mutedForeground),
                trailing: _search.text.isEmpty
                    ? null
                    : ShadIconButton.ghost(
                        width: 28,
                        height: 28,
                        padding: EdgeInsets.zero,
                        icon: const Icon(LucideIcons.x, size: 14),
                        onPressed: _search.clear,
                      ),
              ),
              const SizedBox(height: 12),
              if (filtered.isEmpty)
                ShadCard(
                  padding: const EdgeInsets.symmetric(vertical: 32),
                  child: Center(
                    child: Text(allEntries.isEmpty ? '暂无运行日志' : '没有匹配的日志记录', style: theme.mutedText),
                  ),
                )
              else
                ShadCard(
                  padding: EdgeInsets.zero,
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (final (i, entry) in filtered.indexed) ...[
                        if (i > 0) const Divider(height: 1),
                        _LogRow(entry: entry, onTap: () => _showEntryDetail(entry)),
                      ],
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  List<Widget> _buildNativeRows(BuildContext context, String platform, bool nativeReady) {
    if (!nativeReady) {
      return [
        KeyValueRow(
          label: '原生桥接',
          value: _loading ? '检测中…' : '不可用',
        ),
      ];
    }
    if (platform == 'ios') {
      final groupFound = _env['appGroupContainerFound'] == true;
      final groupWritable = _env['appGroupWritable'] == true;
      final groupOk = groupFound && groupWritable;
      final pendingCount = _asInt(_env['pendingSharedFilesCount']);
      return [
        KeyValueRow(
          label: 'App Group',
          child: groupOk
              ? const ShadBadge(
                  backgroundColor: Color(0xFF16A34A),
                  foregroundColor: Colors.white,
                  child: Text('正常'),
                )
              : const ShadBadge.destructive(child: Text('不可用')),
        ),
        if (!groupOk)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: StatusBanner(
              tone: BannerTone.destructive,
              icon: LucideIcons.triangleAlert,
              message: 'App Group 共享容器不可用（重签名可能未包含 App Group，系统分享扩展将无法传文件）',
            ),
          ),
        const Divider(height: 1),
        KeyValueRow(label: 'Bundle ID', value: '${_env['bundleId'] ?? '-'}', monospace: true),
        const Divider(height: 1),
        KeyValueRow(label: '配置 Group', value: '${_env['configuredAppGroup'] ?? '-'}', monospace: true),
        const Divider(height: 1),
        KeyValueRow(
          label: '共享残留',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('$pendingCount 个', style: ShadTheme.of(context).textTheme.small.copyWith(fontSize: 13)),
              if (pendingCount > 0) ...[
                const SizedBox(width: 8),
                ShadButton.outline(
                  size: ShadButtonSize.sm,
                  onPressed: _cleaningShared ? null : _cleanupShared,
                  child: Text(_cleaningShared ? '清理中…' : '清理共享残留'),
                ),
              ],
            ],
          ),
        ),
      ];
    }
    if (platform == 'android') {
      final cacheBytes = _asInt(_env['sharedCacheBytes']);
      final rawErrors = _env['pendingShareErrors'];
      final errorCount = rawErrors is List ? rawErrors.length : _asInt(rawErrors);
      return [
        KeyValueRow(label: '包名', value: '${_env['packageName'] ?? '-'}', monospace: true),
        const Divider(height: 1),
        KeyValueRow(label: 'Android SDK', value: 'API ${_env['sdkInt'] ?? '-'}'),
        const Divider(height: 1),
        KeyValueRow(label: '分享缓存', value: formatBytes(cacheBytes)),
        const Divider(height: 1),
        KeyValueRow(
          label: '分享错误',
          child: errorCount > 0
              ? ShadBadge.destructive(child: Text('$errorCount 条'))
              : const ShadBadge.outline(child: Text('0 条')),
        ),
      ];
    }
    return [const KeyValueRow(label: '原生桥接', value: '已连接')];
  }
}

class _ConfigBadge extends StatelessWidget {
  const _ConfigBadge({required this.label, required this.ok});

  final String label;
  final bool ok;

  @override
  Widget build(BuildContext context) => ok
      ? ShadBadge.secondary(child: Text('$label已配置'))
      : ShadBadge.outline(child: Text('$label未配置'));
}

class _LevelBadge extends StatelessWidget {
  const _LevelBadge({required this.level});

  final LogLevel level;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    const pad = EdgeInsets.symmetric(horizontal: 6, vertical: 1);
    return switch (level) {
      LogLevel.error => const ShadBadge.destructive(padding: pad, child: Text('ERROR', style: TextStyle(fontSize: 10))),
      LogLevel.warn => ShadBadge.secondary(
        padding: pad,
        backgroundColor: dark ? const Color(0xFF451A03) : const Color(0xFFFEF3C7),
        foregroundColor: dark ? const Color(0xFFFCD34D) : const Color(0xFF92400E),
        child: const Text('WARN', style: TextStyle(fontSize: 10)),
      ),
      LogLevel.info => const ShadBadge.outline(padding: pad, child: Text('INFO', style: TextStyle(fontSize: 10))),
      LogLevel.debug => ShadBadge.secondary(
        padding: pad,
        foregroundColor: theme.colorScheme.mutedForeground,
        child: const Text('DEBUG', style: TextStyle(fontSize: 10)),
      ),
    };
  }
}

class _LogRow extends StatelessWidget {
  const _LogRow({required this.entry, required this.onTap});

  final LogEntry entry;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _LevelBadge(level: entry.level),
                  const SizedBox(width: 6),
                  Text(
                    formatClockTime(entry.timestamp),
                    style: theme.monoText.copyWith(fontSize: 11, color: theme.colorScheme.mutedForeground),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '[${entry.tag}]',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.monoText.copyWith(fontSize: 11, color: theme.colorScheme.primary),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                entry.message,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.monoText.copyWith(fontSize: 12, height: 1.35),
              ),
              if (entry.error != null && entry.error!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  entry.error!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.monoText.copyWith(fontSize: 11, color: theme.colorScheme.destructive),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
