import AppKit
import WebKit
import XCTest
@testable import Computa

@MainActor
final class PhonePasskeyTests: XCTestCase {
    private final class Fixture: NSObject, WKScriptMessageHandlerWithReply {
        var requests: [PhonePasskey.Message] = []
        var helper: URL?
        var active: PhonePasskeyRequest?
        var approvals = 0
        var pending: PhonePasskey.Reply?
        var suspendNext = false
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            let site = message.frameInfo.securityOrigin
            guard let origin = PhonePasskey.origin(url: message.webView?.url, mainFrame: message.frameInfo.isMainFrame,
                                                    scheme: site.protocol, host: site.host, port: site.port),
                  let parsed = PhonePasskey.Message(body: message.body, origin: origin) else {
                replyHandler(["name":"SecurityError"],nil)
                return
            }
            requests.append(parsed)
            if parsed.operation == "abort" {
                pending?(["name":"AbortError"],nil)
                pending = nil
                replyHandler([:],nil)
                return
            }
            if suspendNext { suspendNext = false; pending = replyHandler; return }
            if let helper {
                let request = PhonePasskeyRequest(message:parsed,origin:origin,current:{true},
                    clear:{ [weak self] in self?.active = nil },reply:replyHandler)
                active = request
                request.start(parsed,helper:helper)
                Task { [weak self, weak request] in
                    for _ in 0..<300 {
                        guard let request else { return }
                        if case .ready = request.phase {
                            self?.approvals += 1
                            request.approve()
                            return
                        }
                        try? await Task.sleep(for:.milliseconds(10))
                    }
                    request?.cancel()
                }
                return
            }
            var response: [String: Any] = ["clientDataJSON":"AQ", "authenticatorData":"Aw"]
            if parsed.operation == "create" {
                response["attestationObject"] = "CA"
                response["publicKeyAlgorithm"] = -7
                response["publicKey"] = "Aw"
                response["transports"] = ["hybrid"]
            } else {
                response["signature"] = "BQ"
                response["userHandle"] = "Bw"
            }
            replyHandler(["credential":["type":"public-key","id":"AQI","rawId":"AQI",
                                        "clientExtensionResults":[:],"response":response,
                                        "authenticatorAttachment":"cross-platform"]],nil)
        }
    }

    func testPolicyAndPromptLimits() throws {
        let url = try XCTUnwrap(URL(string: "https://example.net"))
        func policy(_ headers: [String:String]) throws -> PhonePasskey.Policy {
            PhonePasskey.Policy(response: try XCTUnwrap(HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:headers)))
        }
        XCTAssertTrue(try policy([:]).allows("create"))
        let restricted = try policy(["Permissions-Policy":"camera=(), publickey-credentials-get = (), publickey-credentials-create=(self)"])
        XCTAssertFalse(restricted.allows("get"))
        XCTAssertTrue(restricted.allows("create"))
        XCTAssertFalse(try policy(["Feature-Policy":"publickey-credentials-create 'none'"]).allows("create"))
        let now = ContinuousClock.now
        var quota = PhonePasskey.Quota()
        for _ in 0..<6 { XCTAssertTrue(quota.admit(now:now)) }
        XCTAssertFalse(quota.admit(now:now))
        XCTAssertTrue(quota.admit(now:now.advanced(by:.seconds(15))))
    }

    func testOriginRequiresTheSameHTTPSMainFrameAndPort() throws {
        let url = URL(string: "https://accounts.example.org:8443/login")
        func accepted(_ host: String, _ port: Int, _ main: Bool = true) -> String? {
            PhonePasskey.origin(url: url, mainFrame: main, scheme: "https", host: host, port: port)
        }
        XCTAssertEqual(accepted("accounts.example.org",8443),"https://accounts.example.org:8443")
        XCTAssertNil(accepted("accounts.example.org",0))
        XCTAssertNil(accepted("example.org",8443))
        XCTAssertNil(accepted("accounts.example.org",8443,false))
        XCTAssertNil(PhonePasskey.origin(url: URL(string:"http://example.org"),mainFrame:true,scheme:"http",host:"example.org",port:0))
        XCTAssertNil(PhonePasskey.origin(url: URL(string:"https://user@example.org"),mainFrame:true,scheme:"https",host:"example.org",port:0))
        XCTAssertNil(PhonePasskey.Message(body: #"{"id":"91466726-1B62-4437-AE66-4A9DBE778A25","operation":"get","origin":"https://example.net","publicKey":{}}"#, origin:"https://example.org"))
        XCTAssertNil(PhonePasskeyRequest.qr("https://example.org"))
        XCTAssertNotNil(PhonePasskeyRequest.qr("FIDO:/" + String(repeating:"8",count:180)))
    }

    func testCancellationIsSingleUseAndStaleResultsNeverReturn() throws {
        let origin = "https://example.org"
        let input = #"{"id":"91466726-1B62-4437-AE66-4A9DBE778A25","operation":"get","publicKey":{}}"#
        let message = try XCTUnwrap(PhonePasskey.Message(body:input,origin:origin))
        final class Record { var current = true, cleared = 0, answers: [String] = [] }
        let record = Record()
        let request = PhonePasskeyRequest(message:message,origin:origin,current:{record.current},clear:{record.cleared += 1}) { body, _ in
            record.answers.append((body as? [String:String])?["name"] ?? "credential")
        }
        request.receive(Data(#"{"kind":"ready","rp":"example.org","create":false}"#.utf8))
        XCTAssertEqual(request.relyingParty,"example.org")
        record.current = false
        request.receive(Data(#"{"kind":"result","credential":{}}"#.utf8))
        request.cancel()
        XCTAssertEqual(record.answers,["NotAllowedError"])
        XCTAssertEqual(record.cleared,1)
    }

    private func page(_ session: EmbeddedBrowserSession, host: String, fixture: Fixture? = nil) async throws -> WKWebView {
        let id = try session.createTab()
        let view = try XCTUnwrap(session.webView(for:id))
        if let fixture { PhonePasskey.install(on:view.configuration.userContentController, handler:fixture) }
        view.loadHTMLString("<!doctype html><body><main id='ready'>Passkey fixture</main></body>",
                            baseURL: URL(string:"https://" + host + "/"))
        for _ in 0..<200 {
            if !view.isLoading, view.url?.host == host { return view }
            try await Task.sleep(for:.milliseconds(15))
        }
        throw URLError(.timedOut)
    }

    func testRegularTabsOnTwoSitesKeepTheirOwnSessions() async throws {
        let profile = UUID()
        let session = EmbeddedBrowserSession(profileID: profile, defaults: isolatedTestPreferences())
        let separate = EmbeddedBrowserSession(persistent:false, defaults: isolatedTestPreferences())
        defer { session.shutdown(); separate.shutdown() }
        addTeardownBlock { @MainActor in try? await WKWebsiteDataStore.remove(forIdentifier:profile) }
        for host in ["login.example.org","account.example.net"] {
            let fixture = Fixture()
            let view = try await page(session,host:host,fixture:fixture)
            let answer = try await view.callAsyncJavaScript(#"""
            const challenge = new Uint8Array(18).fill(1).subarray(1,17);
            const registration = await navigator.credentials.create({publicKey:{
              rp:{id:location.hostname,name:'Demo'},user:{id:new Uint8Array([1]),name:'test',displayName:'Test'},
              pubKeyCredParams:[{alg:-7,type:'public-key'}],challenge}});
            const got = await navigator.credentials.get({publicKey:{challenge, rpId:location.hostname,
              allowCredentials:[{type:'public-key',id:registration.rawId}]}});
            if (!(registration instanceof PublicKeyCredential && got instanceof PublicKeyCredential &&
              registration.response instanceof AuthenticatorAttestationResponse &&
              registration.response.getTransports()[0] === 'hybrid' &&
              registration.response.getPublicKeyAlgorithm() === -7 &&
              got.response instanceof AuthenticatorAssertionResponse &&
              got.toJSON().response.signature === 'BQ' && new Uint8Array(got.response.userHandle)[0] === 7)) return false;
            document.cookie = 'fixture=' + location.hostname + '; Secure; SameSite=Strict; Path=/';
            return true;
            """#, arguments:[:],in:nil,contentWorld:.page)
            XCTAssertEqual(answer as? Bool,true)
            XCTAssertEqual(fixture.requests.map(\.operation),["create","get"])
            let payload = try XCTUnwrap(fixture.requests.last?.payload)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with:payload) as? [String:Any])
            XCTAssertEqual(body["origin"] as? String, "https://" + host)
            XCTAssertEqual((body["publicKey"] as? [String:Any])?["challenge"] as? String,"AQEBAQEBAQEBAQEBAQEBAQ")
            let fresh = try await page(session,host:host)
            let cookie = try await fresh.evaluateJavaScript("document.cookie")
            XCTAssertEqual(cookie as? String,"fixture=" + host)
            let other = try await page(separate,host:host)
            let isolated = try await other.evaluateJavaScript("document.cookie === '' && !window.webkit?.messageHandlers?.kolmogorPhonePasskey")
            XCTAssertEqual(isolated as? Bool,true)
        }
    }

    func testAbortAndNonPasskeyRequests() async throws {
        let session = EmbeddedBrowserSession(persistent:false,defaults:isolatedTestPreferences())
        defer { session.shutdown() }
        let fixture = Fixture()
        fixture.suspendNext = true
        let view = try await page(session,host:"example.org",fixture:fixture)
        let result = try await view.callAsyncJavaScript(#"""
        const ac = new AbortController();
        const p = navigator.credentials.get({signal:ac.signal,publicKey:{challenge:new Uint8Array(32)}});
        ac.abort();
        let error;
        try { await p } catch (e) { error = e.name }
        try { await navigator.credentials.get({password:true, mediation:"silent"}) } catch (_) {}
        return error;
        """#, arguments:[:],in:nil,contentWorld:.page)
        XCTAssertEqual(result as? String,"AbortError")
        XCTAssertEqual(fixture.requests.map(\.operation),["get","abort"])
        XCTAssertEqual(fixture.requests.first?.id,fixture.requests.last?.id)
    }
    func testWebKitThroughOfflinePhoneWithSignatureVerification() async throws {
        guard let path = ProcessInfo.processInfo.environment["KOLMOGOR_TEST_OFFLINE_PHONE"] else {
            throw XCTSkip("Supply the Cargo offline example for full transport verification")
        }
        let helper = URL(fileURLWithPath: path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath:path))
        let profile = UUID()
        let session = EmbeddedBrowserSession(profileID:profile, defaults:isolatedTestPreferences())
        defer { session.shutdown() }
        addTeardownBlock { @MainActor in try? await WKWebsiteDataStore.remove(forIdentifier:profile) }
        for host in ["login.example.org","account.example.net"] {
            let fixture = Fixture()
            fixture.helper = helper
            let view = try await page(session,host:host,fixture:fixture)
            let result = try await view.callAsyncJavaScript(#"""
            const random = () => crypto.getRandomValues(new Uint8Array(32));
            const client = r => JSON.parse(new TextDecoder().decode(r.response.clientDataJSON));
            const challenge = random();
            const registered = await navigator.credentials.create({publicKey:{
                challenge:random(),rp:{name:"Site",id:location.hostname},
                user:{id:new Uint8Array([1,2,3]),name:"sample",displayName:"Sample"},
                pubKeyCredParams:[{alg:-7,type:"public-key"}],extensions:{credProps:true}}});
            const loggedIn = await navigator.credentials.get({publicKey:{
                challenge,rpId:location.hostname,allowCredentials:[{id:registered.rawId,type:"public-key"}]}});
            if (registered.id !== loggedIn.id || !registered.getClientExtensionResults().credProps.rk
              || client(registered).origin !== location.origin || client(loggedIn).origin !== location.origin
              || client(loggedIn).challenge !== btoa(String.fromCharCode(...challenge)).replace(/\+/g,"-").replace(/\//g,"_").replace(/=+$/,""))
                return "origin or credential mismatch";
            const key = await crypto.subtle.importKey('spki', registered.response.getPublicKey(),
              {name:'ECDSA',namedCurve:'P-256'},false,['verify']);
            const r = loggedIn.response;
            const digest = new Uint8Array(await crypto.subtle.digest('SHA-256',r.clientDataJSON));
            const signed = new Uint8Array([...new Uint8Array(r.authenticatorData),...digest]);
            const sig = new Uint8Array(r.signature);
            const raw = new Uint8Array(64);
            let offset = 2;
            for (const end of [32,64]) {
              if (sig[offset++] !== 2) return 'invalid signature format';
              const len = sig[offset++];
              raw.set(sig.slice(offset+Math.max(len-32,0),offset+len),end-Math.min(32,len));
              offset += len;
            }
            const verify = () => crypto.subtle.verify({name:'ECDSA',hash:'SHA-256'},key,raw,signed);
            if (!await verify()) return "bad signature";
            signed[45] ^= 1;
            if (await verify()) return "accepted tampering";
            document.cookie = 'validated=' + location.hostname + '; Secure; SameSite=Strict; Path=/';
            return "verified";
            """#,arguments:[:],in:nil,contentWorld:.page)
            XCTAssertEqual(result as? String,"verified")
            XCTAssertEqual(fixture.approvals,2)
            let fresh = try await page(session,host:host)
            let cookie = try await fresh.evaluateJavaScript("document.cookie")
            XCTAssertEqual(cookie as? String,"validated=" + host)
        }
    }
}
