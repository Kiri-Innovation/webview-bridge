# Roadmap

This is a backlog of design questions, not a list of commitments for v1. The first integration remains Web plus one native platform, using the [current API](api.md) and [implementation plan](implementation.md#first-implementation).

## Diagnostics

- [x] **Structured debug logging.** Implemented via optional `onDiagnostic` callback on all four SDKs, reporting structured lifecycle/drop/error metadata without logging parameters, results, or full URLs.
- [ ] **Readiness and version diagnostics.** Distinguish sending or receiving the `bridge.ready` announcement from the local session actually becoming ready. Consider exchanging platform and SDK version once during the handshake so both endpoints can log their local version, peer version, and the negotiated protocol version. A build can embed a Git revision when no SDK release version exists. SDK versions are diagnostic only; protocol support determines compatibility. When there is no peer response, report the handshake stage and an unknown peer version.

## API Follow-ups

- [x] **Session closure notification.** Implemented via `onClose(listener)` across all four SDKs, delivering the closing `BridgeError` once (or immediately if already closed).
- [ ] **Peer method and listener availability.** Consider `watchPeerMethod` for a native UI that stays open while SPA routes change. Consider `watchPeerListeners` only if producers need to start or stop expensive work according to whether the peer has any listeners. A watcher needs the current state as well as later changes, including registrations made before readiness. Track the first and last listener, not every registration. Consider read-only getters over the same state only if a caller needs a one-off read; distinguish unknown from absent. Availability is not a guarantee that a later call will succeed.
- [ ] **Convenient named calls.** Try application facades such as `userBridge.getProfile()` over `call('user.getProfile', params)`. Consider an opt-in Web proxy or generated interfaces only if integrations repeatedly write the same wrappers. Keep remote registration explicit and preserve the core call semantics; business-model conversion remains optional.
- [ ] **Naming review.** Revisit `register` versus `registerHandler` after trying the API at real call sites. Consider `BridgeTransport` instead of `RawBridge` if the internal name suggests a second public bridge.

## Performance and Testability

- [ ] **Measure on a real WebView.** Compare a minimal request/response round trip with a representative application payload to separate transport cost from handler cost. Check high-frequency producers and UI responsiveness before adding queues, streaming, or batching. Keep large binary assets on their existing resource paths.
- [ ] **Keep mocking practical on all four platforms.** Evaluate substitutable public bridge or application-facade types for business tests, and an in-memory transport pair for SDK tests. Consider shared protocol fixtures and controlled message delivery for out-of-order replies, caller cancellation, and session closure. Keep origin and frame restrictions, handshake ordering, and reload isolation in real WebView integration checks.
