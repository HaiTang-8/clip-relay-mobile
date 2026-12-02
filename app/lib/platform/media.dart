import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:gal/gal.dart';
import 'package:image/image.dart' as img;
import 'package:share_plus/share_plus.dart';

import '../transfer/payload_io.dart';

const int thumbnailMaxBytes = 32 * 1024;
const int maxInMemorySaveBytes = 25 * 1024 * 1024;
const _platformChannel = MethodChannel('cliprelay/platform');

String? thumbnailFromBytes(List<int> bytes, {int maxBytes = thumbnailMaxBytes}) {
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final decoder = img.findDecoderForData(data);
  final info = decoder?.startDecode(data);
  if (info == null || info.width <= 0 || info.height <= 0 || info.width > 36000000 || info.height > 36000000 || info.width * info.height > 36000000) {
    return null;
  }
  final image = img.decodeImage(data);
  if (image == null) return null;
  final oriented = img.bakeOrientation(image);
  for (final (edge, quality) in const [(240, 70), (160, 60), (96, 50)]) {
    final scale = edge / (oriented.width > oriented.height ? oriented.width : oriented.height);
    final resized = scale < 1
        ? img.copyResize(oriented, width: (oriented.width * scale).round().clamp(1, edge), height: (oriented.height * scale).round().clamp(1, edge))
        : oriented;
    final jpeg = img.encodeJpg(resized, quality: quality);
    if (jpeg.length <= maxBytes) return base64.encode(jpeg);
  }
  return null;
}

Future<String?> makeThumbnail(String path, {int maxBytes = thumbnailMaxBytes}) async {
  try {
    final nativeBytes = await _platformChannel.invokeMethod<Uint8List>('makeThumbnail', {'path': path, 'maxBytes': maxBytes});
    if (nativeBytes != null && nativeBytes.isNotEmpty && nativeBytes.length <= maxBytes) {
      return base64.encode(nativeBytes);
    }
  } catch (_) {}
  try {
    if (await File(path).length() > 40 * 1024 * 1024) return null;
    return await Isolate.run(() => thumbnailFromBytes(File(path).readAsBytesSync(), maxBytes: maxBytes));
  } catch (_) {
    return null;
  }
}

Future<void> saveImageToPhotos(String path) async {
  if (!await Gal.hasAccess()) await Gal.requestAccess();
  await Gal.putImage(path);
}

Rect? _shareOrigin(BuildContext? context) {
  final renderObject = context?.findRenderObject();
  final box = renderObject is RenderBox ? renderObject : null;
  if (box == null || !box.attached || !box.hasSize || box.size.isEmpty) return null;
  return box.localToGlobal(Offset.zero) & box.size;
}

Future<bool> saveFileAs(ReceivedFile file, {BuildContext? context}) async {
  final origin = _shareOrigin(context);
  final fileObj = File(file.path);
  if (file.size > maxInMemorySaveBytes || await fileObj.length() > maxInMemorySaveBytes) {
    final result = await _shareFilesWithOrigin([file], origin);
    return result.status == ShareResultStatus.success;
  }
  final uri = await FilePicker.saveFile(fileName: file.name, bytes: await fileObj.readAsBytes(), mimeType: file.mime);
  return uri != null;
}

Future<ShareResult> _shareFilesWithOrigin(List<ReceivedFile> files, Rect? origin) => SharePlus.instance.share(ShareParams(
  files: [for (final file in files) XFile(file.path, mimeType: file.mime, name: file.name)],
  sharePositionOrigin: origin,
));

Future<void> shareFiles(List<ReceivedFile> files, [BuildContext? context]) async {
  await _shareFilesWithOrigin(files, _shareOrigin(context));
}
