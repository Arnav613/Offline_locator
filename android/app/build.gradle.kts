plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.arnav.offline_location"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    // Off by default from AGP 8, and `MainActivity` reads `BuildConfig.DEBUG` to
    // decide whether to request permissions at launch. Without this the module
    // does not compile at all.
    buildFeatures {
        buildConfig = true
    }

    defaultConfig {
        applicationId = "com.arnav.offline_location"
        // 24 covers the BLE dual-role APIs we need. UWB (androidx.core.uwb) requires 31+
        // and is gated at runtime, not here — most target devices won't have the hardware.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

dependencies {
    // NotificationCompat and ServiceCompat, for the Phase 6 foreground service.
    // Declared explicitly rather than leaned on transitively through the UWB
    // artifact: `ServiceCompat.startForeground` only takes a service-type
    // argument from 1.12, and that overload is exactly what keeps the API 34
    // type check from throwing.
    implementation("androidx.core:core-ktx:1.13.1")

    // UWB ranging (Phase 5). `androidx.core.uwb` wraps the platform `android.uwb`
    // API on 31+ and the Play-services backend below it, which is why the
    // handler talks to it rather than to `android.uwb` directly.
    //
    // Guarded entirely at runtime: `minSdk` stays at 24 and the library is inert
    // on a device with no radio, which is most of them. Adding it costs APK size
    // on hardware that can never use it — accepted, because the alternative is a
    // product flavour split for a feature the A55 does not have anyway.
    implementation("androidx.core.uwb:uwb:1.0.0-alpha08")

    // The androidx UWB surface is coroutine- and Flow-based; ranging results
    // arrive as a Flow rather than a callback.
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.7.3")
}

flutter {
    source = "../.."
}
