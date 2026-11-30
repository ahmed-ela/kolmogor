import XCTest
import WebKit
import LocalAuthentication
@testable import Kolmogor

// Physical-device qualification only. A paired workstation supplies a fresh
// challenge for a network-isolated demo account. The production signing code
// runs, while the fixture substitutes an in-memory transport for the workspace.
final class SavedLoginDeviceFixtureTests: XCTestCase {
    @MainActor func testPairedDeviceApprovesDisposableChromeFixture() async throws {
        let dir = FileManager.default.temporaryDirectory
        let signal = dir.appendingPathComponent("saved-login-qualification-ready")
        let input = dir.appendingPathComponent("saved-login-qualification-offer")
        let output = dir.appendingPathComponent("saved-login-qualification-result")
        guard let enabled = try? Data(contentsOf: dir.appendingPathComponent("saved-login-qualification-opt-in")),
              enabled == Data("isolated-dummy-login".utf8) else { throw XCTSkip("Requires opt-in and a paired, isolated Chrome fixture.") }
        defer {
            for file in [signal,input,dir.appendingPathComponent("saved-login-qualification-opt-in")] {try? FileManager.default.removeItem(at:file)}
        }
        try Data("waiting".utf8).write(to:signal, options:.atomic)
        let deadline = Date().addingTimeInterval(90)
        while !FileManager.default.fileExists(atPath:input.path),Date()<deadline {
            try await Task.sleep(for:.milliseconds(200))
        }
        let offer = try JSONDecoder().decode([String:String].self,from:Data(contentsOf:input))
        let payload = try XCTUnwrap(Data(base64Encoded:try XCTUnwrap(offer["payload"])))
        let challenge = try JSONDecoder().decode(ChromeLoginChallenge.self, from:payload)
        guard challenge.account=="demo@example.invalid",challenge.workspace=="physical-phone-fixture" else { XCTFail("This test accepts only the disposable account");return }
        let id="00000000-0000-4000-8000-000000000001"
        let route="/api/chats/\(id)/turns/\(id)/actions/\(id)/sign-in/saved-login/"
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web=WKWebView(frame:.zero,configuration:config)
        let html="<meta http-equiv='Content-Security-Policy' content=\"default-src 'none'; connect-src 'none'\"><dialog id='chat-sign-in' open><a id='chat-provider-handoff' href='\(route)review'>Approve with Face ID</a></dialog>"
        web.loadHTMLString(html, baseURL:WorkspaceSignIn.origin)
        for _ in 0..<90 {
            if let ready = try? await web.evaluateJavaScript("document.getElementById('chat-sign-in')?.open"), ready as? Bool == true {break}
            try await Task.sleep(for:.milliseconds(100))
        }
        _ = try await web.callAsyncJavaScript("""
            if (location.origin!=='https://accounts.kolmogor.com') throw Error();
            globalThis.fetch = async (url, options) => {
                if (url === base+'prepare') return {ok:true,json:()=>offer};
                if (url === base+'confirm') {
                    globalThis.fixtureReceipt=Object.fromEntries(options.body);
                    return {ok:true,json:()=>({submitted:true})};
                }
                throw Error();
            };
            return true;
            """,arguments:["offer":offer,"base":route],in:nil,contentWorld:.defaultClient)
        try await ChromeLoginApproval.perform(in:web,path:route,context:LAContext())
        let value=try await web.callAsyncJavaScript("return globalThis.fixtureReceipt",arguments:[:],in:nil,contentWorld:.defaultClient)
        let receipt=try XCTUnwrap(value as? [String:String])
        try JSONEncoder().encode(receipt).write(to:output,options:[.atomic,.completeFileProtection])
    }
}
