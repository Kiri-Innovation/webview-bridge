import Foundation

public extension WebViewBridge {
    /// Calls a peer method with an `Encodable` parameter and decodes the JSON response into `Result`.
    func call<Params: Encodable, Result: Decodable>(
        _ method: String,
        params: Params,
        as resultType: Result.Type,
        encoder: JSONEncoder = JSONEncoder(),
        decoder: JSONDecoder = JSONDecoder()
    ) async throws -> Result {
        let resultData = try await callRaw(method) {
            try Self.encodeCodable(params, encoder: encoder)
        }
        return try Self.decodeCodable(resultData, as: resultType, decoder: decoder, errorCode: "INVALID_RESPONSE")
    }

    /// Calls a peer method with `null` params and decodes the JSON response into `Result`.
    func call<Result: Decodable>(
        _ method: String,
        as resultType: Result.Type,
        decoder: JSONDecoder = JSONDecoder()
    ) async throws -> Result {
        let resultData = try await callRaw(method) { WireJSON.nullData }
        return try Self.decodeCodable(resultData, as: resultType, decoder: decoder, errorCode: "INVALID_RESPONSE")
    }

    /// Calls a peer method with an `Encodable` parameter and ignores the response value upon success.
    func call<Params: Encodable>(
        _ method: String,
        params: Params,
        as resultType: Void.Type,
        encoder: JSONEncoder = JSONEncoder()
    ) async throws {
        _ = try await callRaw(method) {
            try Self.encodeCodable(params, encoder: encoder)
        }
    }

    /// Calls a peer method with `null` params and ignores the response value upon success.
    func call(
        _ method: String,
        as resultType: Void.Type
    ) async throws {
        _ = try await callRaw(method) { WireJSON.nullData }
    }

    /// Sends a one-way event with an `Encodable` payload.
    func emit<Payload: Encodable>(
        _ name: String,
        data: Payload,
        encoder: JSONEncoder = JSONEncoder()
    ) async throws {
        try await emitRaw(name) {
            try Self.encodeCodable(data, encoder: encoder)
        }
    }

    /// Subscribes to an event and decodes incoming JSON payloads into `Payload`.
    /// Decode mismatches drop the event and emit a `listener_failed` diagnostic (`reason: "decode_failed"`).
    func on<Payload: Decodable>(
        _ name: String,
        as payloadType: Payload.Type,
        decoder: JSONDecoder = JSONDecoder(),
        listener: @escaping @MainActor (Payload) -> Void
    ) throws -> Cleanup {
        try onRaw(name) { [weak self] data in
            do {
                let decoded = try Self.decodeCodable(
                    data,
                    as: payloadType,
                    decoder: decoder,
                    errorCode: "INVALID_PARAMS"
                )
                listener(decoded)
            } catch {
                self?.reportListenerFailure(event: name, reason: "decode_failed")
            }
        }
    }

    /// Registers a typed handler that decodes `Params` (`INVALID_PARAMS` on mismatch) and encodes `Result` (`ENCODE_ERROR` on failure).
    func register<Params: Decodable, Result: Encodable>(
        _ method: String,
        params paramsType: Params.Type,
        decoder: JSONDecoder = JSONDecoder(),
        encoder: JSONEncoder = JSONEncoder(),
        handler: @escaping @MainActor (Params) async throws -> Result
    ) throws -> Cleanup {
        try registerRaw(method) { paramsData in
            let decoded = try Self.decodeCodable(
                paramsData,
                as: paramsType,
                decoder: decoder,
                errorCode: "INVALID_PARAMS"
            )
            let result = try await handler(decoded)
            return try Self.encodeCodable(result, encoder: encoder)
        }
    }

    /// Registers a typed handler that decodes `Params` (`INVALID_PARAMS` on mismatch) and responds with JSON `null`.
    func register<Params: Decodable>(
        _ method: String,
        params paramsType: Params.Type,
        decoder: JSONDecoder = JSONDecoder(),
        handler: @escaping @MainActor (Params) async throws -> Void
    ) throws -> Cleanup {
        try registerRaw(method) { paramsData in
            let decoded = try Self.decodeCodable(
                paramsData,
                as: paramsType,
                decoder: decoder,
                errorCode: "INVALID_PARAMS"
            )
            try await handler(decoded)
            return WireJSON.nullData
        }
    }

    /// Registers a typed handler that ignores incoming params and encodes `Result` (`ENCODE_ERROR` on failure).
    func register<Result: Encodable>(
        _ method: String,
        returning resultType: Result.Type,
        encoder: JSONEncoder = JSONEncoder(),
        handler: @escaping @MainActor () async throws -> Result
    ) throws -> Cleanup {
        try registerRaw(method) { _ in
            let result = try await handler()
            return try Self.encodeCodable(result, encoder: encoder)
        }
    }

    /// Registers a handler that ignores incoming params and responds with JSON `null`.
    func register(
        _ method: String,
        returning resultType: Void.Type,
        handler: @escaping @MainActor () async throws -> Void
    ) throws -> Cleanup {
        try registerRaw(method) { _ in
            try await handler()
            return WireJSON.nullData
        }
    }

    private static func encodeCodable<Value: Encodable>(_ value: Value, encoder: JSONEncoder) throws -> Data {
        do {
            let data = try encoder.encode(value)
            guard !data.isEmpty else {
                throw BridgeError("ENCODE_ERROR", "Could not encode \(Value.self) as JSON")
            }
            return data
        } catch let error as BridgeError {
            throw error
        } catch {
            throw BridgeError("ENCODE_ERROR", "Could not encode \(Value.self) as JSON")
        }
    }

    private static func decodeCodable<Value: Decodable>(
        _ data: Data,
        as type: Value.Type,
        decoder: JSONDecoder,
        errorCode: String
    ) throws -> Value {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw BridgeError(errorCode, "Could not decode \(Value.self) from JSON")
        }
    }
}
