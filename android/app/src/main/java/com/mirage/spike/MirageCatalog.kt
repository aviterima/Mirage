package com.mirage.spike

/** Product IDs only. Checkout must use the price returned by Google Play. */
object MirageCatalog {
    val packs = linkedMapOf("mirage_routes_4" to 4, "mirage_routes_10" to 10, "mirage_routes_30" to 30).toMap()
    const val ASSISTANT = "mirage_assistant"

    fun balanceLabel(balance: Int): String = when {
        balance < 0 -> "Route packs"
        balance == 0 -> "Get route credits"
        balance == 1 -> "1 credit left · Refill"
        else -> "$balance credits · Refill"
    }

    fun legCount(n: Int) = if (n == 1) "1 leg" else "$n legs"

    fun canBuy(id: String, enabled: Boolean, busy: Boolean, price: String?) =
        enabled && !busy && !price.isNullOrBlank() && packs.containsKey(id)
}
