import Foundation

enum KimiCLIQuota {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static func read(_ slug: String?, directory: URL?) async throws -> [CLIQuotaReader.Bucket] {
        // The publisher generates an in-memory server token and an ephemeral loopback port.
        try await CLIQuotaCommand.withOutput("kimi", ["web", "--port", "0", "--json"], firstLine: true, accountDirectory: directory) { line in
            let ready = try CLIQuotaReader.object(line)
            guard let origin = ready["origin"] as? String, let url = URLComponents(string: origin), url.scheme == "http",
                  url.host == "127.0.0.1", let port = url.port, (1...65535).contains(port), origin == "http://127.0.0.1:\(port)",
                  let token = ready["token"] as? String, !token.isEmpty, token.utf8.count <= 256,
                  token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw CLIQuotaReader.Failure.unavailable }
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.connectionProxyDictionary = [:]
            config.timeoutIntervalForResource = 8
            let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            func get(_ path: String) async throws -> CLIQuotaReader.Object {
                var request = URLRequest(url: URL(string: origin + "/api/v1/" + path)!)
                request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.expectedContentLength <= 1024 * 1024
                else { throw CLIQuotaReader.Failure.unavailable }
                var body = Data()
                for try await byte in bytes {
                    guard body.count < 1024 * 1024 else { throw CLIQuotaReader.Failure.unavailable }
                    body.append(byte)
                }
                guard let data = try CLIQuotaReader.object(body)["data"] as? CLIQuotaReader.Object else { throw CLIQuotaReader.Failure.unavailable }
                return data
            }
            let catalog = try await get("models")
            guard matches(catalog, slug: slug) else { return [] }
            return try await buckets(get("oauth/usage?provider=managed%3Akimi-code"))
        }
    }

    static func matches(_ catalog: CLIQuotaReader.Object, slug: String?) -> Bool {
        guard let items = catalog["items"] as? [CLIQuotaReader.Object] else { return false }
        let rows = slug == nil || slug == "default" ? items : items.filter { $0["model"] as? String == slug }
        return !rows.isEmpty && rows.allSatisfy { $0["provider"] as? String == "managed:kimi-code" }
    }

    static func buckets(_ data: CLIQuotaReader.Object) -> [CLIQuotaReader.Bucket] {
        guard data["kind"] as? String == "ok", let quota = data["quota"] as? CLIQuotaReader.Object,
              let usages = quota["usages"] as? CLIQuotaReader.Object else { return [] }
        func read(_ key: String, _ minutes: Int?) -> CLIQuotaReader.Window? {
            guard let row = usages[key] as? CLIQuotaReader.Object, let ratio = CLIQuotaReader.number(row["usedRatio"]),
                  (0...1).contains(ratio) else { return nil }
            return CLIQuotaReader.window(100 * ratio, minutes: minutes, reset: row["resetAt"])
        }
        // monthCode is part of monthTotal; it is not a second independent limit.
        return [CLIQuotaReader.bucket("plan", "Kimi Code plan", read("limit5h", 300), read("limit7d", 10080)),
                CLIQuotaReader.bucket("month", "Monthly limit", read("monthTotal", nil))].compactMap { $0 }
    }
}
