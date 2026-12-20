# Mirage GPS Route Simulator

Play application ID `com.erikaai.mirage`. Free install. Category Tools. Default locale en-US. No recurring plan.

| One-time product | Display name | US price | Store description |
| --- | --- | --- | --- |
| mirage_routes_4 | 4 Mirage route credits | $4.99 | Plan four online route legs. Includes two place searches and four address lookups. |
| mirage_routes_10 | 10 Mirage route credits | $9.99 | Plan ten online route legs. Includes five place searches and ten address lookups. |

Set each offer to a single-quantity, repeatable purchase. Google Play provides current localized prices. Each credited purchase is consumed by the server. Leave other products inactive.

## Test release

For authorized license testers only. Use the Android and gateway instructions in server/README.md. The ordinary build presents a preview without billing. Keep all offers inactive until the matching billing build, server and payments profile are ready. Provide review access and test credentials through the private Play Console fields when needed. Do not put them in this repository.

The store description is for the paid-routing configuration after release checks. Test receipts are bound to the current installation. Verify durable accounts, refund handling, privacy, reviewer access, policy and permissions before public release. Supply current unedited app captures with sample data.

## Volunteer preview

Use the shared title and short description with the files in `preview/`. Purchases stay off for all volunteers. Do not request payment details. Keep any later checkout tests separate and limited to Play license testers with test instruments.

On a private machine with a full checkout, Android SDK 36 and JDK 17, run `bash play/assemble-preview.sh`. Set MIRAGE_UPLOAD_KEYSTORE to the absolute path of the private upload keystore outside the repository and MIRAGE_UPLOAD_ALIAS to its alias. Set MAPS_API_KEY to the restricted Android SDK key and MIRAGE_API_BASE to the non-billing test gateway. The signing tool prompts locally. Never commit secrets or distribute the keystore. The script stops before upload. Confirm the signing identity and the Play-installed package. Use the Play signing certificate for the Android Maps restriction. Verify map display, route access without payment, and safe stop on a test phone before recruiting users.

Recruit volunteers by private reply with their Play email and registered Play country. Use a separate country list for the closed test as appropriate. Internal tests do not count for the closed test. At application time, at least 12 testers must have stayed opted in continuously for at least 14 days. Ask for actual use and a short private comment. Document problems and fixes. Keep the participant roster private.

Google references are [closed testing](https://support.google.com/googleplay/android-developer/answer/14151465), [country availability](https://support.google.com/googleplay/android-developer/answer/7550024) and [signing](https://developer.android.com/studio/publish/app-signing).
