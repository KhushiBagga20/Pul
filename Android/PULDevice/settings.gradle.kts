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

rootProject.name = "PULDevice"
include(":app")

// Shared with PUL — see Android/PULLink/build.gradle.kts.
include(":link")
project(":link").projectDir = file("../PULLink")
