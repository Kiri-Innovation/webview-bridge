package com.kiri.webviewbridge

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement

/**
 * Default [Json] codec used by typed [WebViewBridge] extensions.
 * Ignores unknown fields for forward compatibility and encodes property defaults
 * so optional fields remain explicit across platforms.
 */
val DefaultBridgeJson: Json = Json {
    ignoreUnknownKeys = true
    encodeDefaults = true
}

/**
 * Calls a peer method with a serializable [params] payload and decodes the response into [R].
 * Use `Unit` for [R] to ignore the response value upon success.
 * Throws [BridgeError] with `ENCODE_ERROR` if encoding fails or `INVALID_RESPONSE` if decoding fails.
 */
@JvmName("callTyped")
suspend inline fun <reified P, reified R> WebViewBridge.call(
    method: String,
    params: P,
    json: Json = DefaultBridgeJson,
): R {
    ensureReadyForSend(method, isMethod = true)
    val encoded: JsonElement = when {
        P::class == Unit::class -> JsonNull
        params is JsonElement -> params
        else -> try {
            json.encodeToJsonElement(params)
        } catch (_: Throwable) {
            throw BridgeError("ENCODE_ERROR", "Could not encode params for $method")
        }
    }
    val raw = call(method, encoded)
    return decodeBridgeValue(raw, json, "INVALID_RESPONSE", "Could not decode response for $method")
}

/**
 * Calls a peer method with `null` params and decodes the response into [R].
 * Use `Unit` for [R] to ignore the response value upon success.
 * Throws [BridgeError] with `INVALID_RESPONSE` if decoding fails.
 */
@JvmName("callTypedNoParams")
suspend inline fun <reified R> WebViewBridge.call(
    method: String,
    json: Json = DefaultBridgeJson,
): R {
    val raw = call(method, JsonNull)
    return decodeBridgeValue(raw, json, "INVALID_RESPONSE", "Could not decode response for $method")
}

/**
 * Sends a one-way event with a serializable [data] payload.
 * Throws [BridgeError] with `ENCODE_ERROR` if encoding fails.
 */
@JvmName("emitTyped")
suspend inline fun <reified T> WebViewBridge.emit(
    name: String,
    data: T,
    json: Json = DefaultBridgeJson,
) {
    ensureReadyForSend(name, isMethod = false)
    val encoded: JsonElement = when {
        T::class == Unit::class -> JsonNull
        data is JsonElement -> data
        else -> try {
            json.encodeToJsonElement(data)
        } catch (_: Throwable) {
            throw BridgeError("ENCODE_ERROR", "Could not encode event data for $name")
        }
    }
    emit(name, encoded)
}

/**
 * Subscribes to an event and decodes incoming payloads into [T].
 * Decode mismatches drop the event and emit a `LISTENER_FAILED` diagnostic (`reason = "decode_failed"`).
 */
@JvmName("onTyped")
inline fun <reified T> WebViewBridge.on(
    name: String,
    json: Json = DefaultBridgeJson,
    crossinline listener: (T) -> Unit,
): () -> Unit = on(name) { raw ->
    val decoded: T = if (T::class == Unit::class) {
        @Suppress("UNCHECKED_CAST")
        Unit as T
    } else if (T::class == JsonElement::class) {
        @Suppress("UNCHECKED_CAST")
        raw as T
    } else {
        try {
            json.decodeFromJsonElement<T>(raw)
        } catch (_: Throwable) {
            reportListenerFailure(name, "decode_failed")
            return@on
        }
    }
    listener(decoded)
}

/**
 * Registers a typed handler that decodes incoming params into [P] (`INVALID_PARAMS` on mismatch)
 * and encodes [R] into JSON (`ENCODE_ERROR` on failure). Use `Unit` for [P] or [R] when absent.
 */
@JvmName("registerTyped")
inline fun <reified P, reified R> WebViewBridge.register(
    method: String,
    json: Json = DefaultBridgeJson,
    crossinline handler: suspend (P) -> R,
): () -> Unit = register(method) { raw ->
    val params: P = decodeBridgeValue(raw, json, "INVALID_PARAMS", "Could not decode params for $method")
    val result = handler(params)
    encodeBridgeResult(result, json, method)
}

/**
 * Registers a typed handler that ignores incoming params and encodes [R] into JSON (`ENCODE_ERROR` on failure).
 * Use `Unit` for [R] to respond with JSON `null`.
 */
@JvmName("registerTypedNoParams")
inline fun <reified R> WebViewBridge.register(
    method: String,
    json: Json = DefaultBridgeJson,
    crossinline handler: suspend () -> R,
): () -> Unit = register(method) { _ ->
    val result = handler()
    encodeBridgeResult(result, json, method)
}

@PublishedApi
internal inline fun <reified T> decodeBridgeValue(
    raw: JsonElement,
    json: Json,
    errorCode: String,
    errorMessage: String,
): T {
    if (T::class == Unit::class) {
        @Suppress("UNCHECKED_CAST")
        return Unit as T
    }
    if (T::class == JsonElement::class) {
        @Suppress("UNCHECKED_CAST")
        return raw as T
    }
    return try {
        json.decodeFromJsonElement<T>(raw)
    } catch (_: Throwable) {
        throw BridgeError(errorCode, errorMessage)
    }
}

@PublishedApi
internal inline fun <reified R> encodeBridgeResult(
    result: R,
    json: Json,
    method: String,
): JsonElement = when {
    R::class == Unit::class -> JsonNull
    result is JsonElement -> result
    else -> try {
        json.encodeToJsonElement(result)
    } catch (_: Throwable) {
        throw BridgeError("ENCODE_ERROR", "Could not encode result for $method")
    }
}
