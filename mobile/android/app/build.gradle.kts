plugins {
    id("com.android.application")
    // Flutter plugin chạy sau Android plugin để nhận đúng cấu hình target của SDK đã pin.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.nexa.nexa_iot"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // ID riêng cho client Nexa của dự án; không dùng applicationId làm authority cho API.
        applicationId = "dev.nexa.nexa_iot"
        // Candidate24 theo Flutter3.47 support matrix; vẫn cần PoC storage/min OS trước nghiệm thu.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Lấy version từ manifest ứng dụng để APK/test report truy vết cùng code state.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Runner chỉ nằm trong test APK androidTest; app phát hành không chứa thao tác phá khóa PoC.
        testInstrumentationRunner = "dev.nexa.nexa_iot.StorageFaultInstrumentation"
    }

    // PoC chỉ dùng debug build; release không được tự ký bằng debug key của template.
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Pin Firebase BoM 35.2.0 -> firebase-messaging 26.0.2 theo PoC đã kiểm chứng từ session 502.
    implementation(platform("com.google.firebase:firebase-bom:35.2.0"))
    implementation("com.google.firebase:firebase-messaging")
    // Đưa GoogleApiAvailability vào classpath biên dịch và giữ các phụ thuộc bắc cầu do Firebase Messaging quản lý.
    implementation("com.google.android.gms:play-services-base:18.9.0") {
        isTransitive = false
    }
}

// Chỉ kích hoạt Google Services plugin khi môi trường ngoài cung cấp google-services.json khớp variant.
// Build không có config vẫn biên dịch SDK và fail closed tại runtime (sdkAvailable=false, không crash).
val hasExternalGoogleServicesConfig = listOf(
    "google-services.json",
    "src/debug/google-services.json",
    "src/release/google-services.json",
    "src/profile/google-services.json",
).any { layout.projectDirectory.file(it).asFile.isFile }

if (hasExternalGoogleServicesConfig) {
    apply(plugin = "com.google.gms.google-services")
}
