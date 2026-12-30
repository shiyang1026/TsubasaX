import com.android.build.api.variant.FilterConfiguration
import org.gradle.api.DefaultTask
import org.gradle.api.file.ConfigurableFileCollection
import org.gradle.api.file.DirectoryProperty
import org.gradle.api.file.FileSystemOperations
import org.gradle.api.tasks.InputFiles
import org.gradle.api.tasks.OutputDirectory
import org.gradle.api.tasks.PathSensitive
import org.gradle.api.tasks.PathSensitivity
import org.gradle.api.tasks.TaskAction
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import javax.inject.Inject

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.compose)
}

abstract class StageLicenseNoticeAssetsTask : DefaultTask() {
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val noticeFiles: ConfigurableFileCollection

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @get:Inject
    abstract val fs: FileSystemOperations

    @TaskAction
    fun stage() {
        val targetDir = outputDir.get().asFile
        fs.sync {
            into(targetDir)
            from(noticeFiles) {
                into("licenses")
            }
        }
    }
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

val releaseVersionName =
    providers
        .gradleProperty("tsubasaxVersionName")
        .orElse(providers.environmentVariable("TSUBASAX_VERSION_NAME"))
        .orElse("1.0.0")
        .get()
val releaseVersionCodeBase =
    providers
        .gradleProperty("tsubasaxVersionCode")
        .orElse(providers.environmentVariable("TSUBASAX_VERSION_CODE"))
        .orNull
        ?.toIntOrNull()
        ?.takeIf { it > 0 }
        ?: 1000099
val enableAbiSplits =
    providers
        .gradleProperty("tsubasaxEnableAbiSplits")
        .orElse(providers.environmentVariable("TSUBASAX_ENABLE_ABI_SPLITS"))
        .orElse("false")
        .get()
        .equals("true", ignoreCase = true)
val requireReleaseSigning =
    providers
        .gradleProperty("tsubasaxRequireReleaseSigning")
        .orElse(providers.environmentVariable("TSUBASAX_REQUIRE_RELEASE_SIGNING"))
        .orElse("false")
        .get()
        .equals("true", ignoreCase = true)
val withoutTsubasa =
    providers
        .gradleProperty("tsubasaxWithoutTsubasa")
        .orElse(providers.environmentVariable("TSUBASAX_WITHOUT_TSUBASA"))
        .orElse("false")
        .get()
        .equals("true", ignoreCase = true)

val androidAbis =
    providers
        .gradleProperty("tsubasaxAndroidAbis")
        .orElse(providers.environmentVariable("TSUBASAX_ANDROID_ABIS"))
        .orElse("arm64-v8a,armeabi-v7a,x86_64")
        .get()
        .split(",")
        .map { it.trim() }
        .filter { it.isNotEmpty() }

val abiVersionCodeOffsets =
    mapOf(
        "armeabi-v7a" to 1,
        "arm64-v8a" to 2,
        "x86_64" to 3,
    )

val repoRootDir = rootProject.projectDir.parentFile
val resolvedNoticeFiles =
    if (!withoutTsubasa && repoRootDir != null) {
        listOf("LICENSE", "NOTICE", "LICENSE-TSUBASA.txt", "NOTICE.txt")
            .map { repoRootDir.resolve(it) }
            .filter { it.isFile }
    } else {
        emptyList()
    }

android {
    namespace = "io.github.shiyang1026.tsubasax"
    compileSdk = 36

    defaultConfig {
        applicationId = "io.github.shiyang1026.tsubasax"
        minSdk = 26
        targetSdk = 36
        versionCode = releaseVersionCodeBase
        versionName = releaseVersionName
    }

    splits {
        abi {
            isEnable = enableAbiSplits
            reset()
            include(*androidAbis.toTypedArray())
            isUniversalApk = false
        }
    }

    signingConfigs {
        val keystorePath = providers.environmentVariable("TSUBASAX_KEYSTORE_PATH").orNull
        val keystorePassword = providers.environmentVariable("TSUBASAX_KEYSTORE_PASSWORD").orNull
        val keyAliasValue = providers.environmentVariable("TSUBASAX_KEY_ALIAS").orNull
        val keyPasswordValue = providers.environmentVariable("TSUBASAX_KEY_PASSWORD").orNull
        val hasKeystoreFile = !keystorePath.isNullOrBlank() && file(keystorePath).isFile
        val hasAllCreds =
            !keystorePassword.isNullOrBlank() &&
                !keyAliasValue.isNullOrBlank() &&
                !keyPasswordValue.isNullOrBlank()
        if (hasKeystoreFile && hasAllCreds) {
            create("release") {
                storeFile = file(keystorePath!!)
                storePassword = keystorePassword
                keyAlias = keyAliasValue
                keyPassword = keyPasswordValue
                enableV1Signing = false
                enableV2Signing = true
                enableV3Signing = true
            }
        } else if (requireReleaseSigning) {
            throw GradleException(
                "Release signing is required (TSUBASAX_REQUIRE_RELEASE_SIGNING=true) " +
                    "but signing keystore file or credentials are missing.",
            )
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

androidComponents {
    onVariants { variant ->
        val capName = variant.name.replaceFirstChar { it.uppercaseChar() }
        val stageTask =
            tasks.register<StageLicenseNoticeAssetsTask>("stage${capName}LicenseNoticeAssets") {
                noticeFiles.from(resolvedNoticeFiles)
            }
        variant.sources.assets?.addGeneratedSourceDirectory(
            stageTask,
            StageLicenseNoticeAssetsTask::outputDir,
        )
        if (enableAbiSplits) {
            variant.outputs.forEach { output ->
                val abiName =
                    output.filters
                        .find { it.filterType == FilterConfiguration.FilterType.ABI }
                        ?.identifier
                val abiOffset = abiVersionCodeOffsets[abiName] ?: 0
                output.versionCode.set(releaseVersionCodeBase * 10 + abiOffset)
            }
        }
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
