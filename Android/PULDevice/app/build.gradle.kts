plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.khushi.puldevice"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.khushi.puldevice"

        // API 24 covers the vibration-amplitude split (O) and the
        // VibratorManager split (S) with runtime checks in Haptics.kt,
        // and is comfortably below the Galaxy S24's Android 16.
        minSdk = 24
        targetSdk = 35
        versionCode = 1
        versionName = "0.1"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }
}

// No third-party dependencies. The app is a socket, a canvas and three
// system services — androidx would be weight with nothing to carry. :link is
// this repo's own PUL Link client, shared with the PUL app.
dependencies {
    implementation(project(":link"))
}
