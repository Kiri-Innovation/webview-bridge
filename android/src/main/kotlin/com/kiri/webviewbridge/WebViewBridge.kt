package com.kiri.webviewbridge

import android.util.Log
import android.webkit.WebView
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** A bridge failure or an error thrown by a handler. Branch on [code], not the message. */
class BridgeError(val code: String, message: String) : Exception(message)

enum class BridgeDiagnosticKind {
    HANDSHAKE_STARTED,
    HANDSHAKE_READY,
    HANDSHAKE_FAILED,
    SESSION_CLOSED,
    CALL_STARTED,
    CALL_SUCCEEDED,
    CALL_FAILED,
    HANDLER_REGISTERED,
    HANDLER_UNREGISTERED,
    HANDLER_FAILED,
    LISTENER_FAILED,
    MESSAGE_DROPPED,
}

/** Metadata-only diagnostic event. Never includes parameters, results, event payloads, or full URLs. */
data class BridgeDiagnostic(
    val kind: BridgeDiagnosticKind,
    val session: String? = null,
    val id: String? = null,
    val method: String? = null,
    val event: String? = null,
    val code: String? = null,
    val reason: String? = null,
)

/** Configuration for a [WebViewBridge] session. */
data class WebViewBridgeOptions(
    /** Optional origin rule (e.g. `"https://example.com"` or `"https://appassets.androidplatform.net"`). `null` allows any origin. */
    val trustedOrigin: String? = null,
    /** Optional metadata-only diagnostic hook. */
    val onDiagnostic: ((BridgeDiagnostic) -> Unit)? = null,
)

/** A session for one WebView document. Call its API and cleanup functions on the main thread. */
class WebViewBridge internal constructor(
    private val transport: BridgeTransport,
    dispatcher: CoroutineDispatcher,
    private val options: WebViewBridgeOptions = WebViewBridgeOptions(),
) {
    /** Bind before loading or restoring the document. Call [close] when replacing the document, on load failure, or on teardown. */
    constructor(
        webView: WebView,
        options: WebViewBridgeOptions = WebViewBridgeOptions(),
    ) : this(AndroidTransport(webView, options.trustedOrigin), Dispatchers.Main.immediate, options)

    private enum class State { Idle, Initializing, Ready, Closed }
    private class Handler(val run: suspend (JsonElement) -> JsonElement)
    private class PendingCall(val method: String, val deferred: CompletableDeferred<JsonElement>)

    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val handlers = mutableMapOf<String, Handler>()
    private val listeners = mutableMapOf<String, MutableMap<Any, (JsonElement) -> Unit>>()
    private val readyListeners = mutableMapOf<Any, () -> Unit>()
    private val closeListeners = mutableMapOf<Any, (BridgeError) -> Unit>()
    private val initWaiters = mutableMapOf<Any, CompletableDeferred<Unit>>()
    private val pending = mutableMapOf<String, PendingCall>()
    private var state = State.Idle
    private var session: String? = null
    private var closeReason: BridgeError? = null
    private var sequence = 0L

    internal var defaultWarningLogger: (String) -> Unit = { message ->
        runCatching { Log.w(LOG_TAG, message) }
    }

    init {
        if (options.trustedOrigin != null && normalizeTrustedOrigin(options.trustedOrigin) == null) {
            throw BridgeError("INVALID_ARGUMENT", "Invalid trustedOrigin")
        }
    }

    /**
     * Arm the transport and start the handshake before loading the page, then await the returned [Deferred].
     * Repeated calls share one handshake. Canceling a returned [Deferred] stops only that caller's wait.
     */
    fun initialize(): Deferred<Unit> {
        checkMain()
        if (state == State.Closed) {
            return CompletableDeferred<Unit>().also { it.completeExceptionally(closedError()) }
        }
        if (state == State.Ready) {
            return CompletableDeferred(Unit)
        }
        if (state == State.Idle) {
            if (!transport.install(::receive, ::onTransportDrop)) {
                val unavailable = BridgeError("BRIDGE_UNAVAILABLE", "WebView does not support WEB_MESSAGE_LISTENER")
                diagnose(BridgeDiagnosticKind.HANDSHAKE_FAILED, code = unavailable.code, reason = "unsupported_webview")
                end(unavailable)
                return CompletableDeferred<Unit>().also { it.completeExceptionally(unavailable) }
            }
            state = State.Initializing
            diagnose(BridgeDiagnosticKind.HANDSHAKE_STARTED)
        }
        val token = Any()
        val waiter = CompletableDeferred<Unit>()
        initWaiters[token] = waiter
        return waiter
    }

    /** Reports whether the handshake is complete, not whether the page or application data is ready. */
    fun isReady(): Boolean {
        checkMain()
        return state == State.Ready
    }

    /** Runs on handshake success (immediately if already ready) and returns an unsubscribe function. Await initialization for failures. */
    fun onReady(listener: () -> Unit): () -> Unit {
        checkOpen()
        if (isReady()) {
            invokeListener("onReady") { listener() }
            return {}
        }
        val token = Any()
        readyListeners[token] = listener
        return {
            checkMain()
            readyListeners.remove(token)
        }
    }

    /** Runs once when the session closes (immediately if already closed) and returns an unsubscribe function. */
    fun onClose(listener: (BridgeError) -> Unit): () -> Unit {
        checkMain()
        if (state == State.Closed) {
            val reason = closeReason ?: closedError()
            invokeListener("onClose") { listener(reason) }
            return {}
        }
        val token = Any()
        closeListeners[token] = listener
        return {
            checkMain()
            closeListeners.remove(token)
        }
    }

    /** Registers one handler per method, even before readiness. Unregistering does not stop a running handler. */
    fun register(method: String, handler: suspend (JsonElement) -> JsonElement): () -> Unit {
        checkOpen()
        if (method.isEmpty() || handlers.containsKey(method)) {
            throw BridgeError("INVALID_ARGUMENT", "Invalid or duplicate method")
        }
        val entry = Handler(handler)
        handlers[method] = entry
        diagnose(BridgeDiagnosticKind.HANDLER_REGISTERED, method = method)
        return {
            checkMain()
            if (handlers[method] === entry) {
                handlers.remove(method)
                diagnose(BridgeDiagnosticKind.HANDLER_UNREGISTERED, method = method)
            }
        }
    }

    /** Subscribes even before readiness and returns an unsubscribe function. Events are not replayed. */
    fun on(name: String, listener: (JsonElement) -> Unit): () -> Unit {
        checkOpen()
        if (name.isEmpty()) throw BridgeError("INVALID_ARGUMENT", "Invalid event name")
        val group = listeners.getOrPut(name) { mutableMapOf() }
        val token = Any()
        group[token] = listener
        return {
            checkMain()
            if (group.remove(token) != null && group.isEmpty()) listeners.remove(name)
        }
    }

    /** Waits for the peer's JSON result. Requires readiness; caller cancellation stops local waiting without closing the session. */
    suspend fun call(
        method: String,
        params: JsonElement = JsonNull,
    ): JsonElement {
        checkReady()
        if (method.isEmpty()) throw BridgeError("INVALID_ARGUMENT", "Invalid method name")
        val id = (++sequence).toString()
        val deferred = CompletableDeferred<JsonElement>()
        pending[id] = PendingCall(method, deferred)
        diagnose(BridgeDiagnosticKind.CALL_STARTED, id = id, method = method)
        try {
            send("request") {
                put("id", id)
                put("method", method)
                put("params", params)
            }
            val value = deferred.await()
            diagnose(BridgeDiagnosticKind.CALL_SUCCEEDED, id = id, method = method)
            return value
        } catch (error: CancellationException) {
            diagnose(BridgeDiagnosticKind.CALL_FAILED, id = id, method = method, code = "CANCELLED")
            throw error
        } catch (error: BridgeError) {
            diagnose(BridgeDiagnosticKind.CALL_FAILED, id = id, method = method, code = error.code)
            throw error
        } finally {
            pending.remove(id)
        }
    }

    /** Sends a one-way event after readiness. Completion means local submission, not delivery or handling by the peer. */
    suspend fun emit(name: String, data: JsonElement = JsonNull) {
        checkReady()
        if (name.isEmpty()) throw BridgeError("INVALID_ARGUMENT", "Invalid event name")
        send("event") {
            put("name", name)
            put("data", data)
        }
    }

    /** Close before replacing or reloading the document, or on teardown. Pending calls fail with `SESSION_CLOSED`. */
    fun close() {
        checkMain()
        end(closedError())
    }

    private fun onTransportDrop(reason: String) {
        diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = reason)
    }

    private fun receive(text: String, acceptReady: (() -> Unit)?) {
        if (state == State.Closed) {
            diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "closed")
            return
        }
        val parsed = runCatching { Json.parseToJsonElement(text) }.getOrNull()
        if (parsed == null) {
            diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "invalid_json")
            return
        }
        val frame = parsed as? JsonObject
        if (frame == null) {
            diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "invalid_frame")
            return
        }
        if (runCatching { frame.checkJSON() }.isFailure) {
            diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "invalid_json")
            return
        }
        val version = frame["version"] as? JsonPrimitive
        if (version == null || version.isString || version.content.toDoubleOrNull() != 1.0) {
            diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "unsupported_version")
            return
        }
        val incoming = frame.string("session")
        if (incoming == null) {
            diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "invalid_frame")
            return
        }
        if (frame.string("type") == "ready") {
            if (state != State.Initializing) {
                diagnose(
                    BridgeDiagnosticKind.MESSAGE_DROPPED,
                    reason = if (state == State.Idle) "not_ready" else "duplicate_ready",
                )
                return
            }
            if (session != null || acceptReady == null) {
                diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "duplicate_ready")
                return
            }
            session = incoming
            acceptReady()
            try {
                send("readyAck") {}
            } catch (error: BridgeError) {
                diagnose(BridgeDiagnosticKind.HANDSHAKE_FAILED, code = error.code, reason = "send_ready_ack_failed")
                end(error)
                return
            }
            state = State.Ready
            diagnose(BridgeDiagnosticKind.HANDSHAKE_READY)
            val waiters = initWaiters.values.toList()
            initWaiters.clear()
            waiters.forEach { it.complete(Unit) }
            val callbacks = readyListeners.values.toList()
            readyListeners.clear()
            for (callback in callbacks) {
                if (state != State.Ready) break
                invokeListener("onReady") { callback() }
            }
            return
        }
        if (incoming != session) {
            diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "session_mismatch")
            return
        }
        if (state != State.Ready) {
            diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "not_ready")
            return
        }
        val id = frame.string("id")
        when (frame.string("type")) {
            "response" -> {
                val entry = id?.let { pending.remove(it) }
                if (entry == null) {
                    diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, id = id, reason = "unknown_response")
                    return
                }
                val result = frame["result"]
                val error = frame["error"] as? JsonObject
                val code = error?.string("code")
                val message = error?.string("message", nonempty = false)
                when {
                    result != null && !frame.containsKey("error") -> entry.deferred.complete(result)
                    result == null && code != null && message != null -> entry.deferred.completeExceptionally(BridgeError(code, message))
                    else -> entry.deferred.completeExceptionally(BridgeError("INVALID_RESPONSE", "Invalid response envelope"))
                }
            }
            "request" -> {
                if (id == null) {
                    diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "invalid_frame")
                    return
                }
                scope.launch { handle(id, frame) }
            }
            "event" -> {
                val name = frame.string("name")
                val data = frame["data"]
                if (name == null || data == null) {
                    diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "invalid_frame")
                    return
                }
                val callbacks = listeners[name]?.values?.toList().orEmpty()
                for (callback in callbacks) {
                    if (state != State.Ready) break
                    invokeListener(name) { callback(data) }
                }
            }
            else -> diagnose(BridgeDiagnosticKind.MESSAGE_DROPPED, reason = "invalid_frame")
        }
    }

    private suspend fun handle(id: String, request: JsonObject) {
        if (state == State.Closed) return
        val method = request.string("method")
        val result = try {
            if (method == null) throw BridgeError("INVALID_REQUEST", "Invalid method name")
            val params = request["params"] ?: throw BridgeError("INVALID_REQUEST", "Missing params")
            val handler = handlers[method] ?: throw BridgeError("METHOD_NOT_FOUND", "No registered handler")
            handler.run(params)
        } catch (cause: Exception) {
            if (cause is CancellationException && state == State.Closed) throw cause
            val failure = cause as? BridgeError ?: BridgeError("HANDLER_ERROR", "Handler failed")
            diagnose(BridgeDiagnosticKind.HANDLER_FAILED, id = id, method = method, code = failure.code)
            sendFailure(id, failure)
            return
        }
        if (state == State.Closed) return
        try {
            send("response") {
                put("id", id)
                put("result", result)
            }
        } catch (error: BridgeError) {
            if (error.code == "ENCODE_ERROR") {
                diagnose(BridgeDiagnosticKind.HANDLER_FAILED, id = id, method = method, code = error.code)
                sendFailure(id, error)
            } else {
                diagnose(BridgeDiagnosticKind.HANDLER_FAILED, id = id, method = method, reason = "send_response_failed")
            }
        }
    }

    private fun sendFailure(id: String, failure: BridgeError) {
        if (state == State.Closed) return
        runCatching {
            send("response") {
                put("id", id)
                put("error", buildJsonObject {
                    put("code", failure.code.ifEmpty { "HANDLER_ERROR" })
                    put("message", failure.message.orEmpty())
                })
            }
        }
    }

    private fun send(type: String, fields: kotlinx.serialization.json.JsonObjectBuilder.() -> Unit) {
        checkOpen()
        val text = try {
            val frame = buildJsonObject {
                put("version", 1)
                put("session", requireNotNull(session))
                put("type", type)
                fields()
            }
            frame.checkJSON()
            Json.encodeToString(JsonElement.serializer(), frame)
        } catch (_: Exception) {
            throw BridgeError("ENCODE_ERROR", "Message cannot be encoded as JSON")
        }
        try {
            transport.send(text)
        } catch (_: Exception) {
            throw BridgeError("TRANSPORT_ERROR", "Could not post to the Web document")
        }
    }

    private fun end(error: BridgeError) {
        if (state == State.Closed) return
        state = State.Closed
        closeReason = error
        val waiters = initWaiters.values.toList()
        initWaiters.clear()
        waiters.forEach { it.completeExceptionally(error) }
        val activePending = pending.values.toList()
        pending.clear()
        activePending.forEach { it.deferred.completeExceptionally(closedError()) }
        val closeCallbacks = closeListeners.values.toList()
        handlers.clear()
        listeners.clear()
        readyListeners.clear()
        closeListeners.clear()
        scope.cancel()
        transport.close()
        diagnose(BridgeDiagnosticKind.SESSION_CLOSED, code = error.code)
        for (callback in closeCallbacks) {
            invokeListener("onClose") { callback(error) }
        }
    }

    private fun invokeListener(event: String, block: () -> Unit) {
        try {
            block()
        } catch (_: Throwable) {
            diagnose(BridgeDiagnosticKind.LISTENER_FAILED, event = event)
        }
    }

    @PublishedApi
    internal fun ensureReadyForSend(name: String, isMethod: Boolean) {
        checkReady()
        if (name.isEmpty()) {
            throw BridgeError("INVALID_ARGUMENT", if (isMethod) "Invalid method name" else "Invalid event name")
        }
    }

    @PublishedApi
    internal fun reportListenerFailure(event: String, reason: String) {
        diagnose(BridgeDiagnosticKind.LISTENER_FAILED, event = event, reason = reason)
    }

    private fun diagnose(
        kind: BridgeDiagnosticKind,
        id: String? = null,
        method: String? = null,
        event: String? = null,
        code: String? = null,
        reason: String? = null,
    ) {
        val hook = options.onDiagnostic
        if (hook == null) {
            if (shouldWarnByDefault(kind)) {
                runCatching {
                    defaultWarningLogger(formatWarning(kind, id, method, event, code, reason))
                }
            }
            return
        }
        runCatching {
            hook.invoke(
                BridgeDiagnostic(
                    kind = kind,
                    session = session,
                    id = id,
                    method = method,
                    event = event,
                    code = code,
                    reason = reason,
                )
            )
        }
    }

    private fun checkMain() = transport.checkAccess()
    private fun checkOpen() {
        checkMain()
        if (state == State.Closed) throw closedError()
    }

    private fun checkReady() {
        checkOpen()
        if (!isReady()) throw BridgeError("NOT_CONNECTED", "Bridge handshake is not complete")
    }

    private companion object {
        const val LOG_TAG = "WebViewBridge"

        fun shouldWarnByDefault(kind: BridgeDiagnosticKind): Boolean = when (kind) {
            BridgeDiagnosticKind.HANDSHAKE_FAILED,
            BridgeDiagnosticKind.MESSAGE_DROPPED,
            BridgeDiagnosticKind.HANDLER_FAILED,
            BridgeDiagnosticKind.LISTENER_FAILED,
            -> true
            else -> false
        }

        fun formatWarning(
            kind: BridgeDiagnosticKind,
            id: String?,
            method: String?,
            event: String?,
            code: String?,
            reason: String?,
        ): String = buildString {
            append("[WebViewBridge] ")
            append(kind.name.lowercase())
            if (reason != null) append(" reason=").append(reason)
            if (code != null) append(" code=").append(code)
            if (method != null) append(" method=").append(method)
            if (event != null) append(" event=").append(event)
            if (id != null) append(" id=").append(id)
        }

        fun closedError() = BridgeError("SESSION_CLOSED", "Bridge session closed")
        fun JsonObject.string(key: String, nonempty: Boolean = true): String? =
            (get(key) as? JsonPrimitive)?.takeIf { it.isString && (!nonempty || it.content.isNotEmpty()) }?.content

        fun JsonElement.checkJSON() {
            when (this) {
                is JsonObject -> values.forEach { it.checkJSON() }
                is JsonArray -> forEach { it.checkJSON() }
                is JsonPrimitive -> if (this != JsonNull && !isString && content != "true" && content != "false") {
                    require(content.toDoubleOrNull()?.isFinite() == true)
                }
            }
        }
    }
}
