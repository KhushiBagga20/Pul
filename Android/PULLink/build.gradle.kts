// PUL Link — the phone half of "open the app, the Mac follows".
//
// A library module shared by the PUL and PUL Device apps. It lives outside
// both Gradle projects and each includes it by path (see their
// settings.gradle.kts), so the two apps stay separate projects and separate
// APKs while the protocol has exactly one implementation.
plugins {
    id("com.android.library")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.khushi.pul.link"
    compileSdk = 35

    defaultConfig {
        minSdk = 24
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }
}

// No dependencies, like the apps that use it: a socket, NsdManager and
// org.json, all of which ship with Android.
dependencies { }
