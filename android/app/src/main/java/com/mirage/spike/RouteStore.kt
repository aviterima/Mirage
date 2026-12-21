package com.mirage.spike

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.mirage.spike.engine.ApiConfig

internal fun testRequestLabel(balance: Int): String = when {
    balance < 0 -> "Your test allowance appears after the first online request."
    balance == 1 -> "1 test request left"
    else -> "$balance test requests left"
}

private tailrec fun Context.checkoutActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.checkoutActivity()
    else -> null
}

/** Remain connected across dismissal. A pending order can complete outside the sheet. */
@Composable
internal fun rememberRouteStore(api: ApiConfig): PlayStoreClient {
    val app = LocalContext.current.applicationContext
    val owner = LocalLifecycleOwner.current
    val store = remember(app, api, owner) { PlayStoreClient(app, api) }
    DisposableEffect(store) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) store.refresh()
        }
        store.start()
        owner.lifecycle.addObserver(observer)
        onDispose {
            owner.lifecycle.removeObserver(observer)
            store.close()
        }
    }
    return store
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun RouteStoreSheet(store: PlayStoreClient, balance: Int, onDismiss: () -> Unit) {
    val state by store.state.collectAsState()
    val activity = LocalContext.current.checkoutActivity()
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        RouteOffers(state, balance, BuildConfig.PLAY_CHECKOUT, activity != null, store::refresh,
            { id -> activity?.let { store.buy(it, id) } }, onDismiss)
    }
}

@Composable
internal fun RouteOffers(
    state: StoreState, balance: Int, enabled: Boolean, hasActivity: Boolean,
    refresh: () -> Unit, buy: (String) -> Unit, close: () -> Unit
) {
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().navigationBarsPadding().verticalScroll(rememberScrollState())
        .padding(start = 20.dp, end = 20.dp, bottom = 24.dp).testTag("routeStore"),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(if (enabled) "Route packs & voice" else "Free test & voice", style = MaterialTheme.typography.headlineSmall)
        if (enabled && balance >= 0) {
            Text(if (balance == 1) "1 route credit left" else "$balance route credits left",
                color = colors.primary, fontWeight = FontWeight.Bold, modifier = Modifier.testTag("routeBalance"))
        }
        if (!enabled) {
            Text("Purchases are disabled. You can test Mirage without payment.",
                color = colors.primary, modifier = Modifier.testTag("storePreview"))
            if (BuildConfig.MIRAGE_API_BASE.isNotBlank()) {
                Text(testRequestLabel(balance), fontWeight = FontWeight.SemiBold, modifier = Modifier.testTag("routeBalance"))
                Text("Each online place search, address lookup or directions request through Mirage uses one test request. Previews, repeats and failed attempts can count. One trip may use several requests.")
                Text("Use Search to look up a place. Typing, choosing a saved place or dropping a pin uses no online search. If your allowance runs out, try Place mode with a pin.")
            }
            Text("Example packs only", style = MaterialTheme.typography.titleMedium)
            Text("These examples do not affect your test allowance and cannot be purchased.")
        } else {
            Text("Pay once per pack. No subscription or automatic refills.", fontWeight = FontWeight.SemiBold)
            Text("One credit covers one successful online route leg, from one stop to the next. Home to a café and back uses two. Distance and time do not change the cost.")
            Text("The first successful calculation uses a credit even if you only preview it. One identical request within 30 minutes is included. Changed or later routes can cost credits. Pausing and failed calculations use no credits.",
                style = MaterialTheme.typography.bodyMedium)
            Text("Test packs are tied to this installation. Use the Search key for online places while you have credits. Saved places and pins need no online search. Searches and route attempts have limits, including retries.",
                style = MaterialTheme.typography.bodyMedium)
            state.message?.let { Text(it, modifier = Modifier.testTag("storeStatus"), color = colors.primary) }
            TextButton(enabled = !state.busy, onClick = refresh, modifier = Modifier.testTag("refreshPacks")) {
                Text("Check balance and pending purchases")
            }
        }
        var example by remember { mutableStateOf(false) }
        if (enabled) OutlinedButton(onClick = { example = !example }, modifier = Modifier.testTag("storeExample")) {
            Text(if (example) "Hide example" else "How many credits would I use?")
        }
        if (example) {
            Text("Home → café · 1 credit\nStay for 20 minutes · 0 credits\nCafé → office · 1 credit\nOffice → home · 1 credit",
                style = MaterialTheme.typography.bodyMedium)
            Text("Total for three new legs · 3 credits", fontWeight = FontWeight.Bold)
            Text("This example uses no credits and does not start a trip.", style = MaterialTheme.typography.bodySmall)
        }
        MirageCatalog.packs.forEach { (id, legs) ->
            val price = state.prices[id]
            val available = MirageCatalog.canBuy(id, enabled && hasActivity, state.busy, price)
            Card(Modifier.fillMaxWidth().testTag("offer_$id"),
                colors = CardDefaults.cardColors(containerColor =
                    if (legs == 10) colors.primaryContainer else colors.surfaceVariant)) {
                Column(Modifier.fillMaxWidth().padding(15.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(if (enabled) "$legs route credits" else "Example · $legs route credits", style = MaterialTheme.typography.titleMedium)
                    Text("Up to ${legs / 2} round trips with one stop each.", style = MaterialTheme.typography.bodyMedium)
                    if (enabled) Text("Includes ${legs / 2} place searches, $legs address lookups and up to ${5 * legs / 2} route attempts.",
                        style = MaterialTheme.typography.bodySmall)
                    Button(onClick = { if (available) buy(id) }, enabled = available,
                        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("buy_$id")) {
                        Text(when {
                            !enabled -> "Purchases off"
                            state.busy -> "Checking…"
                            available -> "Get $legs credits · $price"
                            else -> "Currently unavailable"
                        })
                    }
                }
            }
        }
        HorizontalDivider()
        Text("On-device voice", style = MaterialTheme.typography.titleLarge)
        Text("Included • Dictate places and edit the text before searching.")
        Text("Conversational planning", style = MaterialTheme.typography.titleMedium)
        Text("Conversational planning is unavailable in this build.",
            color = colors.primary, modifier = Modifier.testTag("assistantUnavailable"))
        OutlinedButton(onClick = close, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("closeStore")) {
            Text("Back to trip")
        }
    }
}
