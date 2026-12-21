import java.util.Properties
import java.net.URI
import java.util.zip.ZipInputStream

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

// The legacy configuration is for local debug builds only. Never fall back to
// the previous install's credential for an APK distributed through Play.
val isolatedTest = providers.environmentVariable("MIRAGE_ISOLATED_TEST_ONLY").orNull == "true"
val debugMapsKey = if (isolatedTest) "" else run {
    val props = Properties()
    val f = rootProject.file("local.properties")
    if (f.exists()) f.inputStream().use { props.load(it) }
    props.getProperty("MAPS_API_KEY") ?: System.getenv("MAPS_API_KEY") ?: ""
}

val playMapsKey = if (isolatedTest) "" else
    providers.environmentVariable("MIRAGE_PLAY_MAPS_API_KEY").orNull.orEmpty()

// An offline validation bundle has empty credentials and must stay on its runner.
val validatePlayMaps by tasks.registering {
    doLast {
        if (!isolatedTest) {
            require(playMapsKey.matches(Regex("AIza[A-Za-z0-9_-]{35}"))) {
                "Set the dedicated, restricted MIRAGE_PLAY_MAPS_API_KEY for Play releases."
            }
            require(playMapsKey != debugMapsKey) {
                "The Play and legacy debug Maps keys must be separate."
            }
        }
    }
}
tasks.matching { it.name == "preReleaseBuild" }.configureEach { dependsOn(validatePlayMaps) }

// A deliberate developer-only experiment. Normal APKs use bundled dictation/manual editing.
val experimentalLanguageModel = providers.gradleProperty("experimentalLanguageModel")
    .map { it == "true" }.getOrElse(false)

// Enabled only for an explicitly configured Play test build. Never default to live sales.
val playCheckout = providers.gradleProperty("playCheckout").orNull == "true"
if (playCheckout) {
    require(System.getenv("MIRAGE_API_BASE")?.startsWith("https://") == true) {
        "The Play test build needs an HTTPS Mirage gateway"
    }
}

android {
    namespace = "com.mirage.spike"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.erikaai.mirage"
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
        minSdk = 26
        targetSdk = 36
        versionCode = 49
        versionName = "0.20.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        buildConfigField("boolean", "PLAY_CHECKOUT", playCheckout.toString())
        buildConfigField("boolean", "EXPERIMENTAL_LANGUAGE_MODEL", experimentalLanguageModel.toString())
        // Optional: Mirage's own API gateway (holds the Google key server-side, meters credits).
        buildConfigField("String", "MIRAGE_API_BASE", "\"${System.getenv("MIRAGE_API_BASE") ?: ""}\"")
    }

    // Android tooling may choose a different default user directory on CI.
    // Bind signing explicitly to the key restored and pinned by the workflow.
    if (System.getenv("GITHUB_ACTIONS") == "true" && System.getenv("MIRAGE_ISOLATED_TEST_ONLY") != "true") {
        signingConfigs.getByName("debug") {
            storeFile = file(System.getenv("HOME") + "/.android/debug.keystore")
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }

    buildTypes {
        debug {
            manifestPlaceholders["MAPS_API_KEY"] = debugMapsKey
            buildConfigField("String", "MAPS_API_KEY", "\"$debugMapsKey\"")
        }
        release {
            manifestPlaceholders["MAPS_API_KEY"] = playMapsKey
            buildConfigField("String", "MAPS_API_KEY", "\"$playMapsKey\"")
            isMinifyEnabled = false
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
        unitTests.all {
            it.useJUnit {
                if (!experimentalLanguageModel) {
                    excludeCategories("com.mirage.spike.ExperimentalLanguageModelTests")
                } else {
                    includeCategories("com.mirage.spike.ExperimentalLanguageModelTests")
                }
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

dependencies {
    implementation("com.android.billingclient:billing:8.3.0")
    // Pinned mobile runtime. Both arm64-v8a and x86_64 are supplied by this AAR.
    implementation("com.google.ai.edge.litertlm:litertlm-android:0.18.0")
    implementation("net.java.dev.jna:jna:5.18.1@aar")
    implementation("com.alphacephei:vosk-android:0.3.75@aar")
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.activity:activity-compose:1.9.2")
    implementation(platform("androidx.compose:compose-bom:2024.09.02"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.5")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.5")
    implementation("androidx.navigation:navigation-compose:2.8.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")

    // Location + maps
    implementation("com.google.android.gms:play-services-location:21.3.0")
    implementation("com.google.android.gms:play-services-maps:19.0.0")
    implementation("com.google.maps.android:maps-compose:6.1.0")

    // Networking for Directions / Places REST
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    // JVM unit tests: engine models and the ViewModel state machine (run in CI before release)
    testImplementation("junit:junit:4.13.2")
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    androidTestImplementation(platform("androidx.compose:compose-bom:2024.09.02"))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("androidx.test.uiautomator:uiautomator:2.3.0")
    debugImplementation("androidx.compose.ui:ui-test-manifest")
    // Unit tests run against a stub android.jar whose org.json returns nothing; use the real one.
    testImplementation("org.json:json:20240303")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
}

// Versioned upstream model, packaged into the APK. No first-run model download.
val voiceAssets = layout.buildDirectory.dir("generated/voiceAssets")
val prepareVoiceModel by tasks.registering {
    outputs.dir(voiceAssets)
    inputs.property("modelVersion", "vosk-model-small-en-us-0.15")
    doLast {
        val root = voiceAssets.get().asFile
        val model = root.resolve("model-en-us")
        if (model.resolve("am/final.mdl").exists() && model.resolve("uuid").exists()) return@doLast
        val archive = layout.buildDirectory.file("vosk-model-small-en-us-0.15.zip").get().asFile
        archive.parentFile.mkdirs()
        val connection = URI("https://alphacephei.com/vosk/models/vosk-model-small-en-us-0.15.zip").toURL().openConnection()
        connection.connectTimeout = 30000
        connection.readTimeout = 120000
        connection.getInputStream().use { input -> archive.outputStream().use { input.copyTo(it) } }
        model.deleteRecursively()
        model.mkdirs()
        ZipInputStream(archive.inputStream()).use { zip ->
            var entry = zip.nextEntry
            while (entry != null) {
                val name = entry.name.removePrefix("vosk-model-small-en-us-0.15/")
                val target = model.resolve(name).canonicalFile
                require(target.toPath().startsWith(model.canonicalFile.toPath())) { "Invalid model archive entry" }
                if (entry.isDirectory) target.mkdirs() else {
                    target.parentFile.mkdirs()
                    target.outputStream().use { zip.copyTo(it) }
                }
                zip.closeEntry()
                entry = zip.nextEntry
            }
        }
        require(model.resolve("am/final.mdl").exists()) { "Voice model archive is incomplete" }
        model.resolve("uuid").writeText("mirage-vosk-en-us-0.15-v1")
    }
}
android.sourceSets.getByName("main").assets.srcDir(voiceAssets)

// Keep the in-app policy and the web copy byte-for-byte identical.
val privacyAssets = layout.buildDirectory.dir("generated/privacyAssets")
val preparePrivacyPolicy by tasks.registering(Copy::class) {
    from(rootProject.file("../play/privacy.html"))
    into(privacyAssets)
    rename { "mirage_privacy.html" }
}
android.sourceSets.getByName("main").assets.srcDir(privacyAssets)
tasks.configureEach {
    // Modern AGP resolves asset paths for both the merge and lint model tasks.
    if ((name.startsWith("merge") && name.endsWith("Assets")) || name.contains("lint", ignoreCase = true)) {
        dependsOn(prepareVoiceModel, preparePrivacyPolicy)
    }
}
