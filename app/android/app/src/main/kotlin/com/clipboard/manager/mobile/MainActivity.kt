package com.clipboard.manager.mobile

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID

class MainActivity : FlutterActivity() {
    private val maxShareBytes = 100L * 1024L * 1024L
    private val shareErrors = mutableListOf<String>()
    private val pendingShares = mutableListOf<Map<String, Any?>>()
    private var installerChannel: MethodChannel? = null
    private var platformChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val installer = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clip_relay/installer")
        installerChannel = installer
        installer.setMethodCallHandler { call, result ->
            if (call.method != "installApk") return@setMethodCallHandler result.notImplemented()
            val file = call.argument<String>("path")?.let(::File)
            val isValidPath = try {
                val updateDir = File(cacheDir, "update").canonicalFile
                file != null && file.isFile && file.canonicalFile.parentFile == updateDir
            } catch (_: Exception) {
                false
            }
            if (!isValidPath || file == null) {
                return@setMethodCallHandler result.error("bad_path", "APK not found", null)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
                return@setMethodCallHandler result.success(false)
            }
            val uri = FileProvider.getUriForFile(this, "$packageName.update_files", file)
            startActivity(
                Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            result.success(true)
        }
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cliprelay/platform")
        platformChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "makeThumbnail" -> {
                    val path = call.argument<String>("path")
                    val maxBytes = call.argument<Int>("maxBytes") ?: (32 * 1024)
                    if (path.isNullOrEmpty() || maxBytes <= 0) {
                        result.success(null)
                    } else {
                        Thread {
                            val bytes = buildThumbnail(path, maxBytes)
                            runOnUiThread { result.success(bytes) }
                        }.start()
                    }
                }
                "readClipboard" -> handleReadClipboard(result)
                "readClipboardImage" -> handleReadClipboardImage(result)
                "consumeAndroidShares" -> {
                    val shares = synchronized(pendingShares) {
                        val copy = ArrayList(pendingShares)
                        pendingShares.clear()
                        copy
                    }
                    result.success(shares)
                }
                "consumeShareErrors" -> {
                    val errors = synchronized(shareErrors) {
                        val copy = ArrayList(shareErrors)
                        shareErrors.clear()
                        copy
                    }
                    result.success(errors)
                }
                "inspectEnvironment" -> {
                    val pendingErrors = synchronized(shareErrors) { shareErrors.size }
                    Thread {
                        val cacheBytes = dirSize(File(cacheDir, "shared"))
                        val payload = mapOf(
                            "platform" to "android",
                            "packageName" to packageName,
                            "sdkInt" to Build.VERSION.SDK_INT,
                            "sharedCacheBytes" to cacheBytes,
                            "pendingShareErrors" to pendingErrors,
                        )
                        runOnUiThread { result.success(payload) }
                    }.start()
                }
                "cleanupSharedContainer" -> {
                    Thread {
                        val deleted = deleteFilesUnder(File(cacheDir, "shared")) + deleteFilesUnder(File(cacheDir, "paste"))
                        runOnUiThread { result.success(deleted) }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        installerChannel?.setMethodCallHandler(null)
        installerChannel = null
        platformChannel?.setMethodCallHandler(null)
        platformChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        intent?.let { intent = handleIncomingIntent(it) }
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        val safe = handleIncomingIntent(intent)
        setIntent(safe)
        super.onNewIntent(safe)
    }

    private fun recordShareError(message: String) {
        synchronized(shareErrors) {
            if (shareErrors.size >= 20) shareErrors.removeAt(0)
            shareErrors.add(message)
        }
    }

    @Suppress("DEPRECATION")
    private fun handleIncomingIntent(source: Intent): Intent {
        val action = source.action
        if (action == Intent.ACTION_VIEW) {
            if (source.data?.scheme?.lowercase() == "cliprelay" && source.type == null) {
                val clean = Intent(source)
                clean.clipData = null
                clean.removeExtra(Intent.EXTRA_STREAM)
                clean.removeExtra(Intent.EXTRA_TEXT)
                clean.removeExtra(Intent.EXTRA_MIME_TYPES)
                return clean
            }
            val uris = LinkedHashSet<Uri>()
            source.data?.let { uris.add(it) }
            source.clipData?.let { clip ->
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i)?.uri?.let { uris.add(it) }
                }
            }
            if (uris.isNotEmpty()) {
                enqueueBackgroundShare(null, uris.toList())
            }
            return Intent(Intent.ACTION_MAIN)
        }

        if (action == Intent.ACTION_SEND || action == Intent.ACTION_SEND_MULTIPLE) {
            val text = source.getStringExtra(Intent.EXTRA_TEXT)
            val uris = LinkedHashSet<Uri>()
            if (action == Intent.ACTION_SEND_MULTIPLE) {
                source.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.filterNotNull()?.forEach { uris.add(it) }
            } else {
                source.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let { uris.add(it) }
            }
            source.clipData?.let { clip ->
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i)?.uri?.let { uris.add(it) }
                }
            }
            if (!text.isNullOrEmpty() || uris.isNotEmpty()) {
                enqueueBackgroundShare(text, uris.toList())
            }
            return Intent(Intent.ACTION_MAIN)
        }

        return source
    }

    private fun enqueueBackgroundShare(text: String?, uris: List<Uri>) {
        Thread {
            val root = File(cacheDir, "shared")
            val cutoff = System.currentTimeMillis() - 24L * 60L * 60L * 1000L
            root.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.deleteRecursively() }

            val batchDir = File(root, UUID.randomUUID().toString())
            val copiedPaths = mutableListOf<String>()
            val batchErrors = mutableListOf<String>()
            var cumulativeBytes = 0L

            uris.forEachIndexed { index, uri ->
                if (uri.scheme != "content") {
                    batchErrors.add("已忽略不支持的分享来源（${uri.scheme ?: "unknown"}://）")
                    return@forEachIndexed
                }
                val result = copyShared(uri, File(batchDir, index.toString()), index, maxShareBytes - cumulativeBytes)
                if (result.file != null) {
                    cumulativeBytes += result.bytes
                    copiedPaths.add(result.file.absolutePath)
                } else if (result.error != null) {
                    batchErrors.add(result.error)
                }
            }

            if (batchErrors.isNotEmpty()) {
                for (error in batchErrors) recordShareError(error)
            }

            if (text.isNullOrEmpty() && copiedPaths.isEmpty() && batchErrors.isEmpty()) return@Thread

            val batch = mapOf<String, Any?>(
                "text" to text,
                "files" to copiedPaths,
                "errors" to batchErrors,
            )
            synchronized(pendingShares) {
                pendingShares.add(batch)
            }
            runOnUiThread {
                val channel = platformChannel ?: return@runOnUiThread
                val drained = synchronized(pendingShares) {
                    if (pendingShares.isEmpty()) {
                        null
                    } else {
                        val copy = ArrayList(pendingShares)
                        pendingShares.clear()
                        copy
                    }
                } ?: return@runOnUiThread
                channel.invokeMethod("onAndroidShare", drained, object : MethodChannel.Result {
                    override fun success(result: Any?) {}
                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        synchronized(pendingShares) { pendingShares.addAll(0, drained) }
                    }
                    override fun notImplemented() {
                        synchronized(pendingShares) { pendingShares.addAll(0, drained) }
                    }
                })
            }
        }.start()
    }

    private data class CopyResult(val file: File?, val bytes: Long, val error: String?)

    private fun copyShared(uri: Uri, dir: File, index: Int, remainingBytes: Long): CopyResult {
        if (remainingBytes <= 0L) {
            return CopyResult(null, 0L, "分享文件超过 100 MB 上限")
        }
        val meta = queryMeta(uri)
        if (meta.size != null && meta.size > remainingBytes) {
            return CopyResult(null, 0L, "分享文件超过 100 MB 上限")
        }
        var target: File? = null
        return try {
            dir.mkdirs()
            var finalName = safeName(meta.name, index)
            if (!finalName.contains('.')) {
                val mime = try { contentResolver.getType(uri) } catch (_: Exception) { null }
                val ext = extensionForMime(mime)
                if (!ext.isNullOrEmpty()) finalName = "$finalName.$ext"
            }
            val file = File(dir, finalName)
            target = file
            val input = contentResolver.openInputStream(uri)
                ?: return CopyResult(null, 0L, "无法读取分享文件 #${index + 1}：无法打开内容流")
            var total = 0L
            var exceeded = false
            val buffer = ByteArray(64 * 1024)
            input.use { stream ->
                file.outputStream().use { out ->
                    while (true) {
                        val read = stream.read(buffer)
                        if (read <= 0) break
                        total += read
                        if (total > remainingBytes) {
                            exceeded = true
                            break
                        }
                        out.write(buffer, 0, read)
                    }
                }
            }
            if (exceeded) {
                file.delete()
                CopyResult(null, 0L, "分享文件超过 100 MB 上限")
            } else {
                CopyResult(file, total, null)
            }
        } catch (e: Exception) {
            target?.delete()
            CopyResult(null, 0L, "复制分享文件 #${index + 1} 失败：${e.message ?: e.javaClass.simpleName}")
        }
    }

    private data class UriMeta(val name: String?, val size: Long?)

    private fun queryMeta(uri: Uri): UriMeta {
        return try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
                if (!cursor.moveToFirst()) {
                    UriMeta(null, null)
                } else {
                    val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    val name = if (nameIdx >= 0 && !cursor.isNull(nameIdx)) cursor.getString(nameIdx) else null
                    val size = if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) cursor.getLong(sizeIdx).takeIf { it >= 0L } else null
                    UriMeta(name, size)
                }
            } ?: UriMeta(null, null)
        } catch (_: Exception) {
            UriMeta(null, null)
        }
    }

    private fun extensionForMime(mime: String?): String? {
        val normalized = mime?.lowercase()?.substringBefore(';')?.trim() ?: return null
        if (normalized.isEmpty()) return null
        MimeTypeMap.getSingleton().getExtensionFromMimeType(normalized)?.takeIf { it.isNotEmpty() }?.let { return it }
        return when (normalized) {
            "image/heic" -> "heic"
            "image/heif" -> "heif"
            "image/webp" -> "webp"
            else -> null
        }
    }

    private fun safeName(name: String?, index: Int): String {
        val base = (name ?: "")
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .replace(Regex("[\\u0000-\\u001f\\u007f:*?\"<>|]"), "_")
            .trim()
            .take(120)
        return if (base.isEmpty() || base.all { it == '.' || it.isWhitespace() }) "file-${index + 1}" else base
    }

    private fun buildThumbnail(path: String, maxBytes: Int): ByteArray? = try {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
            null
        } else {
            var sample = 1
            val longest = maxOf(bounds.outWidth, bounds.outHeight)
            while (longest / (sample * 2) >= 240) {
                sample *= 2
            }
            val decoded = BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { inSampleSize = sample })
            if (decoded == null) {
                null
            } else {
                val base = applyExifOrientation(path, decoded)
                try {
                    var encoded: ByteArray? = null
                    outer@ for (size in intArrayOf(240, 160, 96)) {
                        val maxEdge = maxOf(base.width, base.height)
                        val scaled = if (maxEdge > size) {
                            val ratio = size.toFloat() / maxEdge.toFloat()
                            val w = (base.width * ratio).toInt().coerceAtLeast(1)
                            val h = (base.height * ratio).toInt().coerceAtLeast(1)
                            Bitmap.createScaledBitmap(base, w, h, true)
                        } else {
                            base
                        }
                        try {
                            for (quality in intArrayOf(70, 60, 50)) {
                                val out = ByteArrayOutputStream()
                                if (scaled.compress(Bitmap.CompressFormat.JPEG, quality, out)) {
                                    val data = out.toByteArray()
                                    if (data.size <= maxBytes) {
                                        encoded = data
                                        break@outer
                                    }
                                }
                            }
                        } finally {
                            if (scaled !== base && !scaled.isRecycled) scaled.recycle()
                        }
                    }
                    encoded
                } finally {
                    if (!base.isRecycled) base.recycle()
                }
            }
        }
    } catch (_: Throwable) {
        null
    }

    private fun applyExifOrientation(path: String, bitmap: Bitmap): Bitmap {
        val orientation = try {
            ExifInterface(path).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        } catch (_: Exception) {
            ExifInterface.ORIENTATION_NORMAL
        }
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.postRotate(90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.postRotate(270f)
                matrix.postScale(-1f, 1f)
            }
            else -> return bitmap
        }
        return try {
            val rotated = Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
            if (rotated !== bitmap) bitmap.recycle()
            rotated
        } catch (_: Throwable) {
            bitmap
        }
    }

    private fun handleReadClipboard(result: MethodChannel.Result) {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val clip = try { cm?.primaryClip } catch (_: Exception) { null }
        if (clip == null || clip.itemCount == 0) {
            result.success(emptyMap<String, Any?>())
            return
        }
        Thread {
            val payload = readClipboardPayload(clip)
            runOnUiThread { result.success(payload) }
        }.start()
    }

    private fun readClipboardPayload(clip: ClipData): Map<String, Any?> {
        val desc = clip.description
        for (i in 0 until clip.itemCount) {
            val uri = clip.getItemAt(i)?.uri ?: continue
            if (uri.scheme != "content") continue
            val resolverMime = try { contentResolver.getType(uri) } catch (_: Exception) { null }
            val descMime = if (i < desc.mimeTypeCount) desc.getMimeType(i) else null
            val imageMime = when {
                resolverMime != null && resolverMime.startsWith("image/") -> resolverMime
                descMime != null && descMime.startsWith("image/") -> descMime
                desc.hasMimeType("image/*") -> (0 until desc.mimeTypeCount)
                    .mapNotNull { desc.getMimeType(it) }
                    .firstOrNull { it.startsWith("image/") }
                else -> null
            }
            if (imageMime != null) {
                val copied = copyClipboardImage(uri, imageMime)
                if (copied != null) return mapOf("imagePath" to copied)
            }
        }
        for (i in 0 until clip.itemCount) {
            val text = clip.getItemAt(i)?.text?.toString()
            if (!text.isNullOrEmpty()) return mapOf("text" to text)
        }
        return emptyMap()
    }

    private fun handleReadClipboardImage(result: MethodChannel.Result) {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val clip = try { cm?.primaryClip } catch (_: Exception) { null }
        if (clip == null || clip.itemCount == 0) {
            result.success(null)
            return
        }
        Thread {
            var copiedPath: String? = null
            for (i in 0 until clip.itemCount) {
                val uri = clip.getItemAt(i)?.uri ?: continue
                if (uri.scheme != "content") continue
                val mime = try { contentResolver.getType(uri) } catch (_: Exception) { null }
                if (mime != null && mime.startsWith("image/")) {
                    copiedPath = copyClipboardImage(uri, mime)
                    break
                }
            }
            runOnUiThread { result.success(copiedPath) }
        }.start()
    }

    private fun copyClipboardImage(uri: Uri, mime: String): String? {
        if (uri.scheme != "content") return null
        val normalizedMime = mime.lowercase().substringBefore(';').trim()
        val ext = when (normalizedMime) {
            "image/jpeg", "image/jpg" -> "jpg"
            "image/png" -> "png"
            "image/webp" -> "webp"
            "image/gif" -> "gif"
            "image/heic" -> "heic"
            "image/heif" -> "heif"
            "image/bmp" -> "bmp"
            else -> "png"
        }
        val dir = File(cacheDir, "paste").apply { mkdirs() }
        val target = File(dir, "clip-${UUID.randomUUID()}.$ext")
        return try {
            val input = contentResolver.openInputStream(uri) ?: return null
            var total = 0L
            var exceeded = false
            val buffer = ByteArray(64 * 1024)
            input.use { stream ->
                target.outputStream().use { out ->
                    while (true) {
                        val read = stream.read(buffer)
                        if (read <= 0) break
                        total += read
                        if (total > maxShareBytes) {
                            exceeded = true
                            break
                        }
                        out.write(buffer, 0, read)
                    }
                }
            }
            if (exceeded || total == 0L) {
                target.delete()
                null
            } else {
                target.absolutePath
            }
        } catch (_: Exception) {
            target.delete()
            null
        }
    }

    private fun dirSize(file: File): Long {
        if (!file.exists()) return 0L
        if (file.isFile) return file.length()
        return file.listFiles()?.sumOf { dirSize(it) } ?: 0L
    }

    private fun deleteFilesUnder(dir: File): Int {
        if (!dir.exists()) return 0
        var count = 0
        dir.listFiles()?.forEach { child ->
            if (child.isDirectory) {
                count += deleteFilesUnder(child)
                child.delete()
            } else if (child.delete()) {
                count++
            }
        }
        return count
    }
}
