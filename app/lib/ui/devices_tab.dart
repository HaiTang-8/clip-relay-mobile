import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../app/app_controller.dart';
import '../core/app_logger.dart';
import '../core/binding.dart';
import '../core/update.dart';
import 'app.dart';
import 'diagnostics_page.dart';
import 'format.dart';
import 'update_dialog.dart';
import 'widgets.dart';

class DevicesTab extends StatefulWidget {
  const DevicesTab({super.key, required this.controller, this.update, this.isActiveTab = false});

  final AppController controller;
  final UpdateService? update;
  final bool isActiveTab;

  @override
  State<DevicesTab> createState() => _DevicesTabState();
}

class _DevicesTabState extends State<DevicesTab> {
  int? _cacheBytes;
  int _lastReceivedCount = -1;
  int _lastTransferCount = -1;
  bool _clearingCache = false;
  bool _checkingUpdate = false;

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _lastReceivedCount = controller.received.length;
    _lastTransferCount = controller.transfers.length;
    controller.addListener(_onControllerChanged);
    _refreshCacheBytes();
  }

  @override
  void didUpdateWidget(covariant DevicesTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _lastReceivedCount = controller.received.length;
      _lastTransferCount = controller.transfers.length;
      controller.addListener(_onControllerChanged);
      unawaited(_refreshCacheBytes());
    } else if (widget.isActiveTab && !oldWidget.isActiveTab) {
      unawaited(_refreshCacheBytes());
    }
  }

  @override
  void dispose() {
    controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    final count = controller.received.length;
    final transferCount = controller.transfers.length;
    if (count != _lastReceivedCount || transferCount != _lastTransferCount) {
      _lastReceivedCount = count;
      _lastTransferCount = transferCount;
      unawaited(_refreshCacheBytes());
    }
  }

  Future<void> _refreshCacheBytes() async {
    try {
      final bytes = await controller.computeCacheBytes();
      if (mounted) setState(() => _cacheBytes = bytes);
    } catch (_) {}
  }

  Future<void> _clearCache() async {
    if (_clearingCache) return;
    setState(() => _clearingCache = true);
    try {
      await controller.clearLocalCache();
      await _refreshCacheBytes();
      if (mounted) showMessage(context, '本地缓存已清理');
    } catch (error) {
      if (mounted) showMessage(context, '清理缓存失败：$error', destructive: true);
    } finally {
      if (mounted) setState(() => _clearingCache = false);
    }
  }

  Future<void> _checkUpdate(UpdateService service) async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    try {
      await checkForUpdate(context, service, manual: true);
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  Future<void> _unbind() async {
    final ok = await confirm(
      context,
      title: '解除本机绑定',
      description: '将删除本机的密钥和授权凭证，并清除未完成的传输。\n解除后请在电脑端设备列表中释放本机，以腾出设备名额。',
      action: '解除绑定',
      destructive: true,
    );
    if (ok) await controller.unbind();
  }

  Future<void> _verifyDevice(TrustedDevice device) async {
    final isChanged = device.trust == TrustState.changed;
    final ok = await showShadDialog<bool>(
      context: context,
      builder: (context) {
        final theme = ShadTheme.of(context);
        return ShadDialog.alert(
          title: Text(isChanged ? '设备指纹已变化' : '核对设备指纹'),
          description: Text(
            isChanged
                ? '「${device.device.displayName}」的公钥指纹已发生变化。请在该设备上核对以下指纹完全一致后再信任，否则可能存在冒充风险。'
                : '请与「${device.device.displayName}」上显示的本机指纹逐段核对，确认一致后可标记为已校验。',
          ),
          actions: [
            ShadButton.outline(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            ShadButton(onPressed: () => Navigator.pop(context, true), child: const Text('确认并标为已校验')),
          ],
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.muted,
              borderRadius: theme.radius,
              border: Border.all(color: theme.colorScheme.border),
            ),
            child: SelectableText(
              formatFpr(device.device.fingerprint),
              style: theme.monoText.copyWith(fontSize: 13),
            ),
          ),
        );
      },
    );
    if (ok == true) {
      await controller.trustDevice(device.device);
      if (mounted) showMessage(context, '已将「${device.device.displayName}」标为已校验');
    }
  }

  Future<void> _onRefresh() async {
    await controller.refresh();
    await _refreshCacheBytes();
  }

  ThemeMode _modeFromName(String value) => switch (value) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final me = controller.credentials;
    if (me == null) return const SizedBox.shrink();
    final entitlement = me.entitlement;
    final others = controller.devices.where((d) => d.device.deviceId != me.deviceId).toList();
    return RefreshIndicator(
      onRefresh: _onRefresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        children: [
          const SectionTitle('本机'),
          ShadCard(
            padding: EdgeInsets.zero,
            child: ListRow(
              leading: const IconTile(LucideIcons.smartphone),
              title: me.deviceName,
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('指纹 ${formatFpr(me.fingerprint)}', style: theme.monoText.copyWith(fontSize: 12, color: theme.colorScheme.mutedForeground)),
                  const SizedBox(height: 2),
                  Text('服务器 ${formatHost(me.serverUrl)}'),
                  Text(me.boundVia == 'qr' ? '通过电脑扫码绑定' : '通过授权码绑定，请在电脑端核对指纹'),
                ],
              ),
              trailing: ShadIconButton.ghost(
                icon: const Icon(LucideIcons.copy, size: 16),
                onPressed: () => copyText(context, me.fingerprint, done: '指纹已复制'),
              ),
              onLongPress: () => copyText(context, me.fingerprint, done: '指纹已复制'),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '订阅状态：${entitlement['status'] == 'active' ? '有效' : '${entitlement['status']}'}'
            '${me.expiresAt != null ? ' · 到期 ${formatTime(me.expiresAt!)}' : ''}'
            '${entitlement['deviceLimit'] != null ? ' · 设备 ${entitlement['deviceCount']}/${entitlement['deviceLimit']}' : ''}',
            style: theme.mutedText.copyWith(fontSize: 13),
          ),
          const SizedBox(height: 24),
          const SectionTitle('订阅内设备'),
          if (others.isEmpty)
            ShadCard(
              child: Center(child: Text('暂无其他设备', style: theme.mutedText)),
            )
          else
            ShadCard(
              padding: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  for (final (i, device) in others.indexed) ...[
                    if (i > 0) const Divider(height: 1),
                    _DeviceRow(device: device, onVerify: () => _verifyDevice(device)),
                  ],
                ],
              ),
            ),
          const SizedBox(height: 8),
          Text('点击「首次信任」或「指纹已变化」的设备可核对指纹；释放设备请在电脑端操作。', style: theme.mutedText.copyWith(fontSize: 13)),
          const SizedBox(height: 24),
          const SectionTitle('偏好与存储'),
          ShadCard(
            padding: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('外观主题', style: theme.textTheme.small),
                      const SizedBox(height: 8),
                      ShadTabs<String>(
                        value: controller.themeMode.name,
                        onChanged: (value) => unawaited(controller.updatePrefs(themeMode: _modeFromName(value))),
                        tabs: const [
                          ShadTab(
                            value: 'system',
                            padding: EdgeInsets.symmetric(horizontal: 6),
                            child: Text('跟随系统', maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                          ShadTab(
                            value: 'light',
                            padding: EdgeInsets.symmetric(horizontal: 6),
                            child: Text('浅色', maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                          ShadTab(
                            value: 'dark',
                            padding: EdgeInsets.symmetric(horizontal: 6),
                            child: Text('深色', maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                ListRow(
                  leading: const IconTile(LucideIcons.hardDrive),
                  title: '本地缓存',
                  subtitle: Text(_cacheBytes == null ? '正在计算…' : formatBytes(_cacheBytes!)),
                  trailing: ShadButton.outline(
                    size: ShadButtonSize.sm,
                    onPressed: _clearingCache || (_cacheBytes ?? 0) == 0 ? null : _clearCache,
                    child: Text(_clearingCache ? '清理中…' : '清理'),
                  ),
                ),
                const Divider(height: 1),
                ListenableBuilder(
                  listenable: AppLogger.instance,
                  builder: (context, _) {
                    final errors = AppLogger.instance.errorCount;
                    return ListRow(
                      leading: const IconTile(LucideIcons.stethoscope),
                      title: '诊断与日志',
                      subtitle: const Text('查看运行状态、原生桥接与导出日志'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (errors > 0) ...[
                            ShadBadge.destructive(child: Text('$errors')),
                            const SizedBox(width: 6),
                          ],
                          Icon(LucideIcons.chevronRight, size: 16, color: theme.colorScheme.mutedForeground),
                        ],
                      ),
                      onTap: () => Navigator.push<void>(
                        context,
                        MaterialPageRoute(builder: (_) => DiagnosticsPage(controller: controller)),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          if (widget.update case final update?) ...[
            const SizedBox(height: 24),
            const SectionTitle('关于'),
            ShadCard(
              padding: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  ListRow(
                    leading: const IconTile(LucideIcons.info),
                    title: '当前版本 v${update.currentVersion}',
                    trailing: ShadButton.outline(
                      size: ShadButtonSize.sm,
                      onPressed: _checkingUpdate ? null : () => _checkUpdate(update),
                      child: Text(_checkingUpdate ? '检查中…' : '检查更新'),
                    ),
                  ),
                  if (update.platform == 'ios' && update.sourceUrl != null) ...[
                    const Divider(height: 1),
                    ListRow(
                      leading: const IconTile(LucideIcons.packagePlus),
                      title: '全能签软件源',
                      subtitle: Text('${update.sourceUrl}\n点击复制，在全能签「软件源」中添加后可直接更新'),
                      onTap: () => copyText(context, update.sourceUrl.toString(), done: '软件源地址已复制'),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 32),
          ShadButton.outline(
            onPressed: _unbind,
            foregroundColor: theme.colorScheme.destructive,
            hoverForegroundColor: theme.colorScheme.destructive,
            leading: const Icon(LucideIcons.unlink, size: 16),
            child: const Text('解除本机绑定'),
          ),
        ],
      ),
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.device, required this.onVerify});

  final TrustedDevice device;
  final VoidCallback onVerify;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final d = device.device;
    final canVerify = device.trust == TrustState.changed || device.trust == TrustState.firstUse;
    final badge = switch (device.trust) {
      TrustState.verified => const ShadBadge(child: Text('已校验')),
      TrustState.firstUse => ShadBadge.secondary(onPressed: onVerify, child: const Text('首次信任')),
      TrustState.changed => ShadBadge.destructive(onPressed: onVerify, child: const Text('指纹已变化')),
      TrustState.noKeys => const ShadBadge.outline(child: Text('未启用互传')),
    };
    return ListRow(
      leading: IconTile(d.isMobile ? LucideIcons.smartphone : LucideIcons.laptop),
      title: d.displayName,
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${d.platformLabel}${d.lastSeenAt != null ? ' · 最近活跃 ${formatTime(d.lastSeenAt!)}' : ''}'),
          const SizedBox(height: 2),
          Text('指纹 ${formatFpr(d.fingerprint)}', style: theme.monoText.copyWith(fontSize: 12, color: theme.colorScheme.mutedForeground)),
        ],
      ),
      trailing: badge,
      onTap: canVerify ? onVerify : null,
      onLongPress: d.fingerprint == null ? null : () => copyText(context, d.fingerprint!, done: '指纹已复制'),
    );
  }
}
