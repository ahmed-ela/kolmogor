import Foundation
import WebKit

/// Browser compatibility identity for the system WebKit used by every embedded tab.
/// Keep WebKit's platform/engine prefix and add only corroborated product tokens.
enum EmbeddedBrowserIdentity {
    // The Safari Web Inspector iPhone preset verified with the mobile Gmail inbox.
    // macOS WKWebpagePreferences.preferredContentMode alone leaves the desktop UA on the wire.
    static let mobileSiteUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.4 Mobile/15E148 Safari/604.1"

    struct Product: Equatable, Sendable {
        let identifier: String
        let version: String
        let build: String

        init(identifier: String, version: String, build: String) {
            self.identifier = identifier
            self.version = version
            self.build = build
        }

        init?(bundle: Bundle?) {
            guard let bundle, let identifier = bundle.bundleIdentifier,
                  let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
            self.init(identifier: identifier, version: version, build: build)
        }
    }

    @MainActor static let currentApplicationName: String = {
        // Use the installed system Safari, never whichever app Launch Services
        // happens to register as the user's browser. Both products must identify
        // the exact same engine build before adding Safari compatibility tokens.
        applicationName(safari: Product(bundle: Bundle(path: "/Applications/Safari.app")),
                        webKit: Product(bundle: Bundle(for: WKWebView.self)),
                        appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    }()

    // Include the measured engine build as well as every advertised product
    // token. An engine update can retain the same Safari marketing version.
    @MainActor static var currentCacheIdentity: String {
        currentApplicationName + "\nWebKit/" + (Product(bundle: Bundle(for: WKWebView.self))?.build ?? "unknown")
    }

    static func applicationName(safari: Product?, webKit: Product?, appVersion: String?) -> String {
        let app = appVersion.flatMap { validVersion($0) ? "Kolmogor/\($0)" : nil } ?? "Kolmogor"
        guard let safari, let webKit,
              safari.identifier == "com.apple.Safari", webKit.identifier == "com.apple.WebKit",
              validVersion(safari.version), validVersion(safari.build), validVersion(webKit.build),
              safari.build == webKit.build else { return app }
        // 605.1.15 is WebKit's frozen compatibility token, not its actual engine
        // version. WebKit's macOS UA keeps that token in its unmodified prefix:
        // https://github.com/WebKit/WebKit/blob/main/Source/WebCore/platform/mac/UserAgentMac.mm
        // The Version token comes from the installed, matching Safari release;
        // do not guess a newer release if Safari is missing or builds disagree.
        return "Version/\(safari.version) Safari/605.1.15 \(app)"
    }

    private static func validVersion(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 48 else { return false }
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        return components.count <= 6 && components.allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 8 && $0.utf8.allSatisfy { (48...57).contains($0) }
        }
    }
}

/// HTTP responses without `Vary: User-Agent` can retain HTML selected for the
/// previous browser identity. Migrate only this app-owned profile's HTTP caches
/// before admitting its first request. Cookies and all website storage survive.
@MainActor
final class EmbeddedBrowserCacheIdentity {
    typealias Removal = @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void
    static let cacheDataTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
    static func defaultsKey(profileID: UUID) -> String {
        "Computa.EmbeddedBrowser.HTTPCacheIdentity.v1." + profileID.uuidString.lowercased()
    }

    private let defaults: UserDefaults
    private let key: String
    private let identity: String
    private let remove: Removal
    private let changes = EmbeddedModelChangeChannel(ownerToken: UUID().uuidString)
    private var started = false
    private var closed = false
    private(set) var ready: Bool

    init(profileID: UUID, identity: String, defaults: UserDefaults, remove: @escaping Removal) {
        self.defaults = defaults
        self.key = Self.defaultsKey(profileID: profileID)
        self.identity = identity
        self.remove = remove
        ready = defaults.string(forKey: key) == identity
    }

    convenience init(profileID: UUID, store: WKWebsiteDataStore, defaults: UserDefaults) {
        self.init(profileID: profileID, identity: EmbeddedBrowserIdentity.currentCacheIdentity, defaults: defaults) { completion in
            store.removeData(ofTypes: Self.cacheDataTypes, modifiedSince: .distantPast, completionHandler: completion)
        }
    }

    func wait(until deadline: ContinuousClock.Instant) async -> Bool {
        guard !closed, !Task.isCancelled, ContinuousClock.now < deadline else { return false }
        if ready { return true }
        if !started {
            started = true
            remove { [weak self] in
                guard let self, !self.closed else { return }
                // A timeout/cancelled caller never marks completion. The real
                // native callback can release later, freshly requested work.
                self.defaults.set(self.identity, forKey: self.key)
                self.ready = true
                self.changes.signal()
            }
        }
        do {
            while !closed, !Task.isCancelled, !ready, ContinuousClock.now < deadline {
                let revision = try changes.currentRevision()
                _ = try await changes.wait(after: revision, until: deadline)
            }
        } catch { return false }
        return !closed && !Task.isCancelled && ready && ContinuousClock.now < deadline
    }

    func close() {
        closed = true
        changes.close()
    }
}

/// On the affected WebKit build, revalidating subresources in a running page
/// can leave the next web process with empty JS, CSS and images after a 304.
/// Keep the network cache in charge of validation. Retire the in-process
/// copies before subresources start and repair suspect disk entries as needed.
@MainActor
final class EmbeddedBrowserRevalidation: NSObject, WKScriptMessageHandler {
    private static let engine = EmbeddedBrowserIdentity.Product(bundle: Bundle(for: WKWebView.self))?.build
    private enum HostState { case checked, workerRevalidated }
    private var hosts: [String: HostState] = [:]
    private static let affectedBuild = "22625.1.22.11.4"

    private static let world = WKContentWorld.world(name: "Kolmogor.CacheValidation")
    private static let handler = "revalidateScriptCache"

    func install(on controller: WKUserContentController) {
        guard Self.engine == Self.affectedBuild else { return }
        controller.add(self, contentWorld: Self.world, name: Self.handler)
    }

    func uninstall(from controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: Self.handler, contentWorld: Self.world)
    }

    // A worker can revalidate more than once during a single document's lifetime.
    // On this build even a successful 304 can leave an empty script on disk.
    // Signal once, from an isolated world, without relaying any resource URLs.
    func observeScripts(in view: WKWebView) {
        view.evaluateJavaScript(#"""
            (() => {
                const observer = new PerformanceObserver(list => {
                    for (const resource of list.getEntries()) {
                        // This WebKit reports dedicated worker requests as "other".
                        if (resource.initiatorType !== "other" && resource.initiatorType !== "worker") continue;
                        if (resource.transferSize <= 0 || resource.decodedBodySize !== 0) continue;
                        const url = new URL(resource.name);
                        if (url.origin !== location.origin || !/\.[cm]?js$/i.test(url.pathname)) continue;
                        observer.disconnect();
                        window.webkit.messageHandlers.\#(Self.handler).postMessage(true);
                        break;
                    }
                });
                observer.observe({type: "resource", buffered: true});
            })()
            """#, in: nil, in: Self.world, completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.body is Bool, message.frameInfo.isMainFrame,
              let host = message.frameInfo.request.url?.host?.lowercased(),
              message.webView?.url?.host?.lowercased() == host else { return }
        if hosts[host] != nil { hosts[host] = .workerRevalidated }
    }

    static func applies(to response: HTTPURLResponse, engineBuild: String? = engine) -> Bool {
        guard engineBuild == affectedBuild,
              response.statusCode == 200, response.mimeType == "text/html",
              response.value(forHTTPHeaderField: "ETag") != nil || response.value(forHTTPHeaderField: "Last-Modified") != nil,
              let control = response.value(forHTTPHeaderField: "Cache-Control") else { return false }
        let directives = Set(control.lowercased().split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        })
        guard directives.isDisjoint(with: ["immutable", "no-store"]) else { return false }
        return directives.contains("no-cache") || directives.contains { directive in
            let pair = directive.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return pair.count == 2 && pair[0] == "max-age" && (pair[1] == "0" || pair[1] == "\"0\"")
        }
    }

    func prepare(_ site: BrowserSiteDocument, in store: WKWebsiteDataStore) async {
        guard !Task.isCancelled else { return }
        let retry = hosts[site.host] == .workerRevalidated
        let repair = hosts[site.host] != .checked
        let deadline = ContinuousClock.now + .milliseconds(retry ? 1600 : 1000)
        let types = repair ? EmbeddedBrowserCacheIdentity.cacheDataTypes : [WKWebsiteDataTypeMemoryCache]
        // WebKit callbacks have no cancellation API. Bound the policy wait and
        // never start a removal after stop, replacement, teardown or timeout.
        let done = EmbeddedModelChangeChannel(ownerToken: site.tabID.uuidString)
        guard let revision = try? done.currentRevision() else { return }
        let work = Task { @MainActor in
            defer { done.signal() }
            var records = await store.dataRecords(ofTypes: types).filter { site.includesDataGroup($0.displayName) }
            // The network process batches disk writes. A memory-only record can
            // precede its disk entry by about a second on a rapid tab change.
            var delay = 50
            while retry, !records.contains(where: { $0.dataTypes.contains(WKWebsiteDataTypeDiskCache) }),
                  !Task.isCancelled, ContinuousClock.now + .milliseconds(100) < deadline {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
                delay = min(200, delay * 2)
                records = await store.dataRecords(ofTypes: types).filter { site.includesDataGroup($0.displayName) }
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
            if !records.isEmpty { await store.removeData(ofTypes: types, for: records) }
            if repair, !Task.isCancelled {
                if retry, !records.contains(where: { $0.dataTypes.contains(WKWebsiteDataTypeDiskCache) }) { return }
                if hosts.count >= 512 { hosts.removeAll() }
                hosts[site.host] = .checked
            }
        }
        await withTaskCancellationHandler {
            defer { work.cancel() }
            _ = try? await done.wait(after: revision, until: deadline)
        } onCancel: {
            work.cancel()
        }
    }
}
