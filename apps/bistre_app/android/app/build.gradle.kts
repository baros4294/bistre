import java.io.File
import java.util.Properties
import org.gradle.api.provider.Provider
import org.gradle.api.tasks.InputDirectory
import org.gradle.api.tasks.PathSensitive
import org.gradle.api.tasks.PathSensitivity
import org.gradle.process.CommandLineArgumentProvider

plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

class RobolectricSdkDirArgumentProvider(
    @get:InputDirectory
    @get:PathSensitive(PathSensitivity.RELATIVE)
    val sdkDir: Provider<File>,
) : CommandLineArgumentProvider {
    override fun asArguments(): Iterable<String> =
        listOf("-Drobolectric.dependency.dir=${sdkDir.get().absolutePath}")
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
val envKeystorePath = providers.environmentVariable("ANDROID_KEYSTORE_PATH").orNull
    ?: keystoreProps.getProperty("storeFile")
val hasReleaseSigning = !envKeystorePath.isNullOrBlank() && file(envKeystorePath).isFile
// C1: on CI a release build never silently falls back to the debug key. Only a job that
// explicitly builds a debug-signed intermediate (re-signed later by the release signing job,
// or the unshipped CI check build) sets BISTRE_ALLOW_DEBUG_SIGNING=1.
val onCi = providers.environmentVariable("CI").orNull == "true"
val debugSigningAllowed = providers.environmentVariable("BISTRE_ALLOW_DEBUG_SIGNING").orNull == "1"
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
                "META-INF/DEPENDENCIES",
                "META-INF/CHANGES",
                "META-INF/README*",
                "META-INF/LICENSE*",
                "META-INF/NOTICE*",
                "DebugProbesKt.bin",
                "kotlin-tooling-metadata.json",
                "**/*.kotlin_builtins",
                "**/*.kotlin_metadata",
            )
        }
    }

    dependenciesInfo {
        // Omit encrypted Google Play dependency metadata block from direct-distribution APKs.
        includeInApk = false
        includeInBundle = false
    }

    buildFeatures {
        resValues = true
        buildConfig = false
        aidl = false
        shaders = false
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
            val robolectricSdkDirArg = RobolectricSdkDirArgumentProvider(
                stageRobolectricSdks.map { it.destinationDir },
            )
            all {
                it.maxParallelForks = 2
                it.jvmArgumentProviders.add(robolectricSdkDirArg)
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
                storePassword = providers.environmentVariable("ANDROID_KEYSTORE_PASSWORD").orNull
                    ?: keystoreProps.getProperty("storePassword")
                keyAlias = providers.environmentVariable("ANDROID_KEY_ALIAS").orNull
                    ?: keystoreProps.getProperty("keyAlias")
                keyPassword = providers.environmentVariable("ANDROID_KEY_PASSWORD").orNull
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
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.robolectric:robolectric:4.14.1")
    testImplementation("androidx.test:core:1.6.1")
}

flutter {
    source = "../.."
}

// Strip unused Material fragment shaders and unreferenced NOTICES.Z (repo retains THIRD_PARTY_NOTICES.md).
// Flutter's copyFlutterAssetsRelease runs after mergeReleaseAssets and writes into its own intermediates dir.
tasks.matching { it.name == "copyFlutterAssetsRelease" }.configureEach {
    val flutterAssetsDir = layout.buildDirectory.dir(
        "intermediates/assets/release/copyFlutterAssetsRelease/flutter_assets",
    )
    doLast {
        val dir = flutterAssetsDir.get().asFile
        dir.resolve("NOTICES.Z").delete()
        val shaderDir = dir.resolve("shaders")
        listOf("ink_sparkle.frag", "stretch_effect.frag").forEach { name ->
            shaderDir.resolve(name).delete()
        }
    }
}
