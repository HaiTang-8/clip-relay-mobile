import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:relay_crypto/relay_crypto.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../app/app_controller.dart';
import '../core/app_logger.dart';
import '../platform/platform_diagnostics.dart';
import '../platform/share_intake.dart';
import 'app.dart';
import 'diagnostics_page.dart';
import 'format.dart';
import 'widgets.dart';

String defaultDeviceName() => Platform.isIOS ? '我的 iPhone' : '我的 Android 手机';

class BindPage extends StatefulWidget {
  const BindPage({super.key, required this.controller, required this.links, this.share});

  final AppController controller;
  final DeepLinks links;
  final ShareIntake? share;

  @override
  State<BindPage> createState() => _BindPageState();
}

class _BindPageState extends State<BindPage> {
  final _name = TextEditingController(text: defaultDeviceName());
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    widget.links.bindUri.addListener(_onLink);
    widget.share?.pending.addListener(_onShare);
    widget.share?.lastError.addListener(_onShareError);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _onLink();
      _onShare();
      _onShareError();
    });
  }

  @override
  void didUpdateWidget(covariant BindPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.links != widget.links) {
      oldWidget.links.bindUri.removeListener(_onLink);
      widget.links.bindUri.addListener(_onLink);
    }
    if (oldWidget.share != widget.share) {
      oldWidget.share?.pending.removeListener(_onShare);
      oldWidget.share?.lastError.removeListener(_onShareError);
      widget.share?.pending.addListener(_onShare);
      widget.share?.lastError.addListener(_onShareError);
    }
  }

  @override
  void dispose() {
    widget.links.bindUri.removeListener(_onLink);
    widget.share?.pending.removeListener(_onShare);
    widget.share?.lastError.removeListener(_onShareError);
    _name.dispose();
    super.dispose();
  }

  void _onShare() {
    final payload = widget.share?.take();
    if (payload == null) return;
    unawaited(PlatformDiagnostics.cleanupSharedContainer());
    AppLogger.instance.warn(
      'share',
      'dropped shared payload while unbound files=${payload.files.length} hasText=${payload.text?.isNotEmpty == true}',
    );
    if (mounted) showMessage(context, '请先扫码绑定电脑后再分享发送', destructive: true);
  }

  void _onShareError() {
    final err = widget.share?.lastError.value;
    if (err == null) return;
    AppLogger.instance.warn('share', err);
    widget.share?.clearError();
    if (mounted) showMessage(context, err, destructive: true);
  }

  Future<void> _onLink() async {
    final uri = widget.links.bindUri.value;
    if (uri == null || _busy || !mounted) return;
    widget.links.bindUri.value = null;
    Navigator.of(context).popUntil((r) => r.isFirst);
    await _confirmAndBind(uri, sourceNote: '收到来自其他应用的绑定链接。');
  }

  String get _deviceName => _name.text.trim().isEmpty ? defaultDeviceName() : _name.text.trim();

  Future<void> _confirmAndBind(String rawUri, {String? sourceNote}) async {
    final trimmed = rawUri.trim();
    final BindUri parsed;
    try {
      parsed = parseBindUri(trimmed);
    } on RelayCryptoException {
      if (mounted) showMessage(context, '不是有效的绑定链接', destructive: true);
      return;
    }
    if (!mounted) return;
    final ok = await showShadDialog<bool>(
      context: context,
      builder: (context) {
        final theme = ShadTheme.of(context);
        return ShadDialog.alert(
          title: const Text('确认绑定'),
          description: Text(
            '${sourceNote != null ? '$sourceNote\n' : ''}请确认这是你刚在电脑端「添加手机」中生成的，且以下服务器与指纹与电脑端一致。',
          ),
          actions: [
            ShadButton.outline(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            ShadButton(onPressed: () => Navigator.pop(context, true), child: const Text('确认绑定')),
          ],
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.muted,
              borderRadius: theme.radius,
              border: Border.all(color: theme.colorScheme.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('服务器', style: theme.mutedText.copyWith(fontSize: 12)),
                const SizedBox(height: 2),
                Text(formatHost(parsed.server), style: theme.textTheme.small),
                const SizedBox(height: 10),
                Text('电脑端指纹', style: theme.mutedText.copyWith(fontSize: 12)),
                const SizedBox(height: 2),
                SelectableText(formatFpr(parsed.fingerprint), style: theme.monoText.copyWith(fontSize: 13)),
              ],
            ),
          ),
        );
      },
    );
    if (ok == true && mounted) {
      await _bind(() => widget.controller.bindWithUri(trimmed, _deviceName));
    }
  }

  Future<void> _bind(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
      if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
    } catch (error) {
      if (mounted) {
        await showShadDialog<void>(
          context: context,
          builder: (context) => ShadDialog.alert(
            title: const Text('绑定失败'),
            description: Text('$error'),
            actions: [ShadButton(onPressed: () => Navigator.pop(context), child: const Text('好'))],
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _scan() async {
    final uri = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const ScanPage()));
    if (uri != null && mounted) await _confirmAndBind(uri);
  }

  Future<void> _pasteLink() async {
    final clip = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim() ?? '';
    if (!mounted) return;
    final uri = await showShadDialog<String>(
      context: context,
      builder: (_) => _PasteLinkDialog(initialText: clip.startsWith('cliprelay://') ? clip : ''),
    );
    if (uri != null && uri.isNotEmpty && mounted) await _confirmAndBind(uri);
  }

  Future<void> _licenseKey() async {
    final key = await showShadDialog<String>(
      context: context,
      builder: (_) => const _LicenseKeyDialog(),
    );
    if (key != null && key.isNotEmpty && mounted) {
      await _bind(() => widget.controller.bindWithLicenseKey(key, _deviceName));
    }
  }

  void _openDiagnostics() {
    Navigator.push<void>(context, MaterialPageRoute(builder: (_) => DiagnosticsPage(controller: widget.controller)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final notice = widget.controller.notice;
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 12, 0),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  ShadButton.ghost(
                    size: ShadButtonSize.sm,
                    onPressed: _openDiagnostics,
                    leading: const Icon(LucideIcons.stethoscope, size: 15),
                    child: const Text('诊断与日志'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
                children: [
                  const Center(child: IconTile(LucideIcons.smartphoneNfc, size: 72)),
                  const SizedBox(height: 20),
                  Text('超级剪切板', textAlign: TextAlign.center, style: theme.textTheme.h3),
                  const SizedBox(height: 8),
                  Text('请在电脑端扫码绑定', textAlign: TextAlign.center, style: theme.textTheme.large),
                  const SizedBox(height: 8),
                  Text('在电脑端打开「超级剪切板」→ 手机互传 → 添加手机，然后用本应用扫描二维码。', textAlign: TextAlign.center, style: theme.mutedText),
                  if (notice != null) ...[
                    const SizedBox(height: 16),
                    ShadAlert.destructive(icon: const Icon(LucideIcons.circleAlert), description: Text(notice)),
                  ],
                  const SizedBox(height: 28),
                  Text('本机名称', style: theme.textTheme.small),
                  const SizedBox(height: 8),
                  ShadInput(controller: _name, enabled: !_busy, maxLength: 64),
                  const SizedBox(height: 20),
                  if (_busy) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.secondary,
                        borderRadius: theme.radius,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                          const SizedBox(width: 10),
                          Text('正在生成密钥并绑定…', style: theme.textTheme.small),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  ShadButton(
                    onPressed: _busy ? null : _scan,
                    size: ShadButtonSize.lg,
                    leading: const Icon(LucideIcons.scanLine, size: 18),
                    child: const Text('扫描二维码'),
                  ),
                  const SizedBox(height: 12),
                  ShadButton.outline(
                    onPressed: _busy ? null : _pasteLink,
                    size: ShadButtonSize.lg,
                    leading: const Icon(LucideIcons.link, size: 18),
                    child: const Text('粘贴绑定链接'),
                  ),
                  const SizedBox(height: 4),
                  ShadButton.ghost(onPressed: _busy ? null : _licenseKey, child: const Text('使用授权码绑定')),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PasteLinkDialog extends StatefulWidget {
  const _PasteLinkDialog({required this.initialText});

  final String initialText;

  @override
  State<_PasteLinkDialog> createState() => _PasteLinkDialogState();
}

class _PasteLinkDialogState extends State<_PasteLinkDialog> {
  late final TextEditingController _input;

  @override
  void initState() {
    super.initState();
    _input = TextEditingController(text: widget.initialText);
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ShadDialog(
    title: const Text('粘贴绑定链接'),
    actions: [
      ShadButton.outline(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      ShadButton(onPressed: () => Navigator.pop(context, _input.text.trim()), child: const Text('下一步')),
    ],
    child: ShadTextarea(controller: _input, minHeight: 80, maxHeight: 140, placeholder: const Text('cliprelay://bind?...')),
  );
}

class _LicenseKeyDialog extends StatefulWidget {
  const _LicenseKeyDialog();

  @override
  State<_LicenseKeyDialog> createState() => _LicenseKeyDialogState();
}

class _LicenseKeyDialogState extends State<_LicenseKeyDialog> {
  final _input = TextEditingController();

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ShadDialog(
    title: const Text('使用授权码绑定'),
    description: const Text('绑定后请在电脑端核对本机指纹。'),
    actions: [
      ShadButton.outline(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      ShadButton(onPressed: () => Navigator.pop(context, _input.text.trim()), child: const Text('绑定')),
    ],
    child: ShadInput(controller: _input, autocorrect: false, placeholder: const Text('授权码')),
  );
}

class ScanPage extends StatefulWidget {
  const ScanPage({super.key});

  @override
  State<ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<ScanPage> {
  final _scanner = MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  bool _done = false;
  bool _analyzing = false;
  DateTime _lastInvalidAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void dispose() {
    _scanner.dispose();
    super.dispose();
  }

  void _handleCapture(BarcodeCapture capture, {required bool fromGallery}) {
    if (_done) return;
    var sawAny = false;
    for (final code in capture.barcodes) {
      final value = code.rawValue;
      if (value == null || value.isEmpty) continue;
      sawAny = true;
      if (value.startsWith('cliprelay://bind')) {
        _done = true;
        if (mounted) Navigator.pop(context, value);
        return;
      }
    }
    if (fromGallery) {
      if (mounted) {
        showMessage(
          context,
          sawAny ? '这不是超级剪切板的绑定二维码' : '图片中未识别到二维码',
          destructive: true,
        );
      }
      return;
    }
    if (sawAny) {
      final now = DateTime.now();
      if (now.difference(_lastInvalidAt) >= const Duration(seconds: 3)) {
        _lastInvalidAt = now;
        if (mounted) showMessage(context, '这不是超级剪切板的绑定二维码', destructive: true);
      }
    }
  }

  Future<void> _toggleTorch() async {
    try {
      await _scanner.toggleTorch();
    } catch (error) {
      AppLogger.instance.warn('scan', 'toggleTorch failed', error: error);
    }
  }

  Future<void> _pickFromGallery() async {
    if (_analyzing || _done) return;
    setState(() => _analyzing = true);
    try {
      final file = await ImagePicker().pickImage(source: ImageSource.gallery);
      if (file == null || !mounted) return;
      final capture = await _scanner.analyzeImage(file.path, formats: const [BarcodeFormat.qrCode]);
      if (!mounted) return;
      if (capture == null || capture.barcodes.isEmpty) {
        showMessage(context, '图片中未识别到绑定二维码', destructive: true);
      } else {
        _handleCapture(capture, fromGallery: true);
      }
    } catch (error, st) {
      AppLogger.instance.warn('scan', 'analyzeImage failed', error: error, stackTrace: st);
      if (mounted) showMessage(context, '相册识别失败：$error', destructive: true);
    } finally {
      if (mounted) setState(() => _analyzing = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    appBar: AppBar(
      backgroundColor: Colors.black,
      foregroundColor: Colors.white,
      title: const Text('扫码绑定'),
      actions: [
        ValueListenableBuilder<MobileScannerState>(
          valueListenable: _scanner,
          builder: (context, state, _) {
            if (state.torchState == TorchState.unavailable) return const SizedBox.shrink();
            final on = state.torchState == TorchState.on;
            return IconButton(
              tooltip: on ? '关闭手电筒' : '打开手电筒',
              onPressed: _toggleTorch,
              icon: Icon(on ? LucideIcons.flashlight : LucideIcons.flashlightOff, size: 20, color: on ? Colors.amber : Colors.white),
            );
          },
        ),
        TextButton.icon(
          onPressed: _analyzing ? null : _pickFromGallery,
          icon: _analyzing
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
              : const Icon(LucideIcons.images, size: 16, color: Colors.white),
          label: const Text('相册识别', style: TextStyle(color: Colors.white)),
        ),
      ],
    ),
    body: Stack(
      children: [
        MobileScanner(
          controller: _scanner,
          onDetect: (capture) => _handleCapture(capture, fromGallery: false),
          errorBuilder: (context, error) => Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                '无法打开相机：${error.errorDetails?.message ?? error.errorCode.name}\n可点击右上角「相册识别」或返回改用「粘贴绑定链接」。',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
              ),
            ),
          ),
        ),
        const IgnorePointer(child: CustomPaint(size: Size.infinite, painter: _ScanMaskPainter())),
        Align(
          alignment: Alignment.bottomCenter,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 36, left: 24, right: 24),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: const Text('对准电脑端「添加手机」显示的二维码', style: TextStyle(color: Colors.white, fontSize: 14)),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

class _ScanMaskPainter extends CustomPainter {
  const _ScanMaskPainter();

  @override
  void paint(Canvas canvas, Size size) {
    const boxSize = 240.0;
    const radius = 16.0;
    final rect = Rect.fromCenter(center: Offset(size.width / 2, size.height / 2 - 20), width: boxSize, height: boxSize);
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(radius));

    final overlay = Path()
      ..addRect(Offset.zero & size)
      ..addRRect(rrect)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(overlay, Paint()..color = Colors.black.withValues(alpha: 0.55));

    final borderPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.35)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawRRect(rrect, borderPaint);

    final cornerPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;
    const len = 22.0;
    const inset = 2.0;
    final l = rect.left + inset;
    final t = rect.top + inset;
    final r = rect.right - inset;
    final b = rect.bottom - inset;

    canvas.drawPath(Path()..moveTo(l, t + len)..lineTo(l, t + radius)..arcToPoint(Offset(l + radius, t), radius: const Radius.circular(radius))..lineTo(l + len, t), cornerPaint);
    canvas.drawPath(Path()..moveTo(r - len, t)..lineTo(r - radius, t)..arcToPoint(Offset(r, t + radius), radius: const Radius.circular(radius))..lineTo(r, t + len), cornerPaint);
    canvas.drawPath(Path()..moveTo(l, b - len)..lineTo(l, b - radius)..arcToPoint(Offset(l + radius, b), radius: const Radius.circular(radius))..lineTo(l + len, b), cornerPaint);
    canvas.drawPath(Path()..moveTo(r - len, b)..lineTo(r - radius, b)..arcToPoint(Offset(r, b - radius), radius: const Radius.circular(radius))..lineTo(r, b - len), cornerPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
