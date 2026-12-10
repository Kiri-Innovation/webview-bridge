import Foundation
import os
import WebKit

/// A bridge failure or an error thrown by a handler. Branch on `code`, not `message`.
public struct BridgeError: LocalizedError, Sendable, Equatable {
    public let code: String
    public let message: String
    public var errorDescription: String? { message }

    public init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

public enum BridgeDiagnosticKind: String, Sendable, Equatable {
    case handshakeStarted = "handshake_started"
    case handshakeReady = "handshake_ready"
    case handshakeFailed = "handshake_failed"
    case sessionClosed = "session_closed"
    case callStarted = "call_started"
    case callSucceeded = "call_succeeded"
    case callFailed = "call_failed"
    case handlerRegistered = "handler_registered"
    case handlerUnregistered = "handler_unregistered"
    case handlerFailed = "handler_failed"
    case listenerFailed = "listener_failed"
    case messageDropped = "message_dropped"
}

/// Metadata-only diagnostic event. Never includes parameters, results, event payloads, or full URLs.
public struct BridgeDiagnostic: Sendable, Equatable {
    public let kind: BridgeDiagnosticKind
    public let session: String?
    public let id: String?
    public let method: String?
    public let event: String?
    public let code: String?
    public let reason: String?

    public init(
        kind: BridgeDiagnosticKind,
        session: String? = nil,
        id: String? = nil,
        method: String? = nil,
        event: String? = nil,
        code: String? = nil,
        reason: String? = nil
    ) {
        self.kind = kind
        self.session = session
        self.id = id
        self.method = method
        self.event = event
        self.code = code
        self.reason = reason
    }
}

/// Configuration for a `WebViewBridge` session.
public struct WebViewBridgeOptions: Sendable {
    /// Optional origin filter (e.g. `"https://example.com"` or `"myapp://app.local"`). `nil` allows any origin.
    public var trustedOrigin: String?
    /// Optional metadata-only diagnostic hook.
    public var onDiagnostic: (@MainActor @Sendable (BridgeDiagnostic) -> Void)?

    public init(
        trustedOrigin: String? = nil,
        onDiagnostic: (@MainActor @Sendable (BridgeDiagnostic) -> Void)? = nil
    ) {
        self.trustedOrigin = trustedOrigin
        self.onDiagnostic = onDiagnostic
    }
}

private struct ParsedOrigin: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    static func parseTrustedOrigin(_ raw: String) -> ParsedOrigin? {
        guard !raw.isEmpty, let components = URLComponents(string: raw),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let scheme = components.scheme?.lowercased(), !scheme.isEmpty,
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : -1
        return ParsedOrigin(scheme: scheme, host: host, port: components.port ?? defaultPort)
    }

    static func parse(_ url: URL) -> ParsedOrigin? {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty,
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : -1
        return ParsedOrigin(scheme: scheme, host: host, port: url.port ?? defaultPort)
    }
}

private final class UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

@MainActor
private final class WeakBridgeBox {
    weak var owner: WebViewBridge?
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var owner: WebViewBridge?
    let token = UUID()

    init(owner: WebViewBridge) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            owner?.handleScriptMessage(message)
        }
    }
}

private final class HandlerRegistration: @unchecked Sendable {
    private weak var controller: WKUserContentController?
    private var token: UUID?
    private let name: String

    init(name: String) {
        self.name = name
    }

    @MainActor
    func install(on controller: WKUserContentController, owner: WebViewBridge) {
        uninstall()
        controller.removeScriptMessageHandler(forName: name)
        let proxy = WeakScriptMessageHandler(owner: owner)
        controller.add(proxy, name: name)
        WebViewBridge.setActiveHandlerToken(proxy.token, for: controller)
        self.controller = controller
        self.token = proxy.token
    }

    @MainActor
    func uninstall() {
        guard let controller, let token else { return }
        WebViewBridge.removeHandlerIfMatching(controller: controller, token: token)
        self.controller = nil
        self.token = nil
    }

    deinit {
        guard let controller, let token else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                WebViewBridge.removeHandlerIfMatching(controller: controller, token: token)
            }
        } else {
            let box = UncheckedBox(controller)
            let capturedToken = token
            Task { @MainActor in
                WebViewBridge.removeHandlerIfMatching(controller: box.value, token: capturedToken)
            }
        }
    }
}

/// A MainActor-isolated session for one WebView document. A closed session cannot be initialized again.
@MainActor
public final class WebViewBridge: NSObject {
    /// Receives and returns decoded Foundation JSON values. Use `NSNull` for JSON null.
    public typealias Handler = @MainActor (Any) async throws -> Any
    /// Removes a local registration or subscription without stopping active work. Safe to call repeatedly.
    public typealias Cleanup = @MainActor () -> Void

    private static let name = "webViewBridgeV1"
    private static let logger = Logger(subsystem: "com.kiri.webviewbridge", category: "WebViewBridge")
    private static let activeHandlers = NSMapTable<WKUserContentController, NSUUID>.weakToStrongObjects()
    internal var defaultWarningLogger: @MainActor (String) -> Void = { message in
        WebViewBridge.logger.warning("\(message, privacy: .public)")
    }

    private enum State { case idle, initializing, ready, closed }
    private struct Pending {
        let method: String
        let continuation: CheckedContinuation<Data, Error>
    }

    private weak var webView: WKWebView?
    private let registration = HandlerRegistration(name: WebViewBridge.name)
    private var targetFrame: WKFrameInfo?

    private let options: WebViewBridgeOptions
    private let parsedTrustedOrigin: ParsedOrigin?
    private let invalidTrustedOrigin: Bool
    private let armTransport: (@MainActor () -> Void)?
    private let sendText: @MainActor (String, WKFrameInfo?) async throws -> Void
    private let detachTransport: Cleanup

    private var state = State.idle
    private var awaitingAck = false
    private var session: String?
    private var closeReason: BridgeError?
    private var sequence = 0
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var pending: [String: Pending] = [:]
    private var handlers: [String: (UUID, @MainActor (Data) async throws -> Data)] = [:]
    private var listeners: [String: [(UUID, @MainActor (Data) -> Void)]] = [:]
    private var readyListeners: [(UUID, @MainActor () -> Void)] = []
    private var closeListeners: [(UUID, @MainActor (BridgeError) -> Void)] = []

    init(
        options: WebViewBridgeOptions = WebViewBridgeOptions(),
        arm: (@MainActor () -> Void)? = nil,
        sendText: @escaping @MainActor (String, WKFrameInfo?) async throws -> Void,
        detach: @escaping Cleanup = {}
    ) {
        self.options = options
        if let rawOrigin = options.trustedOrigin {
            let parsed = ParsedOrigin.parseTrustedOrigin(rawOrigin)
            self.parsedTrustedOrigin = parsed
            self.invalidTrustedOrigin = parsed == nil
        } else {
            self.parsedTrustedOrigin = nil
            self.invalidTrustedOrigin = false
        }
        self.armTransport = arm
        self.sendText = sendText
        self.detachTransport = detach
        super.init()
    }

    /// Bind before loading the page. Call `close()` when replacing the document, on load failure, or on teardown.
    public convenience init(webView: WKWebView, options: WebViewBridgeOptions = WebViewBridgeOptions()) {
        let box = WeakBridgeBox()
        self.init(
            options: options,
            arm: { [weak webView] in
                guard let view = webView, let owner = box.owner else { return }
                owner.registration.install(on: view.configuration.userContentController, owner: owner)
            },
            sendText: { [weak webView] text, frame in
                guard let view = webView else {
                    throw BridgeError("TRANSPORT_ERROR", "WebView is no longer available")
                }
                let accepted = try await view.callAsyncJavaScript(
                    "return typeof globalThis.__receiveWebViewBridgeV1 === 'function' ? globalThis.__receiveWebViewBridgeV1(message) : false",
                    arguments: ["message": text],
                    in: frame,
                    contentWorld: .page
                ) as? Bool
                guard accepted == true else {
                    throw BridgeError("TRANSPORT_ERROR", "The document did not accept the message")
                }
            },
            detach: {
                box.owner?.registration.uninstall()
            }
        )
        self.webView = webView
        box.owner = self
    }

    /// Arm the transport and start the handshake before loading the page, then await the returned task.
    /// Repeated calls share one handshake. Canceling a caller's task stops only that caller's wait.
    public func initialize() -> Task<Void, Error> {
        if state == .closed { return Task { throw Self.closedError() } }
        if state == .idle {
            if let invalid = validateConfiguration() {
                diagnose(kind: .handshakeFailed, code: invalid.code, reason: "invalid_options")
                end(invalid)
                return Task { throw invalid }
            }
            state = .initializing
            armTransport?()
            diagnose(kind: .handshakeStarted)
        }
        return Task { @MainActor [weak self] in
            guard let self else { throw Self.closedError() }
            if self.state == .ready { return }
            if self.state == .closed { throw Self.closedError() }
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if self.state == .ready {
                        continuation.resume()
                        return
                    }
                    if self.state == .closed {
                        continuation.resume(throwing: Self.closedError())
                        return
                    }
                    self.waiters[waiterID] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelWaiter(waiterID)
                }
            }
        }
    }

    /// Reports whether the handshake is complete, not whether the page or application data is ready.
    public func isReady() -> Bool { state == .ready }

    /// Runs on handshake success (immediately if already ready) and returns an unsubscribe function. Await initialization for failures.
    public func onReady(_ listener: @escaping @MainActor () -> Void) throws -> Cleanup {
        try checkOpen()
        if isReady() { listener(); return {} }
        let token = UUID()
        readyListeners.append((token, listener))
        return { [weak self] in
            self?.readyListeners.removeAll { $0.0 == token }
        }
    }

    /// Runs once when the session closes (immediately if already closed) and returns an unsubscribe function.
    public func onClose(_ listener: @escaping @MainActor (BridgeError) -> Void) -> Cleanup {
        if state == .closed {
            listener(closeReason ?? Self.closedError())
            return {}
        }
        let token = UUID()
        closeListeners.append((token, listener))
        return { [weak self] in
            self?.closeListeners.removeAll { $0.0 == token }
        }
    }

    /// Registers one handler per method, even before readiness, and returns an unregister function.
    public func register(_ method: String, handler: @escaping Handler) throws -> Cleanup {
        try registerRaw(method) { paramsData in
            let params = try WireJSON.decodeFoundationValue(paramsData, errorCode: "INVALID_REQUEST")
            let result = try await handler(params)
            return try WireJSON.encodeFoundationValue(result)
        }
    }

    /// Subscribes even before readiness and returns an unsubscribe function. Events are not replayed.
    public func on(_ name: String, listener: @escaping @MainActor (Any) -> Void) throws -> Cleanup {
        try onRaw(name) { [weak self] data in
            do {
                let value = try WireJSON.decodeFoundationValue(data)
                listener(value)
            } catch {
                self?.reportListenerFailure(event: name, reason: "decode_failed")
            }
        }
    }

    /// Waits for the peer's JSON result. Requires readiness; caller task cancellation stops local waiting without closing the session.
    public func call(_ method: String, params: Any = NSNull()) async throws -> Any {
        let resultData = try await callRaw(method) {
            try WireJSON.encodeFoundationValue(params)
        }
        return try WireJSON.decodeFoundationValue(resultData)
    }

    /// Sends a one-way event after readiness. Completion means local submission, not delivery or handling by the peer.
    public func emit(_ name: String, data: Any = NSNull()) async throws {
        try await emitRaw(name) {
            try WireJSON.encodeFoundationValue(data)
        }
    }

    internal func registerRaw(
        _ method: String,
        handler: @escaping @MainActor (Data) async throws -> Data
    ) throws -> Cleanup {
        try checkOpen()
        guard !method.isEmpty, handlers[method] == nil else {
            throw BridgeError("INVALID_ARGUMENT", "Invalid or duplicate method")
        }
        let token = UUID()
        handlers[method] = (token, handler)
        diagnose(kind: .handlerRegistered, method: method)
        return { [weak self] in
            guard let self, self.handlers[method]?.0 == token else { return }
            self.handlers.removeValue(forKey: method)
            self.diagnose(kind: .handlerUnregistered, method: method)
        }
    }

    internal func onRaw(
        _ name: String,
        listener: @escaping @MainActor (Data) -> Void
    ) throws -> Cleanup {
        try checkOpen()
        guard !name.isEmpty else { throw BridgeError("INVALID_ARGUMENT", "Invalid event name") }
        let token = UUID()
        listeners[name, default: []].append((token, listener))
        return { [weak self] in
            guard let self, var list = self.listeners[name] else { return }
            list.removeAll { $0.0 == token }
            if list.isEmpty { self.listeners.removeValue(forKey: name) } else { self.listeners[name] = list }
        }
    }

    internal func callRaw(
        _ method: String,
        encodeParams: () throws -> Data
    ) async throws -> Data {
        try ensureReady(forName: method, kind: "method")
        guard let session else { throw BridgeError("TRANSPORT_ERROR", "No receiving document") }
        sequence += 1
        let id = String(sequence)
        diagnose(kind: .callStarted, id: id, method: method)
        let encoded: String
        do {
            let paramsData = try encodeParams()
            encoded = WireJSON.encodeRequest(session: session, id: id, method: method, paramsData: paramsData)
        } catch {
            diagnose(kind: .callFailed, id: id, method: method, code: (error as? BridgeError)?.code)
            throw error
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    diagnose(kind: .callFailed, id: id, method: method, code: "CANCELLED")
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = Pending(method: method, continuation: continuation)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do { try await self.sendEncoded(encoded) }
                    catch { self.settle(id, .failure(error)) }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPending(id)
            }
        }
    }

    internal func emitRaw(
        _ name: String,
        encodeData: () throws -> Data
    ) async throws {
        try ensureReady(forName: name, kind: "event")
        guard let session else { throw BridgeError("TRANSPORT_ERROR", "No receiving document") }
        let data = try encodeData()
        let encoded = WireJSON.encodeEvent(session: session, name: name, data: data)
        try await sendEncoded(encoded)
    }

    /// Detaches the transport. Pending calls fail with `SESSION_CLOSED`.
    public func close() { end(Self.closedError()) }

    // MARK: - Transport Integration

    fileprivate static func setActiveHandlerToken(_ token: UUID, for controller: WKUserContentController) {
        activeHandlers.setObject(token as NSUUID, forKey: controller)
    }

    fileprivate static func removeHandlerIfMatching(controller: WKUserContentController, token: UUID) {
        if let active = activeHandlers.object(forKey: controller) as UUID?, active == token {
            controller.removeScriptMessageHandler(forName: name)
            activeHandlers.removeObject(forKey: controller)
        }
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard state != .closed, let webView, message.webView === webView, message.name == Self.name else { return }
        if let expectedOrigin = parsedTrustedOrigin {
            guard let source = message.frameInfo.request.url,
                  let actualOrigin = ParsedOrigin.parse(source),
                  actualOrigin == expectedOrigin else {
                diagnose(kind: .messageDropped, reason: "untrusted_origin")
                return
            }
        }
        guard let text = message.body as? String else {
            diagnose(kind: .messageDropped, reason: "invalid_frame")
            return
        }
        receive(text, frame: message.frameInfo)
    }

    func receive(_ text: String, frame: WKFrameInfo? = nil, sourceURL: URL? = nil) {
        guard state != .closed else {
            diagnose(kind: .messageDropped, reason: "closed")
            return
        }
        if let expectedOrigin = parsedTrustedOrigin, frame == nil {
            guard let sourceURL, let actual = ParsedOrigin.parse(sourceURL), actual == expectedOrigin else {
                diagnose(kind: .messageDropped, reason: "untrusted_origin")
                return
            }
        }
        let fields: [String: Data]
        switch WireJSON.parseTopLevelObject(text) {
        case .invalidJSON:
            diagnose(kind: .messageDropped, reason: "invalid_json")
            return
        case .notObject:
            diagnose(kind: .messageDropped, reason: "invalid_frame")
            return
        case .object(let parsed):
            fields = parsed
        }
        guard WireJSON.isVersionOne(fields["version"]) else {
            diagnose(kind: .messageDropped, reason: "unsupported_version")
            return
        }
        guard let incomingSession = WireJSON.decodeNonEmptyString(fields["session"]) else {
            diagnose(kind: .messageDropped, reason: "invalid_frame")
            return
        }

        let messageType = WireJSON.decodeString(fields["type"])
        if messageType == "ready" {
            guard state == .initializing else {
                diagnose(kind: .messageDropped, reason: state == .idle ? "not_ready" : "duplicate_ready")
                return
            }
            guard session == nil else {
                diagnose(kind: .messageDropped, reason: "duplicate_ready")
                return
            }
            session = incomingSession
            targetFrame = frame
            awaitingAck = true
            let ackText = WireJSON.encodeReadyAck(session: incomingSession)
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.sendEncoded(ackText)
                    self.completeReadiness()
                } catch {
                    guard self.state == .initializing else { return }
                    self.awaitingAck = false
                    let failure = error as? BridgeError ?? BridgeError("TRANSPORT_ERROR", "Could not confirm readiness")
                    self.diagnose(kind: .handshakeFailed, code: failure.code, reason: "send_ready_ack_failed")
                    self.end(failure)
                }
            }
            return
        }

        guard incomingSession == session else {
            diagnose(kind: .messageDropped, reason: "session_mismatch")
            return
        }

        // Web only emits business messages after receiving `readyAck`. If one reaches Swift
        // before `callAsyncJavaScript` finishes resuming, promote to `.ready` immediately so
        // handlers/listeners invoked by that message see `isReady() == true`.
        if state == .initializing && awaitingAck {
            completeReadiness()
        }
        guard state == .ready else {
            diagnose(kind: .messageDropped, reason: "not_ready")
            return
        }

        switch messageType {
        case "response":
            guard let id = WireJSON.decodeNonEmptyString(fields["id"]), pending[id] != nil else {
                diagnose(kind: .messageDropped, id: WireJSON.decodeNonEmptyString(fields["id"]), reason: "unknown_response")
                return
            }
            if let resultData = fields["result"], fields["error"] == nil {
                settle(id, .success(resultData))
            } else if fields["result"] == nil, let errorData = fields["error"],
                      let bridgeError = WireJSON.decodeErrorPayload(errorData) {
                settle(id, .failure(bridgeError))
            } else {
                settle(id, .failure(BridgeError("INVALID_RESPONSE", "Invalid response envelope")))
            }
        case "request":
            guard let id = WireJSON.decodeNonEmptyString(fields["id"]) else {
                diagnose(kind: .messageDropped, reason: "invalid_frame")
                return
            }
            let method = WireJSON.decodeNonEmptyString(fields["method"])
            let paramsData = fields["params"]
            Task { @MainActor [weak self] in
                await self?.handle(id, method: method, paramsData: paramsData)
            }
        case "event":
            guard let name = WireJSON.decodeNonEmptyString(fields["name"]), let data = fields["data"] else {
                diagnose(kind: .messageDropped, reason: "invalid_frame")
                return
            }
            let callbacks = listeners[name]?.map(\.1) ?? []
            for callback in callbacks {
                guard state == .ready else { break }
                callback(data)
            }
        default:
            diagnose(kind: .messageDropped, reason: "invalid_frame")
        }
    }

    private func completeReadiness() {
        guard state == .initializing else { return }
        awaitingAck = false
        state = .ready
        diagnose(kind: .handshakeReady)
        finishInitialization()
        let callbacks = readyListeners.map(\.1)
        readyListeners.removeAll()
        for callback in callbacks {
            guard state == .ready else { break }
            callback()
        }
    }

    private func handle(_ id: String, method: String?, paramsData: Data?) async {
        guard state != .closed else { return }
        let resultData: Data
        do {
            guard let method, let paramsData else {
                throw BridgeError("INVALID_REQUEST", "Invalid request envelope")
            }
            guard let handler = handlers[method]?.1 else {
                throw BridgeError("METHOD_NOT_FOUND", "No registered handler")
            }
            resultData = try await handler(paramsData)
        } catch {
            let failure = error as? BridgeError ?? BridgeError("HANDLER_ERROR", "Handler failed")
            diagnose(kind: .handlerFailed, id: id, method: method, code: failure.code)
            await sendFailure(id, failure)
            return
        }
        guard state != .closed, let session else { return }
        do {
            let encoded = WireJSON.encodeResponseResult(session: session, id: id, resultData: resultData)
            try await sendEncoded(encoded)
        } catch {
            diagnose(kind: .handlerFailed, id: id, method: method, reason: "send_response_failed")
        }
    }

    private func sendFailure(_ id: String, _ failure: BridgeError) async {
        guard state != .closed, let session else { return }
        let code = failure.code.isEmpty ? "HANDLER_ERROR" : failure.code
        let encoded = WireJSON.encodeResponseError(session: session, id: id, code: code, message: failure.message)
        try? await sendEncoded(encoded)
    }

    private func sendEncoded(_ text: String) async throws {
        try checkOpen()
        do {
            try await sendText(text, targetFrame)
        } catch {
            throw state == .closed ? Self.closedError() : BridgeError("TRANSPORT_ERROR", "Could not reach the Web document")
        }
        try checkOpen()
    }

    private func validateConfiguration() -> BridgeError? {
        if invalidTrustedOrigin {
            return BridgeError("INVALID_ARGUMENT", "Invalid trustedOrigin")
        }
        return nil
    }

    internal func ensureReady(forName name: String, kind: String) throws {
        try checkReady()
        guard !name.isEmpty else { throw BridgeError("INVALID_ARGUMENT", "Invalid \(kind) name") }
    }

    internal func reportListenerFailure(event: String, reason: String) {
        diagnose(kind: .listenerFailed, event: event, reason: reason)
    }

    private func diagnose(
        kind: BridgeDiagnosticKind,
        id: String? = nil,
        method: String? = nil,
        event: String? = nil,
        code: String? = nil,
        reason: String? = nil
    ) {
        let diagnostic = BridgeDiagnostic(
            kind: kind,
            session: session,
            id: id,
            method: method,
            event: event,
            code: code,
            reason: reason
        )
        if let onDiagnostic = options.onDiagnostic {
            onDiagnostic(diagnostic)
        } else if Self.shouldWarnByDefault(kind) {
            defaultWarningLogger(Self.formatWarning(diagnostic))
        }
    }

    private static func shouldWarnByDefault(_ kind: BridgeDiagnosticKind) -> Bool {
        switch kind {
        case .handshakeFailed, .messageDropped, .handlerFailed, .listenerFailed:
            return true
        default:
            return false
        }
    }

    private static func formatWarning(_ diagnostic: BridgeDiagnostic) -> String {
        var parts = ["[WebViewBridge] \(diagnostic.kind.rawValue)"]
        if let reason = diagnostic.reason { parts.append("reason=\(reason)") }
        if let code = diagnostic.code { parts.append("code=\(code)") }
        if let method = diagnostic.method { parts.append("method=\(method)") }
        if let event = diagnostic.event { parts.append("event=\(event)") }
        if let id = diagnostic.id { parts.append("id=\(id)") }
        return parts.joined(separator: " ")
    }

    private func checkOpen() throws { if state == .closed { throw Self.closedError() } }
    private func checkReady() throws {
        try checkOpen()
        if !isReady() { throw BridgeError("NOT_CONNECTED", "Bridge handshake is not complete") }
    }

    private func settle(_ id: String, _ result: Result<Data, Error>) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        switch result {
        case .success:
            diagnose(kind: .callSucceeded, id: id, method: entry.method)
        case .failure(let error):
            diagnose(kind: .callFailed, id: id, method: entry.method, code: (error as? BridgeError)?.code)
        }
        entry.continuation.resume(with: result)
    }

    private func cancelPending(_ id: String) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        diagnose(kind: .callFailed, id: id, method: entry.method, code: "CANCELLED")
        entry.continuation.resume(throwing: CancellationError())
    }

    private func cancelWaiter(_ id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        continuation.resume(throwing: CancellationError())
    }

    private func finishInitialization(_ error: BridgeError? = nil) {
        let activeWaiters = Array(waiters.values)
        waiters.removeAll()
        for waiter in activeWaiters {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
    }

    private func end(_ error: BridgeError) {
        guard state != .closed else { return }
        state = .closed
        awaitingAck = false
        closeReason = error
        finishInitialization(error)
        detachTransport()
        targetFrame = nil
        for id in Array(pending.keys) { settle(id, .failure(Self.closedError())) }
        let closeCallbacks = closeListeners.map(\.1)
        handlers.removeAll()
        listeners.removeAll()
        readyListeners.removeAll()
        closeListeners.removeAll()
        diagnose(kind: .sessionClosed, code: error.code)
        for callback in closeCallbacks { callback(error) }
    }

    private static func closedError() -> BridgeError { BridgeError("SESSION_CLOSED", "Bridge session closed") }
}
