import Foundation

/// Pure-Swift Apple Silicon NEON (`SIMD16<UInt8>`) UTF-8 / JSON / HTTP scanning and encoding engine.
///
/// Security invariants:
/// - Strict bounds checking on every byte read (`idx < end`, `idx &+ 16 <= end`).
/// - Strict RFC 8259 JSON validation: unescaped control bytes `< 0x20` rejected, invalid escapes
///   rejected, lone UTF-16 surrogates rejected, invalid UTF-8 rejected, nesting depth capped at 128,
///   frame size capped at 8 MiB, trailing tokens rejected.
/// - Alignment-safe 16-byte SIMD loads (`copyMemory` compiles to single unaligned arm64 `ldr q`).
enum SIMDJSONScanner {
    static let maxFrameBytes = 8 * 1024 * 1024
    static let maxNestingDepth = 128

    struct RPCEnvelope: Sendable, Equatable {
        let hasJSONRPC: Bool
        let isJSONRPC20: Bool
        let hasMethod: Bool
        let idInt: Int?
        /// Byte range of `result` inside the input `Data`, set only when `result` is a JSON object or array
        /// (matching `JSONSerialization.isValidJSONObject`).
        let resultObjectOrArrayRange: Range<Int>?
        let hasResultKey: Bool
        let errorObjectRange: Range<Int>?
    }

    enum ACPUpdateKind: Sendable, Equatable {
        case agentMessageChunk(text: String)
        case agentMessageChunkNonText
        case toolCall(isUpdate: Bool, toolCallID: String, title: String?, status: String?)
        case userMessageChunk(text: String?)
        case ignorable
        case other
    }

    enum ACPMessage: Sendable, Equatable {
        case requestWithID
        case sessionUpdate(sessionID: String, update: ACPUpdateKind)
        case sessionUpdateMissingOrMalformed
        case otherNotification
        case invalid
    }

    // MARK: - Low-level NEON SIMD Primitives

    @inline(__always)
    static func load16(_ ptr: UnsafePointer<UInt8>, at offset: Int) -> SIMD16<UInt8> {
        var vec = SIMD16<UInt8>()
        withUnsafeMutableBytes(of: &vec) { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(start: ptr.advanced(by: offset), count: 16))
        }
        return vec
    }

    @inline(__always)
    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    @inline(__always)
    private static func skipWhitespace(_ ptr: UnsafePointer<UInt8>, _ i: inout Int, _ end: Int) {
        while i < end {
            let b = ptr[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                i &+= 1
            } else {
                return
            }
        }
    }

    /// Validates and advances past a JSON string starting at the opening `"` (`ptr[i] == 0x22`).
    /// Returns `(contentStart, contentEnd, hasEscape)` on success, or `nil` on invalid RFC 8259 string.
    @inline(__always)
    private static func scanString(
        _ ptr: UnsafePointer<UInt8>,
        _ i: inout Int,
        _ end: Int
    ) -> (start: Int, end: Int, hasEscape: Bool)? {
        guard i < end, ptr[i] == 0x22 else { return nil }
        i &+= 1
        let contentStart = i
        var hasEscape = false

        let quoteVec = SIMD16<UInt8>(repeating: 0x22)
        let backslashVec = SIMD16<UInt8>(repeating: 0x5C)
        let ctrlVec = SIMD16<UInt8>(repeating: 0x20)

        while i < end {
            // NEON 16-byte fast-path: skip runs containing no `"`, `\`, or `< 0x20` control byte.
            while i &+ 16 <= end {
                let v = load16(ptr, at: i)
                let special = (v .== quoteVec) .| (v .== backslashVec) .| (v .< ctrlVec)
                if !any(special) {
                    i &+= 16
                } else {
                    break
                }
            }
            if i >= end { return nil }
            let b = ptr[i]
            if b == 0x22 {
                let contentEnd = i
                i &+= 1
                return (contentStart, contentEnd, hasEscape)
            }
            if b < 0x20 {
                return nil
            }
            if b == 0x5C {
                hasEscape = true
                i &+= 1
                guard i < end else { return nil }
                let esc = ptr[i]
                switch esc {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                    i &+= 1
                case 0x75: // \uXXXX
                    guard i &+ 5 <= end,
                          let u1 = parseHex4(ptr, at: i &+ 1) else { return nil }
                    i &+= 5
                    if u1 >= 0xD800 && u1 <= 0xDBFF {
                        // High surrogate must be paired with a low surrogate.
                        guard i &+ 6 <= end, ptr[i] == 0x5C, ptr[i &+ 1] == 0x75,
                              let u2 = parseHex4(ptr, at: i &+ 2),
                              u2 >= 0xDC00 && u2 <= 0xDFFF else { return nil }
                        i &+= 6
                    } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                        // Lone low surrogate is invalid.
                        return nil
                    }
                default:
                    return nil
                }
            } else {
                i &+= 1
            }
        }
        return nil
    }

    @inline(__always)
    private static func hexDigit(_ byte: UInt8) -> UInt16? {
        if byte >= 0x30 && byte <= 0x39 { return UInt16(byte &- 0x30) }
        if byte >= 0x41 && byte <= 0x46 { return UInt16(byte &- 0x37) }
        if byte >= 0x61 && byte <= 0x66 { return UInt16(byte &- 0x57) }
        return nil
    }

    @inline(__always)
    private static func parseHex4(_ ptr: UnsafePointer<UInt8>, at offset: Int) -> UInt16? {
        guard let h0 = hexDigit(ptr[offset]),
              let h1 = hexDigit(ptr[offset &+ 1]),
              let h2 = hexDigit(ptr[offset &+ 2]),
              let h3 = hexDigit(ptr[offset &+ 3]) else { return nil }
        return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
    }

    /// Decodes a validated JSON string span into a Swift `String`.
    /// When `hasEscape == false`, validates & decodes UTF-8 directly from the raw byte slice.
    @inline(__always)
    private static func decodeString(
        _ ptr: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        hasEscape: Bool
    ) -> String? {
        let len = end &- start
        if len == 0 { return "" }
        if !hasEscape {
            let slice = UnsafeBufferPointer(start: ptr.advanced(by: start), count: len)
            return decodeStrictUTF8(slice)
        }
        var out: [UInt8] = []
        out.reserveCapacity(len)
        var i = start
        let backslashVec = SIMD16<UInt8>(repeating: 0x5C)
        while i < end {
            let runStart = i
            while i &+ 16 <= end {
                let v = load16(ptr, at: i)
                if !any(v .== backslashVec) {
                    i &+= 16
                } else {
                    break
                }
            }
            while i < end && ptr[i] != 0x5C {
                i &+= 1
            }
            if i > runStart {
                out.append(contentsOf: UnsafeBufferPointer(start: ptr.advanced(by: runStart), count: i &- runStart))
            }
            if i >= end { break }
            i &+= 1 // skip '\'
            guard i < end else { return nil }
            switch ptr[i] {
            case 0x22: out.append(0x22); i &+= 1
            case 0x5C: out.append(0x5C); i &+= 1
            case 0x2F: out.append(0x2F); i &+= 1
            case 0x62: out.append(0x08); i &+= 1
            case 0x66: out.append(0x0C); i &+= 1
            case 0x6E: out.append(0x0A); i &+= 1
            case 0x72: out.append(0x0D); i &+= 1
            case 0x74: out.append(0x09); i &+= 1
            case 0x75:
                guard i &+ 5 <= end, let u1 = parseHex4(ptr, at: i &+ 1) else { return nil }
                i &+= 5
                let scalarValue: UInt32
                if u1 >= 0xD800 && u1 <= 0xDBFF {
                    guard i &+ 6 <= end, ptr[i] == 0x5C, ptr[i &+ 1] == 0x75,
                          let u2 = parseHex4(ptr, at: i &+ 2),
                          u2 >= 0xDC00 && u2 <= 0xDFFF else { return nil }
                    i &+= 6
                    scalarValue = 0x10000 + ((UInt32(u1 &- 0xD800) << 10) | UInt32(u2 &- 0xDC00))
                } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                    return nil
                } else {
                    scalarValue = UInt32(u1)
                }
                guard let scalar = Unicode.Scalar(scalarValue) else { return nil }
                for b in scalar.utf8 { out.append(b) }
            default:
                return nil
            }
        }
        return out.withUnsafeBufferPointer { decodeStrictUTF8($0) }
    }

    /// Strict UTF-8 validation + decoding (rejects invalid UTF-8 sequences rather than replacing with U+FFFD).
    @inline(__always)
    static func decodeStrictUTF8(_ buffer: UnsafeBufferPointer<UInt8>) -> String? {
        guard let base = buffer.baseAddress else { return "" }
        let count = buffer.count
        if count == 0 { return "" }
        // Fast ASCII check via NEON (high bit == 0 across all 16 lanes).
        var i = 0
        let highBit = SIMD16<UInt8>(repeating: 0x80)
        var allASCII = true
        while i &+ 16 <= count {
            let v = load16(base, at: i)
            if any((v & highBit) .!= 0) {
                allASCII = false
                break
            }
            i &+= 16
        }
        if allASCII {
            while i < count {
                if base[i] >= 0x80 {
                    allASCII = false
                    break
                }
                i &+= 1
            }
        }
        if allASCII {
            return String(decoding: buffer, as: UTF8.self)
        }
        // Non-ASCII bytes present: strictly validate UTF-8 byte sequences.
        guard isValidUTF8(base, count: count) else { return nil }
        return String(decoding: buffer, as: UTF8.self)
    }

    /// Strict RFC 3629 UTF-8 byte validator (rejects overlong encodings, UTF-16 surrogates, > U+10FFFF).
    static func isValidUTF8(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        var i = 0
        let highBit = SIMD16<UInt8>(repeating: 0x80)
        while i < count {
            while i &+ 16 <= count {
                let v = load16(ptr, at: i)
                if !any((v & highBit) .!= 0) {
                    i &+= 16
                } else {
                    break
                }
            }
            if i >= count { return true }
            let b0 = ptr[i]
            if b0 < 0x80 {
                i &+= 1
            } else if b0 >= 0xC2 && b0 <= 0xDF {
                guard i &+ 1 < count else { return false }
                let b1 = ptr[i &+ 1]
                guard (b1 & 0xC0) == 0x80 else { return false }
                i &+= 2
            } else if b0 >= 0xE0 && b0 <= 0xEF {
                guard i &+ 2 < count else { return false }
                let b1 = ptr[i &+ 1], b2 = ptr[i &+ 2]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                if b0 == 0xE0 && b1 < 0xA0 { return false } // overlong
                if b0 == 0xED && b1 >= 0xA0 { return false } // UTF-16 surrogate
                i &+= 3
            } else if b0 >= 0xF0 && b0 <= 0xF4 {
                guard i &+ 3 < count else { return false }
                let b1 = ptr[i &+ 1], b2 = ptr[i &+ 2], b3 = ptr[i &+ 3]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                if b0 == 0xF0 && b1 < 0x90 { return false } // overlong
                if b0 == 0xF4 && b1 > 0x8F { return false } // > U+10FFFF
                i &+= 4
            } else {
                return false
            }
        }
        return true
    }

    @inline(__always)
    private static func rawEqualsASCII(
        _ ptr: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        hasEscape: Bool,
        literal: StaticString
    ) -> Bool {
        if !hasEscape {
            let len = end &- start
            guard len == literal.utf8CodeUnitCount else { return false }
            return literal.withUTF8Buffer { lit in
                guard let litBase = lit.baseAddress else { return len == 0 }
                return memcmp(ptr.advanced(by: start), litBase, len) == 0
            }
        }
        guard let decoded = decodeString(ptr, start: start, end: end, hasEscape: true) else { return false }
        return literal.withUTF8Buffer { lit in
            decoded.utf8.elementsEqual(lit)
        }
    }

    /// Validates and advances past a JSON number, optionally returning an exact `Int` if it has no fraction/exponent.
    @inline(__always)
    private static func scanNumber(
        _ ptr: UnsafePointer<UInt8>,
        _ i: inout Int,
        _ end: Int
    ) -> (valid: Bool, intValue: Int?) {
        let start = i
        guard i < end else { return (false, nil) }
        var negative = false
        if ptr[i] == 0x2D { // '-'
            negative = true
            i &+= 1
            guard i < end else { return (false, nil) }
        }
        if ptr[i] == 0x30 { // '0'
            i &+= 1
            if i < end && ptr[i] >= 0x30 && ptr[i] <= 0x39 {
                return (false, nil) // leading zero forbidden in RFC 8259
            }
        } else if ptr[i] >= 0x31 && ptr[i] <= 0x39 {
            i &+= 1
            while i < end && ptr[i] >= 0x30 && ptr[i] <= 0x39 {
                i &+= 1
            }
        } else {
            return (false, nil)
        }
        var hasFractionOrExp = false
        if i < end && ptr[i] == 0x2E { // '.'
            hasFractionOrExp = true
            i &+= 1
            guard i < end && ptr[i] >= 0x30 && ptr[i] <= 0x39 else { return (false, nil) }
            i &+= 1
            while i < end && ptr[i] >= 0x30 && ptr[i] <= 0x39 {
                i &+= 1
            }
        }
        if i < end && (ptr[i] == 0x65 || ptr[i] == 0x45) { // 'e' or 'E'
            hasFractionOrExp = true
            i &+= 1
            if i < end && (ptr[i] == 0x2B || ptr[i] == 0x2D) {
                i &+= 1
            }
            guard i < end && ptr[i] >= 0x30 && ptr[i] <= 0x39 else { return (false, nil) }
            i &+= 1
            while i < end && ptr[i] >= 0x30 && ptr[i] <= 0x39 {
                i &+= 1
            }
        }
        if hasFractionOrExp {
            return (true, nil)
        }
        // Parse integer strictly without overflowing.
        var value: Int = 0
        var j = negative ? start &+ 1 : start
        var overflow = false
        while j < i {
            let digit = Int(ptr[j] &- 0x30)
            let (mul, mOv) = value.multipliedReportingOverflow(by: 10)
            if mOv { overflow = true; break }
            if negative {
                let (sub, sOv) = mul.subtractingReportingOverflow(digit)
                if sOv { overflow = true; break }
                value = sub
            } else {
                let (add, aOv) = mul.addingReportingOverflow(digit)
                if aOv { overflow = true; break }
                value = add
            }
            j &+= 1
        }
        return (true, overflow ? nil : value)
    }

    /// Validates and skips any single RFC 8259 JSON value, enforcing `maxNestingDepth` and strict UTF-8 inside strings.
    private static func skipValue(
        _ ptr: UnsafePointer<UInt8>,
        _ i: inout Int,
        _ end: Int,
        depth: Int
    ) -> Bool {
        guard depth <= maxNestingDepth else { return false }
        skipWhitespace(ptr, &i, end)
        guard i < end else { return false }
        switch ptr[i] {
        case 0x22: // '"'
            guard let span = scanString(ptr, &i, end) else { return false }
            return isValidUTF8(ptr.advanced(by: span.start), count: span.end &- span.start)
        case 0x7B: // '{'
            guard depth < maxNestingDepth else { return false }
            i &+= 1
            skipWhitespace(ptr, &i, end)
            if i < end && ptr[i] == 0x7D { i &+= 1; return true }
            while true {
                skipWhitespace(ptr, &i, end)
                guard let key = scanString(ptr, &i, end),
                      isValidUTF8(ptr.advanced(by: key.start), count: key.end &- key.start) else { return false }
                skipWhitespace(ptr, &i, end)
                guard i < end && ptr[i] == 0x3A else { return false } // ':'
                i &+= 1
                guard skipValue(ptr, &i, end, depth: depth &+ 1) else { return false }
                skipWhitespace(ptr, &i, end)
                guard i < end else { return false }
                if ptr[i] == 0x2C { i &+= 1; continue } // ','
                if ptr[i] == 0x7D { i &+= 1; return true } // '}'
                return false
            }
        case 0x5B: // '['
            guard depth < maxNestingDepth else { return false }
            i &+= 1
            skipWhitespace(ptr, &i, end)
            if i < end && ptr[i] == 0x5D { i &+= 1; return true }
            while true {
                guard skipValue(ptr, &i, end, depth: depth &+ 1) else { return false }
                skipWhitespace(ptr, &i, end)
                guard i < end else { return false }
                if ptr[i] == 0x2C { i &+= 1; continue } // ','
                if ptr[i] == 0x5D { i &+= 1; return true } // ']'
                return false
            }
        case 0x74: // true
            guard i &+ 4 <= end,
                  ptr[i &+ 1] == 0x72, ptr[i &+ 2] == 0x75, ptr[i &+ 3] == 0x65 else { return false }
            i &+= 4
            return true
        case 0x66: // false
            guard i &+ 5 <= end,
                  ptr[i &+ 1] == 0x61, ptr[i &+ 2] == 0x6C, ptr[i &+ 3] == 0x73, ptr[i &+ 4] == 0x65 else { return false }
            i &+= 5
            return true
        case 0x6E: // null
            guard i &+ 4 <= end,
                  ptr[i &+ 1] == 0x75, ptr[i &+ 2] == 0x6C, ptr[i &+ 3] == 0x6C else { return false }
            i &+= 4
            return true
        default:
            return scanNumber(ptr, &i, end).valid
        }
    }

    // MARK: - Public JSON Validators & Extractors

    /// Validates that `data` is a single well-formed RFC 8259 JSON value within frame & nesting limits.
    static func isValidJSONValue(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= maxFrameBytes else { return false }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            let end = raw.count
            var i = 0
            guard skipValue(ptr, &i, end, depth: 0) else { return false }
            skipWhitespace(ptr, &i, end)
            return i == end
        }
    }

    /// Single-pass NEON SIMD classifier for JSON-RPC envelopes received on stdio (`AgentCLIConnection`).
    /// Validates the full JSON object without Foundation `NSDictionary`/`NSString` boxing.
    static func classifyRPCEnvelope(_ data: Data) -> RPCEnvelope? {
        guard !data.isEmpty, data.count <= maxFrameBytes else { return nil }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let end = raw.count
            var i = 0
            skipWhitespace(ptr, &i, end)
            guard i < end, ptr[i] == 0x7B else { return nil }
            i &+= 1
            skipWhitespace(ptr, &i, end)

            var hasJSONRPC = false
            var isJSONRPC20 = false
            var hasMethod = false
            var idInt: Int? = nil
            var hasResultKey = false
            var resultObjectOrArrayRange: Range<Int>? = nil
            var errorObjectRange: Range<Int>? = nil

            if i < end && ptr[i] == 0x7D {
                i &+= 1
            } else {
                while true {
                    skipWhitespace(ptr, &i, end)
                    guard let key = scanString(ptr, &i, end),
                          isValidUTF8(ptr.advanced(by: key.start), count: key.end &- key.start) else { return nil }
                    skipWhitespace(ptr, &i, end)
                    guard i < end, ptr[i] == 0x3A else { return nil }
                    i &+= 1
                    skipWhitespace(ptr, &i, end)
                    guard i < end else { return nil }

                    let valStart = i
                    if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "jsonrpc") {
                        hasJSONRPC = true
                        if ptr[i] == 0x22 {
                            guard let val = scanString(ptr, &i, end),
                                  isValidUTF8(ptr.advanced(by: val.start), count: val.end &- val.start) else { return nil }
                            isJSONRPC20 = rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "2.0")
                        } else {
                            isJSONRPC20 = false
                            guard skipValue(ptr, &i, end, depth: 1) else { return nil }
                        }
                    } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "method") {
                        hasMethod = true
                        guard skipValue(ptr, &i, end, depth: 1) else { return nil }
                    } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "id") {
                        let b = ptr[i]
                        if b == 0x2D || (b >= 0x30 && b <= 0x39) {
                            let num = scanNumber(ptr, &i, end)
                            guard num.valid else { return nil }
                            idInt = num.intValue
                        } else {
                            idInt = nil
                            guard skipValue(ptr, &i, end, depth: 1) else { return nil }
                        }
                    } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "result") {
                        hasResultKey = true
                        let firstByte = ptr[i]
                        guard skipValue(ptr, &i, end, depth: 1) else { return nil }
                        if firstByte == 0x7B || firstByte == 0x5B {
                            resultObjectOrArrayRange = valStart..<i
                        } else {
                            resultObjectOrArrayRange = nil
                        }
                    } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "error") {
                        let firstByte = ptr[i]
                        guard skipValue(ptr, &i, end, depth: 1) else { return nil }
                        if firstByte == 0x7B {
                            errorObjectRange = valStart..<i
                        } else {
                            errorObjectRange = nil
                        }
                    } else {
                        guard skipValue(ptr, &i, end, depth: 1) else { return nil }
                    }

                    skipWhitespace(ptr, &i, end)
                    guard i < end else { return nil }
                    if ptr[i] == 0x2C { i &+= 1; continue }
                    if ptr[i] == 0x7D { i &+= 1; break }
                    return nil
                }
            }
            skipWhitespace(ptr, &i, end)
            guard i == end else { return nil }
            return RPCEnvelope(
                hasJSONRPC: hasJSONRPC,
                isJSONRPC20: isJSONRPC20,
                hasMethod: hasMethod,
                idInt: idInt,
                resultObjectOrArrayRange: resultObjectOrArrayRange,
                hasResultKey: hasResultKey,
                errorObjectRange: errorObjectRange
            )
        }
    }

    /// Single-pass NEON SIMD parser for incoming ACP notifications (`ProviderCLIChats.receive`).
    /// Handles `agent_message_chunk`, `tool_call`, `tool_call_update`, `user_message_chunk`,
    /// and replay-skippable updates with zero `JSONSerialization` allocations.
    static func parseACPMessage(_ data: Data) -> ACPMessage {
        guard !data.isEmpty, data.count <= maxFrameBytes else { return .invalid }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return .invalid }
            let end = raw.count
            var i = 0
            skipWhitespace(ptr, &i, end)
            guard i < end, ptr[i] == 0x7B else { return .invalid }
            i &+= 1
            skipWhitespace(ptr, &i, end)

            var hasID = false
            var methodIsSessionUpdate = false
            var hasMethodString = false
            var paramsRange: Range<Int>? = nil

            if i < end && ptr[i] == 0x7D {
                i &+= 1
            } else {
                while true {
                    skipWhitespace(ptr, &i, end)
                    guard let key = scanString(ptr, &i, end),
                          isValidUTF8(ptr.advanced(by: key.start), count: key.end &- key.start) else { return .invalid }
                    skipWhitespace(ptr, &i, end)
                    guard i < end, ptr[i] == 0x3A else { return .invalid }
                    i &+= 1
                    skipWhitespace(ptr, &i, end)
                    guard i < end else { return .invalid }

                    if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "id") {
                        // JSON-RPC `id` present (unless explicitly null, which Foundation omits from non-nil checks as NSNull;
                        // in Foundation `msg["id"]` is non-nil even for NSNull! Match Foundation's `msg["id"] != nil` exactly).
                        hasID = true
                        guard skipValue(ptr, &i, end, depth: 1) else { return .invalid }
                    } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "method") {
                        if ptr[i] == 0x22 {
                            guard let val = scanString(ptr, &i, end),
                                  isValidUTF8(ptr.advanced(by: val.start), count: val.end &- val.start) else { return .invalid }
                            hasMethodString = true
                            methodIsSessionUpdate = rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "session/update")
                        } else {
                            hasMethodString = false
                            methodIsSessionUpdate = false
                            guard skipValue(ptr, &i, end, depth: 1) else { return .invalid }
                        }
                    } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "params") {
                        let pStart = i
                        let isObj = ptr[i] == 0x7B
                        guard skipValue(ptr, &i, end, depth: 1) else { return .invalid }
                        paramsRange = isObj ? (pStart..<i) : nil
                    } else {
                        guard skipValue(ptr, &i, end, depth: 1) else { return .invalid }
                    }

                    skipWhitespace(ptr, &i, end)
                    guard i < end else { return .invalid }
                    if ptr[i] == 0x2C { i &+= 1; continue }
                    if ptr[i] == 0x7D { i &+= 1; break }
                    return .invalid
                }
            }
            skipWhitespace(ptr, &i, end)
            guard i == end else { return .invalid }
            guard hasMethodString else { return .invalid }
            if hasID { return .requestWithID }
            guard methodIsSessionUpdate else { return .otherNotification }
            guard let paramsRange else { return .sessionUpdateMissingOrMalformed }
            return parseSessionUpdateParams(ptr, start: paramsRange.lowerBound, end: paramsRange.upperBound)
        }
    }

    private static func parseSessionUpdateParams(
        _ ptr: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> ACPMessage {
        var i = start
        guard i < end, ptr[i] == 0x7B else { return .sessionUpdateMissingOrMalformed }
        i &+= 1
        skipWhitespace(ptr, &i, end)

        var sessionID: String? = nil
        var updateRange: Range<Int>? = nil

        if i < end && ptr[i] == 0x7D {
            return .sessionUpdateMissingOrMalformed
        }
        while true {
            skipWhitespace(ptr, &i, end)
            guard let key = scanString(ptr, &i, end) else { return .invalid }
            skipWhitespace(ptr, &i, end)
            guard i < end, ptr[i] == 0x3A else { return .invalid }
            i &+= 1
            skipWhitespace(ptr, &i, end)
            guard i < end else { return .invalid }

            if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "sessionId") {
                if ptr[i] == 0x22, let val = scanString(ptr, &i, end) {
                    sessionID = decodeString(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape)
                } else {
                    sessionID = nil
                    guard skipValue(ptr, &i, end, depth: 2) else { return .invalid }
                }
            } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "update") {
                let uStart = i
                let isObj = ptr[i] == 0x7B
                guard skipValue(ptr, &i, end, depth: 2) else { return .invalid }
                updateRange = isObj ? (uStart..<i) : nil
            } else {
                guard skipValue(ptr, &i, end, depth: 2) else { return .invalid }
            }

            skipWhitespace(ptr, &i, end)
            guard i < end else { return .invalid }
            if ptr[i] == 0x2C { i &+= 1; continue }
            if ptr[i] == 0x7D { break }
            return .invalid
        }

        guard let sessionID, let updateRange else { return .sessionUpdateMissingOrMalformed }
        let kind = parseUpdateObject(ptr, start: updateRange.lowerBound, end: updateRange.upperBound)
        return .sessionUpdate(sessionID: sessionID, update: kind)
    }

    private static func parseUpdateObject(
        _ ptr: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> ACPUpdateKind {
        var i = start
        guard i < end, ptr[i] == 0x7B else { return .other }
        i &+= 1
        skipWhitespace(ptr, &i, end)
        if i < end && ptr[i] == 0x7D { return .other }

        enum RawKind {
            case none, agentMessageChunk, userMessageChunk, toolCall, toolCallUpdate, ignorable, other
        }
        var kind = RawKind.none
        var toolCallID: String? = nil
        var title: String? = nil
        var status: String? = nil
        var contentRange: Range<Int>? = nil

        while true {
            skipWhitespace(ptr, &i, end)
            guard let key = scanString(ptr, &i, end) else { return .other }
            skipWhitespace(ptr, &i, end)
            guard i < end, ptr[i] == 0x3A else { return .other }
            i &+= 1
            skipWhitespace(ptr, &i, end)
            guard i < end else { return .other }

            if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "sessionUpdate") {
                if ptr[i] == 0x22, let val = scanString(ptr, &i, end) {
                    if rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "agent_message_chunk") {
                        kind = .agentMessageChunk
                    } else if rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "tool_call") {
                        kind = .toolCall
                    } else if rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "tool_call_update") {
                        kind = .toolCallUpdate
                    } else if rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "user_message_chunk") {
                        kind = .userMessageChunk
                    } else if rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "agent_thought_chunk")
                                || rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "plan")
                                || rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "current_mode_update")
                                || rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "available_commands_update")
                                || rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "config_option_update")
                                || rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "session_info_update")
                                || rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "usage_update") {
                        kind = .ignorable
                    } else {
                        kind = .other
                    }
                } else {
                    kind = .other
                    guard skipValue(ptr, &i, end, depth: 3) else { return .other }
                }
            } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "toolCallId") {
                if ptr[i] == 0x22, let val = scanString(ptr, &i, end) {
                    toolCallID = decodeString(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape)
                } else {
                    toolCallID = nil
                    guard skipValue(ptr, &i, end, depth: 3) else { return .other }
                }
            } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "title") {
                if ptr[i] == 0x22, let val = scanString(ptr, &i, end) {
                    title = decodeString(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape)
                } else {
                    title = nil
                    guard skipValue(ptr, &i, end, depth: 3) else { return .other }
                }
            } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "status") {
                if ptr[i] == 0x22, let val = scanString(ptr, &i, end) {
                    status = decodeString(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape)
                } else {
                    status = nil
                    guard skipValue(ptr, &i, end, depth: 3) else { return .other }
                }
            } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "content") {
                let cStart = i
                let isObj = ptr[i] == 0x7B
                guard skipValue(ptr, &i, end, depth: 3) else { return .other }
                contentRange = isObj ? (cStart..<i) : nil
            } else {
                guard skipValue(ptr, &i, end, depth: 3) else { return .other }
            }

            skipWhitespace(ptr, &i, end)
            guard i < end else { return .other }
            if ptr[i] == 0x2C { i &+= 1; continue }
            if ptr[i] == 0x7D { break }
            return .other
        }

        switch kind {
        case .agentMessageChunk:
            if let contentRange, let text = parseTextContentObject(ptr, start: contentRange.lowerBound, end: contentRange.upperBound) {
                return .agentMessageChunk(text: text)
            }
            return .agentMessageChunkNonText
        case .userMessageChunk:
            let text = contentRange.flatMap { parseTextContentObject(ptr, start: $0.lowerBound, end: $0.upperBound) }
            return .userMessageChunk(text: text)
        case .toolCall:
            guard let toolCallID, !toolCallID.isEmpty else { return .other }
            return .toolCall(isUpdate: false, toolCallID: toolCallID, title: title, status: status)
        case .toolCallUpdate:
            guard let toolCallID, !toolCallID.isEmpty else { return .other }
            return .toolCall(isUpdate: true, toolCallID: toolCallID, title: title, status: status)
        case .ignorable:
            return .ignorable
        case .none, .other:
            return .other
        }
    }

    private static func parseTextContentObject(
        _ ptr: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> String? {
        var i = start
        guard i < end, ptr[i] == 0x7B else { return nil }
        i &+= 1
        skipWhitespace(ptr, &i, end)
        if i < end && ptr[i] == 0x7D { return nil }

        var isTextType = false
        var textValue: String? = nil

        while true {
            skipWhitespace(ptr, &i, end)
            guard let key = scanString(ptr, &i, end) else { return nil }
            skipWhitespace(ptr, &i, end)
            guard i < end, ptr[i] == 0x3A else { return nil }
            i &+= 1
            skipWhitespace(ptr, &i, end)
            guard i < end else { return nil }

            if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "type") {
                if ptr[i] == 0x22, let val = scanString(ptr, &i, end) {
                    isTextType = rawEqualsASCII(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape, literal: "text")
                } else {
                    isTextType = false
                    guard skipValue(ptr, &i, end, depth: 4) else { return nil }
                }
            } else if rawEqualsASCII(ptr, start: key.start, end: key.end, hasEscape: key.hasEscape, literal: "text") {
                if ptr[i] == 0x22, let val = scanString(ptr, &i, end) {
                    textValue = decodeString(ptr, start: val.start, end: val.end, hasEscape: val.hasEscape)
                } else {
                    textValue = nil
                    guard skipValue(ptr, &i, end, depth: 4) else { return nil }
                }
            } else {
                guard skipValue(ptr, &i, end, depth: 4) else { return nil }
            }

            skipWhitespace(ptr, &i, end)
            guard i < end else { return nil }
            if ptr[i] == 0x2C { i &+= 1; continue }
            if ptr[i] == 0x7D { break }
            return nil
        }

        return isTextType ? textValue : nil
    }
}

/// Pure-Swift NEON SIMD UTF-8 byte-buffer JSON writer.
/// Scans 16 UTF-8 bytes per vector op for quotes, backslashes, control chars, and JS line separators.
struct SIMDJSONWriter: Sendable {
    private(set) var bytes: [UInt8]

    init(capacity: Int = 256) {
        bytes = []
        bytes.reserveCapacity(capacity)
    }

    var data: Data { Data(bytes) }

    mutating func appendRawASCII(_ literal: StaticString) {
        literal.withUTF8Buffer { bytes.append(contentsOf: $0) }
    }

    mutating func appendRawBytes(_ data: Data) {
        data.withUnsafeBytes { raw in
            bytes.append(contentsOf: raw.bindMemory(to: UInt8.self))
        }
    }

    mutating func appendInt(_ value: Int) {
        if value == 0 {
            bytes.append(0x30)
            return
        }
        var buf: [UInt8] = []
        buf.reserveCapacity(20)
        var v: UInt64
        if value < 0 {
            bytes.append(0x2D)
            v = UInt64(bitPattern: Int64(value) &* -1)
        } else {
            v = UInt64(value)
        }
        while v > 0 {
            buf.append(UInt8(0x30 &+ (v % 10)))
            v /= 10
        }
        for b in buf.reversed() { bytes.append(b) }
    }

    mutating func appendJSONString(_ string: String) {
        bytes.append(0x22) // '"'
        let didFastPath = string.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            appendEscapedUTF8(buf)
            return true
        } ?? false
        if !didFastPath {
            let copy = Array(string.utf8)
            copy.withUnsafeBufferPointer { appendEscapedUTF8($0) }
        }
        bytes.append(0x22) // '"'
    }

    private mutating func appendEscapedUTF8(_ buf: UnsafeBufferPointer<UInt8>) {
        guard let ptr = buf.baseAddress else { return }
        let end = buf.count
        var i = 0
        var runStart = 0

        let quoteVec = SIMD16<UInt8>(repeating: 0x22)
        let backslashVec = SIMD16<UInt8>(repeating: 0x5C)
        let ctrlVec = SIMD16<UInt8>(repeating: 0x20)
        let sepLeadVec = SIMD16<UInt8>(repeating: 0xE2) // U+2028 / U+2029 lead byte

        while i < end {
            while i &+ 16 <= end {
                let v = SIMDJSONScanner.load16(ptr, at: i)
                let needsEscape = (v .== quoteVec) .| (v .== backslashVec) .| (v .< ctrlVec) .| (v .== sepLeadVec)
                if !any(needsEscape) {
                    i &+= 16
                } else {
                    break
                }
            }
            if i >= end { break }
            let b = ptr[i]
            if b >= 0x20 && b != 0x22 && b != 0x5C {
                if b == 0xE2 && i &+ 2 < end && ptr[i &+ 1] == 0x80 && (ptr[i &+ 2] == 0xA8 || ptr[i &+ 2] == 0xA9) {
                    if i > runStart {
                        bytes.append(contentsOf: UnsafeBufferPointer(start: ptr.advanced(by: runStart), count: i &- runStart))
                    }
                    if ptr[i &+ 2] == 0xA8 {
                        appendRawASCII("\\u2028")
                    } else {
                        appendRawASCII("\\u2029")
                    }
                    i &+= 3
                    runStart = i
                    continue
                }
                i &+= 1
                continue
            }
            if i > runStart {
                bytes.append(contentsOf: UnsafeBufferPointer(start: ptr.advanced(by: runStart), count: i &- runStart))
            }
            switch b {
            case 0x22: bytes.append(contentsOf: [0x5C, 0x22]) // \"
            case 0x5C: bytes.append(contentsOf: [0x5C, 0x5C]) // \\
            case 0x08: bytes.append(contentsOf: [0x5C, 0x62]) // \b
            case 0x0C: bytes.append(contentsOf: [0x5C, 0x66]) // \f
            case 0x0A: bytes.append(contentsOf: [0x5C, 0x6E]) // \n
            case 0x0D: bytes.append(contentsOf: [0x5C, 0x72]) // \r
            case 0x09: bytes.append(contentsOf: [0x5C, 0x74]) // \t
            default:
                let hex: [UInt8] = [0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66]
                bytes.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(b >> 4)], hex[Int(b & 0x0F)]])
            }
            i &+= 1
            runStart = i
        }
        if end > runStart {
            bytes.append(contentsOf: UnsafeBufferPointer(start: ptr.advanced(by: runStart), count: end &- runStart))
        }
    }

    /// Builds a JSON-RPC request frame directly into a single UTF-8 byte buffer by validating and
    /// splicing `paramsJSON` verbatim — avoiding Foundation's decode-then-re-encode round-trip.
    static func makeRPCRequestFrame(
        id: Int,
        method: String,
        paramsJSON: Data,
        includeJSONRPC: Bool
    ) throws -> Data {
        guard SIMDJSONScanner.isValidJSONValue(paramsJSON) else {
            throw AgentCLIError.protocolError("Invalid CLI request parameters.")
        }
        var writer = SIMDJSONWriter(capacity: paramsJSON.count + method.utf8.count + 64)
        writer.appendRawASCII("{")
        if includeJSONRPC {
            writer.appendRawASCII("\"jsonrpc\":\"2.0\",")
        }
        writer.appendRawASCII("\"id\":")
        writer.appendInt(id)
        writer.appendRawASCII(",\"method\":")
        writer.appendJSONString(method)
        writer.appendRawASCII(",\"params\":")
        writer.appendRawBytes(paramsJSON)
        writer.appendRawASCII("}")
        return writer.data
    }
}

/// Pure-Swift NEON SIMD HTTP/1.1 header scanner & validator for `LoopbackHTTP`.
enum SIMDHTTPScanner {
    /// Finds the byte index of `\r\n\r\n` within `[0, min(data.count, maxEnd)]` using `SIMD16<UInt8>`.
    static func findHeaderTerminator(_ data: Data, maxHeaderBytes: Int) -> Int? {
        let searchLimit = min(data.count, maxHeaderBytes &+ 4)
        guard searchLimit >= 4 else { return nil }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let crVec = SIMD16<UInt8>(repeating: 0x0D)
            let lastStart = searchLimit &- 4
            var i = 0
            while i <= lastStart {
                while i &+ 16 <= searchLimit {
                    let v = SIMDJSONScanner.load16(ptr, at: i)
                    if !any(v .== crVec) {
                        i &+= 16
                    } else {
                        break
                    }
                }
                if i > lastStart { return nil }
                if ptr[i] == 0x0D && ptr[i &+ 1] == 0x0A && ptr[i &+ 2] == 0x0D && ptr[i &+ 3] == 0x0A {
                    return i
                }
                i &+= 1
            }
            return nil
        }
    }

    /// Lowercases an ASCII header name and validates every byte is `[a-z0-9-]` using NEON `SIMD16<UInt8>`.
    static func lowercaseAndValidateHeaderName(_ ptr: UnsafePointer<UInt8>, count: Int) -> String? {
        guard count > 0 else { return nil }
        var out = [UInt8](repeating: 0, count: count)
        let upperA = SIMD16<UInt8>(repeating: 0x41)
        let upperZ = SIMD16<UInt8>(repeating: 0x5A)
        let lowerA = SIMD16<UInt8>(repeating: 0x61)
        let lowerZ = SIMD16<UInt8>(repeating: 0x7A)
        let digit0 = SIMD16<UInt8>(repeating: 0x30)
        let digit9 = SIMD16<UInt8>(repeating: 0x39)
        let hyphen = SIMD16<UInt8>(repeating: 0x2D)
        let caseBit = SIMD16<UInt8>(repeating: 0x20)

        var i = 0
        while i &+ 16 <= count {
            let v = SIMDJSONScanner.load16(ptr, at: i)
            let isUpper = (v .>= upperA) .& (v .<= upperZ)
            let lowered = v.replacing(with: v | caseBit, where: isUpper)
            let valid = ((lowered .>= lowerA) .& (lowered .<= lowerZ))
                .| ((lowered .>= digit0) .& (lowered .<= digit9))
                .| (lowered .== hyphen)
            guard all(valid) else { return nil }
            for lane in 0..<16 {
                out[i &+ lane] = lowered[lane]
            }
            i &+= 16
        }
        while i < count {
            var b = ptr[i]
            if b >= 0x41 && b <= 0x5A { b |= 0x20 }
            guard (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D else { return nil }
            out[i] = b
            i &+= 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Validates a UTF-8 header value contains no C0 (`0x00...0x1F`), DEL (`0x7F`), or C1 (`U+0080...U+009F`)
    /// control characters (matching `CharacterSet.controlCharacters`), using NEON `SIMD16<UInt8>`.
    static func hasControlCharacters(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
        let ctrlBound = SIMD16<UInt8>(repeating: 0x20)
        let delVec = SIMD16<UInt8>(repeating: 0x7F)
        let c1LeadVec = SIMD16<UInt8>(repeating: 0xC2)
        var i = 0
        while i &+ 16 <= count {
            let v = SIMDJSONScanner.load16(ptr, at: i)
            let hit = (v .< ctrlBound) .| (v .== delVec) .| (v .== c1LeadVec)
            if !any(hit) {
                i &+= 16
            } else {
                break
            }
        }
        while i < count {
            let b = ptr[i]
            if b < 0x20 || b == 0x7F { return true }
            if b == 0xC2 && i &+ 1 < count && ptr[i &+ 1] >= 0x80 && ptr[i &+ 1] <= 0x9F {
                return true
            }
            i &+= 1
        }
        return false
    }
}
