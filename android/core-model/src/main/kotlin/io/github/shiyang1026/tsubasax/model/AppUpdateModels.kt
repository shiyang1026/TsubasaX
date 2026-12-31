package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.net.URI
import java.net.URISyntaxException
import java.util.Locale

object AppUpdateConstants {
    const val DEFAULT_GITHUB_RELEASES_URL =
        "https://api.github.com/repos/shiyang1026/TsubasaX/releases?per_page=20"
    const val ANDROID_UPDATE_MANIFEST_ASSET_NAME = "tsubasax-android-update.json"
    const val MANIFEST_SCHEMA_VERSION = 1
    const val MAX_RELEASES_BODY_BYTES = 2L * 1024 * 1024
    const val MAX_MANIFEST_BODY_BYTES = 256L * 1024
    const val MAX_APK_DOWNLOAD_BYTES = 256L * 1024 * 1024

    val ALLOWED_GITHUB_HOSTS: Set<String> =
        setOf(
            "api.github.com",
            "github.com",
        )
}

class SemVer(
    val major: Long,
    val minor: Long,
    val patch: Long,
    val prerelease: List<String> = emptyList(),
    val buildMetadata: String? = null,
) : Comparable<SemVer> {
    val isPrerelease: Boolean
        get() = prerelease.isNotEmpty()

    // SemVer 2.0 Section 11: build metadata must be ignored for precedence equality and ordering.
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is SemVer) return false
        return major == other.major &&
            minor == other.minor &&
            patch == other.patch &&
            prerelease == other.prerelease
    }

    override fun hashCode(): Int {
        var result = major.hashCode()
        result = 31 * result + minor.hashCode()
        result = 31 * result + patch.hashCode()
        result = 31 * result + prerelease.hashCode()
        return result
    }

    override fun compareTo(other: SemVer): Int {
        val coreCmp =
            compareValuesBy(this, other, SemVer::major, SemVer::minor, SemVer::patch)
        if (coreCmp != 0) return coreCmp
        return comparePrerelease(prerelease, other.prerelease)
    }

    override fun toString(): String =
        buildString {
            append(major)
                .append('.')
                .append(minor)
                .append('.')
                .append(patch)
            if (prerelease.isNotEmpty()) {
                append('-').append(prerelease.joinToString("."))
            }
            if (!buildMetadata.isNullOrEmpty()) {
                append('+').append(buildMetadata)
            }
        }

    companion object {
        fun parse(input: String): SemVer? {
            if (input.isEmpty() || input.trim() != input) return null

            val plusIdx = input.indexOf('+')
            val withoutBuild = if (plusIdx >= 0) input.substring(0, plusIdx) else input
            val buildMeta = if (plusIdx >= 0) input.substring(plusIdx + 1) else null
            if (buildMeta != null && !isValidBuildMetadata(buildMeta)) return null

            val dashIdx = withoutBuild.indexOf('-')
            val corePart = if (dashIdx >= 0) withoutBuild.substring(0, dashIdx) else withoutBuild
            val prerelease =
                if (dashIdx >= 0) {
                    parsePrerelease(withoutBuild.substring(dashIdx + 1))
                } else {
                    emptyList()
                }
            val core = parseCoreSegments(corePart)
            return if (prerelease != null && core != null) {
                SemVer(
                    major = core.first,
                    minor = core.second,
                    patch = core.third,
                    prerelease = prerelease,
                    buildMetadata = buildMeta,
                )
            } else {
                null
            }
        }

        private fun parseCoreSegments(corePart: String): Triple<Long, Long, Long>? {
            val segments = corePart.split('.')
            if (segments.size != 3) return null
            val major = parseNonNegativeSegment(segments[0])
            val minor = parseNonNegativeSegment(segments[1])
            val patch = parseNonNegativeSegment(segments[2])
            return if (major != null && minor != null && patch != null) {
                Triple(major, minor, patch)
            } else {
                null
            }
        }

        private fun parseNonNegativeSegment(segment: String): Long? {
            if (segment.isEmpty() || !segment.all { it in '0'..'9' }) return null
            if (segment.length > 1 && segment.startsWith('0')) return null
            return segment.toLongOrNull()
        }

        private fun parsePrerelease(raw: String): List<String>? {
            if (raw.isEmpty()) return null
            val parts = raw.split('.')
            for (part in parts) {
                if (part.isEmpty() || !part.all(::isIdentifierChar)) return null
                if (part.all { it in '0'..'9' } && part.length > 1 && part.startsWith('0')) {
                    return null
                }
            }
            return parts
        }

        private fun isValidBuildMetadata(raw: String): Boolean =
            raw.isNotEmpty() && raw.split('.').all { seg -> seg.isNotEmpty() && seg.all(::isIdentifierChar) }

        private fun isIdentifierChar(ch: Char): Boolean =
            ch in '0'..'9' || ch in 'A'..'Z' || ch in 'a'..'z' || ch == '-'

        private fun comparePrerelease(
            left: List<String>,
            right: List<String>,
        ): Int {
            if (left.isEmpty() && right.isEmpty()) return 0
            if (left.isEmpty()) return 1
            if (right.isEmpty()) return -1
            val sharedCount = minOf(left.size, right.size)
            for (idx in 0 until sharedCount) {
                val cmp = comparePrereleaseId(left[idx], right[idx])
                if (cmp != 0) return cmp
            }
            return left.size.compareTo(right.size)
        }

        private fun comparePrereleaseId(
            left: String,
            right: String,
        ): Int {
            val leftNum = left.toBigIntegerOrNull()
            val rightNum = right.toBigIntegerOrNull()
            return when {
                leftNum != null && rightNum != null -> leftNum.compareTo(rightNum)
                leftNum != null -> -1
                rightNum != null -> 1
                else -> left.compareTo(right)
            }
        }
    }
}

@Serializable
data class GitHubReleaseAssetDto(
    @SerialName("name") val name: String = "",
    @SerialName("browser_download_url") val browserDownloadUrl: String = "",
    @SerialName("size") val size: Long = 0L,
)

@Serializable
data class GitHubReleaseDto(
    @SerialName("tag_name") val tagName: String = "",
    @SerialName("name") val name: String? = null,
    @SerialName("draft") val draft: Boolean = false,
    @SerialName("prerelease") val prerelease: Boolean = false,
    @SerialName("html_url") val htmlUrl: String = "",
    @SerialName("published_at") val publishedAt: String? = null,
    @SerialName("body") val body: String? = null,
    @SerialName("assets") val assets: List<GitHubReleaseAssetDto> = emptyList(),
)

@Serializable
data class AndroidUpdateManifestApk(
    @SerialName("filename") val filename: String = "",
    @SerialName("url") val url: String = "",
    @SerialName("sha256") val sha256: String = "",
    @SerialName("size_bytes") val sizeBytes: Long = 0L,
    @SerialName("version_code") val versionCode: Int = 0,
)

@Serializable
data class AndroidUpdateManifest(
    @SerialName("schema_version") val schemaVersion: Int = 0,
    @SerialName("version") val version: String = "",
    @SerialName("tag") val tag: String = "",
    @SerialName("version_code_base") val versionCodeBase: Int = 0,
    @SerialName("published_at") val publishedAt: String = "",
    @SerialName("cert_sha256") val certSha256: String = "",
    @SerialName("recommended_abi") val recommendedAbi: String = "",
    @SerialName("apks") val apks: Map<String, AndroidUpdateManifestApk> = emptyMap(),
)

data class AppUpdateRelease(
    val version: String,
    val tagName: String,
    val publishedAt: String?,
    val releaseNotes: String,
    val htmlUrl: String,
    val matchedAbi: String?,
    val apkFilename: String?,
    val apkDownloadUrl: String?,
    val apkSha256: String?,
    val apkSizeBytes: Long?,
    val versionCode: Int?,
    val fromManifest: Boolean,
) {
    val preferredDownloadUrl: String
        get() = apkDownloadUrl ?: htmlUrl

    val canInAppInstall: Boolean
        get() = !apkDownloadUrl.isNullOrBlank() && !apkSha256.isNullOrBlank() && !apkFilename.isNullOrBlank()
}

sealed interface AppUpdateCheckState {
    data object Idle : AppUpdateCheckState

    data object Checking : AppUpdateCheckState

    data class UpToDate(
        val currentVersion: String,
    ) : AppUpdateCheckState

    data class Available(
        val release: AppUpdateRelease,
    ) : AppUpdateCheckState

    data class Downloading(
        val release: AppUpdateRelease,
        val downloadedBytes: Long,
        val totalBytes: Long,
    ) : AppUpdateCheckState

    data class ReadyToInstall(
        val release: AppUpdateRelease,
        val apkPath: String,
        val verifiedSha256: Boolean,
    ) : AppUpdateCheckState

    data class Error(
        val message: String,
    ) : AppUpdateCheckState
}

object AppUpdateResolver {
    private const val UNIFIED_TAG_PREFIX = "v"
    private const val ANDROID_TAG_PREFIX = "android-v"
    private const val SHA256_HEX_LENGTH = 64

    fun isAllowedGitHubUrl(rawUrl: String): Boolean {
        val trimmed = rawUrl.trim()
        if (trimmed.isEmpty()) return false
        val uri =
            try {
                URI(trimmed)
            } catch (_: URISyntaxException) {
                return false
            }
        val scheme = uri.scheme?.lowercase(Locale.ROOT)
        val host = uri.host?.lowercase(Locale.ROOT)
        val validPort = uri.port == -1 || uri.port == 443
        return scheme == "https" &&
            uri.rawUserInfo == null &&
            validPort &&
            host != null &&
            host in AppUpdateConstants.ALLOWED_GITHUB_HOSTS
    }

    fun isValidSha256Hex(raw: String): Boolean =
        raw.length == SHA256_HEX_LENGTH &&
            raw.all { ch -> ch in '0'..'9' || ch in 'a'..'f' }

    fun parseReleaseTag(tagName: String): SemVer? {
        val versionText =
            when {
                tagName.startsWith(UNIFIED_TAG_PREFIX) -> tagName.removePrefix(UNIFIED_TAG_PREFIX)
                tagName.startsWith(ANDROID_TAG_PREFIX) -> tagName.removePrefix(ANDROID_TAG_PREFIX)
                else -> return null
            }
        return SemVer.parse(versionText)
    }

    fun selectLatestRelease(
        releases: List<GitHubReleaseDto>,
        allowPrerelease: Boolean = false,
    ): Pair<SemVer, GitHubReleaseDto>? {
        var best: Pair<SemVer, GitHubReleaseDto>? = null
        for (release in releases) {
            val candidate = parseEligibleRelease(release, allowPrerelease)
            if (candidate != null && shouldReplaceCandidate(best, candidate.first, candidate.second.tagName)) {
                best = candidate
            }
        }
        return best
    }

    private fun parseEligibleRelease(
        release: GitHubReleaseDto,
        allowPrerelease: Boolean,
    ): Pair<SemVer, GitHubReleaseDto>? {
        if (release.draft || !isAllowedGitHubUrl(release.htmlUrl)) return null
        val semver = parseReleaseTag(release.tagName) ?: return null
        val isPre = release.prerelease || semver.isPrerelease
        return if (allowPrerelease || !isPre) semver to release else null
    }

    fun resolveUpdate(
        currentVersion: String,
        release: GitHubReleaseDto,
        manifest: AndroidUpdateManifest?,
        supportedAbis: List<String>,
        preferCommercial: Boolean = false,
    ): AppUpdateRelease? {
        val currentSemVer = SemVer.parse(currentVersion.trim().removePrefix(UNIFIED_TAG_PREFIX)) ?: return null
        val targetSemVer = parseReleaseTag(release.tagName) ?: return null
        if (targetSemVer <= currentSemVer) return null
        if (!isAllowedGitHubUrl(release.htmlUrl)) return null

        val manifestMatched =
            manifest?.let {
                resolveFromManifest(
                    targetSemVer = targetSemVer,
                    release = release,
                    manifest = it,
                    supportedAbis = supportedAbis,
                )
            }
        if (manifestMatched != null) return manifestMatched

        return resolveFromReleaseAssets(
            targetSemVer = targetSemVer,
            release = release,
            supportedAbis = supportedAbis,
            preferCommercial = preferCommercial,
        )
    }

    private fun shouldReplaceCandidate(
        currentBest: Pair<SemVer, GitHubReleaseDto>?,
        candidateVersion: SemVer,
        candidateTag: String,
    ): Boolean {
        if (currentBest == null) return true
        val cmp = candidateVersion.compareTo(currentBest.first)
        if (cmp > 0) return true
        if (cmp == 0) {
            val candidateUnified = candidateTag.startsWith(UNIFIED_TAG_PREFIX)
            val existingUnified = currentBest.second.tagName.startsWith(UNIFIED_TAG_PREFIX)
            return candidateUnified && !existingUnified
        }
        return false
    }

    private fun resolveFromManifest(
        targetSemVer: SemVer,
        release: GitHubReleaseDto,
        manifest: AndroidUpdateManifest,
        supportedAbis: List<String>,
    ): AppUpdateRelease? {
        val manifestVer = SemVer.parse(manifest.version)
        val headerValid =
            manifest.schemaVersion == AppUpdateConstants.MANIFEST_SCHEMA_VERSION &&
                manifest.tag == release.tagName &&
                manifestVer == targetSemVer &&
                manifest.apks.isNotEmpty()
        if (!headerValid) return null

        val (abi, apk) = selectBestManifestAbi(manifest, supportedAbis) ?: return null
        val assetValid =
            apk.filename.isNotBlank() &&
                isAllowedGitHubUrl(apk.url) &&
                isValidSha256Hex(apk.sha256)
        if (!assetValid) return null

        return AppUpdateRelease(
            version = targetSemVer.toString(),
            tagName = release.tagName,
            publishedAt = manifest.publishedAt.ifBlank { release.publishedAt },
            releaseNotes = release.body.orEmpty(),
            htmlUrl = release.htmlUrl,
            matchedAbi = abi,
            apkFilename = apk.filename,
            apkDownloadUrl = apk.url,
            apkSha256 = apk.sha256,
            apkSizeBytes = apk.sizeBytes.takeIf { it > 0L },
            versionCode = apk.versionCode.takeIf { it > 0 },
            fromManifest = true,
        )
    }

    private fun selectBestManifestAbi(
        manifest: AndroidUpdateManifest,
        supportedAbis: List<String>,
    ): Pair<String, AndroidUpdateManifestApk>? {
        for (abi in supportedAbis) {
            manifest.apks[abi]?.let { return abi to it }
        }
        manifest.apks["universal"]?.let { return "universal" to it }
        val recommended = manifest.recommendedAbi.trim()
        if (recommended.isNotEmpty()) {
            manifest.apks[recommended]?.let { return recommended to it }
        }
        return manifest.apks.entries
            .firstOrNull()
            ?.let { it.key to it.value }
    }

    private fun resolveFromReleaseAssets(
        targetSemVer: SemVer,
        release: GitHubReleaseDto,
        supportedAbis: List<String>,
        preferCommercial: Boolean,
    ): AppUpdateRelease {
        val validApks =
            release.assets.filter { asset ->
                val lowered = asset.name.lowercase(Locale.ROOT)
                lowered.endsWith(".apk") && isAllowedGitHubUrl(asset.browserDownloadUrl)
            }
        val preferredVariant =
            validApks
                .filter { asset ->
                    asset.name.lowercase(Locale.ROOT).contains("-commercial") == preferCommercial
                }.ifEmpty { validApks }

        val matched = selectBestAssetForAbis(preferredVariant, supportedAbis)
        return AppUpdateRelease(
            version = targetSemVer.toString(),
            tagName = release.tagName,
            publishedAt = release.publishedAt,
            releaseNotes = release.body.orEmpty(),
            htmlUrl = release.htmlUrl,
            matchedAbi = matched?.first,
            apkFilename = matched?.second?.name,
            apkDownloadUrl = matched?.second?.browserDownloadUrl,
            apkSha256 = null,
            apkSizeBytes = matched?.second?.size?.takeIf { it > 0L },
            versionCode = null,
            fromManifest = false,
        )
    }

    private fun selectBestAssetForAbis(
        apks: List<GitHubReleaseAssetDto>,
        supportedAbis: List<String>,
    ): Pair<String, GitHubReleaseAssetDto>? {
        for (abi in supportedAbis) {
            val token = "-${abi.lowercase(Locale.ROOT)}.apk"
            apks.firstOrNull { it.name.lowercase(Locale.ROOT).endsWith(token) }?.let { return abi to it }
        }
        apks.firstOrNull { it.name.lowercase(Locale.ROOT).endsWith("-universal.apk") }?.let {
            return "universal" to it
        }
        return null
    }
}
