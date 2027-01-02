plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

val extensionAssets = layout.buildDirectory.dir("generated/extensionAssets")
val syncExtensionCatalog by tasks.registering(Sync::class) {
    from(rootProject.file("../src/ext/builtin_store.json"))
    into(extensionAssets)
}

android {
    sourceSets.getByName("main").assets.srcDir(extensionAssets)
    // The literal below is also read by the release workflow before Gradle starts.
    val cargoVersion = rootProject.file("../Cargo.toml").readLines()
        .first { it.startsWith("version = ") }.substringAfter('"').substringBefore('"')
    namespace = "com.ytmrs.lossless"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.ytmrs.lossless"
        val customAppIdSuffix = providers.gradleProperty("applicationIdSuffix").orNull?.trim().orEmpty()
        if (customAppIdSuffix.isNotEmpty()) {
            applicationIdSuffix = customAppIdSuffix
        }
        manifestPlaceholders["displayName"] = if (customAppIdSuffix == ".flowlab") "Flow Lab" else "Spotube"
        // A validation install is launched explicitly via adb. It must not
        // masquerade as a second copy of the signed app in the launcher.
        manifestPlaceholders["launcherCategory"] = if (customAppIdSuffix == ".playbackvalidation")
            "android.intent.category.DEFAULT" else "android.intent.category.LAUNCHER"
        minSdk = 26
        targetSdk = 35
        versionCode = 59
        versionName = "0.6.8"
        check(versionName == cargoVersion) { "Run python scripts/sync-version.py before packaging" }
    }

    val releaseKeystorePath = System.getenv("ANDROID_KEYSTORE_PATH")
    val releaseKeystorePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
    val releaseKeyAlias = System.getenv("ANDROID_KEY_ALIAS")
    val releaseKeyPassword = System.getenv("ANDROID_KEY_PASSWORD")
    val hasReleaseSigning = !releaseKeystorePath.isNullOrBlank() &&
        !releaseKeystorePassword.isNullOrBlank() &&
        !releaseKeyAlias.isNullOrBlank() &&
        !releaseKeyPassword.isNullOrBlank()

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = file(releaseKeystorePath!!)
                storePassword = releaseKeystorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            if (hasReleaseSigning) {
                signingConfig = signingConfigs.getByName("release")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    packaging {
        jniLibs {
            // Keep the universal APK compact. Android extracts the native libraries on install.
            useLegacyPackaging = true
        }
    }

    // Optional, checksum-pinned models. The default build uses app-private model files.
    providers.gradleProperty("beatModelAssets").orNull?.let { path ->
        sourceSets.getByName("main").assets.srcDir(file(path))
    }
}

tasks.named("preBuild") { dependsOn(syncExtensionCatalog) }

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2024.12.01")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("androidx.core:core-ktx:1.15.0")

    // Media3 ExoPlayer + MediaSession (background playback, lockscreen controls, FLAC/AAC/Opus/HLS)
    val media3 = "1.5.1"
    implementation("androidx.media3:media3-exoplayer:$media3")
    implementation("androidx.media3:media3-exoplayer-hls:$media3")
    implementation("androidx.media3:media3-session:$media3")
    implementation("androidx.media3:media3-datasource-okhttp:$media3")

    implementation("org.mozilla:rhino:1.7.15")
    // Networking & JSON
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.7.3")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.23.2")

    // Artwork loading & Palette extraction
    implementation("io.coil-kt:coil-compose:2.7.0")
    implementation("androidx.palette:palette-ktx:1.0.0")

    // Unit testing
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
