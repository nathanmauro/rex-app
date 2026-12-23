import java.util.Properties
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

// Host URLs are personal, so they live in the gitignored local.properties (keys documented in
// local.properties.example). Without them the defaults are blank and the app asks for a URL.
val localProperties =
    Properties().apply {
        val file = rootProject.file("local.properties")

        if (file.isFile) {
            file.inputStream().use { load(it) }
        }
    }

fun localStringField(key: String): String {
    val value = localProperties.getProperty(key, "").trim()
    val escaped = value.replace("\\", "\\\\").replace("\"", "\\\"")

    return "\"$escaped\""
}

android {
    namespace = "dev.nathan.rex"
    compileSdk = 36

    defaultConfig {
        applicationId = "dev.nathan.rex"
        minSdk = 29
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        buildConfigField("String", "DEFAULT_BRIDGE_URL", localStringField("rex.bridgeUrl"))
        buildConfigField("String", "DEFAULT_DIRECT_REX_URL", localStringField("rex.directRexUrl"))
        buildConfigField("String", "DEFAULT_BOSUN_URL", localStringField("rex.bosunUrl"))
        buildConfigField("String", "DEFAULT_SESSION_CWD", localStringField("rex.sessionCwd"))
    }

    buildTypes {
        debug {
            isMinifyEnabled = false
        }
        release {
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
        // The benchmark/daily-driver build: R8-minified, resource-shrunk, arm64-only, signed with
        // the debug key so it sideloads straight over adb. Debug Compose is materially slower
        // and must not be what we measure.
        create("perf") {
            initWith(getByName("release"))
            isMinifyEnabled = true
            isShrinkResources = true
            isDebuggable = false
            signingConfig = signingConfigs.getByName("debug")
            matchingFallbacks += listOf("release")
            ndk { abiFilters += "arm64-v8a" }
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    sourceSets {
        getByName("main") {
            // Bundle shared golden demo fixtures directly without duplicating or modifying shared/.
            assets.srcDirs("src/main/assets", rootProject.file("../shared/fixtures"))
        }
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
    }

    compileOptions {
        // Temurin JDK 17 avoids Oracle GraalVM 21 jlink failure on jdk.internal.vm.ci (see
        // build.sh).
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    packaging {
        resources {
            excludes += "/META-INF/{AL2.0,LGPL2.1}"
        }
    }
}

kotlin {
    jvmToolchain(17)
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2025.05.00")
    implementation(composeBom)
    androidTestImplementation(composeBom)

    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")

    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    // Core icons only; everything else is a lightweight vector in RexIcons.kt.
    implementation("androidx.compose.material:material-icons-core")
    implementation("androidx.profileinstaller:profileinstaller:1.4.0")

    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.8.1")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    // Bosun LiveKit v2 real-time full-duplex audio stack (matches bosun/android).
    implementation("io.livekit:livekit-android:2.31.0")

    // Prototype: hold-to-dictate on the phone's Gemini model, with a proofreading pass. Both are
    // beta and pull in Google Play services; see voice/GeminiDictation.kt.
    implementation("com.google.mlkit:genai-speech-recognition:1.0.0-beta1")
    implementation("com.google.mlkit:genai-proofreading:1.0.0-beta1")

    debugImplementation("androidx.compose.ui:ui-tooling")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.9.0")

    // Device tests; only voice/GeminiDictation needs a real phone so far.
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("androidx.test:runner:1.6.2")

    // Gemini Nano's prompt API, probed as a tidy-up pass by GeminiDictationDeviceTest.
    androidTestImplementation("com.google.mlkit:genai-prompt:1.0.0")
}
