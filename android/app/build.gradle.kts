import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
}

val coreAarCandidates =
    listOf(
        rootProject.file("../core/dist/libtsubasax.aar"),
        rootProject.file("libs/libtsubasax.aar"),
    )
val resolvedCoreAar = coreAarCandidates.firstOrNull { it.isFile }
if (resolvedCoreAar != null) {
    logger.lifecycle("[tsubasax] Bundling :app with ${resolvedCoreAar.absolutePath}")
}

android {
    namespace = "io.github.shiyang1026.tsubasax"
    compileSdk = 36

    defaultConfig {
        applicationId = "io.github.shiyang1026.tsubasax"
        minSdk = 26
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0"
    }

    signingConfigs {
        val keystorePath = providers.environmentVariable("TSUBASAX_KEYSTORE_PATH").orNull
        if (!keystorePath.isNullOrBlank() && file(keystorePath).isFile) {
            create("release") {
                storeFile = file(keystorePath)
                storePassword = providers.environmentVariable("TSUBASAX_KEYSTORE_PASSWORD").orNull
                keyAlias = providers.environmentVariable("TSUBASAX_KEY_ALIAS").orNull
                keyPassword = providers.environmentVariable("TSUBASAX_KEY_PASSWORD").orNull
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            signingConfig =
                signingConfigs.findByName("release")
                    ?: signingConfigs.getByName("debug")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    implementation(project(":core-model"))
    implementation(project(":core-data"))
    implementation(project(":vpn-service"))
    if (resolvedCoreAar != null) {
        implementation(files(resolvedCoreAar))
    }

    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.navigation.compose)

    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.graphics)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.material3.window.size)
    implementation(libs.androidx.compose.material.icons.core)
    implementation(libs.androidx.compose.material.icons.extended)
    debugImplementation(libs.androidx.compose.ui.tooling)

    implementation(libs.camerax.core)
    implementation(libs.camerax.camera2)
    implementation(libs.camerax.lifecycle)
    implementation(libs.camerax.view)
    implementation(libs.zxing.core)
    implementation(libs.okhttp)

    testImplementation(libs.junit)
    testImplementation(libs.kotlinx.coroutines.test)
}
