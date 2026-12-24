allprojects {
    buildscript {
        repositories {
            google {
                content {
                    excludeGroup("io.flutter")
                    excludeGroup("org.rustls")
                }
            }
            maven {
                name = "GoogleMavenCentralMirror"
                url = uri("https://maven-central.storage-download.googleapis.com/maven2")
                content {
                    excludeGroup("io.flutter")
                    excludeGroup("org.rustls")
                }
            }
        }
    }
    repositories {
        google {
            content {
                excludeGroup("io.flutter")
                excludeGroup("org.rustls")
            }
        }
        maven {
            name = "GoogleMavenCentralRobolectric"
            url = uri("https://maven-central.storage-download.googleapis.com/maven2")
            content {
                includeModule("org.robolectric", "android-all-instrumented")
            }
        }
        maven {
            name = "GoogleMavenCentralMirror"
            url = uri("https://maven-central.storage-download.googleapis.com/maven2")
            content {
                excludeGroup("io.flutter")
                excludeGroup("org.rustls")
            }
        }
        mavenCentral {
            content {
                excludeGroup("io.flutter")
                excludeGroup("org.rustls")
            }
        }
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

val pinnedNdkVersion =
    Regex("""ndkVersion\s*=\s*"([^"]+)"""")
        .find(file("app/build.gradle.kts").readText())
        ?.groupValues
        ?.get(1)
        ?: error("ndkVersion not found in app/build.gradle.kts")

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
    // Prevent Flutter library plugins from downloading a second NDK during Gradle builds.
    afterEvaluate {
        if (plugins.hasPlugin("com.android.library")) {
            extensions.findByName("android")?.let { ext ->
                val setter = ext.javaClass.methods.firstOrNull {
                    it.name == "setNdkVersion" && it.parameterCount == 1
                }
                setter?.invoke(ext, pinnedNdkVersion)
            }
        }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
