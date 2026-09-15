pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "PUL"
include(":app")

// Shared with PUL Device — see Android/PULLink/build.gradle.kts.
include(":link")
project(":link").projectDir = file("../PULLink")
