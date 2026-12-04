# Mirage for iPhone

Version 0.3 is the iPhone development candidate for the Android 0.20.0, build 47 feature set. The acceptance target is an iPhone 17 Pro on iOS 26.6.2. The prior iPhone 0.2 engineering build used a diagnostics screen as its home screen. This version opens on the map. Hardware acceptance and recipient distribution are pending.

## Using the planner

Choose **Place**, **Route** or **Itinerary** on the map. Select an origin and destination from a map pin, typed coordinates, address search, current location or the saved library. While a trip is running, the app distinguishes emulated output from the last verified real fix. Selecting a point or opening a saved plan changes the draft. Starting a trip is a separate action.

To set an empty place or the missing endpoint of a route, tap the desired spot on the planner map. To move an existing Place, tap the new spot and confirm **Move pin here**. For more precise placement, tap **Pin** or **Move pin**, pan and zoom until the spot is under the crosshair, then tap **Use map center**. **Cancel** returns you to the editor with the draft intact. To enter an exact latitude and longitude, tap **Place, address or coordinates**, enter the pair, and tap **Use** next to those coordinates.

Each destination has a travel mode, speed and stay settings. Itineraries can combine modes. Named hiking trails use mapped trail geometry. Park, walk and return are separate stages. Archive a plan to keep its available route geometry. Source coverage and network availability affect searches and fresh routes. GPS output transmits latitude and longitude. Displayed speeds, headings and altitude calculated by the planner should be verified independently against the fields that iOS actually gives another app.

The **Saved** tab supports named places, routes, itineraries, aliases, favorites and Android v1 backup import/export. Drafts and journey recordings use separate private files. The **Recordings** tab distinguishes iPhone-sourced journeys, sent coordinates with transport replies and preview samples. The optional interaction log under Setup saves a bounded local list of action categories, supports problem markers and exports on request. Check **Setup → Output diagnostics** to compare the planned position, a coordinate with a transport reply and an independent Core Location observation.

## Installation and hardware acceptance

Two installation packages are supported. A tester with an existing Personal Team can open the prebuilt Xcode project, select their team and connected iPhone, and click Run. First-time preparation uses the included **Prepare This iPhone** scheme on the Mac. This package includes the native libraries and Swift dependencies. The private signed option instead bundles the registered-device app in a notarized Mac assistant. It requires the maintainer’s matching Apple signing profiles. Both paths use an owner-approved USB connection for initial pairing and the installed Xcode for developer image support. Pairing material is excluded from plan backups. [Mac assistant and installation steps](MacSetup/README.md)

The product requirement is a single iPhone app during use. A computer or a second app required during playback would fail that requirement. New installations first try the paired service advertised on a network address assigned to the iPhone itself. The bridge binds its sockets to that same local address. iOS may decline this connection. Previously configured local tunnel connections remain available for diagnostics. Test standalone on a separate authorized phone on the target OS before delivering the recipient download.

| Test | Required observation |
| --- | --- |
| Installation | Open the signed Mac assistant, connect the test phone, approve setup and open Mirage. Record any extra installations or manual steps. |
| Stationary location | With the Mac disconnected and any third-party tunnel switched off, choose a point. A separate location app reports the point. |
| Moving itinerary | Drive, stop, walk and arrive. Check that another app shows movement in the expected order while Mirage is in the background. |
| Locked phone and network changes | Lock and unlock during a trip, then switch Wi-Fi and cellular. Compare the expected path and timing to observations, including gaps. |
| Stop and recovery | Stop mid-route and after a stay. Confirm a fresh physical fix in Mirage and in the other app. Repeat after interrupting a trip and relaunching. |
| Saved data and upgrade | Install over an earlier signed build on the test phone. Verify saved places, Android imports, recordings and interrupted-trip decisions. |

A successful simulator test or signed build cannot establish any of the device-wide observations above.

For a repeatable trial, note the test phone's model, iOS build, Mac setup time and the blue dot's starting position in Apple Maps. Use a route whose start and two later points are easy to distinguish from each other and from the real location. Open Apple Maps with its current-location arrow selected, leaving Mirage in the background. Record which points the blue dot reaches and when. A destination pin or directions preview can appear anywhere and cannot serve as that observation. Compare a route with the screen awake and a repeat with the screen locked across one or more planned stops. On unlocking, record the first position shown. For the lock interval, an independent GPS logger with background permission can record the received fixes and timestamps on the test phone. A single position after unlocking cannot establish what happened during that interval. Measure how long a fresh physical fix takes to return after Stop. Repeat after restarting the phone with the Mac disconnected, and record any setup action needed to resume. Keep precise personal locations and device identifiers out of shared reports.

## Building for development

The app targets iOS 17 or newer. On a Mac with full Xcode, run the following commands from the repository root. Simulator builds use the explicit preview output.

```sh
swift test --package-path ios/MirageCore
bash ios/scripts/generate-project.sh
xcodebuild -project ios/Mirage.xcodeproj -scheme Mirage \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

For the native device output, build the pinned Rust bridge and link it into the device target. The signing workflow provisions the device app separately. The unsigned package is for engineering inspection. [Bridge and protocol](DeviceBridge/README.md)

```sh
rustup toolchain install 1.90.0 --profile minimal
rustup target add --toolchain 1.90.0 aarch64-apple-ios
cargo +1.90.0 test --locked --manifest-path ios/DeviceBridge/Cargo.toml
bash ios/scripts/build-device-bridge.sh aarch64-apple-ios
bash ios/scripts/generate-project.sh
bash ios/scripts/build-device-app.sh
```
