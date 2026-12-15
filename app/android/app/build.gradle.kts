plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val sideBySideV3 = providers.gradleProperty("sideBySideV3").orNull == "true"

android {
    namespace = "com.homer.livetranslator2"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    // The native audio package can contribute more ABIs than Flutter compiled. Advertise only
    // architectures with a Dart runtime (same rule as Live Translator 1).
    val abiByTarget = mapOf("android-arm" to "armeabi-v7a", "android-arm64" to "arm64-v8a",
        "android-x64" to "x86_64", "android-x86" to "x86")
    val targets = providers.gradleProperty("target-platform").orNull?.split(',')
    if (!targets.isNullOrEmpty() && targets.all { it in abiByTarget }) {
        val included = targets.map { abiByTarget.getValue(it) }
        packaging.jniLibs.excludes.addAll((abiByTarget.values - included.toSet()).map { "**/$it/*.so" })
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = if (sideBySideV3) "com.homer.livetranslator3" else "com.homer.livetranslator2"
        manifestPlaceholders["appLabel"] = if (sideBySideV3) "Live Translator 3" else "Live Translator 2"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
