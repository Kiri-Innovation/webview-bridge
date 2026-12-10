# WebViewBridge

WebViewBridge is a bidirectional messaging library for WebViews on iOS, Android, and HarmonyOS. Web and native code use the same protocol to make calls, register async handlers, and send or subscribe to events. Each platform provides its own message transport.

Every call has a unique request ID. This lets callers match responses to the right requests even when they call the same method concurrently and responses arrive out of order. WebViewBridge handles messaging; it is not a plugin framework.

**Status:** Initial SDKs for Web, iOS, Android, and HarmonyOS, with contract tests and real WebView smoke tests. Minimum runtime versions and broader navigation cases still need verification.

## Repository Layout

```text
webview-bridge/
├── README.md
├── Package.swift     # Swift package manifest (iOS/macOS)
├── package.json      # Web package manifest (@kiri/webview-bridge)
├── docs/
│   ├── api.md             # Shared public API contract
│   ├── protocol.md        # Wire format and error codes
│   ├── implementation.md  # SDK boundaries and platform startup
│   └── roadmap.md         # Deferred design questions
├── web/              # Web SDK source and tests
├── ios/              # Swift SDK source and tests
├── android/          # Kotlin source code and standalone Gradle build
├── harmonyos/        # ArkTS HAR source module
└── tests/            # Shared protocol fixtures and test guide
```

## Design Documents

- [API design](docs/api.md): shared constraints for calls, handlers, events, and initialization.
- [Protocol v1](docs/protocol.md): JSON wire format, response matching, and errors.
- [Implementation guide](docs/implementation.md): SDK layers, WebView binding, and startup order.
- [Roadmap](docs/roadmap.md): deferred API, diagnostics, performance, and testing questions.
- [Testing guide](tests/README.md): shared fixtures, SDK test commands, and real WebView checks.

## Integration

Web and iOS manifests live at the repository root so consumers can add this repository directly via pnpm/npm or SwiftPM without a Git submodule. Android and HarmonyOS continue to integrate from a pinned Git submodule (run `git submodule update --init` from a fresh consumer checkout; paths below are relative to the submodule root).

| Platform | Integration |
| --- | --- |
| [Web](web/README.md) | Add via Git URL (e.g. `github:Kiri-Innovation/webview-bridge#<tag-or-commit>`) or local `file:` dependency to the repo root. |
| [iOS](ios/README.md) | Add the repository URL as a Swift package in Xcode / Tuist / `Package.swift` (or repo root locally). |
| [Android](android/README.md) | Include `android/` with Gradle `includeBuild`. |
| [HarmonyOS](harmonyos/README.md) | Reference the HAR source module under `harmonyos/` with an OHPM `file:` dependency. |

The [startup guide](docs/implementation.md#initialization-and-lifecycle) explains when to initialize on Web and native. Each SDK README documents its setup, public API, and runtime constraints.
