import AppKit
import Carbon

private let directory = URL.homeDirectory.appending(path: ".kolmogor-imessage")
private let origin = URL(string: "https://accounts.kolmogor.com/api/devices/imessage/")!

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct Message: Decodable {
    let id: UUID
    let recipient: String?
    let text: String?
    let action: ContactsAction?
}

// The program is constant. Recipient and body are Apple event text descriptors, never source code.
private let program = NSAppleScript(source: """
on accountsummary()
    tell application id "com.apple.MobileSMS"
        set candidates to (every account whose service type is iMessage)
        set online to (every account whose service type is iMessage and connection status is connected)
        set active to (every account whose service type is iMessage and enabled is true)
        return "iMessage services: " & (count of candidates) & ", connected: " & (count of online) & ", enabled: " & (count of active)
    end tell
end accountsummary
on submitmessage(addressText, bodyText)
    tell application id "com.apple.MobileSMS"
        set candidates to (every account whose service type is iMessage)
        if (count of candidates) is 0 then return "no_service"
        if (count of candidates) is greater than 1 then
            set candidates to (every account whose service type is iMessage and connection status is connected)
        end if
        if (count of candidates) is not 1 then return "ambiguous_account"
        set targetAccount to item 1 of candidates
        set targetParticipant to participant addressText of targetAccount
        send bodyText to targetParticipant
        return "accepted"
    end tell
end submitmessage
""")!

@MainActor
private func submit(_ message: Message, ownAddress: String) -> String {
    guard let recipient = message.recipient, let text = message.text else { return "invalid_recipient" }
    let address = recipient == "self" ? ownAddress : recipient
    guard (address as NSString).range(of: #"^(?:\+[1-9][0-9]{6,14}|[A-Za-z0-9.!#$%&'*+_=\-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)$"#,
                                      options: .regularExpression).length == (address as NSString).length,
          !address.isEmpty, address.utf8.count <= 254,
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          text.utf8.count <= 4096 else { return "invalid_recipient" }
    return invoke("submitmessage", arguments: [address, text])
}

@MainActor
private func invoke(_ name: String, arguments: [String]) -> String {
    let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
        targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    event.setParam(NSAppleEventDescriptor(string: name), forKeyword: AEKeyword(keyASSubroutineName))
    let args = NSAppleEventDescriptor.list()
    for (index, value) in arguments.enumerated() { args.insert(NSAppleEventDescriptor(string: value), at: index + 1) }
    event.setParam(args, forKeyword: AEKeyword(keyDirectObject))
    var error: NSDictionary?
    let result = program.executeAppleEvent(event, error: &error)
    if (error?[NSAppleScript.errorNumber] as? Int) == -1743 { return "not_authorized" }
    return error == nil ? result.stringValue ?? "uncertain" : "uncertain"
}

@main
private struct Worker {
    @MainActor static func main() async throws {
        if CommandLine.arguments.dropFirst() == ["--account-status"] {
            print(invoke("accountsummary", arguments: []))
            return
        }
        let token = try String(contentsOf: directory.appending(path: "token"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let ownAddress = try String(contentsOf: directory.appending(path: "self"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else { return }
        // Request Automation permission during setup, before accepting a time-sensitive send.
        let status = invoke("accountsummary", arguments: [])
        try status.write(to: directory.appending(path: "account-status"), atomically: true, encoding: .utf8)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 25
        let client = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        let contacts = AppleContacts()
        func post(_ path: String, data: Data? = nil) async throws -> (Data, Int) {
            var req = URLRequest(url: origin.appending(path: path))
            req.httpMethod = "POST"
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if path == "poll" { req.setValue("1", forHTTPHeaderField: "X-Kolmogor-Contacts") }
            req.httpBody = data
            let (body, response) = try await client.data(for: req)
            return (body, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        while !Task.isCancelled {
            do {
                let (data, status) = try await post("poll")
                if status == 403 { return }
                guard status == 200 else { throw URLError(.badServerResponse) }
                guard let message = try JSONDecoder().decode(Message?.self, from: data) else { continue }
                let result: GuestReceipt
                if let action = message.action {
                    result = contacts.read(action, job: message.id)
                } else {
                    result = GuestReceipt(id: message.id, status: submit(message, ownAddress: ownAddress))
                }
                let receipt = try JSONEncoder().encode(result)
                // Retrying a receipt must never run Messages a second time.
                for _ in 0..<3 {
                    if let (_, code) = try? await post("receipt", data: receipt), [200,403,409].contains(code) { break }
                    try await Task.sleep(for: .seconds(1))
                }
            } catch { try await Task.sleep(for: .seconds(3)) }
        }
    }
}
