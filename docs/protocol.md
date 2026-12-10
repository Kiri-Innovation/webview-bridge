# WebViewBridge Protocol v1

**Status:** Initial v1 implementation. Platform transports and the readiness handshake still need verification in real WebViews.

## Scope

Web and native code can both call async handlers on the other side, wait for results, and send one-way events. All platforms use the same protocol. Each platform supplies a transport that sends and receives JSON strings and ties them to the current WebView page.

The bridge does not define application methods, provide a plugin framework, persist messages, or retry operations. SDK releases and wire protocol versions are independent.

## Wire Format

Each transport message contains one JSON object with `version: 1`, a `type`, and a non-empty `session` string. Web generates a fresh opaque session ID for each document session. Native learns it from `ready` and echoes it in subsequent messages. Both endpoints ignore messages for another session, even on same-URL reloads.

| Type | Required fields besides `version`, `session`, and `type` |
| --- | --- |
| `ready` | None; Web announces readiness. |
| `readyAck` | None; native confirms v1. |
| `request` | `id`, `method`, `params` |
| `response` | `id`, and exactly one of `result` or `error` |
| `event` | `name`, `data` |

`id`, `method`, and `name` are non-empty strings. The caller generates an opaque `id` that it does not reuse within the same bridge session. The receiving bridge copies that ID unchanged into the response. `params`, `result`, and `data` can be any JSON value; use `null` when there is no value rather than omitting the field. `error` is an object with a string `code` and a human-readable string `message`. Callers should branch on `code`, not parse `message`.

**Request:**

```json
{"version":1,"session":"s1","type":"request","id":"a1","method":"settings.get","params":{"key":"theme"}}
```

**Successful response:**

```json
{"version":1,"session":"s1","type":"response","id":"a1","result":{"value":"dark"}}
```

**Error response (instead of a successful response):**

```json
{"version":1,"session":"s1","type":"response","id":"a1","error":{"code":"METHOD_NOT_FOUND","message":"No handler is registered for settings.get"}}
```

**Event:**

```json
{"version":1,"session":"s1","type":"event","name":"settings.changed","data":{"key":"theme","value":"dark"}}
```

Application code passes values, not pre-serialized JSON. Each SDK handles encoding and decoding. Use strings for dates and integer IDs that may exceed JavaScript's safe integer range. Large payloads should be passed by reference rather than carried in bridge messages.

## Calls and Events

- **Make a call.** The caller registers the pending call by ID before sending. A successful send does not complete the call. The caller resolves or rejects it once, on a matching response or a local failure, and removes the pending entry. Calls may overlap and responses may arrive out of order. Unknown IDs and duplicate responses do not complete any call.
- **Handle a call.** The receiving SDK validates the envelope and invokes the explicitly registered handler. The handler validates method-specific parameters. The SDK waits for the handler and sends a success or error response. It does not send success just because the handler started. A handler for a long-running operation can return a `taskId` and announce completion separately.
- **Send or subscribe to an event.** Web code uses `bridge.emit` to publish and `bridge.on` to subscribe. Events have no request ID or response. They do not settle pending calls or confirm delivery to a subscriber.

Calls use `bridge.call` on Web, `try await` in Swift, `suspend` functions in Kotlin, and `await` in ArkTS. The bridge itself does not enforce call or handshake timeouts; callers that need a deadline should use language-native timeout or cancellation primitives and close the bridge if the session is no longer usable. The bridge does not retry automatically.

## Errors

These codes distinguish remote failures returned in a response from local failures reported to the caller:

| Where | Code | Meaning |
| --- | --- | --- |
| Remote | `INVALID_REQUEST` | The v1 request has an identifiable ID but an invalid envelope. |
| Remote | `METHOD_NOT_FOUND` | No handler is registered for the method. |
| Remote | `INVALID_PARAMS` | The parameters do not match the method's input contract. |
| Remote | `HANDLER_ERROR` | The handler failed without returning an application error code. |
| Either | `ENCODE_ERROR` | An outgoing message or a handler result cannot be encoded as JSON. |
| Local | `INVALID_ARGUMENT` | Invalid local API argument (empty method or event name, duplicate handler registration, or invalid `trustedOrigin`). |
| Local | `BRIDGE_UNAVAILABLE` | The integration can determine that the bridge is not available in this environment. |
| Local | `NOT_CONNECTED` | The bridge is not ready to send application messages. |
| Local | `TRANSPORT_ERROR` | The transport reported a send failure. |
| Local | `SESSION_CLOSED` | The page or bridge session has ended. |
| Local | `INVALID_RESPONSE` | A response matches a pending call but has an invalid response envelope. |

Handlers may return application-defined error codes. Do not forward stack traces or internal exception details. If a message cannot be decoded or its version is unsupported, report the failure locally and do not reply. The same applies to a malformed request with no usable ID. Generic types do not replace runtime validation.

## Readiness and Session Lifetime

A bridge session belongs to one page in one WebView. The native endpoint is armed before the page begins running. Once the page installs its receiver, it sends `ready` (the `bridge.ready` announcement), and native confirms v1 support with `readyAck`. Handler registration is not a handshake prerequisite; register handlers needed at readiness before starting initialization. These are control messages, not application events or methods. Native-to-Web application messages must not overtake the confirmation.

Application calls and events sent before readiness fail rather than queue. Registration and subscription are local and may happen earlier. Navigation, reload, load failure, or WebView teardown closes the old session. The surviving endpoint rejects pending initialization and calls; no pending work or replies carry over to the next page.

See the [implementation guide](implementation.md#initialization-and-lifecycle) for both startup sequences and the [public API](api.md#initialization) for application-facing behavior.

## Transport Boundary

Navigation, page path allowlists, and frame access policies belong to the host application. By default, the bridge does not restrict page pathnames, origins, or subframes, and respects each platform WebView's native delivery behavior (for example, HarmonyOS ArkWeb's `postMessage` natively delivers ports only to the top-level document).

When a host exposes privileged methods in a WebView that may load multiple origins, it should restrict navigation at the host layer and may additionally opt in to `trustedOrigin` in the native SDK options so the transport validates the sender's origin using platform-trusted metadata rather than JSON fields. Validate envelopes after transport acceptance and dispatch only explicitly registered methods.

Existing messaging interfaces may coexist with v1 during migration. Enable v1 application messages only after its handshake succeeds. Never match a legacy reply to a v1 request by method or event name.
