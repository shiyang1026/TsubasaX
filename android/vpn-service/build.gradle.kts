import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.library)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.serialization)
}

val coreAarCandidates =
    listOf(
        rootProject.file("../core/dist/libtsubasax.aar"),
        rootProject.file("libs/libtsubasax.aar"),
    )
val resolvedCoreAar = coreAarCandidates.firstOrNull { it.isFile }
if (resolvedCoreAar == null) {
    logger.lifecycle(
        "[tsubasax] libtsubasax.aar not found in ../core/dist/ or android/libs/; " +
            "configuring :vpn-service without native AAR.",
    )
} else {
    logger.lifecycle("[tsubasax] Linking :vpn-service with ${resolvedCoreAar.absolutePath}")
}

android {
    namespace = "io.github.shiyang1026.tsubasax.vpn"
    compileSdk = 36

    defaultConfig {
        minSdk = 26
        buildConfigField("boolean", "HAS_CORE_AAR", (resolvedCoreAar != null).toString())
        consumerProguardFiles("proguard-rules.pro")
    }

    buildFeatures {
        aidl = true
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
    api(project(":core-model"))
    implementation(project(":core-data"))
    implementation(libs.androidx.core.ktx)
    implementation(libs.kotlinx.coroutines.core)
    implementation(libs.kotlinx.coroutines.android)
    if (resolvedCoreAar != null) {
        compileOnly(files(resolvedCoreAar))
    }

    testImplementation(libs.junit)
    testImplementation(libs.kotlinx.coroutines.test)
}
