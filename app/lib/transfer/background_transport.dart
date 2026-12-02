import 'dart:io';

import 'package:background_downloader/background_downloader.dart';

import '../core/app_logger.dart';
import '../core/models.dart';
import 'block_transport.dart';

class BackgroundBlockTransport implements BlockTransport {
  BackgroundBlockTransport({FileDownloader? downloader, this.requireHttps = false}) : _downloader = downloader ?? FileDownloader();

  final FileDownloader _downloader;
  final bool requireHttps;

  Future<void> _run(
    Task task,
    int blockIndex,
    int size,
    CancelToken cancel,
    Future<TaskStatusUpdate> Function(void Function(TaskStatus) onStatus) start,
    String label,
  ) async {
    cancel.throwIfCancelled();
    final safeUrl = AppLogger.redact(task.url);
    if (requireHttps && !task.url.startsWith('https://')) {
      AppLogger.instance.error('storage', '$label rejected non-HTTPS block=$blockIndex url=$safeUrl');
      throw TransferException('$label失败：存储地址必须使用 HTTPS');
    }
    final sw = Stopwatch()..start();
    var retryCount = 0;
    AppLogger.instance.debug('storage', '$label start block=$blockIndex bytes=$size task=${task.taskId} url=$safeUrl');
    final unsub = cancel.onCancel(() => _downloader.cancelTaskWithId(task.taskId));
    final TaskStatusUpdate result;
    try {
      result = await start((status) {
        if (status == TaskStatus.waitingToRetry) {
          retryCount++;
          AppLogger.instance.warn('storage', '$label retry=$retryCount block=$blockIndex task=${task.taskId} url=$safeUrl');
        }
      });
    } finally {
      unsub();
    }
    switch (result.status) {
      case TaskStatus.complete:
        AppLogger.instance.debug(
          'storage',
          '$label complete block=$blockIndex status=${result.responseStatusCode ?? 200} retries=$retryCount ms=${sw.elapsedMilliseconds} url=$safeUrl',
        );
        return;
      case TaskStatus.canceled:
        AppLogger.instance.info('storage', '$label canceled block=$blockIndex task=${task.taskId} ms=${sw.elapsedMilliseconds} url=$safeUrl');
        throw const TransferCancelled();
      default:
        if (cancel.isCancelled) {
          AppLogger.instance.info('storage', '$label canceled block=$blockIndex task=${task.taskId} ms=${sw.elapsedMilliseconds} url=$safeUrl');
          throw const TransferCancelled();
        }
        final code = result.responseStatusCode;
        final reason = result.exception?.description ?? result.status.name;
        AppLogger.instance.error(
          'storage',
          '$label failed block=$blockIndex status=$code taskStatus=${result.status.name} retries=$retryCount ms=${sw.elapsedMilliseconds} url=$safeUrl',
          error: reason,
        );
        throw TransferException(
          code != null && code >= 300 ? '$label失败（HTTP $code）' : '$label失败：$reason',
          statusCode: code,
        );
    }
  }

  void Function(double) _progress(int size, ByteProgress onProgress) => (value) {
        if (value >= 0) onProgress((value * size).round());
      };

  @override
  Future<void> upload(TransferUrl target, File file, {required ByteProgress onProgress, required CancelToken cancel}) async {
    final (base, directory, filename) = await Task.split(file: file);
    final task = UploadTask(
      url: target.url,
      filename: filename,
      directory: directory,
      baseDirectory: base,
      headers: target.headers,
      httpRequestMethod: target.method,
      post: 'binary',
      mimeType: 'application/octet-stream',
      updates: Updates.statusAndProgress,
      retries: 2,
    );
    await _run(
      task,
      target.index,
      target.size,
      cancel,
      (onStatus) => _downloader.upload(task, onStatus: onStatus, onProgress: _progress(target.size, onProgress)),
      '上传',
    );
  }

  @override
  Future<void> download(TransferUrl source, File file, {required ByteProgress onProgress, required CancelToken cancel}) async {
    final (base, directory, filename) = await Task.split(file: file);
    final task = DownloadTask(
      url: source.url,
      filename: filename,
      directory: directory,
      baseDirectory: base,
      headers: source.headers,
      updates: Updates.statusAndProgress,
      retries: 2,
    );
    await _run(
      task,
      source.index,
      source.size,
      cancel,
      (onStatus) => _downloader.download(task, onStatus: onStatus, onProgress: _progress(source.size, onProgress)),
      '下载',
    );
  }
}
