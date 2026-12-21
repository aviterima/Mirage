package com.mirage.spike.engine

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import com.mirage.spike.BuildConfig
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import okio.ByteString.Companion.toByteString

/**
 * Where the billable Google web APIs (Directions, Places, Geocoding) are reached.
 *
 * DIRECT: Play uses the configured key and installed APK identity. Only debug accepts a user key.
 * HOSTED: the app calls Mirage's own gateway, which holds the Google key server-side, meters
 *         each request against the install's credits and returns the same Google JSON.
 *
 * The Android Maps SDK reads the manifest key separately. Google Cloud must restrict
 * the key to the application ID, signing certificate and permitted APIs.
 */
class ApiConfig private constructor(
    hostedBase: String?,
    val directKey: String,
    val installId: String,
    private val androidHeaders: Map<String, String>,
) {
    constructor(hostedBase: String?, directKey: String, installId: String) :
        this(hostedBase, directKey, installId, emptyMap())

    enum class Mode { DIRECT, HOSTED }

    val hostedBase: String? = hostedBase?.trim()?.trimEnd('/')?.takeIf { it.isNotBlank() }
    val mode: Mode get() = if (hostedBase != null) Mode.HOSTED else Mode.DIRECT
    /** Can routing/search work at all? */
    val enabled: Boolean get() = mode == Mode.HOSTED || directKey.isNotBlank()
    // Only unmetered debug fixtures / direct debug mode offer remote type-ahead.
    val remoteTypeahead: Boolean get() = enabled && mode == Mode.DIRECT && androidHeaders.isEmpty()

    fun directionsUrl(query: String): String =
        if (mode == Mode.HOSTED) "$hostedBase/v1/directions?$query"
        else "https://maps.googleapis.com/maps/api/directions/json?$query&key=$directKey"

    fun geocodeUrl(query: String): String =
        if (mode == Mode.HOSTED) "$hostedBase/v1/geocode?$query"
        else "https://maps.googleapis.com/maps/api/geocode/json?$query&key=$directKey"

    fun placesSearchUrl(): String =
        if (mode == Mode.HOSTED) "$hostedBase/v1/places/searchText"
        else "https://places.googleapis.com/v1/places:searchText"

    /** Hosted requests carry only the installation ID, never Google's credentials. */
    fun headers(places: Boolean = false): Map<String, String> =
        if (mode == Mode.HOSTED) mapOf("X-Mirage-Install" to installId)
        else if (places && enabled) androidHeaders + ("X-Goog-Api-Key" to directKey) else androidHeaders

    /** Apply credentials only at the intended endpoint. Never forward them on a redirect. */
    internal fun newMapCall(client: OkHttpClient, request: Request, places: Boolean = false): Call {
        val transport = if (mode == Mode.DIRECT) {
            val url = request.url
            val expectedHost = if (places) "places.googleapis.com" else "maps.googleapis.com"
            require(url.isHttps && url.port == 443 && url.host == expectedHost) { "Unexpected Maps endpoint" }
            check(enabled && (BuildConfig.DEBUG || androidHeaders.isNotEmpty())) { "Maps identity unavailable" }
            client.newBuilder().followRedirects(false).followSslRedirects(false).build()
        } else client
        val authenticated = request.newBuilder()
        headers(places).forEach { (key, value) -> authenticated.header(key, value) }
        return transport.newCall(authenticated.build())
    }

    companion object {
        /** The gateway reports the install's remaining credits on every response. */
        const val CREDITS_HEADER = "X-Mirage-Credits"
        val NONE = ApiConfig(null, "", "")

        /** Resolve once during app setup, never from caller-supplied signing data. */
        fun forInstalledApp(context: Context, userKey: String, installId: String): ApiConfig {
            val gateway = BuildConfig.MIRAGE_API_BASE
            if (gateway.isNotBlank()) return ApiConfig(gateway, "", installId)
            if (BuildConfig.PLAY_CHECKOUT) return NONE // Paid builds cannot fall back to Direct.
            if (BuildConfig.DEBUG) return ApiConfig(null, userKey.ifBlank { BuildConfig.MAPS_API_KEY }, installId)
            val certificate = runCatching { currentCertificate(context) }.getOrNull()
            return directRelease(BuildConfig.MAPS_API_KEY, installId, context.packageName, certificate)
        }

        @Suppress("DEPRECATION") // minSdk 26, signingInfo was introduced in API 28.
        private fun currentCertificate(context: Context): ByteArray? {
            val manager = context.packageManager
            val name = context.packageName
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
                return manager.getPackageInfo(name, PackageManager.GET_SIGNATURES)
                    .signatures?.singleOrNull()?.toByteArray()
            }
            val info = manager.getPackageInfo(name, PackageManager.GET_SIGNING_CERTIFICATES)
                .signingInfo ?: return null
            // Rotation history is oldest first. A multi-signed APK has no single identity.
            if (info.hasMultipleSigners()) return null
            return info.signingCertificateHistory?.lastOrNull()?.toByteArray()
        }

        internal fun directRelease(key: String, installId: String, packageName: String, certificate: ByteArray?): ApiConfig {
            if (key.isBlank() || packageName.isBlank() || certificate == null || certificate.isEmpty()) return NONE
            // Maps expects uppercase SHA-1 hex of the installed signer, with no colons.
            val fingerprint = certificate.toByteString().sha1().hex().uppercase()
            return ApiConfig(null, key, installId, mapOf(
                "X-Android-Package" to packageName,
                "X-Android-Cert" to fingerprint,
            ))
        }
    }
}

/** Remaining hosted credits (-1 = unknown / not hosted), for the Setup screen. */
object CreditsState {
    private val _credits = MutableStateFlow(-1)
    val credits: StateFlow<Int> = _credits.asStateFlow()
    fun report(headerValue: String?) { headerValue?.toIntOrNull()?.let { _credits.value = it } }
}

data class ApiCheck(val api: String, val ok: Boolean, val detail: String)
