package com.mirage.spike

import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

class RouteOffersTest {
    @get:Rule val compose = createComposeRule()
    @Test fun previewDoesNotSell() {
        compose.setContent {
            MaterialTheme { RouteOffers(StoreState(), 0, false, true, {}, { error("No checkout") }, {}) }
        }
        compose.onNodeWithTag("storePreview").assertExists()
        MirageCatalog.packs.keys.forEach {
            compose.onNodeWithTag("buy_$it").performScrollTo().assertIsNotEnabled()
        }
        compose.onNodeWithTag("assistantUnavailable").performScrollTo().assertIsDisplayed()
    }
    @Test fun onlyListedPlayOffersCanOpen() {
        var bought = ""
        val product = "mirage_routes_10"
        compose.setContent {
            MaterialTheme {
                RouteOffers(StoreState(prices = mapOf(product to "€9.49")), 1, true, true,
                    {}, { bought = it }, {})
            }
        }
        compose.onNodeWithTag("buy_mirage_routes_4").assertIsNotEnabled()
        compose.onNodeWithTag("buy_$product").performScrollTo().assertTextContains("€9.49", substring = true).performClick()
        compose.runOnIdle { assertEquals(product, bought) }
    }
}
