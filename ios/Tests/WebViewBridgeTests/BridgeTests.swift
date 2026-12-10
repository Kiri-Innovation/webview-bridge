import Foundation
import WebKit
import XCTest
@testable import WebViewBridge

@MainActor
private final class Peer {
    private(set) var armed = false
    private(set) var detached = false
    private(set) var sent: [[String: Any]] = []
    var onSend: (() -> Void)?
    var sendHook: ((String) async throws -> Void)?

    func arm() { armed = true }

    func send(_ text: String, _ frame: WKFrameInfo?) async throws {
        if let hook = sendHook {
            try await hook(text)
        }
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        sent.append(frame)
        let callback = onSend
        onSend = nil
        callback?()
    }

    func take(_ type: String) throws -> [String: Any] {
        let frame = try XCTUnwrap(sent.first)
        sent.removeFirst()
        XCTAssertEqual(frame["type"] as? String, type)
        return frame
    }

    func deliver(
        _ bridge: WebViewBridge,
        _ fields: [String: Any],
        session: String = "test-web",
        version: Any = 1,
        sourceURL: URL? = nil
    ) throws {
        var frame = fields
        frame["version"] = version
        frame["session"] = session
        let data = try JSONSerialization.data(withJSONObject: frame)
        bridge.receive(String(decoding: data, as: UTF8.self), sourceURL: sourceURL)
    }

    func detach() { detached = true }
}

final class BridgeTests: XCTestCase {
    @MainActor
    func testSharedResponseFixtures() async throws {
        let fixturesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/fixtures/responses.json")
        let fixtures = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixturesURL)) as? [[String: Any]])
        for fixture in fixtures {
            let name = try XCTUnwrap(fixture["name"] as? String)
            let (bridge, peer) = try await start()
            defer { bridge.close() }
            let (call, id) = try await request(bridge, peer, params: ["scope": ["viewport"]])
            var frame = try XCTUnwrap(fixture["fields"] as? [String: Any])
            frame["type"] = "response"
            frame["id"] = id
            try peer.deliver(bridge, frame)

            if let code = fixture["errorCode"] as? String {
                await expectError(code, name) { _ = try await call.value }
            } else {
                let value = try await call.value
                XCTAssertEqual(value as? NSObject, fixture["result"] as? NSObject, name)
            }
        }
    }

    @MainActor
    func testBusinessMessagesWaitForPeerReadinessAndDeferArmingToInitialize() async throws {
        let peer = Peer()
        let bridge = WebViewBridge(arm: peer.arm, sendText: peer.send, detach: peer.detach)
        defer { bridge.close() }
        XCTAssertFalse(peer.armed)

        let ready = bridge.initialize()
        XCTAssertTrue(peer.armed)

        await expectError("NOT_CONNECTED") { _ = try await bridge.call("settings.get") }
        await expectError("NOT_CONNECTED") { try await bridge.emit("settings.changed") }
        XCTAssertFalse(bridge.isReady())
        XCTAssertTrue(peer.sent.isEmpty)

        try peer.deliver(bridge, ["type": "ready"])
        try await ready.value
        let ack = try peer.take("readyAck")
        XCTAssertEqual(ack["version"] as? Int, 1)
        XCTAssertEqual(ack["session"] as? String, "test-web")
        XCTAssertTrue(bridge.isReady())
        try await bridge.emit("settings.changed")
        _ = try peer.take("event")
    }

    @MainActor
    func testIncomingRequestRepliesOnlyAfterHandlerFinishes() async throws {
        let (bridge, peer) = try await start()
        var release: CheckedContinuation<Void, Never>?
        defer { release?.resume(); bridge.close() }
        let started = expectation(description: "Handler started")
        let sent = expectation(description: "Response submitted to transport")
        let params = ["scope": ["viewport"]]
        let result = ["theme": "dark"]
        var received: NSDictionary?
        _ = try bridge.register("settings.get") { value in
            received = value as? NSDictionary
            await withCheckedContinuation {
                release = $0
                started.fulfill()
            }
            return result
        }
        let id = "web-request"
        try peer.deliver(bridge, ["type": "request", "id": id, "method": "settings.get", "params": params])
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(received, params as NSDictionary)
        XCTAssertTrue(peer.sent.isEmpty)

        let finish = try XCTUnwrap(release)
        release = nil
        peer.onSend = { sent.fulfill() }
        finish.resume()
        await fulfillment(of: [sent], timeout: 2)
        let response = try peer.take("response") as NSDictionary
        XCTAssertEqual(
            response,
            ["version": 1, "session": "test-web", "type": "response", "id": id, "result": result] as NSDictionary
        )
        XCTAssertTrue(peer.sent.isEmpty)
    }

    @MainActor
    func testConcurrentCallsMatchByIDAndIgnoreAnotherSession() async throws {
        let (bridge, peer) = try await start()
        defer { bridge.close() }
        let (first, firstID) = try await request(bridge, peer, params: "first")
        let (second, secondID) = try await request(bridge, peer, params: "second")
        XCTAssertNotEqual(firstID, secondID)

        try peer.deliver(bridge, ["type": "response", "id": secondID, "result": "stale"], session: "old")
        try peer.deliver(bridge, ["type": "response", "id": secondID, "result": "second"])
        let secondResult = try await second.value as? String
        XCTAssertEqual(secondResult, "second")
        try peer.deliver(bridge, ["type": "response", "id": firstID, "result": "first"])
        let firstResult = try await first.value as? String
        XCTAssertEqual(firstResult, "first")
    }

    @MainActor
    func testClosingRejectsInFlightCallNotifiesOnCloseAndDetachesTransport() async throws {
        let (bridge, peer) = try await start()
        var closedErrors: [BridgeError] = []
        _ = bridge.onClose { closedErrors.append($0) }
        let (call, id) = try await request(bridge, peer, params: NSNull())

        bridge.close()
        bridge.close()
        try peer.deliver(bridge, ["type": "response", "id": id, "result": NSNull()])
        await expectError("SESSION_CLOSED") { _ = try await call.value }
        XCTAssertFalse(bridge.isReady())
        XCTAssertTrue(peer.detached)
        XCTAssertEqual(closedErrors.map(\.code), ["SESSION_CLOSED"])

        var lateCloseError: BridgeError?
        _ = bridge.onClose { lateCloseError = $0 }
        XCTAssertEqual(lateCloseError?.code, "SESSION_CLOSED")

        await expectError("SESSION_CLOSED") { try await bridge.initialize().value }
        XCTAssertThrowsError(try bridge.register("late") { _ in NSNull() }) {
            XCTAssertEqual(($0 as? BridgeError)?.code, "SESSION_CLOSED")
        }
        XCTAssertThrowsError(try bridge.on("late") { _ in }) {
            XCTAssertEqual(($0 as? BridgeError)?.code, "SESSION_CLOSED")
        }
        XCTAssertThrowsError(try bridge.onReady {}) {
            XCTAssertEqual(($0 as? BridgeError)?.code, "SESSION_CLOSED")
        }
    }

    @MainActor
    func testUnknownResponseDroppedSafelyWithoutClosingSession() async throws {
        var diagnostics: [BridgeDiagnostic] = []
        let (bridge, peer) = try await start(options: .init(onDiagnostic: { diagnostics.append($0) }))
        defer { bridge.close() }

        // Unknown / late response is dropped without crashing.
        try peer.deliver(bridge, ["type": "response", "id": "unknown-id", "result": "late"])
        XCTAssertTrue(diagnostics.contains { $0.kind == .messageDropped && $0.reason == "unknown_response" && $0.id == "unknown-id" })
        XCTAssertTrue(bridge.isReady())

        // Session still works for subsequent calls.
        let (next, nextID) = try await request(bridge, peer, params: "ok")
        try peer.deliver(bridge, ["type": "response", "id": nextID, "result": "still-alive"])
        let value = try await next.value as? String
        XCTAssertEqual(value, "still-alive")
    }

    @MainActor
    func testCancelingCallerTaskDoesNotCloseBridgeOrAbortSharedHandshake() async throws {
        let peer = Peer()
        let bridge = WebViewBridge(arm: peer.arm, sendText: peer.send, detach: peer.detach)
        defer { bridge.close() }

        let canceledInit = bridge.initialize()
        let survivingInit = bridge.initialize()
        canceledInit.cancel()
        do {
            try await canceledInit.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertFalse(peer.detached)

        try peer.deliver(bridge, ["type": "ready"])
        try await survivingInit.value
        _ = try peer.take("readyAck")
        XCTAssertTrue(bridge.isReady())

        let sent = expectation(description: "Cancelable call sent")
        peer.onSend = { sent.fulfill() }
        let canceledCall = Task { try await bridge.call("cancellable", params: NSNull()) }
        await fulfillment(of: [sent], timeout: 2)
        _ = try peer.take("request")
        canceledCall.cancel()
        do {
            _ = try await canceledCall.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertTrue(bridge.isReady())
        XCTAssertFalse(peer.detached)
    }

    @MainActor
    func testEarlyBusinessMessageDuringReadyAckPromotesToReady() async throws {
        let peer = Peer()
        var resumeAck: CheckedContinuation<Void, Never>?
        let ackStarted = expectation(description: "readyAck send started")
        peer.sendHook = { text in
            if text.contains("\"readyAck\"") {
                await withCheckedContinuation { continuation in
                    resumeAck = continuation
                    ackStarted.fulfill()
                }
            }
        }
        let bridge = WebViewBridge(arm: peer.arm, sendText: peer.send, detach: peer.detach)
        defer { resumeAck?.resume(); bridge.close() }

        var readyInHandler = false
        var readyNotifications = 0
        _ = try bridge.onReady { readyNotifications += 1 }
        _ = try bridge.register("bootstrap.ping") { _ in
            readyInHandler = bridge.isReady()
            try await bridge.emit("bootstrap.pong", data: ["ok": true])
            return "pong"
        }

        let initTask = bridge.initialize()
        try peer.deliver(bridge, ["type": "ready"])
        await fulfillment(of: [ackStarted], timeout: 2)
        XCTAssertFalse(bridge.isReady())

        // Web receives readyAck and immediately sends a request before WKWebView's callAsyncJavaScript returns.
        let eventSent = expectation(description: "Handler emitted event")
        peer.onSend = { eventSent.fulfill() }
        try peer.deliver(bridge, ["type": "request", "id": "early-1", "method": "bootstrap.ping", "params": NSNull()])
        await fulfillment(of: [eventSent], timeout: 2)

        XCTAssertTrue(readyInHandler)
        XCTAssertTrue(bridge.isReady())
        XCTAssertEqual(readyNotifications, 1)

        // Now complete the in-flight readyAck send; readiness must remain idempotent.
        resumeAck?.resume()
        resumeAck = nil
        try await initTask.value
        XCTAssertEqual(readyNotifications, 1)
    }

    @MainActor
    func testIncomingRequestErrorHandlingAndRedaction() async throws {
        let (bridge, peer) = try await start()
        defer { bridge.close() }

        struct SecretFailure: Error {}
        _ = try bridge.register("fail.unexpected") { _ in throw SecretFailure() }
        _ = try bridge.register("fail.custom") { _ in throw BridgeError("INVALID_PARAMS", "Bad input") }
        _ = try bridge.register("fail.encode") { _ in Double.nan }

        func deliverAndTakeResponse(_ fields: [String: Any]) async throws -> [String: Any] {
            let sent = expectation(description: "Response sent")
            peer.onSend = { sent.fulfill() }
            try peer.deliver(bridge, fields)
            await fulfillment(of: [sent], timeout: 2)
            return try peer.take("response")
        }

        let missing = try await deliverAndTakeResponse([
            "type": "request", "id": "r1", "method": "unknown.method", "params": NSNull(),
        ])
        XCTAssertEqual((missing["error"] as? [String: Any])?["code"] as? String, "METHOD_NOT_FOUND")

        let invalid = try await deliverAndTakeResponse([
            "type": "request", "id": "r2", "method": "", "params": NSNull(),
        ])
        XCTAssertEqual((invalid["error"] as? [String: Any])?["code"] as? String, "INVALID_REQUEST")

        let unexpected = try await deliverAndTakeResponse([
            "type": "request", "id": "r3", "method": "fail.unexpected", "params": NSNull(),
        ])
        let unexpectedError = try XCTUnwrap(unexpected["error"] as? [String: Any])
        XCTAssertEqual(unexpectedError["code"] as? String, "HANDLER_ERROR")
        XCTAssertEqual(unexpectedError["message"] as? String, "Handler failed")

        let custom = try await deliverAndTakeResponse([
            "type": "request", "id": "r4", "method": "fail.custom", "params": NSNull(),
        ])
        let customError = try XCTUnwrap(custom["error"] as? [String: Any])
        XCTAssertEqual(customError["code"] as? String, "INVALID_PARAMS")
        XCTAssertEqual(customError["message"] as? String, "Bad input")

        let encode = try await deliverAndTakeResponse([
            "type": "request", "id": "r5", "method": "fail.encode", "params": NSNull(),
        ])
        XCTAssertEqual((encode["error"] as? [String: Any])?["code"] as? String, "ENCODE_ERROR")
    }

    @MainActor
    func testInvalidArgumentAndOutboundEncodeErrors() async throws {
        let badOriginBridge = WebViewBridge(
            options: .init(trustedOrigin: "https://example.com/path-not-allowed"),
            sendText: { _, _ in }
        )
        await expectError("INVALID_ARGUMENT") { try await badOriginBridge.initialize().value }

        let (bridge, _) = try await start()
        defer { bridge.close() }

        XCTAssertThrowsError(try bridge.register("") { _ in NSNull() }) {
            XCTAssertEqual(($0 as? BridgeError)?.code, "INVALID_ARGUMENT")
        }
        let unregister = try bridge.register("dup") { _ in NSNull() }
        XCTAssertThrowsError(try bridge.register("dup") { _ in NSNull() }) {
            XCTAssertEqual(($0 as? BridgeError)?.code, "INVALID_ARGUMENT")
        }
        unregister()
        // Re-registering after cleanup succeeds; stale cleanup must not remove the new handler.
        let unregisterSecond = try bridge.register("dup") { _ in "second" }
        unregister()
        XCTAssertThrowsError(try bridge.register("dup") { _ in NSNull() }) {
            XCTAssertEqual(($0 as? BridgeError)?.code, "INVALID_ARGUMENT")
        }
        unregisterSecond()

        XCTAssertThrowsError(try bridge.on("") { _ in }) {
            XCTAssertEqual(($0 as? BridgeError)?.code, "INVALID_ARGUMENT")
        }
        await expectError("INVALID_ARGUMENT") { _ = try await bridge.call("", params: NSNull()) }
        await expectError("INVALID_ARGUMENT") { try await bridge.emit("", data: NSNull()) }
        await expectError("ENCODE_ERROR") { _ = try await bridge.call("bad", params: Double.nan) }
        await expectError("ENCODE_ERROR") { try await bridge.emit("bad", data: Double.infinity) }
    }

    @MainActor
    func testOnReadyReentrancyGuardAndMultiListenerEvents() async throws {
        let peer = Peer()
        let bridge = WebViewBridge(arm: peer.arm, sendText: peer.send, detach: peer.detach)
        var order: [String] = []
        _ = try bridge.onReady {
            order.append("first")
            bridge.close()
        }
        _ = try bridge.onReady {
            order.append("second")
        }
        let ready = bridge.initialize()
        try peer.deliver(bridge, ["type": "ready"])
        try await ready.value
        XCTAssertEqual(order, ["first"])
        XCTAssertFalse(bridge.isReady())

        let (live, livePeer) = try await start()
        defer { live.close() }
        var immediateCalled = false
        _ = try live.onReady { immediateCalled = true }
        XCTAssertTrue(immediateCalled)

        var received: [String] = []
        let unsubA = try live.on("tick") { received.append("A:\($0)") }
        _ = try live.on("tick") { received.append("B:\($0)") }
        try livePeer.deliver(live, ["type": "event", "name": "tick", "data": 1])
        XCTAssertEqual(received, ["A:1", "B:1"])

        received.removeAll()
        unsubA()
        unsubA()
        try livePeer.deliver(live, ["type": "event", "name": "tick", "data": 2])
        XCTAssertEqual(received, ["B:2"])
    }

    @MainActor
    func testOptionalTrustedOriginFilteringAndDiagnostics() async throws {
        var diagnostics: [BridgeDiagnostic] = []
        let peer = Peer()
        let bridge = WebViewBridge(
            options: .init(trustedOrigin: "https://example.com:443", onDiagnostic: { diagnostics.append($0) }),
            arm: peer.arm,
            sendText: peer.send,
            detach: peer.detach
        )
        defer { bridge.close() }
        let ready = bridge.initialize()

        // Untrusted origin is dropped with diagnostic.
        try peer.deliver(bridge, ["type": "ready"], sourceURL: URL(string: "https://evil.example/page"))
        XCTAssertFalse(bridge.isReady())
        XCTAssertTrue(diagnostics.contains { $0.kind == .messageDropped && $0.reason == "untrusted_origin" })

        // Matching origin on any path is accepted.
        try peer.deliver(bridge, ["type": "ready"], sourceURL: URL(string: "https://example.com/welcome?id=1"))
        try await ready.value
        _ = try peer.take("readyAck")
        XCTAssertTrue(bridge.isReady())

        // Unsupported version is dropped cleanly.
        try peer.deliver(bridge, ["type": "event", "name": "e", "data": "secret"], version: 2, sourceURL: URL(string: "https://example.com/welcome"))
        XCTAssertTrue(diagnostics.contains { $0.kind == .messageDropped && $0.reason == "unsupported_version" })
        // Diagnostics never include payload strings.
        XCTAssertFalse(diagnostics.description.contains("secret"))
    }

    @MainActor
    func testWKWebViewBindingHasNoRetainCycle() async {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        weak var weakBridge: WebViewBridge?

        do {
            let bridge = WebViewBridge(webView: webView)
            weakBridge = bridge
            _ = bridge.initialize()
            // Intentionally release without calling close() to ensure WKUserContentController does not retain the bridge.
        }

        XCTAssertNil(weakBridge)
    }

    @MainActor
    func testCodableTypedExtensionsAndCustomCodecs() async throws {
        struct OpenParams: Codable, Equatable {
            let documentUrl: String
            let readOnly: Bool
        }
        struct ViewState: Codable, Equatable {
            let zoomLevel: Double
            let offsets: [Double]
        }

        var diagnostics: [BridgeDiagnostic] = []
        let (bridge, peer) = try await start(options: .init(onDiagnostic: { diagnostics.append($0) }))
        defer { bridge.close() }

        // 1. call(params:as:) with struct + custom snake_case encoder/decoder
        let snakeEncoder = JSONEncoder()
        snakeEncoder.keyEncodingStrategy = .convertToSnakeCase
        let snakeDecoder = JSONDecoder()
        snakeDecoder.keyDecodingStrategy = .convertFromSnakeCase

        let sent1 = expectation(description: "Typed call sent")
        peer.onSend = { sent1.fulfill() }
        let stateTask = Task {
            try await bridge.call(
                "doc.open",
                params: OpenParams(documentUrl: "https://example.com/a.json", readOnly: true),
                as: ViewState.self,
                encoder: snakeEncoder,
                decoder: snakeDecoder
            )
        }
        await fulfillment(of: [sent1], timeout: 2)
        let req1 = try peer.take("request")
        let req1Params = try XCTUnwrap(req1["params"] as? [String: Any])
        XCTAssertEqual(req1Params["document_url"] as? String, "https://example.com/a.json")
        XCTAssertEqual(req1Params["read_only"] as? Bool, true)
        try peer.deliver(bridge, [
            "type": "response",
            "id": try XCTUnwrap(req1["id"] as? String),
            "result": ["zoom_level": 1.5, "offsets": [1.0, 2.0, 3.0]],
        ])
        let state = try await stateTask.value
        XCTAssertEqual(state, ViewState(zoomLevel: 1.5, offsets: [1.0, 2.0, 3.0]))

        // 2. call(as:) with no params + primitive and Optional<T> fragments
        let sent2 = expectation(description: "No-params call sent")
        peer.onSend = { sent2.fulfill() }
        let strTask = Task { try await bridge.call("app.version", as: String.self) }
        await fulfillment(of: [sent2], timeout: 2)
        let req2 = try peer.take("request")
        XCTAssertTrue(req2["params"] is NSNull)
        try peer.deliver(bridge, ["type": "response", "id": try XCTUnwrap(req2["id"] as? String), "result": "1.2.3"])
        let version = try await strTask.value
        XCTAssertEqual(version, "1.2.3")

        let sent3 = expectation(description: "Optional call sent")
        peer.onSend = { sent3.fulfill() }
        let optTask = Task { try await bridge.call("items.find", as: ViewState?.self) }
        await fulfillment(of: [sent3], timeout: 2)
        let req3 = try peer.take("request")
        try peer.deliver(bridge, ["type": "response", "id": try XCTUnwrap(req3["id"] as? String), "result": NSNull()])
        let nilResult = try await optTask.value
        XCTAssertNil(nilResult)

        // 3. call(params:as: Void.self) and call(as: Void.self)
        let sent4 = expectation(description: "Void call with params sent")
        peer.onSend = { sent4.fulfill() }
        let voidTask = Task {
            try await bridge.call("ui.setTheme", params: OpenParams(documentUrl: "m", readOnly: false), as: Void.self)
        }
        await fulfillment(of: [sent4], timeout: 2)
        let req4 = try peer.take("request")
        try peer.deliver(bridge, ["type": "response", "id": try XCTUnwrap(req4["id"] as? String), "result": NSNull()])
        try await voidTask.value

        let sent5 = expectation(description: "Void call without params sent")
        peer.onSend = { sent5.fulfill() }
        let voidTask2 = Task { try await bridge.call("ui.reset", as: Void.self) }
        await fulfillment(of: [sent5], timeout: 2)
        let req5 = try peer.take("request")
        XCTAssertTrue(req5["params"] is NSNull)
        try peer.deliver(bridge, ["type": "response", "id": try XCTUnwrap(req5["id"] as? String), "result": true])
        try await voidTask2.value

        // 4. call error codes: ENCODE_ERROR & INVALID_RESPONSE
        await expectError("ENCODE_ERROR") {
            _ = try await bridge.call("doc.bad", params: Double.nan, as: String.self)
        }
        let sent6 = expectation(description: "Mismatch call sent")
        peer.onSend = { sent6.fulfill() }
        let badRespTask = Task { try await bridge.call("ui.state", as: ViewState.self) }
        await fulfillment(of: [sent6], timeout: 2)
        let req6 = try peer.take("request")
        try peer.deliver(bridge, ["type": "response", "id": try XCTUnwrap(req6["id"] as? String), "result": ["wrong": 1]])
        await expectError("INVALID_RESPONSE") { _ = try await badRespTask.value }

        // 5. emit(data:) with Codable struct and untyped heterogeneous dictionary coexistence
        try await bridge.emit("doc.opened", data: OpenParams(documentUrl: "doc.json", readOnly: true), encoder: snakeEncoder)
        let evt1 = try peer.take("event")
        let evt1Data = try XCTUnwrap(evt1["data"] as? [String: Any])
        XCTAssertEqual(evt1Data["document_url"] as? String, "doc.json")
        let rawDict: [String: Any] = ["a": 1, "b": "two"]
        try await bridge.emit("doc.raw", data: rawDict)
        _ = try peer.take("event")

        // 6. on(as:listener:) valid decode + mismatch drops with listener_failed(decode_failed)
        var receivedStates: [ViewState] = []
        let unsub = try bridge.on("ui.stateChanged", as: ViewState.self, decoder: snakeDecoder) {
            receivedStates.append($0)
        }
        try peer.deliver(bridge, [
            "type": "event",
            "name": "ui.stateChanged",
            "data": ["zoom_level": 2.0, "offsets": [0.0, 0.0, 0.0]],
        ])
        XCTAssertEqual(receivedStates, [ViewState(zoomLevel: 2.0, offsets: [0.0, 0.0, 0.0])])

        try peer.deliver(bridge, ["type": "event", "name": "ui.stateChanged", "data": ["broken": true]])
        XCTAssertEqual(receivedStates.count, 1)
        XCTAssertTrue(diagnostics.contains {
            $0.kind == .listenerFailed && $0.event == "ui.stateChanged" && $0.reason == "decode_failed"
        })
        unsub()

        // 7. register typed overloads: success, INVALID_PARAMS, ENCODE_ERROR, Void & no-params
        let unreg1 = try bridge.register("host.echo", params: OpenParams.self, decoder: snakeDecoder, encoder: snakeEncoder) { params in
            params
        }
        let unreg2 = try bridge.register("host.badEncode", returning: Double.self) { Double.infinity }
        let unreg3 = try bridge.register("host.voidParams", params: String.self) { _ in }
        let unreg4 = try bridge.register("host.voidNoParams", returning: Void.self) {}

        let resp1 = expectation(description: "host.echo ok")
        peer.onSend = { resp1.fulfill() }
        try peer.deliver(bridge, [
            "type": "request",
            "id": "t1",
            "method": "host.echo",
            "params": ["document_url": "ok.json", "read_only": false],
        ])
        await fulfillment(of: [resp1], timeout: 2)
        let out1 = try peer.take("response")
        let out1Result = try XCTUnwrap(out1["result"] as? [String: Any])
        XCTAssertEqual(out1Result["document_url"] as? String, "ok.json")

        let resp2 = expectation(description: "host.echo INVALID_PARAMS")
        peer.onSend = { resp2.fulfill() }
        try peer.deliver(bridge, ["type": "request", "id": "t2", "method": "host.echo", "params": ["nope": 1]])
        await fulfillment(of: [resp2], timeout: 2)
        let out2 = try peer.take("response")
        XCTAssertEqual((out2["error"] as? [String: Any])?["code"] as? String, "INVALID_PARAMS")

        let resp3 = expectation(description: "host.badEncode ENCODE_ERROR")
        peer.onSend = { resp3.fulfill() }
        try peer.deliver(bridge, ["type": "request", "id": "t3", "method": "host.badEncode", "params": NSNull()])
        await fulfillment(of: [resp3], timeout: 2)
        let out3 = try peer.take("response")
        XCTAssertEqual((out3["error"] as? [String: Any])?["code"] as? String, "ENCODE_ERROR")

        let resp4 = expectation(description: "host.voidParams ok")
        peer.onSend = { resp4.fulfill() }
        try peer.deliver(bridge, ["type": "request", "id": "t4", "method": "host.voidParams", "params": "hello"])
        await fulfillment(of: [resp4], timeout: 2)
        let out4 = try peer.take("response")
        XCTAssertTrue(out4["result"] is NSNull)

        let resp5 = expectation(description: "host.voidNoParams ok")
        peer.onSend = { resp5.fulfill() }
        try peer.deliver(bridge, ["type": "request", "id": "t5", "method": "host.voidNoParams", "params": NSNull()])
        await fulfillment(of: [resp5], timeout: 2)
        let out5 = try peer.take("response")
        XCTAssertTrue(out5["result"] is NSNull)

        unreg1()
        unreg2()
        unreg3()
        unreg4()

        // 8. NOT_CONNECTED takes precedence over ENCODE_ERROR when disconnected
        let idlePeer = Peer()
        let idleBridge = WebViewBridge(arm: idlePeer.arm, sendText: idlePeer.send, detach: idlePeer.detach)
        defer { idleBridge.close() }
        await expectError("NOT_CONNECTED") {
            _ = try await idleBridge.call("doc.bad", params: Double.nan, as: String.self)
        }
        await expectError("NOT_CONNECTED") {
            try await idleBridge.emit("doc.bad", data: Double.infinity)
        }
    }

    @MainActor
    func testDefaultWarningDiagnosticsOnlyFireWhenHookIsNil() async throws {
        var warnings: [String] = []
        let peer1 = Peer()
        let bridge1 = WebViewBridge(arm: peer1.arm, sendText: peer1.send, detach: peer1.detach)
        bridge1.defaultWarningLogger = { warnings.append($0) }
        defer { bridge1.close() }

        let ready1 = bridge1.initialize()
        try peer1.deliver(bridge1, ["type": "ready"])
        try await ready1.value
        _ = try peer1.take("readyAck")
        XCTAssertTrue(warnings.isEmpty)

        try peer1.deliver(bridge1, ["type": "event", "name": "e", "data": "top-secret"], version: 2)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("message_dropped"))
        XCTAssertTrue(warnings[0].contains("reason=unsupported_version"))
        XCTAssertFalse(warnings[0].contains("top-secret"))

        // When onDiagnostic is set, defaultWarningLogger is suppressed
        var customDiagnostics: [BridgeDiagnostic] = []
        var suppressedWarnings: [String] = []
        let (bridge2, _) = try await start(options: .init(onDiagnostic: { customDiagnostics.append($0) }))
        bridge2.defaultWarningLogger = { suppressedWarnings.append($0) }
        defer { bridge2.close() }

        bridge2.receive("{bad")
        XCTAssertTrue(suppressedWarnings.isEmpty)
        XCTAssertTrue(customDiagnostics.contains { $0.kind == .messageDropped && $0.reason == "invalid_json" })
    }

    @MainActor
    func testWireJSONScannerAndDirectCodableEdgeCases() async throws {
        // 1. Valid JSON primitives / arrays at top level classify as notObject (invalid_frame), not invalid_json
        for raw in ["\"hello\"", "42", "true", "false", "null", "[1, 2, 3]"] {
            if case .notObject = WireJSON.parseTopLevelObject(raw) {
                // expected
            } else {
                XCTFail("Expected .notObject for \(raw)")
            }
        }

        // 2. Malformed JSON inputs classify as invalidJSON
        let malformed = [
            "",
            "{bad",
            "{\"a\":1,}",
            "[1,]",
            "{\"a\":01}",
            "{\"a\":1e400}",
            "{\"a\":\"\u{0001}\"}",
            "{\"a\":\"\\uD800\"}",
            "{\"a\":\"\\uDC00\"}",
            "{\"a\":\"\\uD83D\\u0041\"}",
            "{\"a\":1} trailing",
            String(repeating: "[", count: 600) + String(repeating: "]", count: 600),
        ]
        for raw in malformed {
            if case .invalidJSON = WireJSON.parseTopLevelObject(raw) {
                // expected
            } else {
                XCTFail("Expected .invalidJSON for \(raw)")
            }
        }

        // 3. Escaped keys, surrogate pairs, unicode, nested structures, and duplicate keys (last wins)
        let tricky = """
        {
          "\\u0076ersion": 1,
          "session": "s\\n\\"桥\\"\\uD83D\\uDE00",
          "type": "event",
          "name": "tick",
          "data": {"old": 1},
          "data": {"emoji": "\\uD83D\\uDE00", "nested": [{}, [true, false, null, -0.5e+2]]}
        }
        """
        guard case .object(let fields) = WireJSON.parseTopLevelObject(tricky) else {
            XCTFail("Expected .object for valid tricky JSON")
            return
        }
        XCTAssertTrue(WireJSON.isVersionOne(fields["version"]))
        XCTAssertEqual(WireJSON.decodeNonEmptyString(fields["session"]), "s\n\"桥\"😀")
        XCTAssertEqual(WireJSON.decodeString(fields["type"]), "event")
        let decodedData = try XCTUnwrap(fields["data"])
        struct TrickyPayload: Decodable, Equatable { let emoji: String }
        let payload = try JSONDecoder().decode(TrickyPayload.self, from: decodedData)
        XCTAssertEqual(payload, TrickyPayload(emoji: "😀"))

        // 4. Pretty-printed custom JSONEncoder + escaped strings in method/session round-trip cleanly
        struct EchoPayload: Codable, Equatable { let text: String }
        let prettyEncoder = JSONEncoder()
        prettyEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let (bridge, peer) = try await start()
        defer { bridge.close() }
        let sent = expectation(description: "Pretty encoded call sent")
        peer.onSend = { sent.fulfill() }
        let task = Task {
            try await bridge.call(
                "echo.\"quoted\"\nline",
                params: EchoPayload(text: "桥😀\t\"ok\""),
                as: EchoPayload.self,
                encoder: prettyEncoder
            )
        }
        await fulfillment(of: [sent], timeout: 2)
        let req = try peer.take("request")
        XCTAssertEqual(req["method"] as? String, "echo.\"quoted\"\nline")
        let reqParams = try XCTUnwrap(req["params"] as? [String: Any])
        XCTAssertEqual(reqParams["text"] as? String, "桥😀\t\"ok\"")
        try peer.deliver(bridge, [
            "type": "response",
            "id": try XCTUnwrap(req["id"] as? String),
            "result": ["text": "桥😀\t\"ok\""],
        ])
        let out = try await task.value
        XCTAssertEqual(out, EchoPayload(text: "桥😀\t\"ok\""))
    }

    @MainActor
    private func start(options: WebViewBridgeOptions = WebViewBridgeOptions()) async throws -> (WebViewBridge, Peer) {
        let peer = Peer()
        let bridge = WebViewBridge(options: options, arm: peer.arm, sendText: peer.send, detach: peer.detach)
        let ready = bridge.initialize()
        try peer.deliver(bridge, ["type": "ready"])
        try await ready.value
        let ack = try peer.take("readyAck")
        XCTAssertEqual(ack["version"] as? Int, 1)
        XCTAssertEqual(ack["session"] as? String, "test-web")
        return (bridge, peer)
    }

    @MainActor
    private func request(_ bridge: WebViewBridge, _ peer: Peer, params: Any) async throws -> (Task<Any, Error>, String) {
        let sent = expectation(description: "Request submitted to transport")
        peer.onSend = { sent.fulfill() }
        let call = Task { try await bridge.call("settings.get", params: params) }
        await fulfillment(of: [sent], timeout: 2)
        let request = try peer.take("request")
        let id = try XCTUnwrap(request["id"] as? String)
        XCTAssertFalse(id.isEmpty)
        XCTAssertEqual(request as NSDictionary, [
            "version": 1, "session": "test-web", "type": "request", "id": id, "method": "settings.get", "params": params,
        ] as NSDictionary)
        return (call, id)
    }

    @MainActor
    private func expectError(_ code: String, _ context: String = "", operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected \(code). \(context)")
        } catch {
            XCTAssertEqual((error as? BridgeError)?.code, code, context)
        }
    }
}
