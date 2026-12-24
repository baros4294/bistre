import org.gradle.api.artifacts.dsl.RepositoryHandler
import org.gradle.api.artifacts.repositories.MavenArtifactRepository
import org.gradle.api.initialization.resolve.RepositoriesMode

val googleMavenCentralMirrorUrl = "https://maven-central.storage-download.googleapis.com/maven2"

fun RepositoryHandler.prependGoogleMavenCentralMirror(excludePluginMarkers: Boolean = false) {
    if (any { it is MavenArtifactRepository && it.name == "GoogleMavenCentralMirror" }) {
        return
    }
    val mirror = maven {
        name = "GoogleMavenCentralMirror"
        url = uri(googleMavenCentralMirrorUrl)
        content {
            excludeGroup("io.flutter")
            excludeGroup("org.rustls")
            if (excludePluginMarkers) {
                excludeModuleByRegex(".*", ".*\\.gradle\\.plugin")
            }
        }
    }
    remove(mirror)
    addFirst(mirror)
}

beforeSettings {
    pluginManagement {
        repositories {
            if (gradle.parent != null) {
                // Included builds (such as Flutter's :gradle) do not declare pluginManagement
                // repositories and resolve *.gradle.plugin markers from gradlePluginPortal()
                // (whose POM checksums are pinned in verification-metadata.xml), while their
                // transitive Maven Central dependencies must resolve from the GCS mirror first.
                prependGoogleMavenCentralMirror(excludePluginMarkers = true)
                gradlePluginPortal()
                google()
                mavenCentral()
            } else {
                prependGoogleMavenCentralMirror()
            }
        }
    }
    dependencyResolutionManagement {
        repositories {
            prependGoogleMavenCentralMirror()
        }
    }
}

var failOnProjectRepos = false

settingsEvaluated {
    failOnProjectRepos =
        dependencyResolutionManagement.repositoriesMode.get() == RepositoriesMode.FAIL_ON_PROJECT_REPOS
}

allprojects {
    buildscript.repositories.prependGoogleMavenCentralMirror(excludePluginMarkers = gradle.parent != null)
    if (!failOnProjectRepos) {
        repositories.prependGoogleMavenCentralMirror()
    }
}
