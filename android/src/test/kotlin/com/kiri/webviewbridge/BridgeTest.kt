package com.kiri.webviewbridge

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private class Peer(private val installSucceeds: Boolean = true) : BridgeTransport {
    private val sent = ArrayDeque<JsonObject>()
    val isEmpty: Boolean get() = sent.isEmpty()
    private var receive: ((String, (() -> Unit)?) -> Unit)? = null
    var installed = false
        private set
    var detached = false
        private set

    override fun install(
        receive: (String, (() -> Unit)?) -> Unit,
        onDrop: (String) -> Unit,
    ): Boolean {
        if (!installSucceeds) return false
        installed = true
        this.receive = receive
        return true
    }

    override fun send(text: String) {
        sent.addLast(Json.parseToJsonElement(text).jsonObject)
    }

    override fun close() {
        receive = null
        detached = true
    }

    fun take(type: String): JsonObject = sent.removeFirst().also {
        assertEquals(type, it.getValue("type").jsonPrimitive.content)
    }

    fun deliverRaw(text: String) {
        receive?.invoke(text) {}
    }

    fun deliver(fields: JsonObject, session: String = "test-web", version: JsonElement = JsonPrimitive(1)) {
        val frame = JsonObject(fields + mapOf("version" to version, "session" to JsonPrimitive(session)))
        receive?.invoke(frame.toString()) {}
    }

    suspend fun start(
        dispatcher: CoroutineDispatcher,
        options: WebViewBridgeOptions = WebViewBridgeOptions(),
    ): WebViewBridge {
        val bridge = WebViewBridge(this, dispatcher, options)
        val ready = bridge.initialize()
        deliver(JsonObject(mapOf("type" to JsonPrimitive("ready"))))
        ready.await()
        val ack = take("readyAck")
        assertEquals(JsonPrimitive(1), ack["version"])
        assertEquals(JsonPrimitive("test-web"), ack["session"])
        return bridge
    }

    fun respond(id: JsonPrimitive, fields: JsonObject, session: String = "test-web") {
        deliver(JsonObject(fields + mapOf("type" to JsonPrimitive("response"), "id" to id)), session)
    }
}

class BridgeTest {
    @Test
    fun sharedResponseFixtures() = runTest {
        val text = requireNotNull(javaClass.getResourceAsStream("/responses.json")).bufferedReader().use { it.readText() }
        for (fixture in Json.parseToJsonElement(text).jsonArray.map { it.jsonObject }) {
            val name = fixture.getValue("name").jsonPrimitive.content
            val peer = Peer()
            val bridge = peer.start(StandardTestDispatcher(testScheduler))
            try {
                val params = Json.parseToJsonElement("""{"scope":["viewport"]}""")
                val call = async(start = CoroutineStart.UNDISPATCHED) { runCatching { bridge.call("settings.get", params) } }
                val request = peer.take("request")
                val id = request.getValue("id").jsonPrimitive
                assertTrue(id.isString && id.content.isNotEmpty())
                assertEquals(
                    buildJsonObject {
                        put("version", 1)
                        put("session", "test-web")
                        put("type", "request")
                        put("id", id)
                        put("method", "settings.get")
                        put("params", params)
                    },
                    request,
                )
                peer.respond(id, fixture.getValue("fields").jsonObject)
                val result = call.await()
                val code = fixture["errorCode"]?.jsonPrimitive?.content
                if (code == null) assertEquals(name, fixture.getValue("result"), result.getOrThrow())
                else assertEquals(name, code, (result.exceptionOrNull() as? BridgeError)?.code)
            } finally {
                bridge.close()
            }
        }
    }

    @Test
    fun businessMessagesWaitForPeerReadinessAndDeferInstallToInitialize() = runTest {
        val peer = Peer()
        val bridge = WebViewBridge(peer, StandardTestDispatcher(testScheduler))
        assertFalse(peer.installed)
        val ready = bridge.initialize()
        assertTrue(peer.installed)
        try {
            val call = runCatching { bridge.call("settings.get") }
            val emit = runCatching { bridge.emit("settings.changed") }
            assertEquals("NOT_CONNECTED", (call.exceptionOrNull() as? BridgeError)?.code)
            assertEquals("NOT_CONNECTED", (emit.exceptionOrNull() as? BridgeError)?.code)
            assertFalse(ready.isCompleted)
            assertFalse(bridge.isReady())
            assertTrue(peer.isEmpty)

            peer.deliver(buildJsonObject { put("type", "ready") })
            ready.await()
            val ack = peer.take("readyAck")
            assertEquals(JsonPrimitive(1), ack["version"])
            assertEquals(JsonPrimitive("test-web"), ack["session"])
            assertTrue(bridge.isReady())
            bridge.emit("settings.changed")
            peer.take("event")
            assertTrue(peer.isEmpty)
        } finally {
            bridge.close()
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun incomingRequestRepliesOnlyAfterHandlerFinishes() = runTest {
        val peer = Peer()
        val bridge = peer.start(StandardTestDispatcher(testScheduler))
        try {
            val params = Json.parseToJsonElement("""{"scope":["viewport"]}""")
            val result = buildJsonObject { put("theme", "dark") }
            val finish = CompletableDeferred<JsonElement>()
            var received: JsonElement? = null
            bridge.register("settings.get") {
                received = it
                finish.await()
            }
            val id = "web-request"
            peer.deliver(
                buildJsonObject {
                    put("type", "request")
                    put("id", id)
                    put("method", "settings.get")
                    put("params", params)
                }
            )
            runCurrent()
            assertEquals(params, received)
            assertTrue(peer.isEmpty)

            finish.complete(result)
            runCurrent()
            assertEquals(
                buildJsonObject {
                    put("version", 1)
                    put("session", "test-web")
                    put("type", "response")
                    put("id", id)
                    put("result", result)
                },
                peer.take("response"),
            )
            assertTrue(peer.isEmpty)
        } finally {
            bridge.close()
        }
    }

    @Test
    fun matchesOutOfOrderAndIgnoresAnotherSession() = runTest {
        val peer = Peer()
        val bridge = peer.start(StandardTestDispatcher(testScheduler))
        try {
            val first = async(start = CoroutineStart.UNDISPATCHED) { bridge.call("settings.get", JsonPrimitive("first")) }
            val firstID = peer.take("request").getValue("id").jsonPrimitive
            val second = async(start = CoroutineStart.UNDISPATCHED) { bridge.call("settings.get", JsonPrimitive("second")) }
            val secondID = peer.take("request").getValue("id").jsonPrimitive
            assertNotEquals(firstID, secondID)

            peer.respond(secondID, JsonObject(mapOf("result" to JsonPrimitive("stale"))), "old")
            peer.respond(secondID, JsonObject(mapOf("result" to JsonPrimitive("second"))))
            assertEquals(JsonPrimitive("second"), second.await())
            assertFalse(first.isCompleted)
            peer.respond(firstID, JsonObject(mapOf("result" to JsonPrimitive("first"))))
            assertEquals(JsonPrimitive("first"), first.await())
        } finally {
            bridge.close()
        }
    }

    @Test
    fun closingRejectsInFlightCallNotifiesOnCloseAndDetachesTransport() = runTest {
        val peer = Peer()
        val bridge = peer.start(StandardTestDispatcher(testScheduler))
        val closedCodes = mutableListOf<String>()
        bridge.onClose { closedCodes += it.code }
        val call = async(start = CoroutineStart.UNDISPATCHED) { runCatching { bridge.call("settings.get") } }
        val id = peer.take("request").getValue("id").jsonPrimitive

        bridge.close()
        bridge.close()
        peer.respond(id, JsonObject(mapOf("result" to JsonNull)))
        assertEquals("SESSION_CLOSED", (call.await().exceptionOrNull() as? BridgeError)?.code)
        assertFalse(bridge.isReady())
        assertTrue(peer.detached)
        assertEquals(listOf("SESSION_CLOSED"), closedCodes)

        var lateCloseCode: String? = null
        bridge.onClose { lateCloseCode = it.code }
        assertEquals("SESSION_CLOSED", lateCloseCode)

        val lateInit = runCatching { bridge.initialize().await() }
        assertEquals("SESSION_CLOSED", (lateInit.exceptionOrNull() as? BridgeError)?.code)
        assertEquals("SESSION_CLOSED", (runCatching { bridge.register("late") { JsonNull } }.exceptionOrNull() as? BridgeError)?.code)
        assertEquals("SESSION_CLOSED", (runCatching { bridge.on("late") {} }.exceptionOrNull() as? BridgeError)?.code)
        assertEquals("SESSION_CLOSED", (runCatching { bridge.onReady {} }.exceptionOrNull() as? BridgeError)?.code)
    }

    @Test
    fun bridgeUnavailableClosesSessionAndNotifiesOnClose() = runTest {
        val diagnostics = mutableListOf<BridgeDiagnostic>()
        val peer = Peer(installSucceeds = false)
        val bridge = WebViewBridge(
            peer,
            StandardTestDispatcher(testScheduler),
            WebViewBridgeOptions(onDiagnostic = { diagnostics += it }),
        )
        var closeCode: String? = null
        bridge.onClose { closeCode = it.code }

        val result = runCatching { bridge.initialize().await() }
        assertEquals("BRIDGE_UNAVAILABLE", (result.exceptionOrNull() as? BridgeError)?.code)
        assertEquals("BRIDGE_UNAVAILABLE", closeCode)
        assertTrue(diagnostics.any { it.kind == BridgeDiagnosticKind.HANDSHAKE_FAILED && it.code == "BRIDGE_UNAVAILABLE" })
        assertTrue(diagnostics.any { it.kind == BridgeDiagnosticKind.SESSION_CLOSED && it.code == "BRIDGE_UNAVAILABLE" })
    }

    @Test
    fun unknownResponseDroppedSafelyWithoutClosingSession() = runTest {
        val diagnostics = mutableListOf<BridgeDiagnostic>()
        val peer = Peer()
        val bridge = peer.start(
            StandardTestDispatcher(testScheduler),
            WebViewBridgeOptions(onDiagnostic = { diagnostics += it }),
        )
        try {
            // Unknown / late response is ignored and logged via diagnostics.
            peer.respond(JsonPrimitive("unknown-id"), buildJsonObject { put("result", "late") })
            assertTrue(diagnostics.any { it.kind == BridgeDiagnosticKind.MESSAGE_DROPPED && it.reason == "unknown_response" && it.id == "unknown-id" })
            assertTrue(bridge.isReady())

            // Subsequent calls continue to work.
            val next = async(start = CoroutineStart.UNDISPATCHED) { bridge.call("next.op") }
            val nextId = peer.take("request").getValue("id").jsonPrimitive
            peer.respond(nextId, buildJsonObject { put("result", "alive") })
            assertEquals(JsonPrimitive("alive"), next.await())
        } finally {
            bridge.close()
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun cancelingCallerDeferredDoesNotAbortSharedHandshakeOrCloseBridge() = runTest {
        val peer = Peer()
        val bridge = WebViewBridge(peer, StandardTestDispatcher(testScheduler))
        try {
            val canceledInit = bridge.initialize()
            val survivingInit = bridge.initialize()
            canceledInit.cancel()
            assertTrue(runCatching { canceledInit.await() }.exceptionOrNull() is CancellationException)
            assertFalse(peer.detached)

            peer.deliver(buildJsonObject { put("type", "ready") })
            survivingInit.await()
            peer.take("readyAck")
            assertTrue(bridge.isReady())

            var callError: Throwable? = null
            val job = launch(start = CoroutineStart.UNDISPATCHED) {
                try {
                    bridge.call("cancellable")
                } catch (e: Throwable) {
                    callError = e
                }
            }
            peer.take("request")
            job.cancel()
            runCurrent()
            assertTrue(callError is CancellationException)
            assertTrue(bridge.isReady())
            assertFalse(peer.detached)
        } finally {
            bridge.close()
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun incomingRequestErrorHandlingAndRedaction() = runTest {
        val peer = Peer()
        val bridge = peer.start(StandardTestDispatcher(testScheduler))
        try {
            bridge.register("fail.unexpected") { throw IllegalStateException("internal secret stack") }
            bridge.register("fail.custom") { throw BridgeError("INVALID_PARAMS", "Bad input") }
            bridge.register("fail.encode") { JsonPrimitive(Double.NaN) }

            fun deliverAndTakeError(fields: JsonObject): JsonObject {
                peer.deliver(fields)
                runCurrent()
                return peer.take("response").getValue("error").jsonObject
            }

            val missing = deliverAndTakeError(
                buildJsonObject { put("type", "request"); put("id", "r1"); put("method", "unknown"); put("params", JsonNull) }
            )
            assertEquals("METHOD_NOT_FOUND", missing.getValue("code").jsonPrimitive.content)

            val invalid = deliverAndTakeError(
                buildJsonObject { put("type", "request"); put("id", "r2"); put("method", ""); put("params", JsonNull) }
            )
            assertEquals("INVALID_REQUEST", invalid.getValue("code").jsonPrimitive.content)

            val unexpected = deliverAndTakeError(
                buildJsonObject { put("type", "request"); put("id", "r3"); put("method", "fail.unexpected"); put("params", JsonNull) }
            )
            assertEquals("HANDLER_ERROR", unexpected.getValue("code").jsonPrimitive.content)
            assertEquals("Handler failed", unexpected.getValue("message").jsonPrimitive.content)

            val custom = deliverAndTakeError(
                buildJsonObject { put("type", "request"); put("id", "r4"); put("method", "fail.custom"); put("params", JsonNull) }
            )
            assertEquals("INVALID_PARAMS", custom.getValue("code").jsonPrimitive.content)
            assertEquals("Bad input", custom.getValue("message").jsonPrimitive.content)

            val encode = deliverAndTakeError(
                buildJsonObject { put("type", "request"); put("id", "r5"); put("method", "fail.encode"); put("params", JsonNull) }
            )
            assertEquals("ENCODE_ERROR", encode.getValue("code").jsonPrimitive.content)
        } finally {
            bridge.close()
        }
    }

    @Test
    fun invalidArgumentAndOutboundEncodeErrors() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        assertEquals(
            "INVALID_ARGUMENT",
            (runCatching { WebViewBridge(Peer(), dispatcher, WebViewBridgeOptions(trustedOrigin = "https://example.com/path")) }.exceptionOrNull() as? BridgeError)?.code,
        )

        val peer = Peer()
        val bridge = peer.start(dispatcher)
        try {
            assertEquals("INVALID_ARGUMENT", (runCatching { bridge.register("") { JsonNull } }.exceptionOrNull() as? BridgeError)?.code)
            val unreg1 = bridge.register("dup") { JsonNull }
            assertEquals("INVALID_ARGUMENT", (runCatching { bridge.register("dup") { JsonNull } }.exceptionOrNull() as? BridgeError)?.code)
            unreg1()
            val unreg2 = bridge.register("dup") { JsonPrimitive("second") }
            // Stale cleanup must not remove the replacement handler.
            unreg1()
            assertEquals("INVALID_ARGUMENT", (runCatching { bridge.register("dup") { JsonNull } }.exceptionOrNull() as? BridgeError)?.code)
            unreg2()

            assertEquals("INVALID_ARGUMENT", (runCatching { bridge.on("") {} }.exceptionOrNull() as? BridgeError)?.code)
            assertEquals("INVALID_ARGUMENT", (runCatching { bridge.call("") }.exceptionOrNull() as? BridgeError)?.code)
            assertEquals("INVALID_ARGUMENT", (runCatching { bridge.emit("") }.exceptionOrNull() as? BridgeError)?.code)
            assertEquals("ENCODE_ERROR", (runCatching { bridge.call("bad", JsonPrimitive(Double.NaN)) }.exceptionOrNull() as? BridgeError)?.code)
            assertEquals("ENCODE_ERROR", (runCatching { bridge.emit("bad", JsonPrimitive(Double.POSITIVE_INFINITY)) }.exceptionOrNull() as? BridgeError)?.code)
        } finally {
            bridge.close()
        }
    }

    @Test
    fun onReadyReentrancyGuardAndMultiListenerIsolation() = runTest {
        val diagnostics = mutableListOf<BridgeDiagnostic>()
        val peer = Peer()
        val bridge = WebViewBridge(
            peer,
            StandardTestDispatcher(testScheduler),
            WebViewBridgeOptions(onDiagnostic = { diagnostics += it }),
        )
        val order = mutableListOf<String>()
        bridge.onReady {
            order += "first"
            bridge.close()
        }
        bridge.onReady {
            order += "second"
        }
        val ready = bridge.initialize()
        peer.deliver(buildJsonObject { put("type", "ready") })
        ready.await()
        assertEquals(listOf("first"), order)
        assertFalse(bridge.isReady())

        val livePeer = Peer()
        val live = livePeer.start(
            StandardTestDispatcher(testScheduler),
            WebViewBridgeOptions(onDiagnostic = { diagnostics += it }),
        )
        try {
            var immediate = false
            live.onReady { immediate = true }
            assertTrue(immediate)

            val received = mutableListOf<String>()
            val unsubA = live.on("tick") { received += "A:$it" }
            live.on("tick") { throw RuntimeException("boom") }
            live.on("tick") { received += "C:$it" }
            livePeer.deliver(buildJsonObject { put("type", "event"); put("name", "tick"); put("data", 1) })
            assertEquals(listOf("A:1", "C:1"), received)
            assertTrue(diagnostics.any { it.kind == BridgeDiagnosticKind.LISTENER_FAILED && it.event == "tick" })

            received.clear()
            unsubA()
            unsubA()
            livePeer.deliver(buildJsonObject { put("type", "event"); put("name", "tick"); put("data", 2) })
            assertEquals(listOf("C:2"), received)
        } finally {
            live.close()
        }
    }

    @Test
    fun normalizeTrustedOriginValidationAndMetadataOnlyDiagnostics() = runTest {
        assertEquals("https://example.com", normalizeTrustedOrigin("https://example.com"))
        assertEquals("https://example.com", normalizeTrustedOrigin("https://EXAMPLE.COM:443/"))
        assertEquals("http://localhost:5173", normalizeTrustedOrigin("http://localhost:5173"))
        assertEquals("myapp://app.local", normalizeTrustedOrigin("myapp://app.local"))
        assertNull(normalizeTrustedOrigin(""))
        assertNull(normalizeTrustedOrigin("example.com"))
        assertNull(normalizeTrustedOrigin("https://example.com/welcome"))
        assertNull(normalizeTrustedOrigin("https://example.com?a=1"))
        assertNull(normalizeTrustedOrigin("https://user:pass@example.com"))

        val diagnostics = mutableListOf<BridgeDiagnostic>()
        val peer = Peer()
        val bridge = peer.start(
            StandardTestDispatcher(testScheduler),
            WebViewBridgeOptions(onDiagnostic = { diagnostics += it }),
        )
        try {
            peer.deliverRaw("{not-json-secret")
            peer.deliverRaw("\"just-a-string-secret\"")
            peer.deliver(buildJsonObject { put("type", "event"); put("name", "e"); put("data", "top-secret") }, version = JsonPrimitive(2))
            assertTrue(diagnostics.any { it.kind == BridgeDiagnosticKind.MESSAGE_DROPPED && it.reason == "invalid_json" })
            assertTrue(diagnostics.any { it.kind == BridgeDiagnosticKind.MESSAGE_DROPPED && it.reason == "invalid_frame" })
            assertTrue(diagnostics.any { it.kind == BridgeDiagnosticKind.MESSAGE_DROPPED && it.reason == "unsupported_version" })
            assertFalse(diagnostics.toString().contains("secret"))
        } finally {
            bridge.close()
        }
    }

    @Serializable
    private data class OpenParams(val url: String, val format: String = "json")

    @Serializable
    private data class ViewState(val zoom: Double, val offsets: List<Double>)

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun typedSerializationExtensionsAndCustomJson() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val diagnostics = mutableListOf<BridgeDiagnostic>()
        val peer = Peer()
        val bridge = peer.start(dispatcher, WebViewBridgeOptions(onDiagnostic = { diagnostics += it }))
        try {
            // 1. call<P, R> with defaults encoded + unknown keys ignored by DefaultBridgeJson
            val stateCall = async(start = CoroutineStart.UNDISPATCHED) {
                bridge.call<OpenParams, ViewState>("doc.open", OpenParams(url = "https://example.com/a.json"))
            }
            val req1 = peer.take("request")
            val req1Params = req1.getValue("params").jsonObject
            assertEquals("https://example.com/a.json", req1Params.getValue("url").jsonPrimitive.content)
            assertEquals("json", req1Params.getValue("format").jsonPrimitive.content)
            peer.respond(
                req1.getValue("id").jsonPrimitive,
                Json.parseToJsonElement("""{"result":{"zoom":1.5,"offsets":[1.0,2.0,3.0],"extraIgnored":true}}""").jsonObject,
            )
            assertEquals(ViewState(1.5, listOf(1.0, 2.0, 3.0)), stateCall.await())

            // 2. Custom Json rejecting unknown keys causes INVALID_RESPONSE
            val strictJson = Json { ignoreUnknownKeys = false }
            val strictCall = async(start = CoroutineStart.UNDISPATCHED) {
                runCatching { bridge.call<ViewState>("ui.getState", json = strictJson) }
            }
            val req2 = peer.take("request")
            assertEquals(JsonNull, req2["params"])
            peer.respond(
                req2.getValue("id").jsonPrimitive,
                Json.parseToJsonElement("""{"result":{"zoom":1.5,"offsets":[0.0],"extra":1}}""").jsonObject,
            )
            assertEquals("INVALID_RESPONSE", (strictCall.await().exceptionOrNull() as? BridgeError)?.code)

            // 3. Nullable result & Unit result
            val nullItemCall = async(start = CoroutineStart.UNDISPATCHED) {
                bridge.call<ViewState?>("items.find")
            }
            val req3 = peer.take("request")
            peer.respond(req3.getValue("id").jsonPrimitive, buildJsonObject { put("result", JsonNull) })
            assertNull(nullItemCall.await())

            val unitCall = async(start = CoroutineStart.UNDISPATCHED) {
                bridge.call<OpenParams, Unit>("ui.setTheme", OpenParams("dark"))
            }
            val req4 = peer.take("request")
            peer.respond(req4.getValue("id").jsonPrimitive, buildJsonObject { put("result", true) })
            unitCall.await()

            val noParamsUnitCall = async(start = CoroutineStart.UNDISPATCHED) {
                bridge.call<Unit>("ui.reset")
            }
            val req5 = peer.take("request")
            assertEquals(JsonNull, req5["params"])
            peer.respond(req5.getValue("id").jsonPrimitive, buildJsonObject { put("result", JsonNull) })
            noParamsUnitCall.await()

            // 4. ENCODE_ERROR on outgoing NaN
            assertEquals(
                "ENCODE_ERROR",
                (runCatching { bridge.call<Double, String>("doc.bad", Double.NaN) }.exceptionOrNull() as? BridgeError)?.code,
            )
            assertEquals(
                "ENCODE_ERROR",
                (runCatching { bridge.emit("doc.bad", Double.POSITIVE_INFINITY) }.exceptionOrNull() as? BridgeError)?.code,
            )

            // 5. emit<T>
            bridge.emit("doc.opened", OpenParams("doc.json"))
            val evt = peer.take("event")
            assertEquals("doc.json", evt.getValue("data").jsonObject.getValue("url").jsonPrimitive.content)

            // 6. on<T> valid decode + mismatch emits LISTENER_FAILED(reason = "decode_failed")
            val seen = mutableListOf<ViewState>()
            val unsub = bridge.on<ViewState>("ui.stateChanged") { seen += it }
            peer.deliver(
                Json.parseToJsonElement("""{"type":"event","name":"ui.stateChanged","data":{"zoom":2.0,"offsets":[0.0,1.0,0.0]}}""").jsonObject,
            )
            assertEquals(listOf(ViewState(2.0, listOf(0.0, 1.0, 0.0))), seen)
            peer.deliver(
                Json.parseToJsonElement("""{"type":"event","name":"ui.stateChanged","data":{"broken":true}}""").jsonObject,
            )
            assertEquals(1, seen.size)
            assertTrue(
                diagnostics.any {
                    it.kind == BridgeDiagnosticKind.LISTENER_FAILED &&
                        it.event == "ui.stateChanged" &&
                        it.reason == "decode_failed"
                },
            )
            unsub()

            // 7. register<P, R>, register<P, Unit>, register<R> + INVALID_PARAMS & ENCODE_ERROR
            val unreg1 = bridge.register<OpenParams, ViewState>("host.open") { params ->
                ViewState(zoom = params.url.length.toDouble(), offsets = listOf(1.0))
            }
            val unreg2 = bridge.register<Double>("host.badEncode") { Double.NaN }
            val unreg3 = bridge.register<OpenParams, Unit>("host.voidParams") { _ -> }

            peer.deliver(
                Json.parseToJsonElement("""{"type":"request","id":"t1","method":"host.open","params":{"url":"abc"}}""").jsonObject,
            )
            runCurrent()
            val out1 = peer.take("response")
            assertEquals(3.0, out1.getValue("result").jsonObject.getValue("zoom").jsonPrimitive.content.toDouble(), 0.0)

            peer.deliver(
                Json.parseToJsonElement("""{"type":"request","id":"t2","method":"host.open","params":{"wrong":1}}""").jsonObject,
            )
            runCurrent()
            val out2 = peer.take("response")
            assertEquals("INVALID_PARAMS", out2.getValue("error").jsonObject.getValue("code").jsonPrimitive.content)

            peer.deliver(
                Json.parseToJsonElement("""{"type":"request","id":"t3","method":"host.badEncode","params":null}""").jsonObject,
            )
            runCurrent()
            val out3 = peer.take("response")
            assertEquals("ENCODE_ERROR", out3.getValue("error").jsonObject.getValue("code").jsonPrimitive.content)

            peer.deliver(
                Json.parseToJsonElement("""{"type":"request","id":"t4","method":"host.voidParams","params":{"url":"x"}}""").jsonObject,
            )
            runCurrent()
            val out4 = peer.take("response")
            assertEquals(JsonNull, out4["result"])

            unreg1()
            unreg2()
            unreg3()

            // 8. NOT_CONNECTED precedence over ENCODE_ERROR when disconnected
            val idleBridge = WebViewBridge(Peer(), dispatcher)
            try {
                assertEquals(
                    "NOT_CONNECTED",
                    (runCatching { idleBridge.call<Double, String>("m", Double.NaN) }.exceptionOrNull() as? BridgeError)?.code,
                )
                assertEquals(
                    "NOT_CONNECTED",
                    (runCatching { idleBridge.emit("e", Double.POSITIVE_INFINITY) }.exceptionOrNull() as? BridgeError)?.code,
                )
            } finally {
                idleBridge.close()
            }
        } finally {
            bridge.close()
        }
    }

    @Test
    fun defaultWarningDiagnosticsOnlyFireWhenHookIsNull() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val warnings = mutableListOf<String>()
        val peer1 = Peer()
        val bridge1 = WebViewBridge(peer1, dispatcher)
        bridge1.defaultWarningLogger = { warnings += it }
        try {
            val ready = bridge1.initialize()
            peer1.deliver(buildJsonObject { put("type", "ready") })
            ready.await()
            peer1.take("readyAck")
            assertTrue(warnings.isEmpty())

            peer1.deliver(
                buildJsonObject { put("type", "event"); put("name", "e"); put("data", "top-secret") },
                version = JsonPrimitive(2),
            )
            assertEquals(1, warnings.size)
            assertTrue(warnings[0].contains("message_dropped"))
            assertTrue(warnings[0].contains("reason=unsupported_version"))
            assertFalse(warnings[0].contains("top-secret"))
        } finally {
            bridge1.close()
        }

        val diagnostics = mutableListOf<BridgeDiagnostic>()
        val suppressedWarnings = mutableListOf<String>()
        val peer2 = Peer()
        val bridge2 = peer2.start(dispatcher, WebViewBridgeOptions(onDiagnostic = { diagnostics += it }))
        bridge2.defaultWarningLogger = { suppressedWarnings += it }
        try {
            peer2.deliverRaw("{bad")
            assertTrue(suppressedWarnings.isEmpty())
            assertTrue(diagnostics.any { it.kind == BridgeDiagnosticKind.MESSAGE_DROPPED && it.reason == "invalid_json" })
        } finally {
            bridge2.close()
        }
    }
}
