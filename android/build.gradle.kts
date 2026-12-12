val useCiMavenMirror = System.getenv("GITHUB_ACTIONS") == "true"
val ciMavenMirrorUrl = "https://maven-central.storage-download.googleapis.com/maven2/"

allprojects {
    repositories {
        if (useCiMavenMirror) {
            maven {
                name = "GoogleMavenCentralMirror"
                url = uri(ciMavenMirrorUrl)
            }
        }
        google()
        mavenCentral()
    }
    if (useCiMavenMirror) {
        repositories.all {
            if (this is org.gradle.api.artifacts.repositories.MavenArtifactRepository) {
                val urlStr = url.toString()
                if (urlStr.startsWith("https://repo.maven.apache.org/maven2") ||
                    urlStr.startsWith("https://repo1.maven.org/maven2")
                ) {
                    setUrl(ciMavenMirrorUrl)
                }
            }
        }
        buildscript.repositories.all {
            if (this is org.gradle.api.artifacts.repositories.MavenArtifactRepository) {
                val urlStr = url.toString()
                if (urlStr.startsWith("https://repo.maven.apache.org/maven2") ||
                    urlStr.startsWith("https://repo1.maven.org/maven2")
                ) {
                    setUrl(ciMavenMirrorUrl)
                }
            }
        }
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
