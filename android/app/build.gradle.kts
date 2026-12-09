plugins {
    id("com.android.application")
}

// Written by scripts/build.ps1 or scripts/build.sh into per-variant subdirectories (debug/ and release/)
// so Debug binaries (EXOSUIT_ALLOW_LIVE_PATCH=1) can never leak into Release builds.
val stageRoot = rootProject.file("build/stage")
val requestedAbis = (findProperty("exosuit.abis") as? String)
    ?.split(",")
    ?.map { it.trim() }
    ?.filter { it.isNotEmpty() }
    ?.takeIf { it.isNotEmpty() }
    ?: listOf("x86_64", "arm64-v8a")

val keystorePath = System.getenv("EXOSUIT_ANDROID_KEYSTORE")?.takeIf { it.isNotEmpty() }
val keystorePassword = System.getenv("EXOSUIT_ANDROID_KEYSTORE_PASSWORD")?.takeIf { it.isNotEmpty() }
val keyAliasEnv = System.getenv("EXOSUIT_ANDROID_KEY_ALIAS")?.takeIf { it.isNotEmpty() }
val keyPasswordEnv = System.getenv("EXOSUIT_ANDROID_KEY_PASSWORD")?.takeIf { it.isNotEmpty() }
val hasReleaseSigning = keystorePath != null && keystorePassword != null && keyAliasEnv != null && keyPasswordEnv != null

android {
    namespace = "com.exosuit.mobile"
    compileSdk = 36
    ndkVersion = "30.0.16248370"

    defaultConfig {
        applicationId = "com.exosuit.mobile"
        minSdk = 30
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0"
        ndk { abiFilters += requestedAbis }
    }

    // Store ui.hl (and fonts) uncompressed so exosuit_jni.c can mmap ui.hl zero-copy via AAsset_openFileDescriptor.
    androidResources {
        noCompress += listOf("hl", "ttf")
    }

    // Keep native .so libraries uncompressed and 16 KB page-aligned inside the APK/AAB for Android 15/16.
    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }

    // Shared debug keystore when EXOSUIT_ANDROID_KEYSTORE is set alone; full release signing when all 4 env vars are set.
    if (keystorePath != null && !hasReleaseSigning) {
        signingConfigs.getByName("debug") {
            storeFile = file(keystorePath)
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }
    if (hasReleaseSigning) {
        signingConfigs.create("release") {
            storeFile = file(keystorePath!!)
            storePassword = keystorePassword
            keyAlias = keyAliasEnv
            keyPassword = keyPasswordEnv
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            if (hasReleaseSigning) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    testOptions {
        unitTests.isReturnDefaultValues = true
    }
    sourceSets.getByName("debug") {
        assets.directories.add(stageRoot.resolve("debug/assets").absolutePath)
        jniLibs.directories.add(stageRoot.resolve("debug/jniLibs").absolutePath)
    }
    sourceSets.getByName("release") {
        assets.directories.add(stageRoot.resolve("release/assets").absolutePath)
        jniLibs.directories.add(stageRoot.resolve("release/jniLibs").absolutePath)
    }
}

dependencies {
    implementation(project(":nativekit"))
    implementation("androidx.core:core:1.16.0")
    testImplementation("junit:junit:4.13.2")
}
