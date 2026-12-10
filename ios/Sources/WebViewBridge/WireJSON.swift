import Foundation

/// Lightweight RFC 8259 UTF-8 JSON envelope codec & top-level scanner.
/// Preserves raw UTF-8 `Data` slices for payload fields (`params`, `result`, `data`) so typed
/// `Codable` calls decode/encode in a single pass without redundant `JSONSerialization` round-trips.
internal enum WireJSON {
    static let nullData = Data("null".utf8)
    private static let maxNestingDepth = 512

    enum TopLevelResult {
        case invalidJSON
        case notObject
        case object([String: Data])
    }

    // MARK: - Outgoing Envelope Encoding

    static func encodeReadyAck(session: String) -> String {
        var out = Data()
        out.reserveCapacity(session.utf8.count + 48)
        appendPrefix(session: session, type: "readyAck", to: &out)
        out.append(0x7D) // '}'
        return String(decoding: out, as: UTF8.self)
    }

    static func encodeRequest(session: String, id: String, method: String, paramsData: Data) -> String {
        var out = Data()
        out.reserveCapacity(session.utf8.count + id.utf8.count + method.utf8.count + paramsData.count + 72)
        appendPrefix(session: session, type: "request", to: &out)
        out.append(contentsOf: ",\"id\":".utf8)
        appendJSONString(id, to: &out)
        out.append(contentsOf: ",\"method\":".utf8)
        appendJSONString(method, to: &out)
        out.append(contentsOf: ",\"params\":".utf8)
        out.append(paramsData)
        out.append(0x7D) // '}'
        return String(decoding: out, as: UTF8.self)
    }

    static func encodeResponseResult(session: String, id: String, resultData: Data) -> String {
        var out = Data()
        out.reserveCapacity(session.utf8.count + id.utf8.count + resultData.count + 64)
        appendPrefix(session: session, type: "response", to: &out)
        out.append(contentsOf: ",\"id\":".utf8)
        appendJSONString(id, to: &out)
        out.append(contentsOf: ",\"result\":".utf8)
        out.append(resultData)
        out.append(0x7D) // '}'
        return String(decoding: out, as: UTF8.self)
    }

    static func encodeResponseError(session: String, id: String, code: String, message: String) -> String {
        var out = Data()
        out.reserveCapacity(session.utf8.count + id.utf8.count + code.utf8.count + message.utf8.count + 88)
        appendPrefix(session: session, type: "response", to: &out)
        out.append(contentsOf: ",\"id\":".utf8)
        appendJSONString(id, to: &out)
        out.append(contentsOf: ",\"error\":{\"code\":".utf8)
        appendJSONString(code, to: &out)
        out.append(contentsOf: ",\"message\":".utf8)
        appendJSONString(message, to: &out)
        out.append(contentsOf: "}}".utf8)
        return String(decoding: out, as: UTF8.self)
    }

    static func encodeEvent(session: String, name: String, data: Data) -> String {
        var out = Data()
        out.reserveCapacity(session.utf8.count + name.utf8.count + data.count + 64)
        appendPrefix(session: session, type: "event", to: &out)
        out.append(contentsOf: ",\"name\":".utf8)
        appendJSONString(name, to: &out)
        out.append(contentsOf: ",\"data\":".utf8)
        out.append(data)
        out.append(0x7D) // '}'
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: - Untyped Foundation JSON Conversion (Single Pass)

    static func encodeFoundationValue(_ value: Any) throws -> Data {
        if value is NSNull {
            return nullData
        }
        if JSONSerialization.isValidJSONObject(value) {
            do {
                return try JSONSerialization.data(withJSONObject: value)
            } catch {
                throw BridgeError("ENCODE_ERROR", "Message cannot be encoded as JSON")
            }
        }
        let wrapped = [value]
        guard JSONSerialization.isValidJSONObject(wrapped),
              let arrayData = try? JSONSerialization.data(withJSONObject: wrapped),
              arrayData.count >= 2,
              arrayData.first == 0x5B,
              arrayData.last == 0x5D else {
            throw BridgeError("ENCODE_ERROR", "Message cannot be encoded as JSON")
        }
        return Data(arrayData.dropFirst().dropLast())
    }

    static func decodeFoundationValue(_ data: Data, errorCode: String = "INVALID_RESPONSE") throws -> Any {
        do {
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw BridgeError(errorCode, "Could not decode JSON value")
        }
    }

    // MARK: - Incoming Top-Level Envelope Scanning

    static func parseTopLevelObject(_ text: String) -> TopLevelResult {
        parseTopLevelObject(Data(text.utf8))
    }

    static func parseTopLevelObject(_ data: Data) -> TopLevelResult {
        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var scanner = Scanner(bytes: bytes)
            scanner.skipWhitespace()
            guard scanner.index < scanner.count else { return .invalidJSON }
            if scanner.bytes[scanner.index] != 0x7B { // '{'
                guard scanner.scanValue() else { return .invalidJSON }
                scanner.skipWhitespace()
                return scanner.index == scanner.count ? .notObject : .invalidJSON
            }
            scanner.index += 1
            scanner.skipWhitespace()
            guard scanner.index < scanner.count else { return .invalidJSON }
            var fields: [String: Data] = [:]
            if scanner.bytes[scanner.index] == 0x7D { // '}'
                scanner.index += 1
                scanner.skipWhitespace()
                return scanner.index == scanner.count ? .object(fields) : .invalidJSON
            }
            while true {
                guard scanner.index < scanner.count, scanner.bytes[scanner.index] == 0x22 else { return .invalidJSON }
                let keyStart = scanner.index
                guard scanner.scanString() else { return .invalidJSON }
                let keyEnd = scanner.index
                guard let key = decodeStringSlice(bytes: bytes, start: keyStart, end: keyEnd) else { return .invalidJSON }
                scanner.skipWhitespace()
                guard scanner.index < scanner.count, scanner.bytes[scanner.index] == 0x3A else { return .invalidJSON }
                scanner.index += 1
                scanner.skipWhitespace()
                let valueStart = scanner.index
                guard scanner.scanValue() else { return .invalidJSON }
                let valueEnd = scanner.index
                fields[key] = Data(bytes[valueStart..<valueEnd])
                scanner.skipWhitespace()
                guard scanner.index < scanner.count else { return .invalidJSON }
                if scanner.bytes[scanner.index] == 0x2C { // ','
                    scanner.index += 1
                    scanner.skipWhitespace()
                    continue
                }
                if scanner.bytes[scanner.index] == 0x7D { // '}'
                    scanner.index += 1
                    break
                }
                return .invalidJSON
            }
            scanner.skipWhitespace()
            return scanner.index == scanner.count ? .object(fields) : .invalidJSON
        }
    }

    static func isVersionOne(_ data: Data?) -> Bool {
        guard let data, let first = data.first else { return false }
        guard first == 0x2D || (first >= 0x30 && first <= 0x39) else { return false }
        return Double(String(decoding: data, as: UTF8.self)) == 1
    }

    static func decodeString(_ data: Data?) -> String? {
        guard let data, data.count >= 2, data.first == 0x22, data.last == 0x22 else { return nil }
        return data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            return decodeStringSlice(bytes: bytes, start: 0, end: bytes.count)
        }
    }

    static func decodeNonEmptyString(_ data: Data?) -> String? {
        guard let text = decodeString(data), !text.isEmpty else { return nil }
        return text
    }

    static func decodeErrorPayload(_ data: Data) -> BridgeError? {
        guard case .object(let fields) = parseTopLevelObject(data),
              let code = decodeNonEmptyString(fields["code"]),
              let message = decodeString(fields["message"]) else {
            return nil
        }
        return BridgeError(code, message)
    }

    // MARK: - Private Helpers

    private static func appendPrefix(session: String, type: String, to out: inout Data) {
        out.append(contentsOf: "{\"version\":1,\"session\":".utf8)
        appendJSONString(session, to: &out)
        out.append(contentsOf: ",\"type\":".utf8)
        appendJSONString(type, to: &out)
    }

    private static func appendJSONString(_ string: String, to out: inout Data) {
        out.append(0x22) // '"'
        for byte in string.utf8 {
            switch byte {
            case 0x22: out.append(contentsOf: [0x5C, 0x22]) // \"
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C]) // \\
            case 0x08: out.append(contentsOf: [0x5C, 0x62]) // \b
            case 0x0C: out.append(contentsOf: [0x5C, 0x66]) // \f
            case 0x0A: out.append(contentsOf: [0x5C, 0x6E]) // \n
            case 0x0D: out.append(contentsOf: [0x5C, 0x72]) // \r
            case 0x09: out.append(contentsOf: [0x5C, 0x74]) // \t
            case 0x00..<0x20:
                let hex = hexDigits
                out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]])
            default:
                out.append(byte)
            }
        }
        out.append(0x22) // '"'
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func decodeStringSlice(bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String? {
        guard end - start >= 2 else { return nil }
        var hasEscape = false
        var i = start + 1
        let innerEnd = end - 1
        while i < innerEnd {
            if bytes[i] == 0x5C {
                hasEscape = true
                break
            }
            i += 1
        }
        if !hasEscape {
            return String(decoding: bytes[(start + 1)..<innerEnd], as: UTF8.self)
        }
        return try? JSONDecoder().decode(String.self, from: Data(bytes[start..<end]))
    }

    private struct Scanner {
        let bytes: UnsafeBufferPointer<UInt8>
        let count: Int
        var index: Int = 0

        init(bytes: UnsafeBufferPointer<UInt8>) {
            self.bytes = bytes
            self.count = bytes.count
        }

        mutating func skipWhitespace() {
            while index < count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0D:
                    index += 1
                default:
                    return
                }
            }
        }

        mutating func scanValue() -> Bool {
            var containers: [Bool] = [] // true = object, false = array
            while true {
                skipWhitespace()
                guard index < count else { return false }
                switch bytes[index] {
                case 0x7B: // '{'
                    guard containers.count < WireJSON.maxNestingDepth else { return false }
                    index += 1
                    skipWhitespace()
                    guard index < count else { return false }
                    if bytes[index] == 0x7D { // '}'
                        index += 1
                    } else {
                        guard bytes[index] == 0x22, scanString() else { return false }
                        skipWhitespace()
                        guard index < count, bytes[index] == 0x3A else { return false }
                        index += 1
                        containers.append(true)
                        continue
                    }
                case 0x5B: // '['
                    guard containers.count < WireJSON.maxNestingDepth else { return false }
                    index += 1
                    skipWhitespace()
                    guard index < count else { return false }
                    if bytes[index] == 0x5D { // ']'
                        index += 1
                    } else {
                        containers.append(false)
                        continue
                    }
                case 0x22: // '"'
                    guard scanString() else { return false }
                case 0x2D, 0x30...0x39:
                    guard scanNumber() else { return false }
                case 0x74: // 't'
                    guard matchLiteral(0x74, 0x72, 0x75, 0x65) else { return false }
                case 0x66: // 'f'
                    guard matchFalse() else { return false }
                case 0x6E: // 'n'
                    guard matchLiteral(0x6E, 0x75, 0x6C, 0x6C) else { return false }
                default:
                    return false
                }

                var needNextValue = false
                while let isObject = containers.last {
                    skipWhitespace()
                    guard index < count else { return false }
                    let closingByte: UInt8 = isObject ? 0x7D : 0x5D
                    if bytes[index] == closingByte {
                        index += 1
                        containers.removeLast()
                        continue
                    }
                    guard bytes[index] == 0x2C else { return false } // ','
                    index += 1
                    if isObject {
                        skipWhitespace()
                        guard index < count, bytes[index] == 0x22, scanString() else { return false }
                        skipWhitespace()
                        guard index < count, bytes[index] == 0x3A else { return false }
                        index += 1
                    }
                    needNextValue = true
                    break
                }
                if !needNextValue {
                    return true
                }
            }
        }

        mutating func scanString() -> Bool {
            guard index < count, bytes[index] == 0x22 else { return false }
            index += 1
            while index < count {
                let b = bytes[index]
                if b == 0x22 {
                    index += 1
                    return true
                }
                if b < 0x20 {
                    return false
                }
                if b == 0x5C { // '\'
                    index += 1
                    guard index < count else { return false }
                    switch bytes[index] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        index += 1
                    case 0x75: // 'u'
                        index += 1
                        guard let unit = scanHex4() else { return false }
                        if (0xD800...0xDBFF).contains(unit) {
                            guard index + 2 <= count,
                                  bytes[index] == 0x5C,
                                  bytes[index + 1] == 0x75 else { return false }
                            index += 2
                            guard let low = scanHex4(), (0xDC00...0xDFFF).contains(low) else { return false }
                        } else if (0xDC00...0xDFFF).contains(unit) {
                            return false
                        }
                    default:
                        return false
                    }
                } else {
                    index += 1
                }
            }
            return false
        }

        private mutating func scanHex4() -> UInt16? {
            guard index + 4 <= count else { return nil }
            var value: UInt16 = 0
            for _ in 0..<4 {
                let b = bytes[index]
                let nibble: UInt16
                switch b {
                case 0x30...0x39: nibble = UInt16(b - 0x30)
                case 0x41...0x46: nibble = UInt16(b - 0x41 + 10)
                case 0x61...0x66: nibble = UInt16(b - 0x61 + 10)
                default: return nil
                }
                value = (value << 4) | nibble
                index += 1
            }
            return value
        }

        private mutating func scanNumber() -> Bool {
            let start = index
            if bytes[index] == 0x2D { // '-'
                index += 1
                guard index < count else { return false }
            }
            if bytes[index] == 0x30 { // '0'
                index += 1
            } else if bytes[index] >= 0x31 && bytes[index] <= 0x39 {
                index += 1
                while index < count && bytes[index] >= 0x30 && bytes[index] <= 0x39 {
                    index += 1
                }
            } else {
                return false
            }

            if index < count && bytes[index] == 0x2E { // '.'
                index += 1
                guard index < count && bytes[index] >= 0x30 && bytes[index] <= 0x39 else { return false }
                while index < count && bytes[index] >= 0x30 && bytes[index] <= 0x39 {
                    index += 1
                }
            }

            var hasExponent = false
            if index < count && (bytes[index] == 0x65 || bytes[index] == 0x45) { // 'e' or 'E'
                hasExponent = true
                index += 1
                if index < count && (bytes[index] == 0x2B || bytes[index] == 0x2D) {
                    index += 1
                }
                guard index < count && bytes[index] >= 0x30 && bytes[index] <= 0x39 else { return false }
                while index < count && bytes[index] >= 0x30 && bytes[index] <= 0x39 {
                    index += 1
                }
            }

            if hasExponent || (index - start) > 308 {
                let text = String(decoding: bytes[start..<index], as: UTF8.self)
                guard let number = Double(text), number.isFinite else { return false }
            }
            return true
        }

        private mutating func matchLiteral(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
            guard index + 4 <= count,
                  bytes[index] == b0,
                  bytes[index + 1] == b1,
                  bytes[index + 2] == b2,
                  bytes[index + 3] == b3 else {
                return false
            }
            index += 4
            return true
        }

        private mutating func matchFalse() -> Bool {
            guard index + 5 <= count,
                  bytes[index] == 0x66,
                  bytes[index + 1] == 0x61,
                  bytes[index + 2] == 0x6C,
                  bytes[index + 3] == 0x73,
                  bytes[index + 4] == 0x65 else {
                return false
            }
            index += 5
            return true
        }
    }
}
