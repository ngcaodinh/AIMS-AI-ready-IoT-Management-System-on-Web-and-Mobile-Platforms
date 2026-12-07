package dev.nexa.nexa_iot

import android.app.Activity
import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.widget.Toast
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.security.MessageDigest
import java.text.Normalizer
import java.util.concurrent.atomic.AtomicBoolean

/** Host cầu nối Android cho lưu CSV private và chuẩn hóa intent, không nhận bearer. */
class MainActivity : FlutterActivity() {
    private companion object {
        val csvCacheInitialized = AtomicBoolean(false)
    }

    private data class DocumentSave(val input: FileInputStream, val result: MethodChannel.Result)

    private var documentSave: DocumentSave? = null
    private val documentSaveRequest = 1515

    /** Đăng ký các thao tác native cho cả Batch 1 CSV export và cầu nối FCM push Android. */
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        cleanupAbandonedCsv()
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.nexa.nexa_iot/batch1")
            .setMethodCallHandler(::handleBatchCall)
        NexaPushBridge.attach(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    /** Chuyển tiếp Intent mới (ví dụ chạm notification khi app đang chạy nền) cho `NexaPushBridge`. */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        NexaPushBridge.onNewIntent(intent)
    }

    /** Chuyển kết quả hộp thoại xin quyền OS Android 13+ về `NexaPushBridge`. */
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (NexaPushBridge.onRequestPermissionsResult(requestCode, grantResults)) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    /** Dọn tệp tạm từ tiến trình trước, chỉ một lần để không đụng export đang hoạt động. */
    private fun cleanupAbandonedCsv() {
        if (!csvCacheInitialized.compareAndSet(false, true)) return
        cacheDir.listFiles()?.forEach { file ->
            if (file.name.startsWith("nexa-csv-") && file.isDirectory) {
                runCatching {
                    if (file.canonicalFile == file.absoluteFile) file.deleteRecursively()
                }
            }
        }
    }

    /** Chọn đúng thao tác native, không tự xuất CSV khi app khởi động lại. */
    private fun handleBatchCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "csvCacheDirectory" -> result.success(cacheDir.path)
            "saveCsv" -> saveCsv(call, result)
            "digestCommandBody" -> {
                val bytes = call.arguments as? ByteArray
                if (bytes == null || bytes.size > 65536) {
                    result.error("INVALID_COMMAND_BODY", null, null)
                } else {
                    result.success(MessageDigest.getInstance("SHA-256").digest(bytes))
                }
            }
            "normalizeReason" -> {
                val reason = call.arguments as? String
                if (reason == null) result.error("INVALID_REASON", null, null)
                else result.success(Normalizer.normalize(reason, Normalizer.Form.NFC))
            }
            else -> result.notImplemented()
        }
    }

    /** Công bố CSV vào Downloads chỉ sau khi ghi đủ tệp được xác minh trong cache private. */
    private fun saveCsv(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        val filename = call.argument<String>("filename")
        if (path == null || filename == null ||
            !Regex("^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\\.csv$", RegexOption.IGNORE_CASE).matches(filename)
        ) {
            result.error("INVALID_CSV_FILE", null, null)
            return
        }
        val file = try {
            File(path).canonicalFile
        } catch (_: IOException) {
            result.error("INVALID_CSV_FILE", null, null)
            return
        }
        val directory = file.parentFile
        if (directory == null || directory.parentFile != cacheDir.canonicalFile ||
            !directory.name.startsWith("nexa-csv-") || file.name != filename || !file.isFile
        ) {
            result.error("INVALID_CSV_FILE", null, null)
            return
        }

        // Mở descriptor trước khi rời Dart; cleanup của màn hình không làm file bị cắt giữa luồng.
        val input = try {
            file.inputStream()
        } catch (_: IOException) {
            result.error("CSV_SAVE_FAILED", null, null)
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            selectDocument(filename, input, result)
            return
        }
        Thread {
            var destination: android.net.Uri? = null
            try {
                input.use { source ->
                    val values = ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, filename)
                        put(MediaStore.MediaColumns.MIME_TYPE, "text/csv")
                        put(MediaStore.MediaColumns.IS_PENDING, 1)
                    }
                    val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                        ?: throw IOException("CSV_DESTINATION_UNAVAILABLE")
                    destination = uri
                    val output = contentResolver.openOutputStream(uri)
                        ?: throw IOException("CSV_DESTINATION_UNAVAILABLE")
                    output.use { stream -> source.copyTo(stream) }
                    values.clear()
                    values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                    if (contentResolver.update(uri, values, null, null) != 1) {
                        throw IOException("CSV_PUBLISH_FAILED")
                    }
                }
                runOnUiThread { result.success(true) }
            } catch (_: Exception) {
                destination?.let { uri -> runCatching { contentResolver.delete(uri, null, null) } }
                runOnUiThread { result.error("CSV_SAVE_FAILED", null, null) }
            }
        }.start()
    }

    /** Mở trình lưu tài liệu Android khi hệ điều hành chưa có Downloads MediaStore. */
    private fun selectDocument(filename: String, input: FileInputStream, result: MethodChannel.Result) {
        if (documentSave != null) {
            input.close()
            result.error("CSV_SAVE_BUSY", null, null)
            return
        }
        documentSave = DocumentSave(input, result)
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "text/csv"
            putExtra(Intent.EXTRA_TITLE, filename)
        }
        try {
            startActivityForResult(intent, documentSaveRequest)
        } catch (_: RuntimeException) {
            documentSave = null
            input.close()
            result.error("CSV_PLATFORM_UNAVAILABLE", null, null)
        }
    }

    /** Ghi vào URI do người dùng chọn, đóng descriptor khi hủy hoặc hoàn tất. */
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != documentSaveRequest) return
        val pending = documentSave ?: return
        documentSave = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending.input.close()
            pending.result.success(false)
            return
        }
        saveDocument(uri, pending)
    }

    /** Chỉ xác nhận sau khi nhà cung cấp tài liệu đã đóng output thành công. */
    private fun saveDocument(uri: Uri, pending: DocumentSave) {
        Thread {
            try {
                pending.input.use { source ->
                    val output = contentResolver.openOutputStream(uri)
                        ?: throw IOException("CSV_DESTINATION_UNAVAILABLE")
                    output.use { stream -> source.copyTo(stream) }
                }
                runOnUiThread {
                    Toast.makeText(this, "Đã lưu tệp CSV", Toast.LENGTH_SHORT).show()
                    pending.result.success(true)
                }
            } catch (_: Exception) {
                runCatching { DocumentsContract.deleteDocument(contentResolver, uri) }
                runOnUiThread { pending.result.error("CSV_SAVE_FAILED", null, null) }
            }
        }.start()
    }

    /** Dọn descriptor private và gỡ tham chiếu Activity khỏi `NexaPushBridge` khi Activity bị hủy. */
    override fun onDestroy() {
        NexaPushBridge.detach(this)
        val pending = documentSave
        documentSave = null
        if (pending != null) {
            runCatching { pending.input.close() }
            pending.result.success(false)
        }
        super.onDestroy()
    }
}
