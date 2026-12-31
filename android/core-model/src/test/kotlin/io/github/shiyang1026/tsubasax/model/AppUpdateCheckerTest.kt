package io.github.shiyang1026.tsubasax.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AppUpdateCheckerTest {
    @Test
    fun semVerOrderingFollowsSpecSection11() {
        val ordered =
            listOf(
                "1.0.0-alpha",
                "1.0.0-alpha.1",
                "1.0.0-beta.2",
                "1.0.0-beta.11",
                "1.0.0-rc.1",
                "1.0.0",
                "1.0.2",
                "1.1.0",
                "2.0.0",
            ).map { raw -> requireNotNull(SemVer.parse(raw)) { "Invalid semver: $raw" } }

        for (idx in 0 until ordered.lastIndex) {
            assertTrue("${ordered[idx]} < ${ordered[idx + 1]}", ordered[idx] < ordered[idx + 1])
        }

        val buildA = requireNotNull(SemVer.parse("1.0.2+sha.1"))
        val buildB = requireNotNull(SemVer.parse("1.0.2+sha.99"))
        assertEquals(buildA, buildB)
        assertEquals(0, buildA.compareTo(buildB))

        listOf("", "v1.0.0", "1.0", "01.0.0", "1.0.0-01", "1.0.0-", "1.0.0+").forEach { invalid ->
            assertNull("Expected invalid semver: $invalid", SemVer.parse(invalid))
        }
    }

    @Test
    fun selectLatestReleaseSupportsUnifiedAndAndroidTagsAndPrefersUnifiedOnTie() {
        val releases =
            listOf(
                GitHubReleaseDto(
                    tagName = "windows-v9.9.9",
                    htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/windows-v9.9.9",
                ),
                GitHubReleaseDto(
                    tagName = "v2.0.0",
                    draft = true,
                    htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/v2.0.0",
                ),
                GitHubReleaseDto(
                    tagName = "v1.1.0-rc.1",
                    prerelease = true,
                    htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.1.0-rc.1",
                ),
                GitHubReleaseDto(
                    tagName = "android-v1.0.3",
                    htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/android-v1.0.3",
                ),
                GitHubReleaseDto(
                    tagName = "v1.0.3",
                    htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.3",
                ),
                GitHubReleaseDto(
                    tagName = "android-v1.0.2",
                    htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/android-v1.0.2",
                ),
            )

        val selected = AppUpdateResolver.selectLatestRelease(releases, allowPrerelease = false)
        assertNotNull(selected)
        assertEquals("1.0.3", selected!!.first.toString())
        assertEquals("v1.0.3", selected.second.tagName)

        val withPre = AppUpdateResolver.selectLatestRelease(releases, allowPrerelease = true)
        assertNotNull(withPre)
        assertEquals("v1.1.0-rc.1", withPre!!.second.tagName)
    }

    @Test
    fun resolveUpdateParsesManifestAndMatchesDeviceAbiPriority() {
        val sha64Arm64 = "a".repeat(64)
        val sha64Armv7 = "b".repeat(64)
        val dlBase = "https://github.com/shiyang1026/TsubasaX/releases/download/v1.0.3"
        val manifestJson =
            """
            {
              "schema_version": 1,
              "version": "1.0.3",
              "tag": "v1.0.3",
              "version_code_base": 1000399,
              "published_at": "2026-12-31T10:00:00Z",
              "cert_sha256": "DEADBEEF",
              "recommended_abi": "arm64-v8a",
              "apks": {
                "arm64-v8a": {
                  "filename": "TsubasaX-1.0.3-android-arm64-v8a.apk",
                  "url": "$dlBase/TsubasaX-1.0.3-android-arm64-v8a.apk",
                  "sha256": "$sha64Arm64",
                  "size_bytes": 21000000,
                  "version_code": 1000399
                },
                "armeabi-v7a": {
                  "filename": "TsubasaX-1.0.3-android-armeabi-v7a.apk",
                  "url": "$dlBase/TsubasaX-1.0.3-android-armeabi-v7a.apk",
                  "sha256": "$sha64Armv7",
                  "size_bytes": 19000000,
                  "version_code": 1000398
                }
              }
            }
            """.trimIndent()

        val manifest = TsubasaJson.codec.decodeFromString<AndroidUpdateManifest>(manifestJson)
        val release =
            GitHubReleaseDto(
                tagName = "v1.0.3",
                htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.3",
                body = "Changelog 1.0.3",
            )

        val arm64Update =
            AppUpdateResolver.resolveUpdate(
                currentVersion = "1.0.2",
                release = release,
                manifest = manifest,
                supportedAbis = listOf("arm64-v8a", "armeabi-v7a"),
            )
        assertNotNull(arm64Update)
        assertTrue(arm64Update!!.fromManifest)
        assertEquals("arm64-v8a", arm64Update.matchedAbi)
        assertEquals(sha64Arm64, arm64Update.apkSha256)
        assertEquals(21000000L, arm64Update.apkSizeBytes)
        assertEquals(1000399, arm64Update.versionCode)
        assertEquals(arm64Update.apkDownloadUrl, arm64Update.preferredDownloadUrl)

        val armv7Update =
            AppUpdateResolver.resolveUpdate(
                currentVersion = "1.0.2",
                release = release,
                manifest = manifest,
                supportedAbis = listOf("armeabi-v7a"),
            )
        assertNotNull(armv7Update)
        assertEquals("armeabi-v7a", armv7Update!!.matchedAbi)
        assertEquals(sha64Armv7, armv7Update.apkSha256)

        val upToDate =
            AppUpdateResolver.resolveUpdate(
                currentVersion = "1.0.3",
                release = release,
                manifest = manifest,
                supportedAbis = listOf("arm64-v8a"),
            )
        assertNull(upToDate)
    }

    @Test
    fun resolveUpdateFallsBackSafelyWhenManifestMissingOrInvalid() {
        val release =
            GitHubReleaseDto(
                tagName = "v1.0.4",
                htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.4",
                assets =
                    listOf(
                        GitHubReleaseAssetDto(
                            name = "TsubasaX-1.0.4-android-x86_64.apk",
                            browserDownloadUrl =
                                "https://github.com/shiyang1026/TsubasaX/releases/download/" +
                                    "v1.0.4/TsubasaX-1.0.4-android-x86_64.apk",
                            size = 18000000L,
                        ),
                    ),
            )

        // Manifest has invalid tag mismatch -> must ignore manifest and fall back to release assets.
        val badManifest =
            AndroidUpdateManifest(
                schemaVersion = 1,
                version = "1.0.4",
                tag = "v9.9.9",
                apks =
                    mapOf(
                        "x86_64" to
                            AndroidUpdateManifestApk(
                                filename = "evil.apk",
                                url = "https://evil.example.com/evil.apk",
                                sha256 = "c".repeat(64),
                            ),
                    ),
            )

        val matchedApk =
            AppUpdateResolver.resolveUpdate(
                currentVersion = "1.0.2",
                release = release,
                manifest = badManifest,
                supportedAbis = listOf("x86_64"),
            )
        assertNotNull(matchedApk)
        assertFalse(matchedApk!!.fromManifest)
        assertEquals("x86_64", matchedApk.matchedAbi)
        assertEquals("TsubasaX-1.0.4-android-x86_64.apk", matchedApk.apkFilename)
        assertNull(matchedApk.apkSha256)

        // Unsupported ABI with no universal APK -> falls back to release html_url.
        val htmlFallback =
            AppUpdateResolver.resolveUpdate(
                currentVersion = "1.0.2",
                release = release,
                manifest = null,
                supportedAbis = listOf("arm64-v8a"),
            )
        assertNotNull(htmlFallback)
        assertNull(htmlFallback!!.apkDownloadUrl)
        assertEquals(release.htmlUrl, htmlFallback.preferredDownloadUrl)
    }

    @Test
    fun urlAllowlistRejectsUntrustedHostsAndNonHttpsSchemes() {
        assertTrue(AppUpdateResolver.isAllowedGitHubUrl("https://api.github.com/repos/shiyang1026/TsubasaX/releases"))
        assertTrue(AppUpdateResolver.isAllowedGitHubUrl("https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.2"))

        assertFalse(AppUpdateResolver.isAllowedGitHubUrl("http://github.com/shiyang1026/TsubasaX"))
        assertFalse(AppUpdateResolver.isAllowedGitHubUrl("https://evil.example.com/release.apk"))
        assertFalse(AppUpdateResolver.isAllowedGitHubUrl("https://github.com@evil.example.com/release.apk"))
        assertFalse(AppUpdateResolver.isAllowedGitHubUrl("https://github.com:8443/release.apk"))
        assertFalse(AppUpdateResolver.isAllowedGitHubUrl("javascript:alert(1)"))
    }
}
