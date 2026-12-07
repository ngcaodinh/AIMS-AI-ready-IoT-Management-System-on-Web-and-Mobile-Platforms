package dev.nexa.nexa_iot

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Cầu nối native Android cho Firebase Cloud Messaging, quyền thông báo OS và tap deep-link (`FEAT-TN-045`–`048`).
 * Mọi thao tác đọc/đổi FCM token đều kiểm cấu hình Firebase, Play Services, quyền OS và cờ phiên từ Dart;
 * tuyệt đối không ghi log token, proof hoặc payload nhạy cảm.
 */
object NexaPushBridge : MethodChannel.MethodCallHandler {
    private const val TAG = "NexaPushBridge"
    private const val CHANNEL_NAME = "dev.nexa.nexa_iot/push"
    private const val NOTIFICATION_CHANNEL_ID = "nexa_iot_alerts"
    private const val NOTIFICATION_CHANNEL_NAME = "Cảnh báo hệ thống IoT"
    private const val PREFS_NAME = "nexa_push_ui_prefs"
    private const val PREF_ASKED_PERMISSION = "push_permission_asked"
    private const val REQUEST_CODE_POST_NOTIFICATIONS = 45045

    private val mainHandler = Handler(Looper.getMainLooper())
    private val osEnvelopeKeys = setOf(
        "from",
        "collapse_key",
        "message_type",
        "android.support.content.wakelockid",
        "profile",
    )

    @Volatile
    private var appContext: Context? = null

    @Volatile
    private var hostActivity: Activity? = null

    @Volatile
    private var channel: MethodChannel? = null

    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingPermissionAllowToken: Boolean = false
    private var pendingTapData: Map<String, Any?>? = null

    /**
     * Gắn MethodChannel vào FlutterEngine hiện hành và giữ ApplicationContext an toàn theo vòng đời Activity.
     * Input
     * Param: activity — Activity Flutter hiện hành dùng để xin quyền runtime và kiểm rationale.
     * Param: messenger — BinaryMessenger của FlutterEngine để giao tiếp với Dart.
     * Side effects: tạo NotificationChannel mặc định trên Android 8+ và xử lý Intent khởi động nếu có.
     */
    fun attach(activity: Activity, messenger: BinaryMessenger) {
        val context = activity.applicationContext
        appContext = context
        hostActivity = activity
        ensureAlertChannel(context)
        val methodChannel = MethodChannel(messenger, CHANNEL_NAME)
        methodChannel.setMethodCallHandler(this)
        channel = methodChannel
        captureLaunchIntent(activity.intent, dispatchImmediately = false)
    }

    /**
     * Gỡ tham chiếu Activity khi Activity bị hủy để tránh rò rỉ bộ nhớ, đồng thời dọn callback chờ quyền.
     * Input
     * Param: activity — Activity vừa gọi `onDestroy`.
     */
    fun detach(activity: Activity) {
        if (hostActivity === activity) {
            hostActivity = null
            pendingPermissionResult?.let { result ->
                pendingPermissionResult = null
                result.success(buildStatusPayload(activity.applicationContext, allowTokenFetch = false))
            }
        }
    }

    /**
     * Tiếp nhận Intent mới khi Activity đang mở (`onNewIntent`) để chuyển tiếp tap thông báo về Dart.
     * Input
     * Param: intent — Intent mới hệ điều hành vừa gửi tới `MainActivity`.
     */
    fun onNewIntent(intent: Intent?) {
        captureLaunchIntent(intent, dispatchImmediately = true)
    }

    /**
     * Xử lý kết quả hộp thoại xin quyền `POST_NOTIFICATIONS` trên Android 13+; phân biệt swipe-away với từ chối thật.
     * Input
     * Param: requestCode — mã yêu cầu từ Android framework.
     * Param: grantResults — mảng kết quả; rỗng khi người dùng vuốt bỏ hộp thoại (`FEAT-TN-045` §8.5).
     * Output: `true` nếu requestCode thuộc bridge này và đã xử lý.
     */
    fun onRequestPermissionsResult(
        requestCode: Int,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQUEST_CODE_POST_NOTIFICATIONS) {
            return false
        }
        val result = pendingPermissionResult ?: return true
        val allowTokenFetch = pendingPermissionAllowToken
        pendingPermissionResult = null
        pendingPermissionAllowToken = false

        val context = appContext
        if (context == null) {
            result.error("CONTEXT_UNAVAILABLE", "Android context unavailable", null)
            return true
        }

        // Swipe-away trả grantResults rỗng: không đánh dấu đã từ chối vĩnh viễn.
        if (grantResults.isEmpty()) {
            finishStatusReply(context, allowTokenFetch = false, result = result)
            return true
        }

        val granted = grantResults[0] == PackageManager.PERMISSION_GRANTED
        markPermissionAsked(context)
        if (!granted) {
            disableAutoInitIfConfigured(context)
        }
        finishStatusReply(context, allowTokenFetch = allowTokenFetch && granted, result = result)
        return true
    }

    /**
     * Kiểm tra build hiện tại có đủ cấu hình Firebase từ môi trường ngoài hay không (`fail closed` khi thiếu).
     * Input
     * Param: context — Context ứng dụng để đọc resource sinh bởi Google Services plugin.
     * Output: `true` chỉ khi đủ thông số Firebase hợp lệ và khởi tạo `FirebaseApp` thành công.
     */
    fun hasFirebaseConfig(context: Context): Boolean {
        return try {
            if (FirebaseApp.getApps(context).isNotEmpty()) {
                true
            } else if (hasRequiredFirebaseResources(context)) {
                FirebaseApp.initializeApp(context) != null
            } else {
                false
            }
        } catch (_: Throwable) {
            Log.w(TAG, "firebase_config_check_failed")
            false
        }
    }

    /**
     * Chuyển tiếp token mới từ `FirebaseMessagingService.onNewToken` sang tầng Dart (không ghi log token).
     * Input
     * Param: context — Context dịch vụ FCM.
     * Param: token — chuỗi token FCM mới cấp bởi SDK.
     */
    fun dispatchNewToken(context: Context, token: String) {
        if (token.isBlank() || !hasFirebaseConfig(context)) {
            return
        }
        val activeChannel = channel ?: return
        mainHandler.post {
            try {
                activeChannel.invokeMethod("onTokenRefreshed", mapOf("token" to token))
            } catch (_: Throwable) {
                Log.w(TAG, "dispatch_token_refresh_failed")
            }
        }
    }

    /**
     * Chuyển tiếp payload data của thông báo nhận ở foreground về Dart để dedupe (không tự điều hướng).
     * Input
     * Param: context — Context dịch vụ FCM.
     * Param: data — bản đồ `data` ứng dụng từ `RemoteMessage`.
     */
    fun dispatchForegroundMessage(context: Context, data: Map<String, String>) {
        if (!hasFirebaseConfig(context) || data.isEmpty()) {
            return
        }
        val cleaned = filterEnvelopeEntries(data)
        if (cleaned.isEmpty()) {
            return
        }
        val activeChannel = channel ?: return
        mainHandler.post {
            try {
                activeChannel.invokeMethod("onForegroundMessage", cleaned)
            } catch (_: Throwable) {
                Log.w(TAG, "dispatch_foreground_message_failed")
            }
        }
    }

    /**
     * Tiếp nhận và định tuyến lệnh từ Dart qua MethodChannel `dev.nexa.nexa_iot/push`.
     * Input
     * Param: call — tên method và tham số từ Dart.
     * Param: result — callback trả kết quả bất đồng bộ về Dart.
     */
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = appContext ?: hostActivity?.applicationContext
        if (context == null) {
            result.error("CONTEXT_UNAVAILABLE", "Android context unavailable", null)
            return
        }
        val allowTokenFetch = call.argument<Boolean>("allowTokenFetch") == true

        when (call.method) {
            "readStatus" -> finishStatusReply(context, allowTokenFetch, result)
            "requestPermission" -> handleRequestPermission(context, allowTokenFetch, result)
            "rotateTokenAfterInvalidation" -> handleRotateToken(context, allowTokenFetch, result)
            "revokeSessionPushState" -> handleRevokeSessionState(context, result)
            "openAppNotificationSettings" -> result.success(openNotificationSettings(context))
            "consumeInitialNotificationTap" -> {
                val tapped = pendingTapData
                pendingTapData = null
                result.success(tapped)
            }
            else -> result.notImplemented()
        }
    }

    /**
     * Yêu cầu quyền `POST_NOTIFICATIONS` trên Android 13+; dưới Android 13 chỉ đọc trạng thái thực tế.
     * Input
     * Param: context — ApplicationContext.
     * Param: allowTokenFetch — true chỉ khi phiên Dart hiện tại đang ở trạng thái full hợp lệ.
     * Param: result — callback trả snapshot mới về Dart.
     */
    private fun handleRequestPermission(
        context: Context,
        allowTokenFetch: Boolean,
        result: MethodChannel.Result,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            finishStatusReply(context, allowTokenFetch, result)
            return
        }
        val granted = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (granted) {
            finishStatusReply(context, allowTokenFetch, result)
            return
        }
        val activity = hostActivity
        if (activity == null) {
            finishStatusReply(context, allowTokenFetch = false, result = result)
            return
        }
        pendingPermissionResult?.let { previous ->
            pendingPermissionResult = null
            previous.success(buildStatusPayload(context, allowTokenFetch = false))
        }
        pendingPermissionResult = result
        pendingPermissionAllowToken = allowTokenFetch
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQUEST_CODE_POST_NOTIFICATIONS,
        )
    }

    /**
     * Hoàn tất đọc trạng thái OS/SDK và chỉ lấy FCM token khi đủ cấu hình + Play Services + quyền + phiên.
     * Input
     * Param: context — ApplicationContext.
     * Param: allowTokenFetch — cờ cổng phiên từ Dart.
     * Param: result — callback trả map trạng thái về Dart.
     */
    private fun finishStatusReply(
        context: Context,
        allowTokenFetch: Boolean,
        result: MethodChannel.Result,
    ) {
        val basePayload = buildStatusPayload(context, allowTokenFetch = false).toMutableMap()
        val sdkAvailable = basePayload["sdkAvailable"] == true
        val permissionStatus = basePayload["permissionStatus"] as? String

        if (!allowTokenFetch || !sdkAvailable || permissionStatus != "GRANTED") {
            if (hasFirebaseConfig(context) && permissionStatus != "GRANTED") {
                disableAutoInitIfConfigured(context)
            }
            result.success(basePayload)
            return
        }

        try {
            val messaging = FirebaseMessaging.getInstance()
            // Chỉ bật auto-init khi đã có phiên full hợp lệ, cấu hình thật và quyền OS GRANTED.
            messaging.isAutoInitEnabled = true
            messaging.token.addOnCompleteListener { task ->
                if (task.isSuccessful && !task.result.isNullOrBlank()) {
                    basePayload["fcmToken"] = task.result
                } else {
                    Log.w(TAG, "fcm_token_fetch_failed")
                }
                result.success(basePayload)
            }
        } catch (_: Throwable) {
            Log.w(TAG, "fcm_token_fetch_unavailable")
            basePayload["sdkAvailable"] = false
            basePayload["fcmToken"] = null
            result.success(basePayload)
        }
    }

    /**
     * Thu hồi token FCM cũ qua `deleteToken()` và xin token mới qua `token` (`FEAT-TN-045` §8.4).
     * Fail closed (trả null) nếu thiếu cấu hình, Play Services, quyền OS hoặc cổng phiên.
     * Input
     * Param: context — ApplicationContext.
     * Param: allowTokenFetch — cổng phiên từ Dart.
     * Param: result — callback trả token mới hoặc null.
     */
    private fun handleRotateToken(
        context: Context,
        allowTokenFetch: Boolean,
        result: MethodChannel.Result,
    ) {
        val status = buildStatusPayload(context, allowTokenFetch = false)
        val sdkAvailable = status["sdkAvailable"] == true
        val permissionStatus = status["permissionStatus"] as? String
        if (!allowTokenFetch || !sdkAvailable || permissionStatus != "GRANTED") {
            result.success(null)
            return
        }

        try {
            val messaging = FirebaseMessaging.getInstance()
            messaging.deleteToken().addOnCompleteListener { deleteTask ->
                if (!deleteTask.isSuccessful) {
                    Log.w(TAG, "fcm_token_delete_failed")
                    result.success(null)
                    return@addOnCompleteListener
                }
                messaging.isAutoInitEnabled = true
                messaging.token.addOnCompleteListener { tokenTask ->
                    if (tokenTask.isSuccessful && !tokenTask.result.isNullOrBlank()) {
                        Log.i(TAG, "fcm_token_rotated")
                        result.success(tokenTask.result)
                    } else {
                        Log.w(TAG, "fcm_token_refresh_after_delete_failed")
                        result.success(null)
                    }
                }
            }
        } catch (_: Throwable) {
            Log.w(TAG, "fcm_token_rotate_unavailable")
            result.success(null)
        }
    }

    /**
     * Tắt FCM auto-init và xóa dữ liệu tap đang chờ trong RAM khi logout hoặc thu hồi phiên.
     * Input
     * Param: context — ApplicationContext.
     * Param: result — callback xác nhận hoàn tất dọn trạng thái phiên.
     */
    private fun handleRevokeSessionState(
        context: Context,
        result: MethodChannel.Result,
    ) {
        pendingTapData = null
        disableAutoInitIfConfigured(context)
        result.success(null)
    }

    /**
     * Tạo bản đồ trạng thái OS/SDK chuẩn xác, luôn giữ `fcmToken = null` ở hàm đồng bộ.
     * Input
     * Param: context — ApplicationContext.
     * Param: allowTokenFetch — không sử dụng trực tiếp ở bước đọc đồng bộ này.
     * Output: Map gồm `sdkAvailable`, `configPresent`, `permissionStatus`, `channelEnabled`, `appVersion`, `fcmToken`.
     */
    private fun buildStatusPayload(
        context: Context,
        allowTokenFetch: Boolean,
    ): Map<String, Any?> {
        val configPresent = hasFirebaseConfig(context)
        val playServicesReady = configPresent && isPlayServicesReady(context)
        val permissionStatus = readPermissionStatus(context)
        val channelEnabled = isAlertChannelEnabled(context)
        return mapOf(
            "sdkAvailable" to (configPresent && playServicesReady),
            "configPresent" to configPresent,
            "permissionStatus" to permissionStatus,
            "channelEnabled" to channelEnabled,
            "appVersion" to readAppVersion(context),
            "fcmToken" to null,
        )
    }

    /**
     * Kiểm tra toàn bộ resource bắt buộc do Google Services plugin sinh ra để phát hiện cấu hình thật.
     * Input
     * Param: context — ApplicationContext.
     * Output: `true` nếu đủ `google_app_id`, `gcm_defaultSenderId`, `google_api_key`, `project_id`.
     */
    private fun hasRequiredFirebaseResources(context: Context): Boolean {
        val requiredKeys = listOf(
            "google_app_id",
            "gcm_defaultSenderId",
            "google_api_key",
            "project_id",
        )
        return requiredKeys.all { key ->
            val resId = context.resources.getIdentifier(key, "string", context.packageName)
            resId != 0 && context.getString(resId).isNotBlank()
        }
    }

    /**
     * Kiểm tra Google Play Services sẵn sàng cho FCM trên thiết bị.
     * Input
     * Param: context — ApplicationContext.
     * Output: `true` khi `isGooglePlayServicesAvailable == ConnectionResult.SUCCESS`.
     */
    private fun isPlayServicesReady(context: Context): Boolean {
        return try {
            GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(context) ==
                ConnectionResult.SUCCESS
        } catch (_: Throwable) {
            false
        }
    }

    /**
     * Đọc trạng thái quyền thông báo OS hiện hành (`GRANTED`, `DENIED`, `NOT_DETERMINED`).
     * Input
     * Param: context — ApplicationContext.
     * Output: chuỗi enum G1 khớp hợp đồng Dart.
     */
    private fun readPermissionStatus(context: Context): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return if (NotificationManagerCompat.from(context).areNotificationsEnabled()) {
                "GRANTED"
            } else {
                "DENIED"
            }
        }
        val granted = ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (granted) {
            return "GRANTED"
        }
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val hasAsked = prefs.getBoolean(PREF_ASKED_PERMISSION, false)
        val showRationale = hostActivity?.let { activity ->
            ActivityCompat.shouldShowRequestPermissionRationale(
                activity,
                Manifest.permission.POST_NOTIFICATIONS,
            )
        } == true
        return if (hasAsked || showRationale) "DENIED" else "NOT_DETERMINED"
    }

    /**
     * Lưu dấu đã từng có kết quả cấp/từ chối quyền OS rõ ràng (không gọi khi người dùng swipe-away).
     * Input
     * Param: context — ApplicationContext.
     */
    private fun markPermissionAsked(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(PREF_ASKED_PERMISSION, true)
            .apply()
    }

    /**
     * Tắt `isAutoInitEnabled` của FCM khi phiên kết thúc hoặc quyền bị từ chối (nếu có cấu hình Firebase).
     * Input
     * Param: context — ApplicationContext.
     */
    private fun disableAutoInitIfConfigured(context: Context) {
        if (!hasFirebaseConfig(context)) return
        try {
            FirebaseMessaging.getInstance().isAutoInitEnabled = false
        } catch (_: Throwable) {
            Log.w(TAG, "disable_auto_init_failed")
        }
    }

    /**
     * Tạo NotificationChannel cảnh báo mặc định nếu chưa tồn tại trên Android 8+.
     * Input
     * Param: context — ApplicationContext.
     */
    private fun ensureAlertChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        if (manager.getNotificationChannel(NOTIFICATION_CHANNEL_ID) != null) return
        val alertChannel = NotificationChannel(
            NOTIFICATION_CHANNEL_ID,
            NOTIFICATION_CHANNEL_NAME,
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Cảnh báo và sự kiện thiết bị IoT từ hệ thống."
        }
        manager.createNotificationChannel(alertChannel)
    }

    /**
     * Kiểm tra cả cấp ứng dụng lẫn NotificationChannel `nexa_iot_alerts` có đang bật hay không.
     * Input
     * Param: context — ApplicationContext.
     * Output: `true` khi thông báo hệ thống và kênh cảnh báo đều được phép hiển thị.
     */
    private fun isAlertChannelEnabled(context: Context): Boolean {
        if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) {
            return false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager =
                context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                    ?: return false
            val alertChannel = manager.getNotificationChannel(NOTIFICATION_CHANNEL_ID)
                ?: return true
            return alertChannel.importance != NotificationManager.IMPORTANCE_NONE
        }
        return true
    }

    /**
     * Mở trang cài đặt thông báo của chính ứng dụng trên OS Android để user bật lại quyền/kênh.
     * Input
     * Param: context — ApplicationContext hoặc Activity.
     * Output: `true` nếu mở được màn hình Settings hệ thống.
     */
    private fun openNotificationSettings(context: Context): Boolean {
        val launcher = hostActivity ?: context
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            }
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = Uri.fromParts("package", context.packageName, null)
            }
        }
        if (launcher !is Activity) {
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            launcher.startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    /**
     * Đọc phiên bản ứng dụng (`versionName+versionCode`) khớp manifest Flutter để gửi `PushInstallationUpsert`.
     * Input
     * Param: context — ApplicationContext.
     * Output: chuỗi phiên bản dạng `0.1.0+1`.
     */
    @Suppress("DEPRECATION")
    private fun readAppVersion(context: Context): String {
        return try {
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                context.packageManager.getPackageInfo(
                    context.packageName,
                    PackageManager.PackageInfoFlags.of(0),
                )
            } else {
                context.packageManager.getPackageInfo(context.packageName, 0)
            }
            val versionName = info.versionName ?: "0.1.0"
            val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.longVersionCode
            } else {
                info.versionCode.toLong()
            }
            "$versionName+$versionCode"
        } catch (_: Throwable) {
            "0.1.0+1"
        }
    }

    /**
     * Trích xuất data map ứng dụng từ Intent tap thông báo (bỏ qua các key bao bì của OS/FCM).
     * Input
     * Param: intent — Intent khởi động hoặc resume Activity.
     * Param: dispatchImmediately — `true` nếu gửi thẳng cho Dart khi Activity đã chạy; `false` để lưu chờ cold-start.
     */
    private fun captureLaunchIntent(intent: Intent?, dispatchImmediately: Boolean) {
        val extras = intent?.extras ?: return
        if (!hasPushTapIndicator(extras)) {
            return
        }
        val appData = extractApplicationData(extras)
        if (appData.isEmpty()) {
            return
        }
        if (dispatchImmediately && channel != null) {
            mainHandler.post {
                try {
                    channel?.invokeMethod("onNotificationTapped", appData)
                } catch (_: Throwable) {
                    pendingTapData = appData
                }
            }
        } else {
            pendingTapData = appData
        }
    }

    /**
     * Kiểm tra Bundle của Intent có dấu hiệu xuất phát từ tap thông báo FCM thay vì mở launcher bình thường.
     * Input
     * Param: extras — Bundle đính kèm Intent.
     * Output: `true` nếu có marker FCM hoặc khóa điều hướng thông báo.
     */
    private fun hasPushTapIndicator(extras: Bundle): Boolean {
        return extras.containsKey("google.message_id") ||
            extras.containsKey("gcm.message_id") ||
            extras.containsKey("notificationId") ||
            extras.containsKey("schemaVersion") ||
            extras.containsKey("routeType")
    }

    /**
     * Lọc bỏ metadata bao bì của FCM/Android khỏi Bundle, giữ nguyên mọi key ứng dụng (kể cả key giả mạo để parser Dart từ chối).
     * Input
     * Param: extras — Bundle từ notification tap Intent.
     * Output: Map chỉ gồm khóa ứng dụng, không sửa hay suy đoán trường thiếu.
     */
    @Suppress("DEPRECATION")
    private fun extractApplicationData(extras: Bundle): Map<String, Any?> {
        val cleaned = LinkedHashMap<String, Any?>()
        for (key in extras.keySet()) {
            if (isOsEnvelopeKey(key)) continue
            val value = extras.get(key)
            if (value is String || value is Number || value is Boolean) {
                cleaned[key] = value
            }
        }
        return cleaned
    }

    /**
     * Lọc bỏ metadata bao bì của FCM khỏi map `RemoteMessage.data` nhận ở foreground.
     * Input
     * Param: raw — map chuỗi từ `RemoteMessage.data`.
     * Output: Map chỉ chứa key ứng dụng.
     */
    private fun filterEnvelopeEntries(raw: Map<String, String>): Map<String, String> {
        val cleaned = LinkedHashMap<String, String>()
        for ((key, value) in raw) {
            if (!isOsEnvelopeKey(key)) {
                cleaned[key] = value
            }
        }
        return cleaned
    }

    /**
     * Xác định một key có thuộc metadata bao bì FCM/Android hay không (`RC-DEEPLINK-002`).
     * Input
     * Param: key — tên khóa trong Intent extras hoặc message data.
     * Output: `true` nếu là khóa hệ thống cần bỏ qua trước khi đưa vào parser allowlist 4 trường.
     */
    private fun isOsEnvelopeKey(key: String): Boolean {
        return key in osEnvelopeKeys ||
            key.startsWith("google.") ||
            key.startsWith("gcm.")
    }
}
