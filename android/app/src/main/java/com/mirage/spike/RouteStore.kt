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
        Text("Route packs & voice", style = MaterialTheme.typography.headlineSmall)
        if (enabled && balance >= 0) {
            Text(if (balance == 1) "1 route credit left" else "$balance route credits left",
                color = colors.primary, fontWeight = FontWeight.Bold, modifier = Modifier.testTag("routeBalance"))
        }
        Text("Pay once per pack. No subscription or automatic refills.", fontWeight = FontWeight.SemiBold)
        Text("One credit covers one successful online route leg, from one stop to the next. Home to a café and back uses two. Distance and time do not change the cost.")
        Text("The first successful calculation, including a preview, uses credits. Pausing, resuming and failed calculations cost nothing. A changed route or a later recalculation can use more.",
            style = MaterialTheme.typography.bodyMedium)
        if (!enabled) {
            Text("Preview only. Purchases are off and your current trip is unchanged.",
                color = colors.primary, modifier = Modifier.testTag("storePreview"))
        } else {
            Text("Test purchases stay on this installation. Online searches require a balance and have separate limits. You can always select a saved place or drop a pin.",
                style = MaterialTheme.typography.bodyMedium)
            state.message?.let { Text(it, modifier = Modifier.testTag("storeStatus"), color = colors.primary) }
            TextButton(enabled = !state.busy, onClick = refresh, modifier = Modifier.testTag("refreshPacks")) {
                Text("Check balance and pending purchases")
            }
        }
        MirageCatalog.packs.forEach { (id, legs) ->
            val price = state.prices[id]
            val available = MirageCatalog.canBuy(id, enabled && hasActivity, state.busy, price)
            Card(Modifier.fillMaxWidth().testTag("offer_$id"),
                colors = CardDefaults.cardColors(containerColor =
                    if (legs == 10) colors.primaryContainer else colors.surfaceVariant)) {
                Column(Modifier.fillMaxWidth().padding(15.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("$legs route credits", style = MaterialTheme.typography.titleMedium)
                    Text("Up to ${legs / 2} round trips with one stop each.", style = MaterialTheme.typography.bodyMedium)
                    if (enabled) Text("Includes ${legs / 2} online place searches and $legs address lookups.",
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
        Text("Planned one-time upgrade for compatible phones. After a separate download, describe a trip in one request, such as “Drive to the café, stay 20 minutes, then go home.”")
        Text("Route credits are separate. This upgrade is not available to buy yet.",
            color = colors.primary, modifier = Modifier.testTag("assistantUnavailable"))
        OutlinedButton(onClick = close, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("closeStore")) {
            Text("Back to trip")
        }
    }
}
