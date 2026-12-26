package io.github.shiyang1026.tsubasax.data.subscription

import io.github.shiyang1026.tsubasax.model.SubscriptionUserinfo
import io.github.shiyang1026.tsubasax.model.SubscriptionUserinfoParser
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.concurrent.TimeUnit

sealed interface SubscriptionFetchResult {
    data class Updated(
        val body: ByteArray,
        val etag: String?,
        val userinfo: SubscriptionUserinfo?,
    ) : SubscriptionFetchResult

    data class NotModified(
        val etag: String?,
        val userinfo: SubscriptionUserinfo?,
    ) : SubscriptionFetchResult
}

sealed class SubscriptionFetchException(
    message: String,
    cause: Throwable? = null,
) : IOException(message, cause) {
    class InvalidUrl(
        message: String,
    ) : SubscriptionFetchException(message)

    class InsecureRedirect(
        message: String,
    ) : SubscriptionFetchException(message)

    class TooManyRedirects(
        maxRedirects: Int,
    ) : SubscriptionFetchException("Stopped after $maxRedirects redirects")

    class BodyTooLarge(
        maxBytes: Long,
    ) : SubscriptionFetchException("Subscription response body exceeds $maxBytes bytes")

    class HttpError(
        val code: Int,
    ) : SubscriptionFetchException("Unexpected HTTP status $code")
}

class SubscriptionFetcher(
    baseClient: OkHttpClient = defaultClient(),
    private val maxBodyBytes: Long = TsubasaConstants.MAX_SUBSCRIPTION_BODY_BYTES,
    private val maxRedirects: Int = DEFAULT_MAX_REDIRECTS,
    private val userAgent: String = DEFAULT_USER_AGENT,
) {
    private val client: OkHttpClient =
        baseClient
            .newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .build()

    fun fetch(
        rawUrl: String,
        etag: String? = null,
    ): SubscriptionFetchResult {
        val initialUrl =
            rawUrl.trim().toHttpUrlOrNull()
                ?: throw SubscriptionFetchException.InvalidUrl("Invalid subscription URL")
        validateScheme(initialUrl.scheme)

        var currentUrl = initialUrl
        var startedHttps = initialUrl.isHttps
        var redirects = 0

        while (true) {
            val reqBuilder =
                Request
                    .Builder()
                    .url(currentUrl)
                    .get()
                    .header("User-Agent", userAgent)
            if (!etag.isNullOrBlank() && isSameOrigin(initialUrl, currentUrl)) {
                reqBuilder.header("If-None-Match", etag.trim())
            }

            client.newCall(reqBuilder.build()).execute().use { response ->
                val code = response.code
                if (isRedirectStatus(code)) {
                    redirects++
                    val nextUrl = resolveRedirectTarget(currentUrl, response, startedHttps, redirects)
                    if (nextUrl.isHttps) {
                        startedHttps = true
                    }
                    currentUrl = nextUrl
                    return@use
                }

                return handleTerminalResponse(response, etag)
            }
        }
    }

    private fun resolveRedirectTarget(
        currentUrl: HttpUrl,
        response: Response,
        startedHttps: Boolean,
        redirects: Int,
    ): HttpUrl {
        if (redirects > maxRedirects) {
            throw SubscriptionFetchException.TooManyRedirects(maxRedirects)
        }
        val location = response.header("Location")?.trim().orEmpty()
        if (location.isEmpty()) {
            throw SubscriptionFetchException.InvalidUrl("Redirect response missing Location header")
        }
        val nextUrl =
            currentUrl.resolve(location)
                ?: throw SubscriptionFetchException.InvalidUrl("Invalid redirect target")
        validateScheme(nextUrl.scheme)
        if (startedHttps && !nextUrl.isHttps) {
            throw SubscriptionFetchException.InsecureRedirect("Refusing HTTPS to HTTP redirect downgrade")
        }
        return nextUrl
    }

    private fun handleTerminalResponse(
        response: Response,
        requestEtag: String?,
    ): SubscriptionFetchResult {
        val serverEtag = response.header("ETag")?.trim()?.ifEmpty { null }
        val userinfo = SubscriptionUserinfoParser.parse(response.header(HEADER_SUBSCRIPTION_USERINFO))

        return when (response.code) {
            HTTP_NOT_MODIFIED ->
                SubscriptionFetchResult.NotModified(
                    etag = serverEtag ?: requestEtag?.trim()?.ifEmpty { null },
                    userinfo = userinfo,
                )

            HTTP_OK -> {
                val body = readBodyLimited(response)
                SubscriptionFetchResult.Updated(
                    body = body,
                    etag = serverEtag,
                    userinfo = userinfo,
                )
            }

            else -> throw SubscriptionFetchException.HttpError(response.code)
        }
    }

    private fun readBodyLimited(response: Response): ByteArray {
        val body = response.body ?: return ByteArray(0)
        val contentLength = body.contentLength()
        if (contentLength > maxBodyBytes) {
            throw SubscriptionFetchException.BodyTooLarge(maxBodyBytes)
        }

        val out = ByteArrayOutputStream()
        val buffer = ByteArray(READ_BUFFER_SIZE)
        var totalRead = 0L
        body.byteStream().use { input ->
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                totalRead += read.toLong()
                if (totalRead > maxBodyBytes) {
                    throw SubscriptionFetchException.BodyTooLarge(maxBodyBytes)
                }
                out.write(buffer, 0, read)
            }
        }
        return out.toByteArray()
    }

    private fun validateScheme(scheme: String) {
        if (scheme != "http" && scheme != "https") {
            throw SubscriptionFetchException.InvalidUrl("Unsupported URL scheme: $scheme")
        }
    }

    private fun isRedirectStatus(code: Int): Boolean =
        code == 301 || code == 302 || code == 303 || code == 307 || code == 308

    private fun isSameOrigin(
        a: HttpUrl,
        b: HttpUrl,
    ): Boolean = a.scheme == b.scheme && a.host == b.host && a.port == b.port

    companion object {
        private const val DEFAULT_TIMEOUT_SECONDS = 15L
        private const val DEFAULT_MAX_REDIRECTS = 5
        private const val DEFAULT_USER_AGENT = "tsubasax-android"
        private const val HEADER_SUBSCRIPTION_USERINFO = "Subscription-Userinfo"
        private const val HTTP_OK = 200
        private const val HTTP_NOT_MODIFIED = 304
        private const val READ_BUFFER_SIZE = 8 * 1024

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
