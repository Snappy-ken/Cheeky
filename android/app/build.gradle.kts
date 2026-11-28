plugins {
    id("com.android.application")
}

android {
    namespace = "com.wifidashboard.app"
    compileSdk {
        version = release(36)
    }

    defaultConfig {
        applicationId = "com.wifidashboard.app"
        minSdk = 26 // Android 8.0 and newer
        targetSdk = 36
        versionCode = 1
        versionName = "1.0"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
}

// No libraries: the app is one screen built from Android's own WebView.
