package io.github.shiyang1026.tsubasax.data.update

import io.github.shiyang1026.tsubasax.model.AndroidUpdateManifest
import io.github.shiyang1026.tsubasax.model.AppUpdateConstants
import io.github.shiyang1026.tsubasax.model.AppUpdateRelease
import io.github.shiyang1026.tsubasax.model.AppUpdateResolver
import io.github.shiyang1026.tsubasax.model.GitHubReleaseDto
import io.github.shiyang1026.tsubasax.model.SemVer
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.serialization.SerializationException
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import timber.log.Timber
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.TimeUnit

sealed interface AppUpdateFetchOutcome {
    data class UpToDate(
        val currentVersion: String,
    ) : AppUpdateFetchOutcome

    data class Available(
        val release: AppUpdateRelease,
    ) : AppUpdateFetchOutcome
}

sealed class AppUpdateFetchException(
    message: String,
    cause: Throwable? = null,
) : IOException(message, cause) {
    class InvalidUrl(
        message: String,
    ) : AppUpdateFetchException(message)

    class InsecureRedirect(
        message: String,
    ) : AppUpdateFetchException(message)

    class TooManyRedirects(
        maxRedirects: Int,
    ) : AppUpdateFetchException("Stopped after $maxRedirects redirects")

    class BodyTooLarge(
        maxBytes: Long,
    ) : AppUpdateFetchException("Response body exceeds $maxBytes bytes")

    class HttpError(
        val code: Int,
    ) : AppUpdateFetchException("Unexpected HTTP status $code")

    class InvalidPayload(
        message: String,
        cause: Throwable? = null,
    ) : AppUpdateFetchException(message, cause)

    class SizeMismatch(
        expected: Long,
        actual: Long,
    ) : AppUpdateFetchException("APK size mismatch: expected $expected bytes, got $actual bytes")

    class ChecksumMismatch(
        expected: String,
        actual: String,
    ) : AppUpdateFetchException("APK SHA-256 mismatch: expected $expected, got $actual")
}

class AppUpdateFetcher internal constructor(
    baseClient: OkHttpClient,
    private val releasesUrl: String,
    private val maxReleasesBytes: Long,
    private val maxManifestBytes: Long,
    private val maxRedirects: Int,
    private val allowedInitialHosts: Set<String>,
    private val allowedRedirectHosts: Set<String>,
    private val requireHttps: Boolean,
) {
    constructor(
        baseClient: OkHttpClient = defaultClient(),
        releasesUrl: String = AppUpdateConstants.DEFAULT_GITHUB_RELEASES_URL,
        maxReleasesBytes: Long = AppUpdateConstants.MAX_RELEASES_BODY_BYTES,
        maxManifestBytes: Long = AppUpdateConstants.MAX_MANIFEST_BODY_BYTES,
        maxRedirects: Int = DEFAULT_MAX_REDIRECTS,
    ) : this(
        baseClient = baseClient,
        releasesUrl = releasesUrl,
        maxReleasesBytes = maxReleasesBytes,
        maxManifestBytes = maxManifestBytes,
        maxRedirects = maxRedirects,
        allowedInitialHosts = AppUpdateConstants.ALLOWED_GITHUB_HOSTS,
        allowedRedirectHosts = PRODUCTION_REDIRECT_HOSTS,
        requireHttps = true,
    )

    private val client: OkHttpClient =
        baseClient
            .newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .build()

    // Large APK downloads over cellular links can exceed the 30s metadata callTimeout.
    private val downloadClient: OkHttpClient =
        baseClient
            .newBuilder()
            .readTimeout(DOWNLOAD_READ_TIMEOUT_SECONDS, TimeUnit.SECONDS)
            .callTimeout(DOWNLOAD_CALL_TIMEOUT_MINUTES, TimeUnit.MINUTES)
            .followRedirects(false)
            .followSslRedirects(false)
            .build()

    fun checkForUpdates(
        currentVersion: String,
        supportedAbis: List<String>,
        allowPrerelease: Boolean = false,
        preferCommercial: Boolean = false,
    ): AppUpdateFetchOutcome {
        val currentSemVer =
            SemVer.parse(currentVersion.trim().removePrefix("v"))
                ?: throw AppUpdateFetchException.InvalidPayload("Invalid current version: $currentVersion")

        val userAgent = "TsubasaX-Android/$currentSemVer"
        val releasesBytes =
            fetchBounded(
                rawUrl = releasesUrl,
                maxBytes = maxReleasesBytes,
                accept = "application/vnd.github+json",
                userAgent = userAgent,
                sendGitHubApiVersion = true,
            )
        val releases =
            try {
                TsubasaJson.codec.decodeFromString<List<GitHubReleaseDto>>(releasesBytes.decodeToString())
            } catch (ex: SerializationException) {
                throw AppUpdateFetchException.InvalidPayload("Failed to decode releases list", ex)
            }

        val effectiveAllowPre = allowPrerelease || currentSemVer.isPrerelease
        val latest = AppUpdateResolver.selectLatestRelease(releases, effectiveAllowPre)
        if (latest == null || latest.first <= currentSemVer) {
            return AppUpdateFetchOutcome.UpToDate(currentSemVer.toString())
        }

        val latestRelease = latest.second
        val manifest = tryFetchManifest(latestRelease, userAgent)
        val resolved =
            AppUpdateResolver.resolveUpdate(
                currentVersion = currentSemVer.toString(),
                release = latestRelease,
                manifest = manifest,
                supportedAbis = supportedAbis,
                preferCommercial = preferCommercial,
            ) ?: return AppUpdateFetchOutcome.UpToDate(currentSemVer.toString())

        return AppUpdateFetchOutcome.Available(resolved)
    }

    fun downloadAndVerifyApk(
        release: AppUpdateRelease,
        updatesDir: File,
        userAgentVersion: String = release.version,
        onProgress: (Long, Long) -> Unit = { _, _ -> },
    ): File {
        val params = validateApkDownloadParams(release)
        prepareUpdatesDir(updatesDir)
        val partFile = File(updatesDir, "${params.safeName}.part")
        val finalFile = File(updatesDir, params.safeName)
        if (partFile.exists()) {
            partFile.delete()
        }

        val userAgent = "TsubasaX-Android/$userAgentVersion"
        return try {
            val actualSha256 =
                executeWithRedirects(
                    httpClient = downloadClient,
                    rawUrl = params.downloadUrl,
                    accept = "application/octet-stream",
                    userAgent = userAgent,
                    sendGitHubApiVersion = false,
                ) { response ->
                    streamVerifyToFile(
                        response = response,
                        destFile = partFile,
                        expectedSize = params.expectedSize,
                        onProgress = onProgress,
                    )
                }
            if (actualSha256 != params.expectedSha256) {
                throw AppUpdateFetchException.ChecksumMismatch(params.expectedSha256, actualSha256)
            }
            moveVerifiedApk(partFile, finalFile)
            finalFile
        } catch (ex: IOException) {
            partFile.delete()
            throw ex
        }
    }

    private data class ValidatedApkParams(
        val downloadUrl: String,
        val expectedSha256: String,
        val safeName: String,
        val expectedSize: Long?,
    )

    private fun validateApkDownloadParams(release: AppUpdateRelease): ValidatedApkParams {
        val downloadUrl =
            release.apkDownloadUrl?.trim().takeIf { !it.isNullOrEmpty() }
                ?: throw AppUpdateFetchException.InvalidPayload("Release has no downloadable APK URL")
        val expectedSha256 =
            release.apkSha256?.trim().takeIf { !it.isNullOrEmpty() && AppUpdateResolver.isValidSha256Hex(it) }
                ?: throw AppUpdateFetchException.InvalidPayload("Release APK is missing a valid SHA-256 digest")
        val safeName = validateSafeApkFileName(release.apkFilename.orEmpty())
        val expectedSize = release.apkSizeBytes?.takeIf { it > 0L }
        if (expectedSize != null && expectedSize > AppUpdateConstants.MAX_APK_DOWNLOAD_BYTES) {
            throw AppUpdateFetchException.BodyTooLarge(AppUpdateConstants.MAX_APK_DOWNLOAD_BYTES)
        }
        return ValidatedApkParams(
            downloadUrl = downloadUrl,
            expectedSha256 = expectedSha256,
            safeName = safeName,
            expectedSize = expectedSize,
        )
    }

    private fun tryFetchManifest(
        release: GitHubReleaseDto,
        userAgent: String,
    ): AndroidUpdateManifest? {
        val manifestAsset =
            release.assets.firstOrNull { it.name == AppUpdateConstants.ANDROID_UPDATE_MANIFEST_ASSET_NAME }
                ?: return null
        return try {
            val manifestBytes =
                fetchBounded(
                    rawUrl = manifestAsset.browserDownloadUrl,
                    maxBytes = maxManifestBytes,
                    accept = "application/json",
                    userAgent = userAgent,
                    sendGitHubApiVersion = false,
                )
            TsubasaJson.codec.decodeFromString<AndroidUpdateManifest>(manifestBytes.decodeToString())
        } catch (ex: IOException) {
            Timber.tag(LOG_TAG).w(ex, "Failed to fetch Android update manifest for %s; using fallback", release.tagName)
            null
        } catch (ex: SerializationException) {
            Timber.tag(LOG_TAG).w(ex, "Failed to parse Android update manifest for %s; using fallback", release.tagName)
            null
        }
    }

    private fun fetchBounded(
        rawUrl: String,
        maxBytes: Long,
        accept: String,
        userAgent: String,
        sendGitHubApiVersion: Boolean,
    ): ByteArray =
        executeWithRedirects(
            httpClient = client,
            rawUrl = rawUrl,
            accept = accept,
            userAgent = userAgent,
            sendGitHubApiVersion = sendGitHubApiVersion,
        ) { response ->
            readBodyLimited(response, maxBytes)
        }

    private fun <T> executeWithRedirects(
        httpClient: OkHttpClient,
        rawUrl: String,
        accept: String,
        userAgent: String,
        sendGitHubApiVersion: Boolean,
        handler: (Response) -> T,
    ): T {
        val initialUrl =
            rawUrl.trim().toHttpUrlOrNull()
                ?: throw AppUpdateFetchException.InvalidUrl("Invalid update URL")
        validateUrl(initialUrl, isRedirect = false)

        var currentUrl = initialUrl
        var startedHttps = initialUrl.isHttps
        var redirects = 0

        while (true) {
            val reqBuilder =
                Request
                    .Builder()
                    .url(currentUrl)
                    .get()
                    .header("Accept", accept)
                    .header("User-Agent", userAgent)
            if (sendGitHubApiVersion && currentUrl.host.equals("api.github.com", ignoreCase = true)) {
                reqBuilder.header("X-GitHub-Api-Version", GITHUB_API_VERSION)
            }

            httpClient.newCall(reqBuilder.build()).execute().use { response ->
                if (isRedirectStatus(response.code)) {
                    redirects++
                    val nextUrl = resolveRedirectTarget(currentUrl, response, startedHttps, redirects)
                    if (nextUrl.isHttps) {
                        startedHttps = true
                    }
                    currentUrl = nextUrl
                    return@use
                }
                if (response.code != HTTP_OK) {
                    throw AppUpdateFetchException.HttpError(response.code)
                }
                return handler(response)
            }
        }
    }

    private fun streamVerifyToFile(
        response: Response,
        destFile: File,
        expectedSize: Long?,
        onProgress: (Long, Long) -> Unit,
    ): String {
        val body =
            response.body
                ?: throw AppUpdateFetchException.InvalidPayload("APK download returned empty body")
        val contentLength = body.contentLength()
        if (contentLength > AppUpdateConstants.MAX_APK_DOWNLOAD_BYTES) {
            throw AppUpdateFetchException.BodyTooLarge(AppUpdateConstants.MAX_APK_DOWNLOAD_BYTES)
        }
        val totalForProgress = expectedSize ?: contentLength.takeIf { it > 0L } ?: 0L
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(APK_BUFFER_SIZE)
        var downloaded = 0L

        body.byteStream().use { input ->
            FileOutputStream(destFile).use { output ->
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    downloaded += read.toLong()
                    enforceDownloadedBounds(downloaded, expectedSize)
                    output.write(buffer, 0, read)
                    digest.update(buffer, 0, read)
                    onProgress(downloaded, totalForProgress)
                }
                output.fd.sync()
            }
        }

        if (expectedSize != null && downloaded != expectedSize) {
            throw AppUpdateFetchException.SizeMismatch(expectedSize, downloaded)
        }
        return digest.digest().joinToString("") { byte -> String.format(Locale.ROOT, "%02x", byte) }
    }

    private fun enforceDownloadedBounds(
        downloaded: Long,
        expectedSize: Long?,
    ) {
        if (downloaded > AppUpdateConstants.MAX_APK_DOWNLOAD_BYTES) {
            throw AppUpdateFetchException.BodyTooLarge(AppUpdateConstants.MAX_APK_DOWNLOAD_BYTES)
        }
        if (expectedSize != null && downloaded > expectedSize) {
            throw AppUpdateFetchException.SizeMismatch(expectedSize, downloaded)
        }
    }

    private fun validateSafeApkFileName(rawName: String): String {
        val name = rawName.trim()
        val valid =
            name.isNotEmpty() &&
                name.lowercase(Locale.ROOT).endsWith(".apk") &&
                !name.contains('/') &&
                !name.contains('\\') &&
                !name.contains("..")
        if (!valid) {
            throw AppUpdateFetchException.InvalidPayload("Unsafe APK filename: $rawName")
        }
        return name
    }

    private fun prepareUpdatesDir(updatesDir: File) {
        if (!updatesDir.exists() && !updatesDir.mkdirs()) {
            throw IOException("Unable to create updates directory: ${updatesDir.absolutePath}")
        }
        updatesDir.listFiles()?.forEach { child ->
            if (child.isFile) {
                child.delete()
            }
        }
    }

    private fun moveVerifiedApk(
        partFile: File,
        finalFile: File,
    ) {
        if (finalFile.exists()) {
            finalFile.delete()
        }
        if (!partFile.renameTo(finalFile)) {
            partFile.copyTo(finalFile, overwrite = true)
            partFile.delete()
        }
    }

    private fun resolveRedirectTarget(
        currentUrl: HttpUrl,
        response: Response,
        startedHttps: Boolean,
        redirects: Int,
    ): HttpUrl {
        if (redirects > maxRedirects) {
            throw AppUpdateFetchException.TooManyRedirects(maxRedirects)
        }
        val location = response.header("Location")?.trim().orEmpty()
        if (location.isEmpty()) {
            throw AppUpdateFetchException.InvalidUrl("Redirect missing Location header")
        }
        val nextUrl =
            currentUrl.resolve(location)
                ?: throw AppUpdateFetchException.InvalidUrl("Invalid redirect target")
        if (startedHttps && !nextUrl.isHttps) {
            throw AppUpdateFetchException.InsecureRedirect("Refusing HTTPS to HTTP redirect downgrade")
        }
        validateUrl(nextUrl, isRedirect = true)
        return nextUrl
    }

    private fun validateUrl(
        url: HttpUrl,
        isRedirect: Boolean,
    ) {
        val invalidHttps = requireHttps && (!url.isHttps || url.port != HTTPS_DEFAULT_PORT)
        if (invalidHttps) {
            throw AppUpdateFetchException.InvalidUrl("Only HTTPS (port 443) update URLs are allowed")
        }
        if (url.username.isNotEmpty() || url.password.isNotEmpty()) {
            throw AppUpdateFetchException.InvalidUrl("Credentials in update URL are not allowed")
        }
        val host = url.host.lowercase(Locale.ROOT)
        val allowed = if (isRedirect) allowedRedirectHosts else allowedInitialHosts
        if (host !in allowed) {
            throw AppUpdateFetchException.InvalidUrl("Host $host is not in allowed update hosts")
        }
    }

    private fun readBodyLimited(
        response: Response,
        maxBytes: Long,
    ): ByteArray {
        val body = response.body ?: return ByteArray(0)
        if (body.contentLength() > maxBytes) {
            throw AppUpdateFetchException.BodyTooLarge(maxBytes)
        }
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(READ_BUFFER_SIZE)
        var totalRead = 0L
        body.byteStream().use { input ->
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                totalRead += read.toLong()
                if (totalRead > maxBytes) {
                    throw AppUpdateFetchException.BodyTooLarge(maxBytes)
                }
                out.write(buffer, 0, read)
            }
        }
        return out.toByteArray()
    }

    private fun isRedirectStatus(code: Int): Boolean =
        code == 301 || code == 302 || code == 303 || code == 307 || code == 308

    companion object {
        private const val LOG_TAG = "AppUpdateFetcher"
        private const val DEFAULT_TIMEOUT_SECONDS = 15L
        private const val DOWNLOAD_READ_TIMEOUT_SECONDS = 30L
        private const val DOWNLOAD_CALL_TIMEOUT_MINUTES = 10L
        private const val DEFAULT_MAX_REDIRECTS = 5
        private const val GITHUB_API_VERSION = "2022-11-28"
        private const val HTTPS_DEFAULT_PORT = 443
        private const val HTTP_OK = 200
        private const val READ_BUFFER_SIZE = 8 * 1024
        private const val APK_BUFFER_SIZE = 32 * 1024

        // GitHub release assets redirect from github.com to *.githubusercontent.com object storage.
        private val PRODUCTION_REDIRECT_HOSTS: Set<String> =
            setOf(
                "api.github.com",
                "github.com",
                "objects.githubusercontent.com",
                "release-assets.githubusercontent.com",
            )

        fun defaultClient(): OkHttpClient =
            OkHttpClient
                .Builder()
                .connectTimeout(DEFAULT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
                .readTimeout(DEFAULT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
                .writeTimeout(DEFAULT_TIMEOUT_SECONDS, TimeUnit.SECONDS)
                .callTimeout(DEFAULT_TIMEOUT_SECONDS * 2, TimeUnit.SECONDS)
                .followRedirects(false)
                .followSslRedirects(false)
                .build()
    }
}
