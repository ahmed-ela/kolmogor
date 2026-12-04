// swiftc -O -whole-module-optimization Sources/Computa/Runtime/ToolResultEncoding.swift Benchmarks/ToolResultEncoding/main.swift -o /tmp/kolmogor-encoding-bench
// No model or account. Compare release-optimized kernels; these aren't entire tool timings.
import CryptoKit
import Foundation

func previousQuote(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 34: result += "\\\""
        case 92: result += "\\\\"
        case 10: result += "\\n"
        case 13: result += "\\r"
        case 9: result += "\\t"
        case 0..<32: result += String(format: "\\u%04x", scalar.value)
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result + "\""
}
func previousPrefix(_ value: String) -> String {
    var text = "", bytes = 0
    for scalar in value.unicodeScalars {
        let piece = String(scalar)
        let cost = previousQuote(piece).utf8.count - 2
        guard bytes + cost <= 4096 else { break }
        bytes += cost; text += piece
    }
    return text
}
func compare(_ name: String, _ old: (Int) -> String, _ new: (Int) -> String) {
    func time(_ f: (Int) -> String) -> (Double, Int) {
        var checksum = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for index in 0..<128 {
            let output = f(index)
            checksum &+= Int(output.utf8.last ?? 0) + output.utf8.count
        }
        return (Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6, checksum)
    }
    for i in 0..<128 { precondition(old(i).utf8.elementsEqual(new(i).utf8)) }
    var baseline = [Double](), updated = [Double]()
    for round in 0..<12 {
        let a, b: (Double, Int)
        if round.isMultiple(of: 2) { a = time(old); b = time(new) } else { b = time(new); a = time(old) }
        precondition(a.1 == b.1)
        if round > 0 { baseline.append(a.0); updated.append(b.0) }
    }
    print("\(name) ms per 128, median: \(baseline.sorted()[5]) -> \(updated.sorted()[5])")
}
let fields = ["article text ", "é漢🙂e\u{301} \n\"\t\\", "evidence \u{0001}\u{000f}\r"].map { String(repeating: $0, count: 512) }
compare("quoted browser prefix", { previousQuote(previousPrefix(fields[$0 % fields.count])) }, {
    BrowserFieldEncoding.quote(BrowserFieldEncoding.prefix(fields[$0 % fields.count], startUTF8: 0, limit: 4096).text)
})
let digests = (0..<128).map { SHA256.hash(data: Data("\($0) fixture evidence".utf8)) }
compare("SHA-256 display", { digests[$0].map { String(format: "%02x", $0) }.joined() }, { digests[$0].toolResultHex })
