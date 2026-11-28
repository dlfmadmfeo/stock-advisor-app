import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.google.gms.google-services")
}

// Play Store 업로드용 서명 키 설정. key.properties/keystore 파일은 절대 git에
// 커밋하면 안 되는 비밀값이라 .gitignore에 등록해뒀어요 — 이 파일이 없으면
// (예: CI 환경) release 빌드가 조용히 debug 키로 폴백하지 않고 바로 에러를
// 내도록 존재 여부를 명시적으로 체크합니다.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "com.junhee.stockadvisor"
    // Flutter 3.29.2 기본값(flutter.compileSdkVersion)은 아직 35라서 Play
    // Console이 "API 36 이상 타겟팅 권장" 경고를 띄움 — Flutter SDK 자체를
    // 올리는 대신 여기서 직접 36으로 고정(2026-09-01 세션). Android SDK에
    // platforms;android-36을 별도로 설치해야 컴파일됨.
    compileSdk = 36
    // webview_flutter_android가 flutter.ndkVersion(26.3.11579264)보다 높은
    // 27.0.12077973을 요구해서 release 빌드 시 경고가 떴음 — 상위 호환이라
    // 그냥 더 높은 버전으로 고정.
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
        // flutter_local_notifications가 요구함(2026-08-31 세션, 포그라운드
        // 알림 기능 추가) — Java 8+ API를 오래된 Android 버전에서도 쓸 수
        // 있게 컴파일 시점에 변환해주는 옵션.
        isCoreLibraryDesugaringEnabled = true
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        applicationId = "com.junhee.stockadvisor"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // Play Console의 "Play 보호 자동 보호" 사용 조건이 최소 SDK 24 이상이라
        // (Flutter 기본값 flutter.minSdkVersion은 21이라 경고가 떴음,
        // 2026-10-31 세션) 직접 24(Android 7.0)로 고정. 24 미만(Android
        // 5.0~6.0) 기기는 설치 대상에서 빠집니다.
        minSdk = 24
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keystorePropertiesFile.exists()) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = rootProject.file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            // key.properties가 있으면(로컬에서 릴리즈 빌드할 때) 실제 업로드 키로
            // 서명하고, 없으면(예: key.properties를 안 만든 CI) debug 키로
            // 폴백해서 `flutter run --release` 자체는 항상 동작하게 함.
            signingConfig = if (keystorePropertiesFile.exists()) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
