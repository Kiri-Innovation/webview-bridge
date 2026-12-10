# Testing WebViewBridge

## SDK contract tests

The tests use the production bridge with an in-memory transport. No WebView is created. The transport records outbound frames and lets the test deliver a response at a chosen point. The tests await actual sends or start calls deterministically instead of sleeping.

| SDK | Command from the repository root |
| --- | --- |
| Web | `node --test web/test/bridge.test.ts` (Node.js 22.18+) |
| iOS | `swift test` (macOS 12+; no simulator required) |
| Android | `gradle -p android testDebugUnitTest` (Gradle 9.7, JDK 17+, Android compile SDK 36) |

[`fixtures/responses.json`](fixtures/responses.json) is shared by these runners and the HarmonyOS device suite. Each runner supplies the wire session and request ID from its own bridge, then delivers the fixture's response fields. The fixtures check explicit `null`, nested JSON results, a missing result, result/error exclusivity, and preservation of a remote error code. Each runner also checks outbound request fields, that inbound requests reply only after the async handler finishes, and that `call` and `emit` cannot send before the handshake. The suites cover same-method calls returning out of order, stale sessions, and rejection of pending calls and transport detachment on close.

### HarmonyOS device tests

The [HAR `ohosTest` suite](../harmonyos/src/ohosTest/ets/test/Bridge.test.ets) uses Hypium and the actual ArkTS JSON codec. Only the transport is replaced, so the suite does not start ArkWeb. It runs the same contract checks as the other SDKs.

Create a fresh, unsigned device-test project outside this repository:

```sh
python3 tests/harmonyos/prepare.py "$HOME/Develop/webview-bridge-ohos-tests"
```

The script copies the HAR source and packages the shared JSON fixture as an `ohosTest` raw resource. It does not overwrite an existing project or configure signing. Open the generated project in DevEco Studio, configure development signing for the `default` product, and check that `hdc list targets` sees a device with HarmonyOS 6.0.1 or later. Then run from that project's directory:

```sh
ohpm install --all
hvigorw onDeviceTest -p module=webview_bridge -p coverage=false --no-daemon
```

Before rerunning device tests after changing the SDK, tests, or fixtures, refresh the existing workspace from the repository root:

```sh
python3 tests/harmonyos/prepare.py --sync "$HOME/Develop/webview-bridge-ohos-tests"
```

This updates only the generated HAR and fixture, not the host app or signing. If a source file has been removed from the repository, sync reports the stale copy rather than deleting it automatically.

The test command installs the generated `com.kiri.webviewbridge.tests` app and its test module, not a consumer app. Check the Hypium test summary for pass and failure counts, not just the Hvigor build status. The unsigned host and HAR can be built before a device is available; that does not count as running the device suite.

## Real WebView smoke tests

All three native runners load the same [test page](webview/page.ts), bundled from the production Web SDK. They check the handshake, nested JSON calls in both directions, delivery of a Web event, and the same checks after rebinding and loading the same URL in the same WebView. A fresh document ID confirms that the reload did not reuse the first document. The page is served from local assets, not the network.

From the repository root, with `esbuild` installed:

```sh
SMOKE="$HOME/Develop/webview-bridge-smoke"
python3 tests/webview/prepare.py "$SMOKE"
```

Use a new directory for each build; the script does not overwrite an existing workspace. Pass `--esbuild /path/to/esbuild` if needed. The generated `page.html` also works as a standalone browser check: served over localhost without a native host, it should display `BRIDGE_UNAVAILABLE`.

### Apple: WKWebView and a custom URL scheme

```sh
cd "$SMOKE/tests/webview/AppleWebViewSmoke"
xcodebuild test -scheme WebViewSmoke-Package \
  -destination 'platform=iOS Simulator,id=SIMULATOR_UDID' \
  -derivedDataPath "$SMOKE/ios-derived"
```

If Xcode's test-manager service cannot launch the runner, use the same command with `build-for-testing` in place of `test` and run the built XCTest bundle directly on the booted simulator:

```sh
PLATFORM="$(xcode-select -p)/Platforms/iPhoneSimulator.platform/Developer"
PRODUCTS="$SMOKE/ios-derived/Build/Products/Debug-iphonesimulator"
SIMCTL_CHILD_DYLD_FRAMEWORK_PATH="$PRODUCTS:$PLATFORM/Library/Frameworks" \
SIMCTL_CHILD_DYLD_LIBRARY_PATH="$PRODUCTS:$PLATFORM/usr/lib" \
xcrun simctl spawn SIMULATOR_UDID "$PLATFORM/Library/Xcode/Agents/xctest" \
  -XCTest All "$PRODUCTS/WebViewSmokeTests.xctest"
```

`swift test` in the same package runs the smoke test on macOS WebKit, not iOS.

### Android: WebView with an intercepted HTTPS page

```sh
gradle -p "$SMOKE/android" -Pandroid.useAndroidX=true assembleDebugAndroidTest
adb -s ANDROID_SERIAL install -r -t "$SMOKE/android/build/outputs/apk/androidTest/debug/webview-bridge-debug-androidTest.apk"
adb -s ANDROID_SERIAL shell am instrument -w com.kiri.webviewbridge.test/androidx.test.runner.AndroidJUnitRunner
```

The test runner should report `OK (1 test)`.

### HarmonyOS: ArkWeb with an intercepted HTTPS page

From the repository root, update the signed test workspace described above. The smoke-test option adds a fixture page and a launchable entry only to that test app; it does not change signing.

```sh
OHOS="$HOME/Develop/webview-bridge-ohos-tests"
python3 tests/harmonyos/prepare.py --sync "$OHOS" --webview-page "$SMOKE/page.html"

cd "$OHOS"
hvigorw assembleHap -p module=entry@default -p product=default --no-daemon
hdc install -r entry/build/default/outputs/default/entry-default-signed.hap
hdc shell aa start -b com.kiri.webviewbridge.tests -a EntryAbility
hdc shell hilog -x -T WebViewBridgeSmoke -P "$(hdc shell pidof com.kiri.webviewbridge.tests)"
```

Wait for `PASS: bidirectional calls and same-URL reload` on the app screen or in the current process log. An install or ability launch alone does not count as a pass.

These are smoke tests, not a runtime support matrix. They do not cover untrusted origins and iframes, late replies across a real navigation, or minimum runtime versions.
