# Mirage GPS Route Simulator

Play application ID `com.erikaai.mirage`. Free install. Category Tools. Default locale en-US. No recurring plan.

| One-time product | Display name | US price | Store description |
| --- | --- | --- | --- |
| mirage_routes_4 | 4 Mirage route credits | $4.99 | Plan four online route legs. Includes two place searches and four address lookups. |
| mirage_routes_10 | 10 Mirage route credits | $9.99 | Plan ten online route legs. Includes five place searches and ten address lookups. |

These are proposed products for a future billing release. Leave every offer inactive during the free preview. For paid routing, configure each offer as a single-quantity, repeatable purchase. Google Play provides localized prices. The server consumes credited purchases.

## Future checkout test

For authorized license testers only. Use the Android and gateway instructions in server/README.md. The ordinary build presents a preview without billing. Keep all offers inactive until the matching billing build, server and payments profile are ready. Provide review access and test credentials through the private Play Console fields when needed. Do not put them in this repository.

The store description is for the paid-routing configuration after release checks. Test receipts are bound to the current installation. Verify durable accounts, refund handling, privacy, reviewer access, policy and permissions before public release. Supply current unedited app captures with sample data.

## Volunteer preview

Use the shared title and short description with the files in `preview/`. Purchases stay off for all volunteers. Do not request payment details. Keep any later checkout tests separate and limited to Play license testers with test instruments.

### Build the free preview

Use a private machine with a full checkout, Android SDK 36, JDK 17 and Python 3. Export `MIRAGE_UPLOAD_KEYSTORE` as the absolute path of the upload keystore outside the repository, `MIRAGE_UPLOAD_ALIAS` as its alias and `MIRAGE_PLAY_MAPS_API_KEY` as the separate Android-restricted Play credential. Build 49 keeps the 0.20.0 version name. Leave `MAPS_API_KEY` unset on the release machine. It is reserved for local debug builds. Automated checks run with empty Maps credentials and no installer export on the Play branch. Choose one routing mode before running `bash play/assemble-preview.sh`.

- **Direct preview** — Export `MIRAGE_DIRECT_PREVIEW=1` and unset `MIRAGE_API_BASE`. Mirage uses the existing Google project for the map and web requests. No Mirage gateway or per-install credit meter is active. Requests can incur Google charges even though the test is free for volunteers.
- **Hosted preview** — Unset `MIRAGE_DIRECT_PREVIEW` or set it to `0`. Export `MIRAGE_API_BASE` as the HTTPS URL of an existing test gateway configured for free access. The Android key supplies map tiles. Keep the separate web service key on the gateway.

The script rejects conflicting settings and checks the compiled configuration. The signing tool prompts locally. Never commit secrets or distribute the keystore. The script stops before upload.

### Check before distribution

1. Review usage of the original key and migrate existing installs before retiring it. Avoid changing restrictions on a shared key without checking active clients. Verify the upload certificate on the bundle. In Google Cloud, check that the Android key allows `com.erikaai.mirage` with the SHA-1 of the **Play app signing certificate** for installed APKs. The upload certificate serves a separate purpose.
2. Limit the key to Maps SDK for Android and, for direct mode only, the required Directions, Geocoding and Places (New) APIs. Confirm that existing quota limits cover the test. Leave paid services and quota increases off.
3. For direct mode, verify that each web endpoint enforces the Android package and signer restrictions. A successful map display alone cannot establish this. If enforcement is missing or uncertain, hold distribution and use a protected gateway when available. Never relax key restrictions to make a route work.
4. In an internal test, verify the Play-installed package on a phone. Check map display, place search, address lookup, route planning without payment, and restoration of the real location after Stop before recruiting volunteers.

Recruit volunteers by private reply with their Play email and registered Play country. Use a separate country list for the closed test as appropriate. Internal tests do not count for the closed test. At application time, at least 12 testers must have stayed opted in continuously for at least 14 days. Ask for actual use and a short private comment. Document problems and fixes. Keep the participant roster private.

Google references are [closed testing](https://support.google.com/googleplay/android-developer/answer/14151465), [country availability](https://support.google.com/googleplay/android-developer/answer/7550024) and [signing](https://developer.android.com/studio/publish/app-signing).
