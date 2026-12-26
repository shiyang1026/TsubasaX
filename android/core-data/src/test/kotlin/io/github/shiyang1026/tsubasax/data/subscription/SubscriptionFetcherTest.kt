package io.github.shiyang1026.tsubasax.data.subscription

import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class SubscriptionFetcherTest {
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
    fun fetchesSubscriptionWithEtagAndParsesUserinfo() {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .addHeader("ETag", "\"v1-etag\"")
                .addHeader("Subscription-Userinfo", "upload=1024; download=2048; total=10240; expire=1900000000")
                .setBody("tsubasa://pass@example.com:443#NodeA"),
        )

        val fetcher = SubscriptionFetcher()
        val result = fetcher.fetch(server.url("/sub").toString())
        assertTrue(result is SubscriptionFetchResult.Updated)
        val updated = result as SubscriptionFetchResult.Updated
        assertEquals("tsubasa://pass@example.com:443#NodeA", updated.body.decodeToString())
        assertEquals("\"v1-etag\"", updated.etag)
        assertNotNull(updated.userinfo)
        assertEquals(3072L, updated.userinfo!!.usedBytes)
        assertEquals(1900000000L, updated.userinfo!!.expireEpochSeconds)
    }

    @Test
    fun sendsIfNoneMatchAndHandles304NotModified() {
        server.enqueue(
            MockResponse()
                .setResponseCode(304)
                .addHeader("ETag", "\"v1-etag\"")
                .addHeader("Subscription-Userinfo", "upload=500; download=500; total=5000"),
        )

        val fetcher = SubscriptionFetcher()
        val result = fetcher.fetch(server.url("/sub").toString(), etag = "\"v1-etag\"")
        assertTrue(result is SubscriptionFetchResult.NotModified)
        val notMod = result as SubscriptionFetchResult.NotModified
        assertEquals("\"v1-etag\"", notMod.etag)
        assertEquals(1000L, notMod.userinfo?.usedBytes)

        val recorded = server.takeRequest()
        assertEquals("\"v1-etag\"", recorded.getHeader("If-None-Match"))
    }

    @Test
    fun okResponseWithoutEtagDoesNotReusePreviousEtag() {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody("tsubasa://pass@example.com:443#NodeB"),
        )

        val fetcher = SubscriptionFetcher()
        val result = fetcher.fetch(server.url("/sub").toString(), etag = "\"old-etag\"")
        assertTrue(result is SubscriptionFetchResult.Updated)
        val updated = result as SubscriptionFetchResult.Updated
        assertNull(updated.etag)
    }

    @Test(expected = SubscriptionFetchException.BodyTooLarge::class)
    fun rejectsResponseBodyExceedingLimit() {
        server.enqueue(
            MockResponse()
                .setResponseCode(200)
                .setBody("X".repeat(2048)),
        )

        val fetcher = SubscriptionFetcher(maxBodyBytes = 1024L)
        fetcher.fetch(server.url("/large").toString())
    }

    @Test(expected = SubscriptionFetchException.InsecureRedirect::class)
    fun refusesHttpsToHttpDowngradeRedirect() {
        val interceptingClient =
            OkHttpClient
                .Builder()
                .addInterceptor(
                    Interceptor { chain ->
                        Response
                            .Builder()
                            .request(chain.request())
                            .protocol(Protocol.HTTP_1_1)
                            .code(302)
                            .message("Found")
                            .header("Location", "http://insecure.example.com/sub")
                            .body("".toResponseBody("text/plain".toMediaType()))
                            .build()
                    },
                ).build()

        val fetcher = SubscriptionFetcher(baseClient = interceptingClient)
        fetcher.fetch("https://secure.example.com/sub")
    }

    @Test(expected = SubscriptionFetchException.TooManyRedirects::class)
    fun stopsAfterMaxRedirects() {
        repeat(4) { idx ->
            server.enqueue(
                MockResponse()
                    .setResponseCode(302)
                    .addHeader("Location", "/step-${idx + 1}"),
            )
        }
        val fetcher = SubscriptionFetcher(maxRedirects = 3)
        fetcher.fetch(server.url("/step-0").toString())
    }
}
