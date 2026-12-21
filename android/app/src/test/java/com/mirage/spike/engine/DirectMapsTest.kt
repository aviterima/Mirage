package com.mirage.spike.engine

import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class DirectMapsTest {
    private val key = "fixture-only"
    private val app = "example.fixture"
    private val direct = ApiConfig.directRelease(key, "install", app, "abc".toByteArray())

    @Test fun everyDirectClientUsesTheInstalledIdentityAndDoesNotRetryARejection() = runBlocking {
        // Synthetic responses intercepted before DNS. Never exercise an actual Google service.
        val requests = mutableListOf<Request>()
        val client = OkHttpClient.Builder().addInterceptor { chain ->
            val request = chain.request()
            requests.add(request)
            Response.Builder().request(request).protocol(Protocol.HTTP_1_1)
                .code(403).message("Denied").body("{}".toResponseBody()).build()
        }.build()
        val results = KeyTester(direct, client).test()
        assertEquals(3, results.size)
        assertTrue(results.none { it.ok })
        assertEquals(3, requests.size)
        assertEquals(setOf("/maps/api/geocode/json", "/maps/api/directions/json", "/v1/places:searchText"),
            requests.map { it.url.encodedPath }.toSet())
        for (request in requests) {
            assertEquals(app, request.header("X-Android-Package"))
            assertEquals("A9993E364706816ABA3E25717850C26C9CD0D89D", request.header("X-Android-Cert"))
            assertNull(request.header("X-Mirage-Install"))
            if (request.url.host == "places.googleapis.com") {
                assertEquals(key, request.header("X-Goog-Api-Key"))
                assertNull(request.url.queryParameter("key"))
            } else {
                assertEquals("maps.googleapis.com", request.url.host)
                assertNull(request.header("X-Goog-Api-Key"))
                assertEquals(key, request.url.queryParameter("key"))
            }
        }
    }

    @Test fun absentSignerOrKeyNeverEnablesDirectCalls() {
        for (cfg in listOf(
            ApiConfig.directRelease(key, "install", app, null),
            ApiConfig.directRelease(key, "install", app, byteArrayOf()),
            ApiConfig.directRelease("", "install", app, byteArrayOf(1)),
        )) {
            assertFalse(cfg.enabled)
            assertTrue(cfg.headers(places = true).isEmpty())
            assertFalse(cfg.remoteTypeahead)
        }
    }

    @Test fun directHeadersCannotBeAttachedToOtherDestinations() {
        val client = OkHttpClient()
        for (url in listOf("https://maps.googleapis.com.example.invalid/", "http://maps.googleapis.com/",
            "https://maps.googleapis.com:8443/", "https://example.invalid/")) {
            assertThrows(IllegalArgumentException::class.java) {
                direct.newMapCall(client, Request.Builder().url(url).build())
            }
        }
    }

    @Test fun hostedQueriesOnlySendInstallationIdentity() {
        val cfg = ApiConfig("https://gateway.example.invalid", key, "fixture")
        val request = cfg.newMapCall(OkHttpClient(), Request.Builder().url(cfg.placesSearchUrl()).build(), true).request()
        assertEquals("fixture", request.header("X-Mirage-Install"))
        assertNull(request.header("X-Android-Package"))
        assertNull(request.header("X-Android-Cert"))
        assertNull(request.header("X-Goog-Api-Key"))
        assertFalse(cfg.remoteTypeahead)
    }
}
