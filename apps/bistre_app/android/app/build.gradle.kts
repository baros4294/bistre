import org.gradle.api.file.RegularFileProperty
import org.gradle.api.provider.ValueSource
import org.gradle.api.provider.ValueSourceParameters
import java.util.Properties

plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

abstract class RustlsPlatformVerifierVersion : ValueSource<String, RustlsPlatformVerifierVersion.Params> {
    interface Params : ValueSourceParameters {
        val lockFile: RegularFileProperty
    }

    override fun obtain(): String {
        val lines = parameters.lockFile.get().asFile.readLines()
        val idx = lines.indexOfFirst { it.trim() == "name = \"rustls-platform-verifier-android\"" }
        val version = if (idx < 0) {
            null
        } else {
            lines.drop(idx + 1)
                .firstOrNull { it.trimStart().startsWith("version = ") }
                ?.substringAfter('"', "")
                ?.substringBefore('"', "")
                ?.takeIf { it.isNotEmpty() }
        }
        return version ?: error("rustls-platform-verifier-android not found in Cargo.lock")
    }
}

val rustlsPlatformVerifierVersion = providers.of(RustlsPlatformVerifierVersion::class) {
    parameters.lockFile.set(layout.projectDirectory.file("../../../../Cargo.lock"))
}

repositories {
    maven {
        url = uri("https://github.com/rustls/rustls-platform-verifier/raw/maven-archive/android-release-support/maven/")
    }
}

val robolectricSdkVersions = listOf(
    "14-robolectric-10818077-i7",
    "15-robolectric-12650502-i7",
)
val robolectricSdkConfigurations = robolectricSdkVersions.mapIndexed { index, sdkVersion ->
    configurations.create("robolectricSdk$index") {
        isCanBeConsumed = false
        isCanBeResolved = true
        isTransitive = false
        dependencies.add(project.dependencies.create("org.robolectric:android-all-instrumented:$sdkVersion"))
    }
}

val robolectricSdkDir = layout.buildDirectory.dir("robolectric-sdks")
val stageRobolectricSdks by tasks.registering(Sync::class) {
    robolectricSdkConfigurations.forEach { from(it) }
    into(robolectricSdkDir)
}

configurations.configureEach {
    val isTestConfig = name.startsWith("test") ||
        name.contains("UnitTest") ||
        name.contains("AndroidTest")
    resolutionStrategy.eachDependency {
        if (requested.group == "org.rustls" && requested.name == "rustls-platform-verifier") {
            useVersion(rustlsPlatformVerifierVersion.get())
            because("Android TLS verifier AAR must match rustls-platform-verifier-android in Cargo.lock")
        }
        if (isTestConfig && requested.group == "org.ow2.asm") {
            useVersion("9.9")
            because("Support JDK 25 bytecode in Robolectric JVM unit tests")
        }
    }
}

val keystoreProps = Properties().apply {
    val propsFile = rootProject.file("key.properties")
    if (propsFile.isFile) {
        propsFile.inputStream().use { load(it) }
    }
}
val envKeystorePath = System.getenv("ANDROID_KEYSTORE_PATH")
    ?: keystoreProps.getProperty("storeFile")
val hasReleaseSigning = !envKeystorePath.isNullOrBlank() && file(envKeystorePath).isFile
// C1: on CI a release build never silently falls back to the debug key. Only a job that
// explicitly builds a debug-signed intermediate (re-signed later by the release signing job,
// or the unshipped CI check build) sets BISTRE_ALLOW_DEBUG_SIGNING=1.
val onCi = System.getenv("CI") == "true"
val debugSigningAllowed = System.getenv("BISTRE_ALLOW_DEBUG_SIGNING") == "1"
if (onCi && !hasReleaseSigning && !debugSigningAllowed) {
    throw GradleException(
        "Release signing keystore missing on CI (set ANDROID_KEYSTORE_PATH, or BISTRE_ALLOW_DEBUG_SIGNING=1 for an unshipped build)",
    )
}

val requestedPlatforms = providers.gradleProperty("target-platform").orNull.orEmpty()
    .split(",")
    .map { it.trim() }
    .filter { it.isNotEmpty() }
val isEmulatorX64Build = requestedPlatforms == listOf("android-x64")

android {
    namespace = "dev.bistre.bistre_app"
    compileSdk = 36
    ndkVersion = "30.0.16248370"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.bistre.app"
        minSdk = 29
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        ndk {
            abiFilters += if (isEmulatorX64Build) listOf("x86_64") else listOf("arm64-v8a")
            debugSymbolLevel = "NONE"
        }
        resourceConfigurations += listOf("en", "vi", "ar")
        resValue("string", "bistre_distribution_channel", "direct")
    }

    packaging {
        jniLibs {
            // Required for Android 15+ 16 KB uncompressed native library alignment (ADR-0002).
            useLegacyPackaging = false
            // Drop unused ABI shims from transitive plugins (such as libdartjni.so).
            excludes += if (isEmulatorX64Build) {
                listOf("lib/armeabi-v7a/**", "lib/x86/**", "lib/arm64-v8a/**")
            } else {
                listOf("lib/armeabi-v7a/**", "lib/x86/**", "lib/x86_64/**")
            }
        }
        resources {
            excludes += listOf(
                "META-INF/androidx/**",
                "META-INF/*.version",
                "META-INF/*.kotlin_module",
                "META-INF/com.android.tools/**",
                "META-INF/LICENSE*",
                "META-INF/NOTICE*",
                "DebugProbesKt.bin",
                "kotlin-tooling-metadata.json",
            )
        }
    }

    buildFeatures {
        resValues = true
    }

    testOptions {
        unitTests {
            isIncludeAndroidResources = true
            isReturnDefaultValues = true
            val robolectricOffline =
                providers.gradleProperty("robolectric.offline")
                    .orElse(providers.systemProperty("robolectric.offline"))
                    .orElse("true")
                    .get()
            val robolectricRepoUrl =
                providers.gradleProperty("robolectric.dependency.repo.url")
                    .orElse(providers.systemProperty("robolectric.dependency.repo.url"))
                    .orNull
            all {
                it.dependsOn(stageRobolectricSdks)
                it.systemProperty(
                    "robolectric.dependency.dir",
                    robolectricSdkDir.get().asFile.absolutePath,
                )
                it.systemProperty("robolectric.offline", robolectricOffline)
                if (!robolectricRepoUrl.isNullOrBlank()) {
                    it.systemProperty("robolectric.dependency.repo.url", robolectricRepoUrl)
                }
            }
        }
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = file(envKeystorePath!!)
                storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
                    ?: keystoreProps.getProperty("storePassword")
                keyAlias = System.getenv("ANDROID_KEY_ALIAS")
                    ?: keystoreProps.getProperty("keyAlias")
                keyPassword = System.getenv("ANDROID_KEY_PASSWORD")
                    ?: keystoreProps.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        debug {
            // Isolate debug installs side-by-side from the installed production app.
            applicationIdSuffix = ".dev"
        }
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            // Uses the provisioned release keystore when available (local key.properties); otherwise
            // the debug key, which CI allows only for builds that are never shipped as-is (above).
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    implementation("androidx.profileinstaller:profileinstaller:1.4.0")
    implementation("androidx.work:work-runtime-ktx:2.12.0")
    implementation("org.rustls:rustls-platform-verifier")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.14.1")
    testImplementation("androidx.test:core:1.6.1")
    testImplementation("androidx.work:work-testing:2.12.0")
}

flutter {
    source = "../.."
}
