import CryptoKit

// Wire encodings only. The callers still compute, verify, and retain the same evidence.
extension SHA256Digest {
    var toolResultHex: String {
        withUnsafeBytes { bytes in
            String(unsafeUninitializedCapacity: bytes.count * 2) { output in
                func digit(_ n: UInt8) -> UInt8 { n < 10 ? 48 + n : 87 + n }
                for (i, b) in bytes.enumerated() {
                    output[2 * i] = digit(b >> 4)
                    output[2 * i + 1] = digit(b & 15)
                }
                return bytes.count * 2
            }
        }
    }
}

enum BrowserFieldEncoding {
    // The byte budget is for the escaped payload, not its two quotation marks.
    // Keep raw UTF-8 offsets, including splits between combining scalars.
    static func prefix(_ value: String, startUTF8: Int, limit: Int) -> (text: String, end: Int) {
        let bytes = value.utf8
        guard startUTF8 >= 0, let start = bytes.index(bytes.startIndex, offsetBy: startUTF8, limitedBy: bytes.endIndex),
              start == bytes.endIndex || bytes[start] & 0xc0 != 0x80 else { return ("", startUTF8) }
        var end = start, budget = limit, consumed = 0
        while end < bytes.endIndex {
            let b = bytes[end]
            let width = b < 0x80 ? 1 : b < 0xe0 ? 2 : b < 0xf0 ? 3 : 4
            let cost: Int
            switch b {
            case 9, 10, 13, 34, 92: cost = 2
            case 0..<32: cost = 6
            default: cost = width
            }
            guard cost <= budget else { break }
            budget -= cost
            consumed += width
            bytes.formIndex(&end, offsetBy: width)
        }
        return (String(decoding: bytes[start..<end], as: UTF8.self), startUTF8 + consumed)
    }

    static func quote(_ value: String) -> String {
        let bytes = value.utf8
        guard bytes.contains(where: { $0 < 32 || $0 == 34 || $0 == 92 }) else { return "\"" + value + "\"" }
        var out: [UInt8] = [34]
        out.reserveCapacity(bytes.count + 2)
        for b in bytes {
            switch b {
            case 34, 92: out.append(92); out.append(b)
            case 9: out.append(92); out.append(116)
            case 10: out.append(92); out.append(110)
            case 13: out.append(92); out.append(114)
            case 0..<32:
                let low = b & 15
                out.append(contentsOf: [92, 117, 48, 48, 48 + (b >> 4), low < 10 ? low + 48 : low + 87])
            default: out.append(b)
            }
        }
        out.append(34)
        return String(decoding: out, as: UTF8.self)
    }
}
