import com.diffplug.spotless.LineEnding
import io.gitlab.arturbosch.detekt.Detekt
import io.gitlab.arturbosch.detekt.extensions.DetektExtension

plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.android.library) apply false
    alias(libs.plugins.kotlin.android) apply false
    alias(libs.plugins.kotlin.jvm) apply false
    alias(libs.plugins.kotlin.compose) apply false
    alias(libs.plugins.kotlin.serialization) apply false
    alias(libs.plugins.spotless)
    alias(libs.plugins.detekt) apply false
}

val ktlintVersion = libs.versions.ktlint.get()
val rootEditorConfig = rootProject.file("../.editorconfig")
val detektConfigFile = rootProject.file("config/detekt/detekt.yml")

spotless {
    lineEndings = LineEnding.UNIX

    kotlin {
        target("**/src/**/*.kt")
        targetExclude("**/build/**/*.kt")
        val ktlintStep = ktlint(ktlintVersion)
        if (rootEditorConfig.isFile) {
            ktlintStep.setEditorConfigPath(rootEditorConfig)
        } else {
            ktlintStep.editorConfigOverride(
                mapOf(
                    "max_line_length" to "120",
                    "ktlint_function_naming_ignore_when_annotated_with" to "Composable",
                ),
            )
        }
    }
    kotlinGradle {
        target("*.gradle.kts", "*/build.gradle.kts")
        targetExclude("**/build/**/*.gradle.kts")
        val ktlintStep = ktlint(ktlintVersion)
        if (rootEditorConfig.isFile) {
            ktlintStep.setEditorConfigPath(rootEditorConfig)
        } else {
            ktlintStep.editorConfigOverride(
                mapOf(
                    "max_line_length" to "120",
                ),
            )
        }
    }
}

subprojects {
    apply(plugin = "io.gitlab.arturbosch.detekt")

    extensions.configure<DetektExtension> {
        buildUponDefaultConfig = true
        allRules = false
        config.setFrom(detektConfigFile)
        parallel = true
    }

    tasks.withType<Detekt>().configureEach {
        jvmTarget = "17"
        exclude("**/build/**")
        reports {
            html.required.set(false)
            xml.required.set(false)
            txt.required.set(false)
            sarif.required.set(false)
            md.required.set(false)
        }
    }
}
