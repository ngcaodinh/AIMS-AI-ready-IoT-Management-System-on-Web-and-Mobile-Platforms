package dev.nexa.nexa_iot

import java.io.File
import java.io.IOException
import java.util.UUID

/**
 * Tạo thư mục con duy nhất trong `cacheDir/nexa-csv-share` cho mỗi lần chia sẻ CSV,
 * giữ nguyên tên file hiển thị gốc và đảm bảo URI FileProvider của các lần chia sẻ trước
 * không bao giờ bị ghi đè (`B1-AND-CSV`).
 */
internal object CsvShareStager {
    private const val SHARE_ROOT_NAME = "nexa-csv-share"
    private const val STALE_SHARE_WINDOW_MS = 10 * 60 * 1000L
    private val SHARE_ID_PATTERN = Regex("^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$")

    /**
     * Sao chép tệp CSV nguồn sang một thư mục con tách biệt trong cache để cấp URI FileProvider bất biến.
     *
     * # Input
     * Param: cacheDir — thư mục cache private của ứng dụng.
     * Param: sourceFile — tệp CSV nguồn đã xác minh nằm trong thư mục tạm hợp lệ.
     * Param: filename — tên tệp CSV hiển thị gốc dùng cho Intent/FileProvider.
     * Param: nowMs — mốc thời gian hiện tại (ms) để dọn các thư mục chia sẻ quá hạn 10 phút.
     * Param: shareId — định danh duy nhất cho lượt chia sẻ (mặc định UUID ngẫu nhiên).
     *
     * # Output
     * File đích nằm tại `cacheDir/nexa-csv-share/<shareId>/<filename>`.
     *
     * # Errors
     * Ném `IOException` nếu không tạo được thư mục, đường dẫn thoát root hoặc bị trùng đích.
     */
    fun stageShareCopy(
        cacheDir: File,
        sourceFile: File,
        filename: String,
        nowMs: Long = System.currentTimeMillis(),
        shareId: String = UUID.randomUUID().toString(),
    ): File {
        if (!SHARE_ID_PATTERN.matches(shareId)) {
            throw IOException("CSV_SHARE_DIR_FAILED")
        }
        val shareRoot = File(cacheDir, SHARE_ROOT_NAME).canonicalFile
        if (!shareRoot.exists() && !shareRoot.mkdirs()) {
            throw IOException("CSV_SHARE_DIR_FAILED")
        }
        if (!shareRoot.isDirectory) {
            throw IOException("CSV_SHARE_DIR_FAILED")
        }

        // Chỉ dọn bản chia sẻ cũ quá 10 phút để giữ nguyên mọi URI FileProvider đang mở.
        val staleBeforeMs = nowMs - STALE_SHARE_WINDOW_MS
        shareRoot.listFiles()?.forEach { entry ->
            if (entry.lastModified() < staleBeforeMs) {
                runCatching { entry.deleteRecursively() }
            }
        }

        val shareBatchDir = File(shareRoot, shareId).canonicalFile
        if (shareBatchDir.parentFile != shareRoot) {
            throw IOException("INVALID_CSV_FILE")
        }
        if (shareBatchDir.exists() || !shareBatchDir.mkdir()) {
            throw IOException("CSV_SHARE_DIR_FAILED")
        }

        val target = File(shareBatchDir, filename).canonicalFile
        if (target.parentFile != shareBatchDir || target.name != filename) {
            runCatching { shareBatchDir.deleteRecursively() }
            throw IOException("INVALID_CSV_FILE")
        }

        return try {
            // Không overwrite để bảo đảm mỗi URI chia sẻ trỏ tới một tệp bất biến duy nhất.
            sourceFile.copyTo(target, overwrite = false)
            target
        } catch (error: Exception) {
            runCatching { shareBatchDir.deleteRecursively() }
            throw error
        }
    }
}
