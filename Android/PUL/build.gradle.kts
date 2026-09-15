// Root build file. Plugin versions are declared here and applied per-module.
// Kept identical to Android/PULDevice so the shared :link module builds the
// same way from either project.
plugins {
    id("com.android.application") version "8.7.3" apply false
    id("com.android.library") version "8.7.3" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
}
