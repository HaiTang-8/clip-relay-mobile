import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../app/app_controller.dart';
import '../platform/media.dart';
import '../transfer/block_transport.dart';
import '../transfer/payload_io.dart';
import '../transfer/receive_service.dart';
import 'app.dart';
import 'format.dart';
import 'widgets.dart';

Uint8List? decodeThumbnail(String? value) {
  if (value == null) return null;
  try {
    return base64.decode(base64.normalize(value.replaceAll('-', '+').replaceAll('_', '/')));
  } on FormatException {
    return null;
  }
}

class InboxTab extends StatefulWidget {
  const InboxTab({super.key, required this.controller, this.onOpenDevices});

  final AppController controller;
  final VoidCallback? onOpenDevices;

  @override
  State<InboxTab> createState() => _InboxTabState();
}

class _InboxTabState extends State<InboxTab> {
  final _code = TextEditingController();
  bool _finding = false;
  bool _showCodeLookup = false;
  String _filter = 'all';

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  Future<void> _find() async {
    final code = _code.text.trim();
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      showMessage(context, '请输入 6 位取件码', destructive: true);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _finding = true);
    try {
      final view = await widget.controller.findByCode(code);
      _code.clear();
      if (mounted) {
        await showItemSheet(context, widget.controller, view.item.itemId, onOpenDevices: widget.onOpenDevices);
      }
    } catch (error) {
      if (mounted) showMessage(context, error, destructive: true);
    } finally {
      if (mounted) setState(() => _finding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final controller = widget.controller;
    final myId = controller.credentials?.deviceId;
    final items = switch (_filter) {
      'incoming' => controller.items.where((v) => v.item.senderDeviceId != myId).toList(),
      'outgoing' => controller.items.where((v) => v.item.senderDeviceId == myId).toList(),
      _ => controller.items,
    };
    final emptyText = switch (_filter) {
      'incoming' => '暂无收到的取件\n下拉可刷新',
      'outgoing' => '暂无我发出的取件',
      _ => '暂无取件\n下拉可刷新',
    };
    return RefreshIndicator(
      onRefresh: controller.refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Row(
            children: [
              Expanded(
                child: ShadTabs<String>(
                  value: _filter,
                  onChanged: (value) => setState(() => _filter = value),
                  tabs: const [
                    ShadTab(
                      value: 'all',
                      padding: EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      child: Text('全部', maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
                    ),
                    ShadTab(
                      value: 'incoming',
                      padding: EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      child: Text('收到的', maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
                    ),
                    ShadTab(
                      value: 'outgoing',
                      padding: EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      child: Text('我发出的', maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _showCodeLookup
                  ? ShadButton.secondary(
                      size: ShadButtonSize.sm,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      onPressed: () => setState(() => _showCodeLookup = false),
                      leading: const Icon(LucideIcons.hash, size: 14),
                      child: const Text('取件码'),
                    )
                  : ShadButton.outline(
                      size: ShadButtonSize.sm,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      onPressed: () => setState(() => _showCodeLookup = true),
                      leading: const Icon(LucideIcons.hash, size: 14),
                      child: const Text('取件码'),
                    ),
            ],
          ),
          if (_showCodeLookup) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: ShadInput(
                    controller: _code,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    onSubmitted: (_) => _find(),
                    placeholder: const Text('输入 6 位取件码'),
                    leading: Icon(LucideIcons.hash, size: 16, color: theme.colorScheme.mutedForeground),
                  ),
                ),
                const SizedBox(width: 8),
                ShadButton(onPressed: _finding ? null : _find, child: Text(_finding ? '查找中' : '取件')),
              ],
            ),
          ],
          const SizedBox(height: 16),
          if (items.isEmpty)
            ShadCard(
              padding: const EdgeInsets.symmetric(vertical: 40),
              child: Center(
                child: Text(controller.refreshing ? '正在加载…' : emptyText, textAlign: TextAlign.center, style: theme.mutedText),
              ),
            )
          else
            ShadCard(
              padding: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  for (final (i, view) in items.indexed) ...[
                    if (i > 0) const Divider(height: 1),
                    _ItemTile(controller: controller, view: view, onOpenDevices: widget.onOpenDevices),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

String itemTitle(ItemView view) {
  final manifest = view.opened?.manifest;
  if (manifest == null) return '取件 ${view.item.pickupCode}';
  if (manifest.kind == 'text') {
    final text = (manifest.text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
    return text.isEmpty ? '文本' : text;
  }
  final names = manifest.entries.map((e) => e.name.isEmpty ? '未命名' : e.name).toList();
  return names.length == 1 ? names.first : '${names.first} 等 ${names.length} 个${manifest.kind == 'image' ? '图片' : '文件'}';
}

IconData itemIcon(ItemView view) => switch (view.opened?.manifest.kind) {
  'text' => LucideIcons.fileText,
  'image' => LucideIcons.image,
  'files' => LucideIcons.file,
  _ => LucideIcons.lock,
};

class _ItemTile extends StatelessWidget {
  const _ItemTile({required this.controller, required this.view, this.onOpenDevices});

  final AppController controller;
  final ItemView view;
  final VoidCallback? onOpenDevices;

  Future<void> _quickCopyText(BuildContext context) async {
    final cached = controller.received[view.item.itemId];
    if (cached != null) {
      await copyText(context, cached.text ?? '', done: '文本已复制');
      return;
    }
    try {
      final content = await controller.receive(view);
      if (context.mounted) await copyText(context, content.text ?? '', done: '已取件并复制到剪贴板');
    } on TransferCancelled catch (_) {
    } catch (error) {
      if (context.mounted) showMessage(context, error, destructive: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final item = view.item;
    final thumb = decodeThumbnail(view.opened?.manifest.thumbnail);
    final transfer = controller.transfers['recv-${item.itemId}'];
    final mine = item.senderDeviceId == controller.credentials?.deviceId;
    final picked = controller.picked.contains(item.itemId);
    final cached = controller.received.containsKey(item.itemId);
    final unpickedRemote = !mine && !picked && !view.undecryptable && view.error == null;
    final canQuickCopyText = !mine && view.opened?.manifest.kind == 'text' && view.error == null;
    final downloading = transfer != null && transfer.error == null;

    final subtitle = [
      controller.deviceName(item.senderDeviceId),
      formatBytes(item.plaintextSize),
      formatRemaining(item.expiresAt),
    ].join(' · ');

    const badgePad = EdgeInsets.symmetric(horizontal: 6, vertical: 1);
    const badgeText = TextStyle(fontSize: 11);

    final badges = <Widget>[
      if (unpickedRemote)
        ShadBadge(
          padding: badgePad,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                margin: const EdgeInsets.only(right: 4),
                decoration: BoxDecoration(color: theme.colorScheme.primaryForeground, shape: BoxShape.circle),
              ),
              const Text('未取件', style: badgeText),
            ],
          ),
        ),
      if (mine) const ShadBadge.secondary(padding: badgePad, child: Text('我发出', style: badgeText)),
      if (cached) const ShadBadge.outline(padding: badgePad, child: Text('已缓存', style: badgeText)),
      if (picked) const ShadBadge.outline(padding: badgePad, child: Text('已取件', style: badgeText)),
      if (item.deleteAfterPickup)
        ShadBadge.outline(
          padding: badgePad,
          foregroundColor: theme.colorScheme.destructive,
          child: const Text('阅后即焚', style: badgeText),
        ),
    ];

    return ListRow(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      leading: thumb != null
          ? ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.memory(
                thumb,
                width: 40,
                height: 40,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => IconTile(itemIcon(view)),
              ),
            )
          : IconTile(itemIcon(view)),
      title: itemTitle(view),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (badges.isNotEmpty) ...[
            const SizedBox(height: 5),
            Wrap(spacing: 6, runSpacing: 4, children: badges),
          ],
          if (view.error != null) ...[
            const SizedBox(height: 4),
            Text('${view.error}', style: TextStyle(color: theme.colorScheme.destructive, fontSize: 12)),
          ] else if (downloading) ...[
            const SizedBox(height: 6),
            ShadProgress(value: transfer.progress?.fraction, minHeight: 4),
          ],
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(item.pickupCode, style: theme.monoText.copyWith(fontSize: 13)),
          if (mine)
            ShadIconButton.ghost(
              width: 32,
              height: 32,
              padding: EdgeInsets.zero,
              icon: const Icon(LucideIcons.copy, size: 15),
              onPressed: () => copyText(context, item.pickupCode, done: '取件码已复制'),
            )
          else if (canQuickCopyText)
            ShadIconButton.ghost(
              width: 32,
              height: 32,
              padding: EdgeInsets.zero,
              icon: downloading
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(LucideIcons.copy, size: 15),
              onPressed: downloading ? null : () => _quickCopyText(context),
            ),
        ],
      ),
      onTap: () => showItemSheet(context, controller, item.itemId, onOpenDevices: onOpenDevices),
    );
  }
}

Future<void> showItemSheet(
  BuildContext context,
  AppController controller,
  String itemId, {
  VoidCallback? onOpenDevices,
}) => showShadSheet<void>(
  context: context,
  side: ShadSheetSide.bottom,
  builder: (context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final view = controller.items.where((v) => v.item.itemId == itemId).firstOrNull;
      if (view == null) {
        return const ShadSheet(
          child: SafeArea(
            top: false,
            child: SizedBox(height: 120, child: Center(child: Text('取件已不存在'))),
          ),
        );
      }
      return _ItemSheet(controller: controller, view: view, onOpenDevices: onOpenDevices);
    },
  ),
);

class _ItemSheet extends StatelessWidget {
  const _ItemSheet({required this.controller, required this.view, this.onOpenDevices});

  final AppController controller;
  final ItemView view;
  final VoidCallback? onOpenDevices;

  Future<void> _receive(BuildContext context) async {
    try {
      final content = await controller.receive(view);
      if (content.kind == 'text' && context.mounted) await copyText(context, content.text ?? '', done: '已取件并复制到剪贴板');
    } on TransferCancelled catch (_) {
    } catch (error) {
      if (context.mounted) showMessage(context, error, destructive: true);
    }
  }

  Future<void> _delete(BuildContext context) async {
    final ok = await confirm(context, title: '删除取件', description: '删除后订阅内所有设备都无法再取件。', action: '删除', destructive: true);
    if (!ok || !context.mounted) return;
    try {
      await controller.deleteItem(view.item);
      if (context.mounted) Navigator.pop(context);
    } catch (error) {
      if (context.mounted) showMessage(context, error, destructive: true);
    }
  }

  Future<void> _guard(BuildContext context, Future<void> Function() action, String done) async {
    try {
      await action();
      if (context.mounted) showMessage(context, done);
    } catch (error) {
      if (context.mounted) showMessage(context, '操作失败：$error', destructive: true);
    }
  }

  bool get _isFingerprintMismatch {
    if (view.error == null) return false;
    if (controller.changedDevices.any((d) => d.device.deviceId == view.item.senderDeviceId)) return true;
    return '${view.error}'.contains('指纹');
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final item = view.item;
    final manifest = view.opened?.manifest;
    final transfer = controller.transfers['recv-${item.itemId}'];
    final content = controller.received[item.itemId];
    final thumb = decodeThumbnail(manifest?.thumbnail);
    final maxBodyHeight = max(100.0, min(640.0, MediaQuery.sizeOf(context).height * 0.82 - 140.0));

    return ShadSheet(
      title: Text(itemTitle(view), maxLines: 2, overflow: TextOverflow.ellipsis),
      description: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () => copyText(context, item.pickupCode, done: '取件码已复制'),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.secondary,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('取件码 ${item.pickupCode}', style: theme.monoText.copyWith(fontSize: 13)),
                      const SizedBox(width: 4),
                      Icon(LucideIcons.copy, size: 13, color: theme.colorScheme.mutedForeground),
                    ],
                  ),
                ),
              ),
              Text(formatBytes(item.plaintextSize), style: theme.mutedText.copyWith(fontSize: 13)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '来自 ${controller.deviceName(item.senderDeviceId)} · ${formatTime(item.createdAt)} · ${formatRemaining(item.expiresAt)}'
            '${item.deleteAfterPickup ? '\n其他设备取件后即删除' : ''}',
            style: theme.mutedText.copyWith(fontSize: 13),
          ),
        ],
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxBodyHeight),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (thumb != null && content == null) ...[
                  const SizedBox(height: 4),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.memory(
                      thumb,
                      height: 160,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => SizedBox(
                        height: 96,
                        child: Center(child: Icon(LucideIcons.imageOff, size: 32, color: theme.colorScheme.mutedForeground)),
                      ),
                    ),
                  ),
                ],
                if (manifest != null && manifest.kind != 'text' && content == null) ...[
                  const SizedBox(height: 12),
                  for (final entry in manifest.entries)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        '• ${entry.name.isEmpty ? '未命名' : entry.name}（${formatBytes(entry.size)}）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.mutedText,
                      ),
                    ),
                ],
                const SizedBox(height: 14),
                if (view.error != null) ...[
                  ShadAlert.destructive(icon: const Icon(LucideIcons.circleAlert), description: Text('${view.error}')),
                  if (_isFingerprintMismatch && onOpenDevices != null) ...[
                    const SizedBox(height: 10),
                    ShadButton.outline(
                      onPressed: () {
                        Navigator.pop(context);
                        onOpenDevices?.call();
                      },
                      leading: const Icon(LucideIcons.shieldAlert, size: 16),
                      child: const Text('前往设备页核对指纹'),
                    ),
                  ],
                ] else if (transfer != null && transfer.error == null) ...[
                  Text(transfer.progress?.label ?? '正在准备', style: theme.textTheme.small),
                  const SizedBox(height: 8),
                  ShadProgress(value: transfer.progress?.fraction),
                  const SizedBox(height: 4),
                  Align(
                    alignment: Alignment.centerRight,
                    child: ShadButton.ghost(size: ShadButtonSize.sm, onPressed: transfer.cancel.cancel, child: const Text('取消')),
                  ),
                ] else if (content == null) ...[
                  if (transfer?.error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text('上次取件失败：${transfer!.error}', style: theme.mutedText.copyWith(color: theme.colorScheme.destructive)),
                    ),
                  ShadButton(
                    size: ShadButtonSize.lg,
                    onPressed: () => _receive(context),
                    leading: const Icon(LucideIcons.download, size: 18),
                    child: Text(transfer?.error != null ? '重试取件' : '取件'),
                  ),
                ] else
                  _ContentActions(content: content, guard: (action, done) => _guard(context, action, done)),
                const SizedBox(height: 8),
                ShadButton.ghost(
                  onPressed: () => _delete(context),
                  foregroundColor: theme.colorScheme.destructive,
                  hoverForegroundColor: theme.colorScheme.destructive,
                  leading: const Icon(LucideIcons.trash2, size: 16),
                  child: const Text('删除取件'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ContentActions extends StatelessWidget {
  const _ContentActions({required this.content, required this.guard});

  final ReceivedContent content;
  final Future<void> Function(Future<void> Function() action, String done) guard;

  void _openImageViewer(BuildContext context, List<ReceivedFile> images, int index) {
    Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _ImageViewerPage(images: images, initialIndex: index),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    if (content.kind == 'text') {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            constraints: const BoxConstraints(maxHeight: 240),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.muted,
              border: Border.all(color: theme.colorScheme.border),
              borderRadius: theme.radius,
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                content.text ?? '',
                style: theme.textTheme.p.copyWith(fontSize: 14, height: 1.5, color: theme.colorScheme.foreground),
              ),
            ),
          ),
          const SizedBox(height: 12),
          ShadButton(
            size: ShadButtonSize.lg,
            onPressed: () => copyText(context, content.text ?? ''),
            leading: const Icon(LucideIcons.copy, size: 18),
            child: const Text('复制文本'),
          ),
        ],
      );
    }
    final images = content.files.where((f) => f.isImage).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (images.isNotEmpty) ...[
          SizedBox(
            height: 120,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              itemCount: images.length,
              itemBuilder: (context, index) {
                final image = images[index];
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: GestureDetector(
                    onTap: () => _openImageViewer(context, images, index),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.file(
                        File(image.path),
                        height: 120,
                        fit: BoxFit.cover,
                        cacheHeight: 360,
                        errorBuilder: (_, _, _) => const SizedBox(width: 90, child: Center(child: Icon(LucideIcons.imageOff))),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 4),
          Text('点击图片可全屏缩放预览', style: theme.mutedText.copyWith(fontSize: 12)),
          const SizedBox(height: 10),
          ShadButton(
            size: ShadButtonSize.lg,
            onPressed: () => guard(() async {
              for (final image in images) {
                await saveImageToPhotos(image.path);
              }
            }, '已存入相册'),
            leading: const Icon(LucideIcons.images, size: 18),
            child: Text(images.length > 1 ? '全部存入相册' : '存入相册'),
          ),
          const SizedBox(height: 8),
        ],
        for (final file in content.files.where((f) => !f.isImage))
          ListRow(
            padding: const EdgeInsets.symmetric(vertical: 8),
            leading: const IconTile(LucideIcons.file, size: 36),
            title: file.name,
            subtitle: Text(formatBytes(file.size)),
            trailing: Builder(
              builder: (btnContext) => ShadIconButton.ghost(
                icon: const Icon(LucideIcons.fileDown, size: 18),
                onPressed: () async {
                  try {
                    if (await saveFileAs(file, context: btnContext) && btnContext.mounted) {
                      showMessage(btnContext, '已保存');
                    }
                  } catch (error) {
                    if (btnContext.mounted) showMessage(btnContext, '保存失败：$error', destructive: true);
                  }
                },
              ),
            ),
          ),
        Builder(
          builder: (btnContext) => ShadButton.outline(
            size: ShadButtonSize.lg,
            onPressed: () => guard(() => shareFiles(content.files, btnContext), '已打开分享'),
            leading: const Icon(LucideIcons.share, size: 18),
            child: Text(Platform.isIOS ? '分享 / 存储到「文件」' : '分享 / 保存'),
          ),
        ),
      ],
    );
  }
}

class _ImageViewerPage extends StatefulWidget {
  const _ImageViewerPage({required this.images, required this.initialIndex});

  final List<ReceivedFile> images;
  final int initialIndex;

  @override
  State<_ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends State<_ImageViewerPage> {
  late final PageController _pageController;
  late int _index;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex;
    _pageController = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _saveCurrent() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await saveImageToPhotos(widget.images[_index].path);
      if (mounted) showMessage(context, '已存入相册');
    } catch (error) {
      if (mounted) showMessage(context, '保存失败：$error', destructive: true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = widget.images[_index];
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          PageView.builder(
            controller: _pageController,
            itemCount: widget.images.length,
            onPageChanged: (i) => setState(() => _index = i),
            itemBuilder: (context, i) => InteractiveViewer(
              minScale: 0.8,
              maxScale: 5,
              child: Center(
                child: Image.file(
                  File(widget.images[i].path),
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => const Icon(LucideIcons.imageOff, color: Colors.white54, size: 48),
                ),
              ),
            ),
          ),
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${_index + 1} / ${widget.images.length}',
                      style: const TextStyle(color: Colors.white, fontSize: 13, fontFeatures: [FontFeature.tabularFigures()]),
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    style: IconButton.styleFrom(backgroundColor: Colors.black.withValues(alpha: 0.6)),
                    icon: const Icon(LucideIcons.x, color: Colors.white, size: 20),
                  ),
                ],
              ),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              color: Colors.black.withValues(alpha: 0.65),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          current.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white70, fontSize: 13),
                        ),
                      ),
                      const SizedBox(width: 12),
                      ShadButton.secondary(
                        size: ShadButtonSize.sm,
                        onPressed: _saving ? null : _saveCurrent,
                        leading: const Icon(LucideIcons.download, size: 15),
                        child: Text(_saving ? '保存中…' : '保存此图'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
