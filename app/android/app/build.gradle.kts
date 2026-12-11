plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Stable dev signing: CI decodes the dev keystore (repo secrets) to a temp file
// and sets these. Without them (local builds, fork PRs) release builds fall
// back to the throwaway debug key. This is a dev key, not for store releases.
val devKeystore: String? = System.getenv("GW_DEV_KEYSTORE")?.takeIf { it.isNotBlank() }

// Google Play upload key: set only for the Play app bundle, once the owner has
// made one (GW_UPLOAD_KEYSTORE*, PKCS12, one password). It wins over the dev key.
val uploadKeystore: String? = System.getenv("GW_UPLOAD_KEYSTORE")?.takeIf { it.isNotBlank() }

android {
    namespace = "org.ghostwave.ghostwave_app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        // flutter_local_notifications needs core library desugaring
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "org.ghostwave.ghostwave_app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (devKeystore != null) {
            create("dev") {
                storeFile = file(devKeystore)
                storeType = "pkcs12"
                storePassword = System.getenv("GW_DEV_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("GW_DEV_KEY_ALIAS")
                // PKCS12 made with openssl: one password for store and key
                keyPassword = System.getenv("GW_DEV_KEYSTORE_PASSWORD")
            }
        }
        if (uploadKeystore != null) {
            create("upload") {
                storeFile = file(uploadKeystore)
                storeType = "pkcs12"
                storePassword = System.getenv("GW_UPLOAD_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("GW_UPLOAD_KEY_ALIAS")
                keyPassword = System.getenv("GW_UPLOAD_KEYSTORE_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(
                when {
                    uploadKeystore != null -> "upload"
                    devKeystore != null -> "dev"
                    else -> "debug"
                },
            )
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

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
