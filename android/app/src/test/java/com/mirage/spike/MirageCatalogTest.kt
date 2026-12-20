package com.mirage.spike

import org.junit.Assert.*
import org.junit.Test

class MirageCatalogTest {
    @Test fun onlyTheThreeRefillsAreConsumable() {
        assertEquals(listOf(4, 10, 30), MirageCatalog.packs.values.toList())
        assertFalse(MirageCatalog.canBuy(MirageCatalog.ASSISTANT, true, false, "€12.90"))
        assertFalse(MirageCatalog.canBuy("credits_500", true, false, "€12.90"))
    }
    @Test fun requireLiveOfferAndIdleCheckout() {
        val id = "mirage_routes_10"
        assertFalse(MirageCatalog.canBuy(id, false, false, "£8.99"))
        assertFalse(MirageCatalog.canBuy(id, true, true, "£8.99"))
        assertFalse(MirageCatalog.canBuy(id, true, false, null))
        assertFalse(MirageCatalog.canBuy(id, true, false, " "))
        assertTrue(MirageCatalog.canBuy(id, true, false, "£8.99"))
    }
    @Test fun unknownBalanceDoesNotImplyExhaustion() {
        assertEquals("Route packs", MirageCatalog.balanceLabel(-1))
        assertEquals("Get route credits", MirageCatalog.balanceLabel(0))
        assertEquals("1 credit left · Refill", MirageCatalog.balanceLabel(1))
        assertEquals("3 credits · Refill", MirageCatalog.balanceLabel(3))
    }
}
