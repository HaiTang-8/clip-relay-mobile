import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_ui/shadcn_ui.dart';

import '../app/app_controller.dart';
import '../core/app_logger.dart';
import '../platform/media.dart';
import '../platform/paste_button.dart';
import '../platform/platform_diagnostics.dart';
import '../platform/share_intake.dart';
import '../transfer/block_transport.dart';
import '../transfer/payload_io.dart';
import '../transfer/send_service.dart';
import 'app.dart';
import 'format.dart';
import 'widgets.dart';

class SendTab extends StatefulWidget {
  const SendTab({
    super.key,
    required this.controller,
    required this.share,
    this.isActiveTab = true,
    this.onOpenDevices,
  });

  final AppController controller;
  final ShareIntake share;
  final bool isActiveTab;
  final VoidCallback? onOpenDevices;

  @override
  State<SendTab> createState() => _SendTabState();
}

class _SendTabState extends State<SendTab> {
  final _text = TextEditingController();
  final List<SourceEntry> _files = [];
  final List<String> _stagedPaths = [];
  final Set<String> _busyJobs = {};
  late String _expiresIn;
  late bool _deleteAfterPickup;
  String? _sharedNote;
  SharedPayload? _deferredShare;
  int _draftEpoch = 0;
  bool _fromShare = false;
  bool _busy = false;
  bool _handlingShare = false;

  AppController get controller => widget.controller;

  String get _stagingRootPath => p.normalize(p.join(controller.workDir.path, 'shared_staging'));

  bool _isStagedPath(String path) => p.isWithin(_stagingRootPath, p.normalize(path));

  void _onTextChanged() => _draftEpoch++;

  @override
  void initState() {
    super.initState();
    _expiresIn = expiryOptions.containsKey(controller.defaultExpiresIn) ? controller.defaultExpiresIn : '24h';
    _deleteAfterPickup = controller.defaultDeleteAfterPickup;
    _text.addListener(_onTextChanged);
    widget.share.pending.addListener(_onShare);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onShare());
  }

  @override
  void didUpdateWidget(covariant SendTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.share != widget.share) {
      oldWidget.share.pending.removeListener(_onShare);
      widget.share.pending.addListener(_onShare);
    }
  }

  @override
  void dispose() {
    widget.share.pending.removeListener(_onShare);
    _text.removeListener(_onTextChanged);
    _text.dispose();
    final toDelete = <String>[..._stagedPaths];
    _stagedPaths.clear();
    final deferred = _deferredShare;
    _deferredShare = null;
    if (deferred != null) toDelete.addAll(deferred.files);
    _cleanupStagedPaths(toDelete);
    super.dispose();
  }

  bool get _hasDraft => _text.text.trim().isNotEmpty || _files.isNotEmpty;

  Future<void> _deleteStagedFile(String path) async {
    if (!_isStagedPath(path)) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
      final parent = file.parent;
      if (_isStagedPath(parent.path) && await parent.exists()) {
        if (await parent.list().isEmpty) await parent.delete();
        final grandParent = parent.parent;
        if (_isStagedPath(grandParent.path) && await grandParent.exists()) {
          if (await grandParent.list().isEmpty) await grandParent.delete();
        }
      }
    } on FileSystemException catch (_) {}
  }

  void _cleanupStagedPaths(Iterable<String> paths) {
    final targets = [
      for (final path in paths)
        if (_isStagedPath(path)) path,
    ];
    if (targets.isEmpty) return;
    unawaited(Future.wait([for (final path in targets) _deleteStagedFile(path)]));
  }

  void _drainDeferredShare() {
    if (!mounted || _busy || _handlingShare) return;
    final next = _deferredShare;
    if (next == null) return;
    _deferredShare = null;
    unawaited(_processShare(next));
  }

  Future<void> _onShare() async {
    final payload = widget.share.take();
    if (payload == null) return;
    if (_busy || _handlingShare) {
      final previous = _deferredShare;
      _deferredShare = payload;
      if (previous != null) _cleanupStagedPaths(previous.files);
      if (mounted) showMessage(context, '正在发送当前内容，完成后将载入分享');
      return;
    }
    await _processShare(payload);
  }

  Future<void> _processShare(SharedPayload payload) async {
    _handlingShare = true;
    final stagedPaths = <String>[];
    try {
      final staged = payload.files.isNotEmpty && payload.files.every(_isStagedPath)
          ? payload
          : await stageSharedFiles(payload, controller.workDir);
      stagedPaths.addAll(staged.files);
      final entries = <SourceEntry>[];
      final acceptedPaths = <String>[];
      var unreadable = payload.files.length - staged.files.length;
      for (final path in staged.files) {
        try {
          if (await File(path).exists()) {
            entries.add(await SourceEntry.fromFile(path));
            acceptedPaths.add(path);
          } else {
            unreadable++;
          }
        } catch (error) {
          unreadable++;
          AppLogger.instance.warn('share', 'failed to read shared file', error: error);
        }
      }
      final sharedText = staged.text?.trim() ?? '';
      if (!mounted) {
        _cleanupStagedPaths(stagedPaths);
        return;
      }
      if (entries.isEmpty && sharedText.isEmpty) {
        _cleanupStagedPaths(stagedPaths);
        AppLogger.instance.warn('share', 'shared payload unreadable files=${payload.files.length} unreadable=$unreadable');
        showMessage(context, '无法读取分享的文件，请重试', destructive: true);
        return;
      }
      if (_hasDraft) {
        final replace = await confirm(
          context,
          title: '替换当前草稿？',
          description: '收到新的系统分享内容，是否替换当前正在编辑的内容？',
          action: '替换',
        );
        if (!replace || !mounted) {
          _cleanupStagedPaths(stagedPaths);
          return;
        }
      }
      if (_busy) {
        final previous = _deferredShare;
        _deferredShare = SharedPayload(text: sharedText.isEmpty ? null : sharedText, files: acceptedPaths);
        if (previous != null) _cleanupStagedPaths(previous.files);
        _cleanupStagedPaths(stagedPaths.where((path) => !acceptedPaths.contains(path)));
        showMessage(context, '正在发送当前内容，完成后将载入分享');
        return;
      }
      final oldStaged = List<String>.of(_stagedPaths);
      final unusedNew = stagedPaths.where((path) => !acceptedPaths.contains(path)).toList();
      _stagedPaths.clear();
      setState(() {
        if (entries.isNotEmpty) {
          _files
            ..clear()
            ..addAll(entries);
          _stagedPaths.addAll(acceptedPaths);
          _text.clear();
          _sharedNote = sharedText.isNotEmpty ? sharedText : null;
          _fromShare = true;
        } else {
          _files.clear();
          _sharedNote = null;
          _fromShare = false;
          _text.text = sharedText;
        }
        _draftEpoch++;
      });
      _cleanupStagedPaths(oldStaged);
      _cleanupStagedPaths(unusedNew);
      if (unreadable > 0) {
        showMessage(context, '已载入 ${entries.length} 个文件，另有 $unreadable 个文件无法读取', destructive: true);
      } else {
        showMessage(context, '已载入分享内容，确认后点击发送');
      }
    } catch (error, st) {
      _cleanupStagedPaths(stagedPaths);
      AppLogger.instance.warn('share', 'failed to process shared payload', error: error, stackTrace: st);
      if (mounted) showMessage(context, '无法读取分享的文件，请重试', destructive: true);
    } finally {
      _handlingShare = false;
      _drainDeferredShare();
    }
  }

  void _unfocus() => FocusScope.of(context).unfocus();

  Future<void> _pasteIntoInput() async {
    try {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (!mounted) return;
      if (text == null || text.isEmpty) {
        showMessage(context, '剪贴板中没有文本');
        return;
      }
      _text.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    } catch (error) {
      if (mounted) showMessage(context, '读取剪贴板失败：$error', destructive: true);
    }
  }

  Future<void> _takePhoto() async {
    _unfocus();
    try {
      final photo = await ImagePicker().pickImage(source: ImageSource.camera, requestFullMetadata: false);
      if (photo == null || !mounted) return;
      final entry = await SourceEntry.fromFile(photo.path, name: photo.name);
      if (mounted) {
        setState(() {
          _files.add(entry);
          _draftEpoch++;
        });
      }
    } catch (error) {
      AppLogger.instance.warn('send', 'camera capture failed', error: error);
      if (mounted) showMessage(context, '无法拍照：$error', destructive: true);
    }
  }

  Future<void> _pickImages() async {
    _unfocus();
    try {
      final images = await ImagePicker().pickMultiImage(requestFullMetadata: false);
      final entries = [for (final image in images) await SourceEntry.fromFile(image.path, name: image.name)];
      if (entries.isNotEmpty && mounted) {
        setState(() {
          _files.addAll(entries);
          _draftEpoch++;
        });
      }
    } catch (error) {
      AppLogger.instance.warn('send', 'pickMultiImage failed', error: error);
      if (mounted) showMessage(context, '无法选择图片：$error', destructive: true);
    }
  }

  Future<void> _pickFiles() async {
    _unfocus();
    try {
      final picked = await FilePicker.pickFiles();
      final entries = <SourceEntry>[];
      for (final file in picked) {
        final path = file.path ?? await _copyToTemp(file);
        entries.add(await SourceEntry.fromFile(path, name: file.name));
      }
      if (entries.isNotEmpty && mounted) {
        setState(() {
          _files.addAll(entries);
          _draftEpoch++;
        });
      }
    } catch (error) {
      AppLogger.instance.warn('send', 'pickFiles failed', error: error);
      if (mounted) showMessage(context, '无法选择文件：$error', destructive: true);
    }
  }

  void _removeFileAt(int index) {
    final removed = _files.removeAt(index);
    final path = removed.path;
    if (path != null && _stagedPaths.remove(path)) {
      _cleanupStagedPaths([path]);
    }
    if (_stagedPaths.isEmpty) _fromShare = false;
    _draftEpoch++;
  }

  Future<String> _copyToTemp(PlatformFile file) async {
    final dir = Directory(p.join(controller.workDir.path, 'picked', '${DateTime.now().microsecondsSinceEpoch}'));
    await dir.create(recursive: true);
    final target = File(p.join(dir.path, safeFileName(file.name, 0)));
    final sink = target.openWrite();
    await sink.addStream(file.readAsByteStream());
    await sink.close();
    return target.path;
  }

  Future<SendDraft> _draft({String? text, List<SourceEntry>? files}) async {
    final entries = files ?? _files;
    if (entries.isEmpty) {
      final value = text ?? _text.text;
      if (value.isEmpty) throw const TransferException('请输入文本或选择图片、文件');
      return SendDraft(
        kind: 'text',
        entries: [SourceEntry.bytes(utf8.encode(value), name: '', mime: 'text/plain; charset=utf-8')],
        preview: value.length > 200 ? value.substring(0, 200) : value,
        expiresIn: _expiresIn,
        deleteAfterPickup: _deleteAfterPickup,
      );
    }
    final allImages = entries.every((e) => e.mime.startsWith('image/'));
    return SendDraft(
      kind: allImages ? 'image' : 'files',
      entries: List.of(entries),
      thumbnail: allImages && entries.first.path != null ? await makeThumbnail(entries.first.path!) : null,
      expiresIn: _expiresIn,
      deleteAfterPickup: _deleteAfterPickup,
    );
  }

  void _clearDraft() {
    final shouldCleanShare = _fromShare;
    final toDelete = List<String>.of(_stagedPaths);
    _stagedPaths.clear();
    setState(() {
      _files.clear();
      _text.clear();
      _sharedNote = null;
      _fromShare = false;
      _draftEpoch++;
    });
    _cleanupStagedPaths(toDelete);
    if (shouldCleanShare) {
      unawaited(PlatformDiagnostics.cleanupSharedContainer());
    }
  }

  Future<void> _presentSuccess(SendResult result) async {
    if (!mounted) return;
    if (widget.isActiveTab) {
      await _showResult(result);
    } else {
      showMessage(context, '发送成功，取件码：${result.pickupCode}');
    }
  }

  Future<void> _send({String? text, List<SourceEntry>? files}) async {
    if (_busy) return;
    _unfocus();
    final clearDraftOnSuccess = files == null && text == null;
    final startEpoch = _draftEpoch;
    final beforeOutboxIds = controller.outbox.keys.toSet();
    setState(() => _busy = true);
    try {
      final draft = await _draft(text: text, files: files);
      final total = draft.entries.fold(0, (sum, e) => sum + e.size);
      if (total > maxPlaintextBytes) throw const TransferException('内容超过 100 MB 上限');
      final title = draft.kind == 'text' ? (draft.preview ?? '文本') : '${draft.entries.length} 个${draft.kind == 'image' ? '图片' : '文件'}';
      final result = await controller.send(draft, title: title);
      if (!mounted) return;
      if (clearDraftOnSuccess && _draftEpoch == startEpoch) _clearDraft();
      setState(() => _busy = false);
      await _presentSuccess(result);
    } on TransferCancelled {
      if (mounted) showMessage(context, '已取消发送');
    } catch (error) {
      if (mounted) {
        final createdOutbox = controller.outbox.keys.any((id) => !beforeOutboxIds.contains(id));
        if (clearDraftOnSuccess && createdOutbox && _draftEpoch == startEpoch) _clearDraft();
        showMessage(context, '发送失败：$error', destructive: true);
      }
    } finally {
      if (mounted && _busy) setState(() => _busy = false);
      _drainDeferredShare();
    }
  }

  Future<void> _sendClipboardImage(String imagePath) async {
    try {
      final ext = p.extension(imagePath).toLowerCase();
      final name = ext.isNotEmpty ? '剪贴板图片$ext' : '剪贴板图片.png';
      final detectedMime = mimeOf(imagePath);
      final mime = detectedMime == 'application/octet-stream' ? 'image/png' : detectedMime;
      final entry = await SourceEntry.fromFile(imagePath, name: name, mime: mime);
      if (mounted) await _send(files: [entry]);
    } catch (error) {
      AppLogger.instance.warn('paste', 'failed to read clipboard image', error: error);
      if (mounted) showMessage(context, '无法读取剪贴板图片：$error', destructive: true);
    } finally {
      try {
        await File(imagePath).delete();
      } on FileSystemException catch (_) {}
    }
  }

  void _onPasted(PastedContent content) {
    if (content.hasError) {
      AppLogger.instance.warn('paste', content.error!);
      showMessage(context, content.error!, destructive: true);
      return;
    }
    if (_busy) {
      final imagePath = content.imagePath;
      if (imagePath != null) {
        unawaited(File(imagePath).delete().then<void>((_) {}, onError: (_) {}));
      }
      showMessage(context, '正在发送中，请稍候');
      return;
    }
    final imagePath = content.imagePath;
    if (imagePath != null) {
      unawaited(_sendClipboardImage(imagePath));
    } else if (content.text?.isNotEmpty == true) {
      unawaited(_send(text: content.text));
    } else {
      showMessage(context, '剪贴板中没有可发送的文本或图片');
    }
  }

  Future<void> _resumeJob(OutboxJob job) async {
    if (_busyJobs.contains(job.itemId)) return;
    setState(() => _busyJobs.add(job.itemId));
    try {
      final result = await controller.resumeSend(job);
      if (mounted) await _presentSuccess(result);
    } on TransferCancelled catch (_) {
    } catch (error) {
      if (mounted) showMessage(context, '发送失败：$error', destructive: true);
    } finally {
      if (mounted) {
        setState(() => _busyJobs.remove(job.itemId));
      } else {
        _busyJobs.remove(job.itemId);
      }
    }
  }

  Future<void> _discardJob(OutboxJob job) async {
    if (_busyJobs.contains(job.itemId)) return;
    setState(() => _busyJobs.add(job.itemId));
    try {
      await controller.discardSend(job);
    } catch (error) {
      if (mounted) showMessage(context, '放弃失败：$error', destructive: true);
    } finally {
      if (mounted) {
        setState(() => _busyJobs.remove(job.itemId));
      } else {
        _busyJobs.remove(job.itemId);
      }
    }
  }

  Future<void> _showResult(SendResult result) => showShadDialog<void>(
    context: context,
    builder: (context) {
      final theme = ShadTheme.of(context);
      return ShadDialog(
        title: const Text('发送成功'),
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
              Text('取件码', style: theme.mutedText),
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

  Widget _buildRecipientBanner() {
    final changed = controller.changedDevices;
    if (changed.isNotEmpty) {
      return StatusBanner(
        tone: BannerTone.destructive,
        icon: LucideIcons.shieldAlert,
        message: '有 ${changed.length} 台设备指纹已变化，不会向其发送',
        actionLabel: widget.onOpenDevices == null ? null : '去核对',
        onAction: widget.onOpenDevices,
      );
    }
    final usable = controller.otherUsableDevices;
    if (usable.isEmpty) {
      return StatusBanner(
        tone: BannerTone.warning,
        icon: LucideIcons.triangleAlert,
        message: '当前没有可用的电脑接收端，发出的内容仅本机可解密',
        actionLabel: widget.onOpenDevices == null ? null : '查看设备',
        onAction: widget.onOpenDevices,
      );
    }
    final names = usable.take(2).map((d) => d.device.displayName).join('、');
    final suffix = usable.length > 2 ? ' 等' : '';
    return StatusBanner(
      tone: BannerTone.info,
      icon: LucideIcons.shieldCheck,
      message: '将端到端加密发送至 $names$suffix（共 ${usable.length} 台）',
    );
  }

  Widget _fileLeading(SourceEntry entry) {
    if (entry.mime.startsWith('image/') && entry.path != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.file(
          File(entry.path!),
          width: 40,
          height: 40,
          fit: BoxFit.cover,
          cacheWidth: 120,
          errorBuilder: (_, _, _) => const IconTile(LucideIcons.image, size: 40),
        ),
      );
    }
    return IconTile(entry.mime.startsWith('image/') ? LucideIcons.image : LucideIcons.file, size: 40);
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final outgoing = controller.transfers.values.where((t) => t.outgoing).toList();
    final failedJobs = controller.outbox.values.where((job) => !controller.transfers.containsKey('send-${job.itemId}')).toList();
    final total = _files.fold(0, (sum, e) => sum + e.size);
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _unfocus,
      child: ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.all(16),
        children: [
          _buildRecipientBanner(),
          const SizedBox(height: 12),
          ShadCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('一键发送剪贴板', style: theme.textTheme.small),
                      const SizedBox(height: 2),
                      Text('读取系统剪贴板并直接加密发送', style: theme.mutedText.copyWith(fontSize: 12)),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                PasteButton(onPasted: _onPasted, label: '发送剪贴板', enabled: !_busy),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(child: Text('发送内容', style: theme.textTheme.small)),
              if (_files.isEmpty)
                ShadButton.ghost(
                  size: ShadButtonSize.sm,
                  onPressed: _busy ? null : _pasteIntoInput,
                  leading: const Icon(LucideIcons.clipboard, size: 14),
                  child: const Text('粘贴到输入框'),
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (_files.isEmpty)
            ShadTextarea(
              controller: _text,
              enabled: !_busy,
              minHeight: 120,
              maxHeight: 260,
              placeholder: const Text('输入要发送的文本'),
            )
          else
            ShadCard(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (index, entry) in _files.indexed)
                    ListRow(
                      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                      leading: _fileLeading(entry),
                      title: entry.name,
                      subtitle: Text(formatBytes(entry.size)),
                      trailing: ShadIconButton.ghost(
                        icon: const Icon(LucideIcons.x, size: 16),
                        onPressed: _busy ? null : () => setState(() => _removeFileAt(index)),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                    child: Text(
                      '合计 ${formatBytes(total)}${total > maxPlaintextBytes ? '（超过 100 MB 上限）' : ''}',
                      style: theme.mutedText.copyWith(
                        fontSize: 13,
                        color: total > maxPlaintextBytes ? theme.colorScheme.destructive : null,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (_sharedNote != null) ...[
            const SizedBox(height: 10),
            ShadCard(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(child: Text('分享附言', style: theme.textTheme.small)),
                      ShadIconButton.ghost(
                        width: 28,
                        height: 28,
                        padding: EdgeInsets.zero,
                        icon: const Icon(LucideIcons.x, size: 14),
                        onPressed: () => setState(() => _sharedNote = null),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(_sharedNote!, maxLines: 4, overflow: TextOverflow.ellipsis, style: theme.mutedText.copyWith(fontSize: 13)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      ShadButton.outline(
                        size: ShadButtonSize.sm,
                        onPressed: () => copyText(context, _sharedNote!, done: '附言已复制'),
                        child: const Text('复制附言'),
                      ),
                      ShadButton.ghost(
                        size: ShadButtonSize.sm,
                        onPressed: _busy
                            ? null
                            : () {
                                final note = _sharedNote!;
                                final toDelete = List<String>.of(_stagedPaths);
                                _stagedPaths.clear();
                                setState(() {
                                  _files.clear();
                                  _sharedNote = null;
                                  _fromShare = false;
                                  _text.text = note;
                                  _draftEpoch++;
                                });
                                _cleanupStagedPaths(toDelete);
                              },
                        child: const Text('改发附言'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ShadButton.outline(
                onPressed: _busy ? null : _takePhoto,
                leading: const Icon(LucideIcons.camera, size: 16),
                child: const Text('拍照'),
              ),
              ShadButton.outline(
                onPressed: _busy ? null : _pickImages,
                leading: const Icon(LucideIcons.images, size: 16),
                child: const Text('相册'),
              ),
              ShadButton.outline(
                onPressed: _busy ? null : _pickFiles,
                leading: const Icon(LucideIcons.paperclip, size: 16),
                child: const Text('文件'),
              ),
              if (_files.isNotEmpty)
                ShadButton.ghost(
                  onPressed: _busy
                      ? null
                      : () {
                          final toDelete = List<String>.of(_stagedPaths);
                          _stagedPaths.clear();
                          setState(() {
                            _files.clear();
                            _fromShare = false;
                            _draftEpoch++;
                          });
                          _cleanupStagedPaths(toDelete);
                        },
                  child: const Text('改为发送文本'),
                ),
            ],
          ),
          const SizedBox(height: 20),
          Text('有效期', style: theme.textTheme.small),
          const SizedBox(height: 8),
          ShadTabs<String>(
            value: _expiresIn,
            onChanged: (value) {
              setState(() => _expiresIn = value);
              unawaited(controller.updatePrefs(defaultExpiresIn: value));
            },
            tabs: [for (final e in expiryOptions.entries) ShadTab(value: e.key, child: Text(e.value))],
          ),
          const SizedBox(height: 16),
          ShadSwitch(
            value: _deleteAfterPickup,
            onChanged: (value) {
              setState(() => _deleteAfterPickup = value);
              unawaited(controller.updatePrefs(defaultDeleteAfterPickup: value));
            },
            label: const Text('取件后即删'),
            sublabel: const Text('其他设备首次取件完成后自动删除'),
          ),
          const SizedBox(height: 20),
          ShadButton(
            size: ShadButtonSize.lg,
            onPressed: _busy ? null : () => _send(),
            leading: const Icon(LucideIcons.send, size: 18),
            child: Text(_busy ? '正在发送…' : '发送'),
          ),
          for (final transfer in outgoing) _TransferCard(controller: controller, transfer: transfer),
          if (failedJobs.isNotEmpty) ...[
            const SizedBox(height: 24),
            const SectionTitle('未完成的发送'),
            ShadCard(
              padding: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  for (final (i, job) in failedJobs.indexed) ...[
                    if (i > 0) const Divider(height: 1),
                    ListRow(
                      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                      title: job.summary,
                      subtitle: Text('取件码 ${job.pickupCode} · ${formatBytes(job.plaintextSize)}'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ShadButton.ghost(
                            size: ShadButtonSize.sm,
                            onPressed: _busyJobs.contains(job.itemId) ? null : () => _resumeJob(job),
                            child: const Text('继续'),
                          ),
                          ShadButton.ghost(
                            size: ShadButtonSize.sm,
                            onPressed: _busyJobs.contains(job.itemId) ? null : () => _discardJob(job),
                            child: const Text('放弃'),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TransferCard extends StatelessWidget {
  const _TransferCard({required this.controller, required this.transfer});

  final AppController controller;
  final Transfer transfer;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final progress = transfer.progress;
    final failed = transfer.error != null;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: ShadCard(
        padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(transfer.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.small),
                  const SizedBox(height: 12),
                  if (failed)
                    Text('发送失败：${transfer.error}', style: theme.mutedText.copyWith(color: theme.colorScheme.destructive))
                  else ...[
                    ShadProgress(value: progress?.fraction),
                    const SizedBox(height: 8),
                    Text(
                      progress == null
                          ? '正在准备'
                          : '${progress.label}${progress.total > 0 ? ' ${formatBytes(progress.done)} / ${formatBytes(progress.total)}' : ''}',
                      style: theme.mutedText.copyWith(fontSize: 13),
                    ),
                  ],
                ],
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: failed
                  ? ShadButton.ghost(
                      size: ShadButtonSize.sm,
                      onPressed: () => controller.dismissTransfer(transfer.id),
                      child: const Text('关闭'),
                    )
                  : ShadButton.ghost(size: ShadButtonSize.sm, onPressed: transfer.cancel.cancel, child: const Text('取消')),
            ),
          ],
        ),
      ),
    );
  }
}
