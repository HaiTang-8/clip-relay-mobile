import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

class PastedContent {
  const PastedContent({this.text, this.imagePath, this.error});

  final String? text;
  final String? imagePath;
  final String? error;

  bool get isEmpty => (text == null || text!.isEmpty) && (imagePath == null || imagePath!.isEmpty);
  bool get hasError => error != null && error!.isNotEmpty;
}

typedef ClipboardPayload = PastedContent;

const _pasteChannel = MethodChannel('cliprelay/paste');
const _platformChannel = MethodChannel('cliprelay/platform');

class PasteButton extends StatefulWidget {
  const PasteButton({super.key, required this.onPasted, this.label = '发送剪贴板', this.enabled = true});

  final ValueChanged<PastedContent> onPasted;
  final String label;
  final bool enabled;

  @override
  State<PasteButton> createState() => _PasteButtonState();
}

class _PasteButtonState extends State<PasteButton> {
  static bool? _nativeSupported;
  static final Set<_PasteButtonState> _activeStates = {};
  static bool _channelAttached = false;

  int? _viewId;

  static void _ensureChannelAttached() {
    if (_channelAttached) return;
    _channelAttached = true;
    _pasteChannel.setMethodCallHandler(_handleNativeCall);
  }

  static Future<void> _handleNativeCall(MethodCall call) async {
    if (call.method != 'pasted') return;
    final raw = call.arguments;
    final args = raw is Map
        ? {
            for (final entry in raw.entries)
              if (entry.key is String) entry.key as String: entry.value,
          }
        : const <String, Object?>{};
    final payload = PastedContent(
      text: args['text'] as String?,
      imagePath: args['imagePath'] as String?,
      error: args['error'] as String?,
    );
    final viewId = args['viewId'];
    if (viewId is int) {
      for (final state in List<_PasteButtonState>.of(_activeStates)) {
        if (state.mounted && state._viewId == viewId && state.widget.enabled) {
          state.widget.onPasted(payload);
        }
      }
      return;
    }
    for (final state in List<_PasteButtonState>.of(_activeStates)) {
      if (state.mounted && state.widget.enabled) state.widget.onPasted(payload);
    }
  }

  @override
  void initState() {
    super.initState();
    _activeStates.add(this);
    _ensureChannelAttached();
    if (Platform.isIOS && _nativeSupported == null) {
      _pasteChannel
          .invokeMethod<bool>('isSupported')
          .then(
            (value) {
              if (mounted) setState(() => _nativeSupported = value == true);
            },
            onError: (_) {
              if (mounted) setState(() => _nativeSupported = false);
            },
          );
    }
  }

  @override
  void dispose() {
    _activeStates.remove(this);
    super.dispose();
  }

  Future<void> _readFallback() async {
    try {
      try {
        final raw = await _platformChannel.invokeMethod<Map<Object?, Object?>>('readClipboard');
        if (!mounted) return;
        final text = raw?['text'] as String?;
        final imagePath = raw?['imagePath'] as String?;
        final error = raw?['error'] as String?;
        if (error != null && error.isNotEmpty) {
          widget.onPasted(PastedContent(error: error));
          return;
        }
        if (imagePath != null && imagePath.isNotEmpty) {
          widget.onPasted(PastedContent(imagePath: imagePath));
          return;
        }
        if (text != null && text.isNotEmpty) {
          widget.onPasted(PastedContent(text: text));
          return;
        }
        widget.onPasted(const PastedContent());
        return;
      } on MissingPluginException {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        if (!mounted) return;
        final text = data?.text;
        if (text != null && text.isNotEmpty) {
          widget.onPasted(PastedContent(text: text));
          return;
        }
        widget.onPasted(const PastedContent());
      }
    } catch (error) {
      if (mounted) widget.onPasted(PastedContent(error: '读取剪贴板失败：$error'));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (Platform.isIOS && _nativeSupported == true) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      return IgnorePointer(
        ignoring: !widget.enabled,
        child: Opacity(
          opacity: widget.enabled ? 1.0 : 0.5,
          child: SizedBox(
            height: 44,
            width: 140,
            child: UiKitView(
              key: ValueKey(isDark),
              viewType: 'cliprelay/paste_button',
              creationParams: {'isDark': isDark},
              creationParamsCodec: const StandardMessageCodec(),
              onPlatformViewCreated: (id) => _viewId = id,
            ),
          ),
        ),
      );
    }
    return ShadButton.secondary(
      onPressed: !widget.enabled || (Platform.isIOS && _nativeSupported == null) ? null : _readFallback,
      leading: const Icon(LucideIcons.clipboardPaste, size: 16),
      child: Text(widget.label),
    );
  }
}
