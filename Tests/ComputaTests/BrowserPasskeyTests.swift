import AuthenticationServices
import XCTest
@testable import Computa

final class BrowserPasskeyTests: XCTestCase {
    @MainActor
    func testChecksGrantBeforeTouchingBrowserCredentialManager() {
        func forbidden<T>(_ value: T) -> T {
            XCTFail("Unexpected access to a protected API")
            return value
        }
        XCTAssertEqual(BrowserPasskeys.status(entitled: false, authorization: forbidden(.authorized),
                                               configured: forbidden(true)), .missingEntitlement)
        XCTAssertEqual(BrowserPasskeys.status(entitled: true, authorization: .denied, configured: forbidden(true)), .denied)
        XCTAssertEqual(BrowserPasskeys.status(entitled: true, authorization: .notDetermined,
                                               configured: forbidden(true)), .needsPermission)
        XCTAssertEqual(BrowserPasskeys.status(entitled: true, authorization: .authorized, configured: false), .unconfigured)
        XCTAssertEqual(BrowserPasskeys.status(entitled: true, authorization: .authorized, configured: true), .ready)
    }

    @MainActor
    func testNoPromptWithoutSignedCapability() async throws {
        try XCTSkipIf(BrowserPasskeys.hasEntitlement, "Requires the standard unprovisioned test host")
        let access = await BrowserPasskeys.requestAccess()
        XCTAssertEqual(access, .missingEntitlement)
    }

    func testChatGPTAndGoogleRestartWithoutOAuthState() throws {
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/v3/signin/challenge/pk?state=private&continue=https://evil.example#secret"))
        let chat = try XCTUnwrap(URL(string: "https://chatgpt.com/auth/login?code=secret"))
        let openAI = try XCTUnwrap(URL(string: "https://auth.openai.com/log-in?state=private"))
        let other = try XCTUnwrap(URL(string: "https://other.example/login"))
        let googleOnly = PasskeySignIn.destination(for: google, chatGPTSetup: false, history: [])
        XCTAssertEqual(googleOnly?.startURL.absoluteString, "https://accounts.google.com/")
        for (current, setup, history) in [(google, false, [google, openAI]), (google, true, []),
                                          (google, false, [chat]), (chat, false, []), (openAI, false, [])] {
            let result = PasskeySignIn.destination(for: current, chatGPTSetup: setup, history: history)
            XCTAssertEqual(result?.startURL.absoluteString, "https://chatgpt.com/auth/login")
        }
        XCTAssertEqual(PasskeySignIn.destination(for: google, chatGPTSetup: false, history: [other, chat]), .google)
    }

    func testOpenAIVerificationRoutesAfterGoogleDoNotReplayChallenges() throws {
        for path in ["log-in/passkey", "mfa/challenge", "passkey-verification", "u/verify-passkey"] {
            let url = try XCTUnwrap(URL(string: "https://auth.openai.com/\(path)?state=private#fragment"))
            let result = PasskeySignIn.destination(for: url, chatGPTSetup: false, history: [])
            XCTAssertEqual(result?.startURL.absoluteString, "https://chatgpt.com/auth/login")
        }
    }

    func testNoHelpForLookalikesInsecurePagesOrOrdinaryBrowsing() throws {
        for address in ["https://accounts.google.com.evil.example/signin/challenge/pk", "http://accounts.google.com/challenge/pk",
                        "https://accounts.google.com:8443/challenge/pk", "https://user@accounts.google.com/challenge/pk",
                        "https://accounts.google.com/?next=/signin/challenge/pk", "https://chatgpt.com/c/abc",
                        "https://auth.openai.com/oauth/callback?code=secret", "https://accounts.google.com/signout"] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertNil(PasskeySignIn.destination(for: url, chatGPTSetup: true, history: []), address)
        }
    }

    func testLaunchServicesOnlyAcceptsWebAddressesWithoutUserInfo() throws {
        for address in ["https://example.com/a?b=c", "http://localhost:8080/"] {
            XCTAssertTrue(EmbeddedBrowserURLPolicy.acceptsExternalWebURL(try XCTUnwrap(URL(string: address))))
        }
        for address in ["javascript:alert(1)", "file:///tmp/example", "about:blank", "https://name:password@example.com",
                        "https://host:99999/", "custom://app/"] {
            XCTAssertFalse(EmbeddedBrowserURLPolicy.acceptsExternalWebURL(try XCTUnwrap(URL(string: address))))
        }
    }
}
