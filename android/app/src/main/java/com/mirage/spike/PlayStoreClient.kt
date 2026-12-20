package com.mirage.spike

import android.app.Activity
import android.content.Context
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingFlowParams
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.PendingPurchasesParams
import com.android.billingclient.api.ProductDetails
import com.android.billingclient.api.Purchase
import com.android.billingclient.api.QueryProductDetailsParams
import com.android.billingclient.api.QueryPurchasesParams
import com.mirage.spike.engine.ApiConfig
import com.mirage.spike.engine.CreditsState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okio.ByteString.Companion.encodeUtf8
import org.json.JSONObject
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

data class StoreState(
    val prices: Map<String, String> = emptyMap(),
    val busy: Boolean = false,
    val message: String? = null,
    val assistantOwned: Boolean = false,
)

/**
 * Main-thread, activity-scoped client. The gateway verifies, credits and consumes each
 * completed pack. Play returns unconsumed purchases on later starts after interruptions.
 * Never persist tokens in app preferences or infer a balance from a product ID.
 */
class PlayStoreClient(context: Context, private val api: ApiConfig) {
    private val app = context.applicationContext
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val operations = Mutex()
    private val mutable = MutableStateFlow(StoreState())
    val state: StateFlow<StoreState> = mutable.asStateFlow()
    private val gateway = api.hostedBase?.toHttpUrlOrNull()?.takeIf {
        it.isHttps && it.username.isEmpty() && it.password.isEmpty() &&
            it.query == null && it.fragment == null && api.installId.isNotBlank()
    }
    private val accountId = api.installId.lowercase().encodeUtf8().sha256().hex()
    private val http by lazy {
        OkHttpClient.Builder().callTimeout(15, TimeUnit.SECONDS)
            .followRedirects(false).followSslRedirects(false).build()
    }
    private val billing: BillingClient? =
        if (BuildConfig.PLAY_CHECKOUT && gateway != null) {
            BillingClient.newBuilder(app)
                .setListener { result, purchases -> onPurchase(result, purchases.orEmpty()) }
                .enablePendingPurchases(PendingPurchasesParams.newBuilder().enableOneTimeProducts().build())
                .enableAutoServiceReconnection()
                .build()
        } else null
    private var closed = false
    private var waitingForPlay = false
    private var pending = false

    fun start() = refresh()

    /** Refresh on resume, including returns from Play or pending-payment approval. */
    fun refresh() {
        if (closed) return
        if (billing == null) {
            mutable.value = StoreState(message = "Purchases are unavailable in this build.")
            return
        }
        if (!operations.isLocked) sync(emptyList(), null)
    }

    fun close() {
        closed = true
        scope.cancel()
        billing?.endConnection()
    }

    private fun onPurchase(result: BillingResult, purchases: List<Purchase>) {
        scope.launch {
            waitingForPlay = false
            when (result.responseCode) {
                BillingClient.BillingResponseCode.OK -> sync(purchases, null)
                BillingClient.BillingResponseCode.ITEM_ALREADY_OWNED ->
                    sync(emptyList(), "Checking your previous purchase…")
                BillingClient.BillingResponseCode.USER_CANCELED ->
                    mutable.value = mutable.value.copy(busy = false, message = "Purchase canceled.")
                else -> sync(emptyList(), "Google Play couldn't confirm checkout. Check your balance before retrying.")
            }
        }
    }

    private fun sync(reported: List<Purchase>, notice: String?) {
        val client = billing ?: return
        scope.launch {
            operations.withLock {
                mutable.value = StoreState(busy = true, message = notice ?: "Checking purchases…")
                try {
                    if (!checkGateway()) {
                        unavailable()
                        return@withLock
                    }
                    connect(client)
                    val purchases = (owned(client) + reported).distinctBy { it.purchaseToken }
                        .filter { it.products.size == 1 && it.products.first() in MirageCatalog.packs }
                    pending = purchases.any { it.purchaseState == Purchase.PurchaseState.PENDING }
                    val completed = purchases.filter { it.purchaseState == Purchase.PurchaseState.PURCHASED }
                    for (purchase in completed) {
                        check(purchase.purchaseToken.isNotBlank())
                        val response = request(JSONObject().put("productId", purchase.products.single())
                            .put("purchaseToken", purchase.purchaseToken))
                        check(response.opt("verified") == true)
                        reportCredits(response)
                    }
                    if (completed.isNotEmpty() && !checkGateway()) {
                        unavailable()
                        return@withLock
                    }
                    val prices = if (pending) emptyMap() else products(client, MirageCatalog.packs.keys)
                        .mapNotNull { item -> item.oneTimePurchaseOfferDetails?.let {
                            item.productId to it.formattedPrice
                        } }.toMap()
                    val message = when {
                        pending -> "Payment is pending. Your balance will update when Google Play confirms it."
                        completed.isNotEmpty() -> "Purchase verified. Your balance has been updated."
                        prices.isEmpty() -> "Google Play has no route packs available for this account."
                        else -> notice
                    }
                    waitingForPlay = false
                    mutable.value = StoreState(prices = prices, message = message)
                } catch (e: Exception) {
                    if (e is CancellationException && e !is TimeoutCancellationException) throw e
                    mutable.value = StoreState(message = "Couldn't check purchases. Reconnect and refresh before buying again.")
                }
            }
        }
    }

    /** Fetch a fresh Play offer and require its price to match what the user tapped. */
    fun buy(activity: Activity, id: String) {
        val client = billing ?: return
        if (closed || waitingForPlay || pending || operations.isLocked || id !in MirageCatalog.packs) return
        val shown = mutable.value.prices[id] ?: return
        scope.launch {
            operations.withLock {
                mutable.value = mutable.value.copy(busy = true, message = "Checking the price with Google Play…")
                try {
                    if (!checkGateway()) {
                        unavailable()
                        return@withLock
                    }
                    connect(client)
                    val details = products(client, setOf(id)).singleOrNull { it.productId == id }
                    val offer = details?.oneTimePurchaseOfferDetails
                    if (details == null || offer == null || offer.formattedPrice != shown) {
                        sync(emptyList(), "The offer changed. Review the current price before buying.")
                        return@withLock
                    }
                    if (activity.isFinishing || activity.isDestroyed) {
                        mutable.value = mutable.value.copy(busy = false, message = "Reopen the store to continue.")
                        return@withLock
                    }
                    val product = BillingFlowParams.ProductDetailsParams.newBuilder().setProductDetails(details)
                    offer.offerToken?.takeIf { it.isNotBlank() }?.let { product.setOfferToken(it) }
                    val params = BillingFlowParams.newBuilder().setObfuscatedAccountId(accountId)
                        .setProductDetailsParamsList(listOf(product.build())).build()
                    waitingForPlay = true
                    val result = client.launchBillingFlow(activity, params)
                    if (!result.ok()) onPurchase(result, emptyList())
                } catch (e: Exception) {
                    if (e is CancellationException && e !is TimeoutCancellationException) throw e
                    waitingForPlay = false
                    mutable.value = StoreState(message = "Checkout is unavailable. Refresh to check for purchases.")
                }
            }
        }
    }

    private fun unavailable() {
        mutable.value = StoreState(message = "Route purchases are unavailable on this server.")
    }

    private suspend fun connect(client: BillingClient) {
        if (client.isReady) return
        val connected = withTimeout(20_000) {
            suspendCancellableCoroutine<Boolean> { continuation ->
                client.startConnection(object : BillingClientStateListener {
                    override fun onBillingSetupFinished(result: BillingResult) {
                        if (continuation.isActive) continuation.resume(result.ok())
                    }
                    override fun onBillingServiceDisconnected() = Unit // Automatic reconnection on next request.
                })
            }
        }
        check(connected)
    }

    private suspend fun products(client: BillingClient, ids: Set<String>): List<ProductDetails> {
        val params = QueryProductDetailsParams.newBuilder().setProductList(ids.map {
            QueryProductDetailsParams.Product.newBuilder().setProductId(it)
                .setProductType(BillingClient.ProductType.INAPP).build()
        }).build()
        return withTimeout(20_000) {
            suspendCancellableCoroutine<List<ProductDetails>?> { continuation ->
                client.queryProductDetailsAsync(params) { result, payload ->
                    if (continuation.isActive) continuation.resume(
                        if (result.ok()) payload.productDetailsList.filter { it.productId in ids } else null
                    )
                }
            } ?: error("Offer query failed")
        }
    }

    private suspend fun owned(client: BillingClient): List<Purchase> {
        val params = QueryPurchasesParams.newBuilder().setProductType(BillingClient.ProductType.INAPP).build()
        return withTimeout(20_000) {
            suspendCancellableCoroutine<List<Purchase>?> { continuation ->
                client.queryPurchasesAsync(params) { result, purchases ->
                    if (continuation.isActive) continuation.resume(if (result.ok()) purchases else null)
                }
            } ?: error("Purchase query failed")
        }
    }

    private fun BillingResult.ok() = responseCode == BillingClient.BillingResponseCode.OK

    private suspend fun checkGateway(): Boolean {
        val status = request()
        if (status.opt("checkoutEnabled") != true || status.optString("packageName") != app.packageName) return false
        return reportCredits(status)
    }

    private fun reportCredits(response: JSONObject): Boolean {
        val balance = response.optInt("credits", -1)
        if (balance < 0) return false
        CreditsState.report(balance.toString())
        return true
    }

    private suspend fun request(body: JSONObject? = null): JSONObject = withContext(Dispatchers.IO) {
        val endpoint = if (body == null) "credits" else "purchase"
        val url = checkNotNull(gateway).newBuilder().addPathSegments("v1/$endpoint").build()
        val request = Request.Builder().url(url)
        api.headers().forEach { (key, value) -> request.header(key, value) }
        if (body != null) request.post(body.toString().toRequestBody("application/json".toMediaType()))
        http.newCall(request.build()).execute().use { response ->
            check(response.isSuccessful)
            JSONObject(checkNotNull(response.body).string())
        }
    }
}
