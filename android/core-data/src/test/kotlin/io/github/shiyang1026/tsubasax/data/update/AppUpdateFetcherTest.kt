package io.github.shiyang1026.tsubasax.data.update

import io.github.shiyang1026.tsubasax.model.AppUpdateConstants
import io.github.shiyang1026.tsubasax.model.AppUpdateRelease
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.security.MessageDigest
import java.util.Locale

class AppUpdateFetcherTest {
    private lateinit var server: MockWebServer

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    @Test
    fun fetchesReleasesAndManifestAndMatchesAbi() {
        val manifestUrl = server.url("/manifest.json").toString()
        val sha64 = "d".repeat(64)
        val dlBase = "https://github.com/shiyang1026/TsubasaX/releases/download/v1.0.3"
        val releasesJson =
            """
            [
              {
                "tag_name": "v1.0.3",
                "draft": false,
                "prerelease": false,
                "html_url": "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.3",
                "published_at": "2026-12-31T00:00:00Z",
                "body": "Release 1.0.3",
                "assets": [
                  {
                    "name": "${AppUpdateConstants.ANDROID_UPDATE_MANIFEST_ASSET_NAME}",
                    "browser_download_url": "$manifestUrl",
                    "size": 512
                  }
                ]
              }
            ]
            """.trimIndent()
        val manifestJson =
            """
            {
              "schema_version": 1,
              "version": "1.0.3",
              "tag": "v1.0.3",
              "version_code_base": 1000399,
              "published_at": "2026-12-31T00:00:00Z",
              "cert_sha256": "ABCD",
              "recommended_abi": "arm64-v8a",
              "apks": {
                "arm64-v8a": {
                  "filename": "TsubasaX-1.0.3-android-arm64-v8a.apk",
                  "url": "$dlBase/TsubasaX-1.0.3-android-arm64-v8a.apk",
                  "sha256": "$sha64",
                  "size_bytes": 20480000,
                  "version_code": 1000399
                }
              }
            }
            """.trimIndent()

        server.enqueue(MockResponse().setResponseCode(200).setBody(releasesJson))
        server.enqueue(MockResponse().setResponseCode(200).setBody(manifestJson))

        val fetcher = createLocalFetcher(server.url("/releases").toString())
        val outcome = fetcher.checkForUpdates(currentVersion = "1.0.2", supportedAbis = listOf("arm64-v8a"))
        assertTrue(outcome is AppUpdateFetchOutcome.Available)
        val available = outcome as AppUpdateFetchOutcome.Available
        assertTrue(available.release.fromManifest)
        assertEquals("1.0.3", available.release.version)
        assertEquals("arm64-v8a", available.release.matchedAbi)
        assertEquals(sha64, available.release.apkSha256)
    }

    @Test
    fun fallsBackToReleaseAssetsWhenManifestReturns404() {
        val manifestUrl = server.url("/missing-manifest.json").toString()
        val dlBase = "https://github.com/shiyang1026/TsubasaX/releases/download/v1.0.4"
        val releasesJson =
            """
            [
              {
                "tag_name": "v1.0.4",
                "draft": false,
                "prerelease": false,
                "html_url": "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.4",
                "assets": [
                  {
                    "name": "${AppUpdateConstants.ANDROID_UPDATE_MANIFEST_ASSET_NAME}",
                    "browser_download_url": "$manifestUrl",
                    "size": 100
                  },
                  {
                    "name": "TsubasaX-1.0.4-android-arm64-v8a.apk",
                    "browser_download_url": "$dlBase/TsubasaX-1.0.4-android-arm64-v8a.apk",
                    "size": 19000000
                  }
                ]
              }
            ]
            """.trimIndent()

        server.enqueue(MockResponse().setResponseCode(200).setBody(releasesJson))
        server.enqueue(MockResponse().setResponseCode(404))

        val fetcher = createLocalFetcher(server.url("/releases").toString())
        val outcome = fetcher.checkForUpdates(currentVersion = "1.0.2", supportedAbis = listOf("arm64-v8a"))
        assertTrue(outcome is AppUpdateFetchOutcome.Available)
        val available = outcome as AppUpdateFetchOutcome.Available
        assertFalse(available.release.fromManifest)
        assertEquals("TsubasaX-1.0.4-android-arm64-v8a.apk", available.release.apkFilename)
    }

    @Test(expected = AppUpdateFetchException.InvalidUrl::class)
    fun productionFetcherRejectsUntrustedHost() {
        val fetcher = AppUpdateFetcher(releasesUrl = "https://evil.example.com/releases")
        fetcher.checkForUpdates(currentVersion = "1.0.2", supportedAbis = listOf("arm64-v8a"))
    }

    @Test(expected = AppUpdateFetchException.InvalidUrl::class)
    fun productionFetcherRejectsNonStandardHttpsPort() {
        val fetcher = AppUpdateFetcher(releasesUrl = "https://api.github.com:8443/repos/shiyang1026/TsubasaX/releases")
        fetcher.checkForUpdates(currentVersion = "1.0.2", supportedAbis = listOf("arm64-v8a"))
    }

    @Test(expected = AppUpdateFetchException.BodyTooLarge::class)
    fun rejectsReleasesBodyExceedingLimit() {
        server.enqueue(MockResponse().setResponseCode(200).setBody("X".repeat(1024)))
        val fetcher =
            createLocalFetcher(
                releasesUrl = server.url("/releases").toString(),
                maxReleasesBytes = 128L,
            )
        fetcher.checkForUpdates(currentVersion = "1.0.2", supportedAbis = listOf("arm64-v8a"))
    }

    @Test
    fun downloadsAndVerifiesApkSha256AndCleansTempOnMismatch() {
        val apkBytes = "mock-apk-payload-v1.0.3".toByteArray()
        val expectedSha = sha256Hex(apkBytes)
        val apkUrl = server.url("/download/TsubasaX-1.0.3-android-arm64-v8a.apk").toString()
        val release =
            AppUpdateRelease(
                version = "1.0.3",
                tagName = "v1.0.3",
                publishedAt = "2026-12-31T00:00:00Z",
                releaseNotes = "",
                htmlUrl = "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.3",
                matchedAbi = "arm64-v8a",
                apkFilename = "TsubasaX-1.0.3-android-arm64-v8a.apk",
                apkDownloadUrl = apkUrl,
                apkSha256 = expectedSha,
                apkSizeBytes = apkBytes.size.toLong(),
                versionCode = 1000399,
                fromManifest = true,
            )

        server.enqueue(
            MockResponse()
                .setResponseCode(302)
                .addHeader("Location", "/cdn/TsubasaX-1.0.3-android-arm64-v8a.apk"),
        )
        server.enqueue(MockResponse().setResponseCode(200).setBody(apkBytes.decodeToString()))

        val updatesDir = File(System.getProperty("java.io.tmpdir"), "tsubasax-apk-test-${System.nanoTime()}")
        try {
            val fetcher = createLocalFetcher(server.url("/releases").toString())
            var lastProgress = 0L
            val file =
                fetcher.downloadAndVerifyApk(release, updatesDir) { done, _ ->
                    lastProgress = done
                }
            assertTrue(file.isFile)
            assertEquals(apkBytes.size.toLong(), lastProgress)
            assertEquals("TsubasaX-1.0.3-android-arm64-v8a.apk", file.name)
            assertFalse(File(updatesDir, "${file.name}.part").exists())

            server.enqueue(MockResponse().setResponseCode(200).setBody("tampered-apk-payload-00"))
            var failedChecksum = false
            try {
                fetcher.downloadAndVerifyApk(release, updatesDir)
            } catch (_: AppUpdateFetchException.ChecksumMismatch) {
                failedChecksum = true
            }
            assertTrue(failedChecksum)
            assertFalse(File(updatesDir, "${file.name}.part").exists())
        } finally {
            updatesDir.deleteRecursively()
        }
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest
            .getInstance("SHA-256")
            .digest(bytes)
            .joinToString("") { b -> String.format(Locale.ROOT, "%02x", b) }

    private fun createLocalFetcher(
        releasesUrl: String,
        maxReleasesBytes: Long = AppUpdateConstants.MAX_RELEASES_BODY_BYTES,
    ): AppUpdateFetcher {
        val host = server.hostName.lowercase(Locale.ROOT)
        return AppUpdateFetcher(
            baseClient = AppUpdateFetcher.defaultClient(),
            releasesUrl = releasesUrl,
            maxReleasesBytes = maxReleasesBytes,
            maxManifestBytes = AppUpdateConstants.MAX_MANIFEST_BODY_BYTES,
            maxRedirects = 3,
            allowedInitialHosts = setOf(host),
            allowedRedirectHosts = setOf(host),
            requireHttps = false,
        )
    }
}
