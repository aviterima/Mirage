# Mirage gateway and Android purchase pilot

The server keeps the Google web-service key out of the Android client. The map display uses a separate Android Maps SDK key restricted to the app’s package and signing certificate. Use a test environment with Google Cloud billing limits and server-side API restrictions. Keep credentials in a managed secret store.

## Operating modes

- **Existing test gateway**. When `PLAY_CHECKOUT` is unset, the old `installs` collection and the per-request debit remain in use. The default test grant is 200 requests per installation. Purchases are disabled. Keep this environment private.
- **Play pilot**. Set `PLAY_CHECKOUT=true` only on a separate, isolated license-testing deployment. New wallets have zero credits. Balances in `playWallets` never inherit test credits. Use only Play license testers and test payment instruments. The switch enables the actual Play verification and consumption paths. Do not turn it on for the public release.

The pilot requires Firestore, a service identity permitted to verify and consume purchases in the Android Publisher API, and an HTTPS deployment. Set `GOOGLE_MAPS_KEY` for an existing project enabled for Directions (Legacy), Geocoding and Places (New). A new Cloud project requires migration to the Routes API first. Configure Android with its own restricted Maps SDK key, the HTTPS `MIRAGE_API_BASE` and the matching checkout build flag. For Google Play use `com.erikaai.mirage` and the Play signing certificate.

## Purchase contract

The app sends its UUID in `X-Mirage-Install`. For each purchase it also sets Play’s obfuscated account ID to the lowercase SHA-256 hex digest of the UTF-8 lowercase UUID. This binds a token to its original installation during the pilot. An installation UUID alone is not authenticated identity.

- `GET /v1/credits` returns `credits`, `checkoutEnabled` and `packageName`. Require a positive readiness flag and matching package before starting checkout.
- `POST /v1/purchase` takes JSON fields `productId` and `purchaseToken`. The server accepts only `mirage_routes_4`, `mirage_routes_10` and `mirage_routes_30`. Set them up as single-quantity consumable one-time products. No assistant entitlement is available in this pilot.
- A verified purchase atomically writes a token-hash receipt and adds credits once, then calls Google Play to consume the purchase for repeat sales. A retry with the same token and account completes a missed consumption step or returns the current balance. Treat only `verified: true` with a numeric `credits` balance as confirmed. Refresh unconsumed purchases on reconnect. Never grant credits locally.
- Responses from the map proxy include the `X-Mirage-Credits` balance when available. A 402 means insufficient credits for the request. A 429 means a pooled service limit was reached. Display the returned message and offer pins or saved places when search allowance runs out.

## What a test pack covers

A successful new directions response costs one credit per leg, including when requested for a preview. A request with two intermediate stops uses three credits. The gateway accepts up to ten intermediate stops per request. Standard driving requests omit live traffic. A matching route identified by normalized origin, destination, waypoints, travel mode and transit preference can be requested up to twice more in the following 30 minutes without another credit, including after the balance reaches zero. A later calculation can cost credits again. The short-term deduplication ledger stores request digests and counters, never route responses. Expired entries are pruned on the next successful new debit.

The pilot limits all external attempts, including failures. A failed calculation spends no route credit. Search and lookup requests require a positive balance and spend no route credits.

| Product | Legs | Place searches | Address lookups | Directions attempts |
| --- | ---: | ---: | ---: | ---: |
| mirage_routes_4 | 4 | 2 | 4 | 16 |
| mirage_routes_10 | 10 | 5 | 10 | 40 |
| mirage_routes_30 | 30 | 15 | 30 | 120 |

Each allowance pools across purchases. The attempts allowance includes initial calculations, duplicate requests and retries. Exhausted attempts may need support even when route credits remain. Before paid release, meter real costs, add authenticated support and recovery, and remove any possibility of stranding paid credits after technical failures.

## Tests and release conditions

Run `node --check server/index.js` and `node --test server/store.test.mjs` from the repository root with Node 20 or newer. The tests use an in-memory transaction fixture. They make no actual purchases or Maps requests. Run integration tests with Firestore, Play license testers and the real Android app before marketing any paid feature.

Before public sales, add a stable authenticated customer account, purchase recovery across devices, anti-abuse controls, automated retry for outstanding consumption, and reconciliation of refunds, revocations and voided purchases. Exclude coordinate-bearing request URLs and billing tokens from logs. Validate the current limits and Maps licensing against the customer-facing offer. The prototype does not implement full account restoration or guarantee a particular gross margin.

Google references include [purchase verification](https://developer.android.com/google/play/billing/security), [purchase state](https://developers.google.com/android-publisher/api-ref/rest/v3/purchases.products) and [consumption](https://developers.google.com/android-publisher/api-ref/rest/v3/purchases.products/consume).
