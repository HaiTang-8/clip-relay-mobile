import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../app/app_controller.dart';
import '../core/app_logger.dart';
import '../core/update.dart';
import '../platform/share_intake.dart';
import 'app.dart';
import 'devices_tab.dart';
import 'inbox_tab.dart';
import 'send_tab.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.controller, required this.share, required this.links, this.update});

  final AppController controller;
  final ShareIntake share;
  final DeepLinks links;
  final UpdateService? update;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  int _tab = 0;
  int _lastNoticeSeq = 0;
  Timer? _pollTimer;
  Timer? _tickTimer;

  static const _tabTitles = ['取件', '发送', '设备'];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.share.pending.addListener(_onShare);
    widget.share.lastError.addListener(_onShareError);
    widget.links.bindUri.addListener(_onLink);
    widget.controller.addListener(_onNotice);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == null || lifecycle == AppLifecycleState.resumed) _startTimers();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _onShare();
      _onShareError();
      _onLink();
      _onNotice();
    });
  }

  @override
  void didUpdateWidget(covariant HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.share != widget.share) {
      oldWidget.share.pending.removeListener(_onShare);
      oldWidget.share.lastError.removeListener(_onShareError);
      widget.share.pending.addListener(_onShare);
      widget.share.lastError.addListener(_onShareError);
    }
    if (oldWidget.links != widget.links) {
      oldWidget.links.bindUri.removeListener(_onLink);
      widget.links.bindUri.addListener(_onLink);
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onNotice);
      widget.controller.addListener(_onNotice);
    }
  }

  @override
  void dispose() {
    _stopTimers();
    WidgetsBinding.instance.removeObserver(this);
    widget.share.pending.removeListener(_onShare);
    widget.share.lastError.removeListener(_onShareError);
    widget.links.bindUri.removeListener(_onLink);
    widget.controller.removeListener(_onNotice);
    super.dispose();
  }

  void _startTimers() {
    _pollTimer ??= Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && widget.controller.bound) unawaited(widget.controller.refresh());
    });
    _tickTimer ??= Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  void _stopTimers() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _tickTimer?.cancel();
    _tickTimer = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startTimers();
      unawaited(widget.controller.refresh());
      unawaited(widget.share.pollNativeErrors());
    } else {
      _stopTimers();
    }
  }

  void _onShare() {
    if (widget.share.pending.value != null && _tab != 1 && mounted) setState(() => _tab = 1);
  }

  void _onShareError() {
    final err = widget.share.lastError.value;
    if (err == null) return;
    AppLogger.instance.warn('share', err);
    if (mounted) showMessage(context, err, destructive: true);
    widget.share.clearError();
  }

  void _onLink() {
    if (widget.links.bindUri.value == null) return;
    widget.links.bindUri.value = null;
    if (mounted) showMessage(context, '本机已绑定。如需重新绑定，请先在「设备」页解除绑定');
  }

  void _onNotice() {
    if (!widget.controller.bound) return;
    final notice = widget.controller.notice;
    final seq = widget.controller.noticeSeq;
    if (notice != null && seq != _lastNoticeSeq && mounted) {
      _lastNoticeSeq = seq;
      final isError = widget.controller.noticeIsError;
      showMessage(context, notice, destructive: isError);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.controller.noticeSeq == seq) widget.controller.clearNotice();
      });
    }
  }

  void _openDevices() {
    if (_tab != 2) setState(() => _tab = 2);
  }

  Widget _buildPeerChip(BuildContext context) {
    final controller = widget.controller;
    final theme = ShadTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    if (controller.changedDevices.isNotEmpty) {
      return ShadBadge.destructive(
        onPressed: _openDevices,
        child: const Text('指纹变化'),
      );
    }
    final usableCount = controller.otherUsableDevices.length;
    if (usableCount == 0) {
      return ShadBadge.outline(
        onPressed: _openDevices,
        foregroundColor: dark ? const Color(0xFFFCD34D) : const Color(0xFFB45309),
        child: const Text('无可用电脑'),
      );
    }
    return ShadBadge.secondary(
      onPressed: _openDevices,
      child: Text('$usableCount 台设备'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final controller = widget.controller;
    final myId = controller.credentials?.deviceId;
    final hasUnread = controller.items.any(
      (v) => v.item.senderDeviceId != myId && !controller.picked.contains(v.item.itemId) && !v.undecryptable && v.error == null,
    );
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 10, 8),
              child: Row(
                children: [
                  Expanded(child: Text(_tabTitles[_tab], style: theme.textTheme.h4)),
                  _buildPeerChip(context),
                  const SizedBox(width: 4),
                  ShadIconButton.ghost(
                    width: 34,
                    height: 34,
                    padding: EdgeInsets.zero,
                    onPressed: controller.refreshing ? null : controller.refresh,
                    icon: controller.refreshing
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(LucideIcons.refreshCw, size: 17),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: IndexedStack(
                index: _tab,
                children: [
                  InboxTab(controller: controller, onOpenDevices: _openDevices),
                  SendTab(
                    controller: controller,
                    share: widget.share,
                    isActiveTab: _tab == 1,
                    onOpenDevices: _openDevices,
                  ),
                  DevicesTab(controller: controller, update: widget.update, isActiveTab: _tab == 2),
                ],
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: _BottomBar(
        index: _tab,
        onSelected: (index) => setState(() => _tab = index),
        items: [
          (LucideIcons.inbox, '取件', hasUnread),
          (LucideIcons.send, '发送', false),
          (LucideIcons.monitorSmartphone, '设备', false),
        ],
      ),
    );
  }
}

class _BottomBar extends StatelessWidget {
  const _BottomBar({required this.index, required this.onSelected, required this.items});

  final int index;
  final ValueChanged<int> onSelected;
  final List<(IconData, String, bool)> items;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.background,
        border: Border(top: BorderSide(color: colors.border)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 60,
          child: Row(
            children: [
              for (final (i, (icon, label, dot)) in items.indexed)
                Expanded(
                  child: Semantics(
                    button: true,
                    selected: i == index,
                    child: InkResponse(
                      onTap: () => onSelected(i),
                      highlightShape: BoxShape.rectangle,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Icon(icon, size: 22, color: i == index ? colors.primary : colors.mutedForeground),
                              if (dot)
                                Positioned(
                                  right: -3,
                                  top: -2,
                                  child: Container(
                                    width: 8,
                                    height: 8,
                                    decoration: BoxDecoration(color: colors.destructive, shape: BoxShape.circle),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            label,
                            style: theme.textTheme.small.copyWith(
                              fontSize: 12,
                              color: i == index ? colors.primary : colors.mutedForeground,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
