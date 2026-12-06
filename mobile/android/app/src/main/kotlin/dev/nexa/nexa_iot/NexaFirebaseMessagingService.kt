package dev.nexa.nexa_iot

import android.util.Log
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage

/**
 * Dịch vụ nhận token rotation và thông điệp foreground từ Firebase Cloud Messaging (`FEAT-TN-045`/`046`).
 * Không tự cấp quyền, không tự điều hướng, không ghi log token hoặc nội dung thông báo.
 */
class NexaFirebaseMessagingService : FirebaseMessagingService() {
    companion object {
        private const val TAG = "NexaFcmService"
    }

    /**
     * Nhận token FCM mới khi SDK xoay vòng hoặc cấp mới và chuyển về bridge kiểm cổng phiên/cấu hình.
     * Input
     * Param: token — token FCM mới từ SDK; tuyệt đối không ghi log hoặc lưu plaintext tại đây.
     */
    override fun onNewToken(token: String) {
        super.onNewToken(token)
        Log.i(TAG, "fcm_new_token_callback_received")
        NexaPushBridge.dispatchNewToken(applicationContext, token)
    }

    /**
     * Nhận thông điệp FCM khi ứng dụng đang mở và chuyển map data sang bridge để dedupe banner foreground.
     * Input
     * Param: message — đối tượng `RemoteMessage` từ SDK FCM.
     */
    override fun onMessageReceived(message: RemoteMessage) {
        super.onMessageReceived(message)
        Log.i(TAG, "fcm_foreground_message_received")
        NexaPushBridge.dispatchForegroundMessage(applicationContext, message.data)
    }
}
