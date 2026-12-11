import AppKit
import CoreImage.CIFilterBuiltins
import Observation
import Security
import SwiftUI
import WebKit

@MainActor
enum PhonePasskey {
    typealias Reply = @MainActor @Sendable (Any?, String?) -> Void
    static let helper: URL? = {
        guard !BrowserPasskeys.hasEntitlement else { return nil }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/kolmogor-phone-passkeys")
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let expectation = #"identifier "com.ahmedelamin.LocalCodex.PhonePasskeys" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "MSMG8CJLB3""#
        guard FileManager.default.isExecutableFile(atPath: url.path),
              url.resolvingSymlinksInPath() == url.standardizedFileURL,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expectation as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return url
    }()

    static func install(on controller: WKUserContentController, handler: WKScriptMessageHandlerWithReply) {
        controller.addScriptMessageHandler(handler, contentWorld: .page, name: PhonePasskeyScript.handler)
        controller.addUserScript(WKUserScript(source: PhonePasskeyScript.source, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true, in: .page))
    }

    static func origin(url: URL?, mainFrame: Bool, scheme: String, host: String, port: Int) -> String? {
        guard mainFrame, scheme == "https", let url, url.scheme == scheme, url.host == host,
              !host.isEmpty, url.user == nil, url.password == nil,
              (url.port ?? 443) == (port == 0 ? 443 : port), (1...65535).contains(url.port ?? 443) else { return nil }
        let effectivePort = url.port ?? 443
        return "https://" + host + (effectivePort == 443 ? "" : ":\(effectivePort)")
    }

    // A page may call the script handler directly. Enforce response policy here,
    // independently of feature detection or wrappers in the page’s JavaScript world.
    struct Policy {
        let modern: String
        let legacy: String
        init(response: HTTPURLResponse) {
            modern = response.value(forHTTPHeaderField: "Permissions-Policy")?.lowercased() ?? ""
            legacy = response.value(forHTTPHeaderField: "Feature-Policy")?.lowercased() ?? ""
        }
        func allows(_ operation: String) -> Bool {
            guard ["create","get"].contains(operation) else { return false }
            let feature = "publickey-credentials-" + operation
            for item in modern.split(separator: ",") {
                let parts = item.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.first == feature && (parts.count != 2 || !["*", "(self)"].contains(parts[1])) { return false }
            }
            for item in legacy.split(separator: ";") {
                let words = item.split(whereSeparator: { $0.isWhitespace })
                if words.first == Substring(feature) && (words.count != 2 || !["*", "'self'"].contains(words[1])) {
                    return false
                }
            }
            return true
        }
    }

    struct Quota {
        private var starts: [ContinuousClock.Instant] = []
        mutating func admit(now: ContinuousClock.Instant = .now) -> Bool {
            starts.removeAll { now - $0 >= .seconds(15) }
            guard starts.count < 6 else { return false }
            starts.append(now)
            return true
        }
    }

    struct Message {
        let id: UUID
        let operation: String
        let payload: Data
        let timeout: Int
        init?(body: Any, origin: String) {
            guard let text = body as? String, text.utf8.count <= 65536,
                  let fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let idText = fields["id"] as? String, let id = UUID(uuidString: idText),
                  let operation = fields["operation"] as? String, ["get","create","abort"].contains(operation),
                  fields.keys.allSatisfy({ ["id","operation","publicKey"].contains($0) }) else { return nil }
            self.id = id
            self.operation = operation
            let pk = fields["publicKey"] as? [String: Any] ?? [:]
            timeout = min(120000, max(1000, pk["timeout"] as? Int ?? 120000))
            guard let data = try? JSONSerialization.data(withJSONObject: [
                "origin": origin, "operation": operation, "publicKey": pk
            ]), data.count <= 65536 else { return nil }
            payload = data + Data([10])
        }
    }
}

/// State belongs only to the presenting tab. Neither QR material nor credential responses
/// are sent to the sidebar, saved in browser history, or evaluated as JavaScript.
@MainActor @Observable
final class PhonePasskeyRequest {
    enum Phase { case checking, ready, connecting, scan(NSImage), verifying }
    private(set) var phase = Phase.checking
    private(set) var relyingParty = ""
    let origin: String
    let id: UUID
    let creating: Bool
    @ObservationIgnored private var reply: PhonePasskey.Reply?
    @ObservationIgnored private let current: @MainActor () -> Bool
    @ObservationIgnored private let clear: @MainActor () -> Void
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var writer: FileHandle?
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?

    init(message: PhonePasskey.Message, origin: String, current: @escaping @MainActor () -> Bool,
         clear: @escaping @MainActor () -> Void, reply: @escaping PhonePasskey.Reply) {
        self.origin = origin
        self.id = message.id
        self.creating = message.operation == "create"
        self.current = current
        self.clear = clear
        self.reply = reply
    }

    func start(_ message: PhonePasskey.Message, helper: URL) {
        let worker = Process(), input = Pipe(), output = Pipe()
        worker.executableURL = helper
        worker.environment = [:]
        worker.standardInput = input
        worker.standardOutput = output
        worker.standardError = FileHandle.nullDevice
        do { try worker.run() } catch { cancel(); return }
        process = worker
        writer = input.fileHandleForWriting
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(message.timeout))
            if !Task.isCancelled { self?.cancel() }
        }
        // A full request can exceed the pipe buffer. Never block the app's main actor.
        let stream = output.fileHandleForReading, sink = input.fileHandleForWriting
        observer = Task.detached { [weak self] in
            defer { try? stream.close() }
            do {
                try sink.write(contentsOf: message.payload)
                var line = Data()
                for try await byte in stream.bytes {
                    if Task.isCancelled { return }
                    if byte == 10 {
                        await self?.receive(line)
                        line.removeAll(keepingCapacity: true)
                    } else if line.count >= 131072 { break }
                    else { line.append(byte) }
                }
            } catch {}
            await self?.cancel()
        }
    }

    func approve() {
        guard case .ready = phase, let writer, current() else { cancel(); return }
        phase = .connecting
        do { try writer.write(contentsOf: Data("continue\n".utf8)) } catch { cancel() }
    }

    func receive(_ line: Data) {
        guard reply != nil, current(),
              let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let kind = event["kind"] as? String else { cancel(); return }
        switch (phase, kind) {
        case (.checking, "ready"):
            guard let rp = event["rp"] as? String, !rp.isEmpty, event["create"] as? Bool == creating
            else { cancel(); return }
            relyingParty = rp
            phase = .ready
        case (.connecting, "qr"):
            guard let url = event["value"] as? String, let code = Self.qr(url) else { cancel(); return }
            phase = .scan(code)
        case (.scan, "waiting"): phase = .verifying
        case (.verifying, "result"):
            guard let credential = event["credential"] as? [String: Any] else { cancel(); return }
            finish(["credential":credential])
        case (_, "error"):
            cancel(event["name"] as? String ?? "NotAllowedError")
        default: cancel()
        }
    }

    func cancel(_ name: String = "NotAllowedError") { finish(["name":name]) }
    private func finish(_ result: [String: Any]) {
        guard let callback = reply else { return }
        reply = nil
        timeout?.cancel()
        observer?.cancel()
        try? writer?.close()
        if let process, process.isRunning { process.terminate() }
        process = nil
        phase = .checking
        clear()
        callback(result, nil)
    }

    static func qr(_ text: String) -> NSImage? {
        guard text.hasPrefix("FIDO:/"), (50...1024).contains(text.utf8.count),
              text.utf8.dropFirst(6).allSatisfy({ (48...57).contains($0) }) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        let rect = image.extent.insetBy(dx: -4, dy: -4)
        let background = CIImage(color: .white).cropped(to: rect)
        let code = image.composited(over: background).transformed(by: .init(scaleX: 6, y: 6))
        guard let cg = CIContext().createCGImage(code, from: code.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

struct PhonePasskeyNotice: View {
    let request: PhonePasskeyRequest
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if case .scan(let code) = request.phase {
                Image(nsImage: code).interpolation(.none).resizable().frame(width: 196, height: 196)
                    .accessibilityLabel("Passkey QR code").privacySensitive()
            }
            VStack(alignment: .leading, spacing: 4) {
                Label(request.creating ? "Save a passkey on your phone" : "Sign in with a phone passkey",
                      systemImage: "person.badge.key").fontWeight(.medium)
                Text(verbatim: request.origin).fixedSize(horizontal: false, vertical: true)
                if !request.relyingParty.isEmpty && request.origin != "https://" + request.relyingParty {
                    Text("Passkey for \(request.relyingParty)")
                }
                Group {
                    switch request.phase {
                    case .checking: Text("Checking website…")
                    case .ready: Text("Keep Bluetooth on and use a nearby phone. Your passkey stays on your device.")
                    case .connecting: Text("Connecting…")
                    case .scan: Text("Scan with your phone’s camera and approve the request on your phone. Keep this code private.")
                    case .verifying: Text("Confirm on your phone…")
                    }
                }.foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Cancel") { request.cancel() }
            if case .ready = request.phase {
                Button("Use phone") { if NSApp.isActive { request.approve() } }.buttonStyle(.borderedProminent)
            }
        }.font(.callout).padding(12)
        Divider()
    }
}
