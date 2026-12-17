plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.roundtable.oracle"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // flutter_local_notifications 需要 core library desugaring，
        // 否则 checkDebugAarMetadata 直接失败。
        // 原因：它用了 java.time 等 Java 8+ API，而 minSdk 低于这些 API 的引入版本，
        // 需要 desugar 把新 API 重写成兼容实现。
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        applicationId = "com.roundtable.oracle"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // 只出中文，去掉用不到的语言资源，让 APK 小一点。
        resourceConfigurations += listOf("zh", "en")
    }

    buildTypes {
        release {
            // 自用工具，先用 debug 签名保证能装。真要发布再换自己的 keystore。
            signingConfig = signingConfigs.getByName("debug")
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }

    packaging {
        resources {
            // 各家长语音 SDK 常带重复的 META-INF 文件，不排除会构建失败。
            excludes += setOf(
                "META-INF/DEPENDENCIES",
                "META-INF/LICENSE",
                "META-INF/LICENSE.txt",
                "META-INF/NOTICE",
                "META-INF/NOTICE.txt",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // desugar 实现库。版本要够新，否则部分 java.time API 仍不可用。
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}

flutter {
    source = "../.."
}
