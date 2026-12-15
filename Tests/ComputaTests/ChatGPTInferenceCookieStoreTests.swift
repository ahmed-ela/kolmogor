import Foundation
import WebKit
import XCTest
@testable import Computa

@MainActor
final class ChatGPTInferenceCookieStoreTests: XCTestCase {
    private let conversation = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

    private func cookie(_ name: String = "session_fixture", domain: String = "chatgpt.com", path: String = "/",
                        value: String = "PRIVATE_SYNTHETIC_VALUE", expiry: Date? = nil, partition: String? = nil) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path,
            .secure: "TRUE", .init(rawValue: "HttpOnly"): "TRUE"]
        if let expiry { properties[.expires] = expiry }
        if let partition { properties[.init(rawValue: "StoragePartition")] = partition }
        return try XCTUnwrap(HTTPCookie(properties: properties))
    }

    func testPolicyExcludesPairedAndUnpairedCanonicalRootConversationFamiliesOnly() throws {
        let cookies = try [cookie(), cookie("conv_key_" + conversation), cookie("history_off_" + conversation, value: "0"),
            cookie("conv_key_bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"), cookie("conv_key_not-a-uuid"),
            cookie("conv_key_" + conversation.uppercased()), cookie("conv_key_" + conversation, path: "/auth"),
            cookie("history_off_" + conversation, domain: "auth.chatgpt.com")]
        let selected = try ChatGPTInferenceCookieSeed.select(cookies, now: Date())
        XCTAssertEqual(selected.eligibleCookieCount, 8)
        XCTAssertEqual(selected.excludedConversationCookieCount, 3)
        XCTAssertEqual(selected.cookies.count, 5)
        XCTAssertTrue(zip(selected.cookies, [cookies[0], cookies[4], cookies[5], cookies[6], cookies[7]]).allSatisfy { $0 === $1 })
    }

    func testPolicyUsesOnlyStrictChatGPTDomainsAndKeepsCookieAttributesAndPaths() throws {
        let cookies = try [cookie(domain: ".chatgpt.com", path: "/auth"), cookie(domain: "auth.chatgpt.com"),
            cookie(domain: ".other.chatgpt.com"), cookie(domain: "google.com"), cookie(domain: "openai.com"),
            cookie(domain: "chatgpt.com.evil.test"), cookie(domain: "evilchatgpt.com")]
        let selection = try ChatGPTInferenceCookieSeed.select(cookies, now: Date())
        XCTAssertEqual(selection.cookies.count, 3)
        for (actual, expected) in zip(selection.cookies, cookies.prefix(3)) {
            XCTAssertTrue(actual === expected)
            XCTAssertEqual(actual.properties as NSDictionary?, expected.properties as NSDictionary?)
        }
    }

    func testPolicySkipsExpiredCookiesAndRejectsDuplicateOrOverBoundSources() throws {
        let now = Date()
        XCTAssertTrue(try ChatGPTInferenceCookieSeed.select([cookie(expiry: now.addingTimeInterval(-1))], now: now).cookies.isEmpty)
        let one = try cookie()
        XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select([one, one], now: now))
        XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select(Array(repeating: one, count: 4_097), now: now))
        let tooMany = try (0..<513).map { try cookie("fixture_\($0)") }
        XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select(tooMany, now: now))
        XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select([], now: Date(timeIntervalSince1970: .nan)))
    }

    func testForeignDuplicateIdentitiesCannotBlockOrEnterVerifiedChatGPTSeed() async throws {
        for domain in ["example.invalid", "chatgpt.com.evil.invalid", "evilchatgpt.com", "google.com"] {
            let auth = try cookie(), foreign = try cookie("PRIVATE_FOREIGN", domain: domain)
            let changedForeign = try cookie("PRIVATE_FOREIGN", domain: domain, value: "DIFFERENT_PRIVATE_VALUE")
            let source = CookieSeedStore([foreign, changedForeign, foreign, auth]), destination = CookieSeedStore()
            let selection = try ChatGPTInferenceCookieSeed.select(source.cookies, now: Date())
            XCTAssertEqual(selection.ignoredOutOfScopeDuplicateCount, 2)
            XCTAssertEqual(selection.eligibleCookieCount, 1); XCTAssertEqual(selection.cookies.count, 1)
            XCTAssertTrue(selection.cookies[0] === auth)
            let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
            try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {})
            XCTAssertNil(seed.failureDiagnostic); XCTAssertNotNil(seed.verifiedSummary)
            XCTAssertEqual(destination.sets.count, 1); XCTAssertTrue(destination.sets[0] === auth)
            XCTAssertEqual(destination.cookies.count, 1); XCTAssertTrue(destination.cookies[0] === auth)
            XCTAssertTrue(source.sets.isEmpty); XCTAssertEqual(source.cookies.count, 4)
        }
    }

    func testExpiredChatGPTDuplicatesNeverEnterTheVerifiedSeed() async throws {
        let now = Date()
        for domain in ["chatgpt.com", ".chatgpt.com", "auth.chatgpt.com"] {
            let active = try cookie(domain: domain, value: "LIVE_VALUE", expiry: now.addingTimeInterval(3_600))
            let expired = try cookie(domain: domain, value: "EXPIRED_VALUE", expiry: now.addingTimeInterval(-60))
            for original in [[expired, active], [active, expired], [expired, expired]] {
                let expected = original.contains { $0 === active } ? [active] : []
                let selection = try ChatGPTInferenceCookieSeed.select(original, now: now)
                XCTAssertEqual(selection.ignoredExpiredDuplicateCount, 1)
                XCTAssertEqual(selection.cookies.count, expected.count)
                XCTAssertTrue(zip(selection.cookies, expected).allSatisfy { $0 === $1 })

                let source = CookieSeedStore(original), destination = CookieSeedStore()
                let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
                try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {})
                XCTAssertNotNil(seed.verifiedSummary)
                XCTAssertEqual(destination.sets.count, expected.count)
                XCTAssertTrue(zip(destination.sets, expected).allSatisfy { $0 === $1 })
                XCTAssertTrue(source.sets.isEmpty)
                XCTAssertTrue(zip(source.cookies, original).allSatisfy { $0 === $1 })
            }
        }
    }

    func testTwoLiveChatGPTRowsStillRejectRegardlessOfExpiredDuplicateOrder() throws {
        let now = Date()
        for domain in ["chatgpt.com", ".chatgpt.com", "auth.chatgpt.com"] {
            let first = try cookie(domain: domain, value: "FIRST_VALUE", expiry: now.addingTimeInterval(3_600))
            let second = try cookie(domain: domain, value: "SECOND_VALUE", expiry: now.addingTimeInterval(7_200))
            let expired = try cookie(domain: domain, value: "EXPIRED_VALUE", expiry: now.addingTimeInterval(-60))
            for cookies in [[first, second], [expired, first, second], [first, expired, second], [first, second, expired]] {
                var diagnostic: ChatGPTInferenceCookieSeed.FailureDiagnostic?
                XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select(cookies, now: now, onFailure: { diagnostic = $0 })) {
                    XCTAssertEqual($0 as? ChatGPTInferenceCookieSeed.Failure, .invalidSource)
                }
                XCTAssertEqual(diagnostic?.reason, .duplicateIdentity)
                XCTAssertEqual(diagnostic?.attributeMismatchMask, 136)
            }
        }
    }

    func testExcludedCanonicalConversationDuplicatesNeverEnterVerifiedSeedOrMutateSource() async throws {
        let now = Date()
        for domain in ["chatgpt.com", ".chatgpt.com"] {
            for prefix in ["conv_key_", "history_off_"] {
                let auth = try cookie(), first = try cookie(prefix + conversation, domain: domain, value: "FIRST_PRIVATE_VALUE")
                let changed = try cookie(prefix + conversation, domain: domain, value: "OTHER_PRIVATE_VALUE")
                let expired = try cookie(prefix + conversation, domain: domain, expiry: now.addingTimeInterval(-10))
                for duplicates in [[first, first], [first, changed], [expired, first], [first, expired], [expired, expired]] {
                    let original = duplicates + [auth], source = CookieSeedStore(original), destination = CookieSeedStore()
                    let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
                    try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {})
                    XCTAssertNil(seed.failureDiagnostic); XCTAssertNotNil(seed.verifiedSummary)
                    XCTAssertEqual(destination.sets.count, 1); XCTAssertTrue(destination.sets[0] === auth)
                    XCTAssertEqual(destination.cookies.count, 1); XCTAssertTrue(destination.cookies[0] === auth)
                    XCTAssertTrue(source.sets.isEmpty); XCTAssertEqual(source.cookies.count, original.count)
                    XCTAssertTrue(zip(source.cookies, original).allSatisfy { $0 === $1 })
                }
            }
        }
    }

    func testExcludedConversationDuplicateCountIsSeparateAndDoesNotSelectARepresentative() throws {
        let now = Date(), auth = try cookie(), foreign = try cookie(domain: "example.invalid")
        let excluded = try cookie("conv_key_" + conversation)
        let changed = try cookie("conv_key_" + conversation, value: "DIFFERENT_PRIVATE_VALUE")
        let expired = try cookie("conv_key_" + conversation, expiry: now.addingTimeInterval(-1))
        let selection = try ChatGPTInferenceCookieSeed.select([foreign, foreign, excluded, changed, expired, auth], now: now)
        XCTAssertEqual(selection.ignoredOutOfScopeDuplicateCount, 1)
        XCTAssertEqual(selection.ignoredExcludedConversationDuplicateCount, 2)
        XCTAssertEqual(selection.eligibleCookieCount, 3)
        XCTAssertEqual(selection.excludedConversationCookieCount, 2)
        XCTAssertEqual(selection.cookies.count, 1); XCTAssertTrue(selection.cookies[0] === auth)
    }

    func testConversationLikeDuplicateVariantsStillRejectBeforeDestinationAccess() async throws {
        let variants = try [cookie("conv_key_not-a-uuid"), cookie("history_off_" + conversation.uppercased()),
            cookie("Conv_key_" + conversation), cookie("history_off_" + conversation + "x"),
            cookie("conv_key_" + conversation, path: "/auth"), cookie("history_off_" + conversation, path: "//"),
            cookie("conv_key_" + conversation, domain: "auth.chatgpt.com"),
            cookie("history_off_" + conversation, domain: ".auth.chatgpt.com")]
        for value in variants {
            let source = CookieSeedStore([value, value]), destination = CookieSeedStore()
            let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
            do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected rejection") }
            catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .invalidSource) }
            XCTAssertEqual(seed.failureDiagnostic?.reason, .duplicateIdentity)
            XCTAssertEqual(destination.reads, 0); XCTAssertTrue(destination.sets.isEmpty); XCTAssertTrue(source.sets.isEmpty)
        }
    }

    func testExcludedConversationDuplicatesKeepFieldExpiryAndTotalBounds() throws {
        let original = try cookie("conv_key_" + conversation)
        func changed(_ edit: (DiagnosticCookie) -> Void) throws -> HTTPCookie {
            let value = try XCTUnwrap(DiagnosticCookie(properties: original.properties!)); edit(value); return value
        }
        let huge = try changed { $0.replacementValue = String(repeating: "x", count: 65_537) }
        let large = try changed { $0.replacementValue = String(repeating: "x", count: 65_536) }
        let cases: [([HTTPCookie], ChatGPTInferenceCookieSeed.FailureDiagnostic.Reason)] = [
            ([original, try changed { $0.missingProperties = true }], .invalidFields),
            ([original, try changed { $0.replacementExpiry = Date(timeIntervalSince1970: .infinity) }], .nonfiniteExpiry),
            ([original, huge], .fieldBytes), (Array(repeating: large, count: 17), .totalBytes),
            (Array(repeating: original, count: 4_097), .sourceCount),
        ]
        for (cookies, reason) in cases {
            var diagnostic: ChatGPTInferenceCookieSeed.FailureDiagnostic?
            XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select(cookies, now: Date(), onFailure: { diagnostic = $0 }))
            XCTAssertEqual(diagnostic?.reason, reason)
        }
    }

    func testExcludedDuplicatesDoNotMaskLaterAuthAmbiguityOrDestinationVerification() async throws {
        let excluded = try cookie("history_off_" + conversation), auth = try cookie()
        let ambiguous = ChatGPTInferenceCookieSeed(source: CookieSeedStore([excluded, excluded, auth, auth]), destination: CookieSeedStore())
        do { try await ambiguous.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .invalidSource) }
        XCTAssertEqual(ambiguous.failureDiagnostic?.reason, .duplicateIdentity)
        let source = CookieSeedStore([excluded, excluded, auth]), destination = CookieSeedStore()
        destination.dropWrites = true
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected readback rejection") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .verificationFailed) }
        XCTAssertNil(seed.verifiedSummary); XCTAssertEqual(seed.failureDiagnostic?.reason, .verificationCount)
        XCTAssertEqual(destination.sets.count, 1); XCTAssertTrue(destination.sets[0] === auth); XCTAssertTrue(source.sets.isEmpty)
    }

    func testForeignDuplicatesDoNotRelaxGlobalBoundsOrInvalidChatGPTCandidateChecks() throws {
        let foreign = try cookie("PRIVATE_FOREIGN", domain: "example.invalid")
        let invalidDomain = try XCTUnwrap(DiagnosticCookie(properties: cookie().properties!))
        invalidDomain.replacementDomain = "bad_label.chatgpt.com"
        let invalidPath = try XCTUnwrap(DiagnosticCookie(properties: cookie().properties!))
        invalidPath.replacementPath = "not-absolute"
        let invalidFields = try XCTUnwrap(DiagnosticCookie(properties: foreign.properties!))
        invalidFields.replacementName = "PRIVATE_NAME\0"
        let huge = try XCTUnwrap(DiagnosticCookie(properties: foreign.properties!))
        huge.replacementValue = String(repeating: "x", count: 65_537)
        let large = try XCTUnwrap(DiagnosticCookie(properties: foreign.properties!))
        large.replacementValue = String(repeating: "x", count: 65_536)
        let cases: [([HTTPCookie], ChatGPTInferenceCookieSeed.Failure, ChatGPTInferenceCookieSeed.FailureDiagnostic.Reason)] = [
            ([foreign, foreign, invalidDomain], .invalidSource, .invalidScopeFields),
            ([foreign, foreign, invalidPath], .invalidSource, .invalidScopeFields),
            ([foreign, foreign, invalidFields], .invalidSource, .invalidFields),
            (Array(repeating: foreign, count: 4_097), .bounds, .sourceCount),
            ([foreign, foreign, huge], .bounds, .fieldBytes),
            (Array(repeating: large, count: 17), .bounds, .totalBytes),
        ]
        for (cookies, failure, reason) in cases {
            var diagnostic: ChatGPTInferenceCookieSeed.FailureDiagnostic?
            XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select(cookies, now: Date(), onFailure: { diagnostic = $0 })) {
                XCTAssertEqual($0 as? ChatGPTInferenceCookieSeed.Failure, failure)
            }
            XCTAssertEqual(diagnostic?.reason, reason)
        }
    }

    func testRetainedDuplicateDiagnosticReportsOnlyExactAttributeMaskAndKeepsRejection() throws {
        let now = Date(), first = try cookie("PRIVATE_NAME", value: "PRIVATE_VALUE", expiry: now.addingTimeInterval(60))
        let changedValue = try cookie("PRIVATE_NAME", value: "DIFFERENT_PRIVATE_VALUE", expiry: now.addingTimeInterval(60))
        let changedExpiry = try cookie("PRIVATE_NAME", value: "PRIVATE_VALUE", expiry: now.addingTimeInterval(120))
        let both = try cookie("PRIVATE_NAME", value: "DIFFERENT_PRIVATE_VALUE", expiry: now.addingTimeInterval(120))
        for (second, expectedMask) in [(first, 0), (changedValue, 8), (changedExpiry, 128), (both, 136)] {
            var diagnostic: ChatGPTInferenceCookieSeed.FailureDiagnostic?
            XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select([first, second], now: now, onFailure: { diagnostic = $0 })) {
                XCTAssertEqual($0 as? ChatGPTInferenceCookieSeed.Failure, .invalidSource)
            }
            let record = try XCTUnwrap(diagnostic)
            XCTAssertEqual(record.phase, .sourceSelection); XCTAssertEqual(record.reason, .duplicateIdentity)
            XCTAssertEqual(record.code, .invalidSource); XCTAssertEqual(record.attributeMismatchMask, expectedMask)
            XCTAssertEqual(record.comparison, .uniqueIdentity); XCTAssertEqual(record.completedWrites, 0)
            XCTAssertEqual(record.selectedCount, 1); XCTAssertEqual(record.sourceCount, 2)
            for forbidden in ["PRIVATE", "chatgpt.com", "name=", "domain=", "path=", "value=", "expiry="] {
                XCTAssertFalse(record.record.contains(forbidden))
            }
            XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select([first, second], now: now)) {
                XCTAssertEqual($0 as? ChatGPTInferenceCookieSeed.Failure, .invalidSource)
            }
        }
    }

    func testPartitionIdentityPreservesAllOriginalObjectsAndRejectsWithinPartitionDuplicates() async throws {
        let unpartitioned = try cookie(), first = try cookie(partition: "https://a.example"), second = try cookie(partition: "https://b.example")
        let originals = [unpartitioned, first, second]
        let source = CookieSeedStore(originals), destination = CookieSeedStore()
        let selection = try ChatGPTInferenceCookieSeed.select(originals, now: Date())
        XCTAssertEqual(selection.cookies.count, 3); XCTAssertEqual(selection.selectedPartitionedCookieCount, 2)
        XCTAssertTrue(zip(selection.cookies, originals).allSatisfy { $0 === $1 })
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {})
        XCTAssertNotNil(seed.verifiedSummary); XCTAssertTrue(source.sets.isEmpty)
        XCTAssertTrue(zip(destination.sets, originals).allSatisfy { $0 === $1 })
        for original in originals {
            var properties = try XCTUnwrap(original.properties); properties[.value] = "CONFLICTING_PRIVATE_VALUE"
            let conflict = try XCTUnwrap(HTTPCookie(properties: properties))
            for (duplicate, mask) in [(original, 0), (conflict, 8)] {
                var diagnostic: ChatGPTInferenceCookieSeed.FailureDiagnostic?
                XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select([original, duplicate], now: Date(), onFailure: { diagnostic = $0 }))
                XCTAssertEqual(diagnostic?.reason, .duplicateIdentity)
                XCTAssertEqual(diagnostic?.attributeMismatchMask, mask)
                XCTAssertEqual(diagnostic?.duplicatePartition, original === unpartitioned ? .absent : .present)
            }
        }
    }

    func testRealWebKitPartitionCoexistenceAndOriginalCookieCopyKeepExactIdentity() async throws {
        let sourceStore = WKWebsiteDataStore.nonPersistent(), destinationStore = WKWebsiteDataStore.nonPersistent()
        XCTAssertFalse(sourceStore.isPersistent); XCTAssertFalse(destinationStore.isPersistent)
        let partitions: [String?] = [nil, "", "https://a.example", "https://b.example"]
        for partition in partitions {
            let value = try cookie(partition: partition)
            await withCheckedContinuation { continuation in sourceStore.httpCookieStore.setCookie(value) { continuation.resume() } }
        }
        let original = await cookies(sourceStore)
        XCTAssertEqual(original.count, 4, "Each exact public partition is a distinct native cookie identity")
        func labels(_ cookies: [HTTPCookie]) -> [String] {
            cookies.map { value in
                guard let partition = value.properties?[.init(rawValue: "StoragePartition")] else { return "absent" }
                return "present:" + (partition as? String ?? "INVALID")
            }.sorted()
        }
        XCTAssertEqual(labels(original), ["absent", "present:", "present:https://a.example", "present:https://b.example"])
        let seed = ChatGPTInferenceCookieSeed(source: ChatGPTWKInferenceCookieStore(sourceStore),
            destination: ChatGPTWKInferenceCookieStore(destinationStore))
        try await seed.run(until: .now + .seconds(10), isCurrent: { true }, onDrained: {})
        XCTAssertNil(seed.failureDiagnostic); XCTAssertEqual(seed.verifiedSummary?.seededCookieCount, 4)
        let copied = await cookies(destinationStore), retained = await cookies(sourceStore)
        XCTAssertEqual(copied.count, 4); XCTAssertEqual(labels(copied), labels(original))
        XCTAssertEqual(retained.count, 4); XCTAssertEqual(labels(retained), labels(original))
        for value in copied { XCTAssertEqual(value.value, "PRIVATE_SYNTHETIC_VALUE") }
        let validation = ChatGPTInferenceCookieValidation(source: ChatGPTWKInferenceCookieStore(sourceStore))
        let matches = try await validation.run(expected: copied, until: .now + .seconds(10), isCurrent: { true }, onDrained: {})
        XCTAssertTrue(matches)
        for store in [sourceStore, destinationStore] {
            for value in await cookies(store) {
                await withCheckedContinuation { continuation in store.httpCookieStore.delete(value) { continuation.resume() } }
            }
            let empty = await cookies(store); XCTAssertTrue(empty.isEmpty)
        }
    }

    func testPartitionIdentityUsesExactBytesAndPreservesAbsentVersusEmpty() throws {
        let values = try [cookie(), cookie(partition: ""), cookie(partition: "https://\u{00e9}.example"),
                          cookie(partition: "https://e\u{0301}.example")]
        let selection = try ChatGPTInferenceCookieSeed.select(values, now: Date())
        XCTAssertEqual(selection.cookies.count, 4); XCTAssertEqual(selection.selectedPartitionedCookieCount, 3)
        XCTAssertTrue(zip(selection.cookies, values).allSatisfy { $0 === $1 })
    }

    func testPartitionTypeAndBytesFailClosedBeforeAnyDestinationAccess() async throws {
        let original = try cookie()
        let invalid: [Any] = [NSNull(), NSNumber(value: 1), ["private": "value"], ["PRIVATE"], "PRIVATE\0PARTITION", String(repeating: "x", count: 65_537)]
        for (index, raw) in invalid.enumerated() {
            let changed = try XCTUnwrap(DiagnosticCookie(properties: original.properties!))
            changed.replacementPartition = raw
            let source = CookieSeedStore([changed]), destination = CookieSeedStore()
            let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
            do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected partition rejection") }
            catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, index == invalid.count - 1 ? .bounds : .invalidSource) }
            XCTAssertEqual(seed.failureDiagnostic?.reason, index == invalid.count - 1 ? .fieldBytes : .invalidPartition)
            XCTAssertEqual(destination.reads, 0); XCTAssertTrue(destination.sets.isEmpty); XCTAssertTrue(source.sets.isEmpty)
            XCTAssertFalse(seed.failureDiagnostic?.record.contains("PRIVATE") ?? true)
        }
        let large = try cookie(partition: String(repeating: "x", count: 65_536))
        let many = try (0..<17).map { index -> HTTPCookie in
            var properties = try XCTUnwrap(large.properties); properties[.name] = "fixture_\(index)"
            return try XCTUnwrap(HTTPCookie(properties: properties))
        }
        var diagnostic: ChatGPTInferenceCookieSeed.FailureDiagnostic?
        XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select(many, now: Date(), onFailure: { diagnostic = $0 }))
        XCTAssertEqual(diagnostic?.reason, .totalBytes)
    }

    func testDestinationAndPrewarmValidationRejectDroppedOrAlteredPartition() async throws {
        let original = try cookie(partition: "https://a.example")
        for replacement in [nil, "https://b.example"] as [String?] {
            var properties = try XCTUnwrap(original.properties)
            properties[.init(rawValue: "StoragePartition")] = replacement
            let changed = try XCTUnwrap(HTTPCookie(properties: properties))
            let source = CookieSeedStore([original]), destination = CookieSeedStore()
            destination.writeTransform = { _ in changed }
            let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
            do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected partition readback rejection") }
            catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .verificationFailed) }
            XCTAssertNil(seed.verifiedSummary); XCTAssertEqual(seed.failureDiagnostic?.reason, .verificationAttributes)
            XCTAssertEqual(seed.failureDiagnostic?.attributeMismatchMask, 2_048)
            XCTAssertEqual(seed.failureDiagnostic?.comparison, .singleRemaining)
            XCTAssertTrue(source.sets.isEmpty); XCTAssertTrue(destination.sets[0] === original)
            let validation = ChatGPTInferenceCookieValidation(source: CookieSeedStore([changed]))
            let matches = try await validation.run(expected: [original], until: .now + .seconds(2), isCurrent: { true }, onDrained: {})
            XCTAssertFalse(matches, "A partition-only source change cannot authorize a prewarmed view")
        }
        let validation = ChatGPTInferenceCookieValidation(source: CookieSeedStore([original]))
        let matches = try await validation.run(expected: [original], until: .now + .seconds(2), isCurrent: { true }, onDrained: {})
        XCTAssertTrue(matches)
    }

    func testTwoPartitionDestinationCannotSwapValuesOrCollapseIdentity() async throws {
        let first = try cookie(value: "FIRST_PRIVATE_VALUE", partition: "https://a.example")
        let second = try cookie(value: "SECOND_PRIVATE_VALUE", partition: "https://b.example")
        for swapValues in [true, false] {
            let source = CookieSeedStore([first, second]), destination = CookieSeedStore()
            destination.writeTransform = { original in
                var properties = original.properties!
                if swapValues { properties[.value] = original === first ? second.value : first.value }
                else { properties[.init(rawValue: "StoragePartition")] = "https://a.example" }
                return HTTPCookie(properties: properties)!
            }
            let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
            do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected partition-bound value rejection") }
            catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .verificationFailed) }
            XCTAssertNil(seed.verifiedSummary); XCTAssertEqual(seed.failureDiagnostic?.reason, .verificationAttributes)
            XCTAssertEqual(destination.sets.count, 2); XCTAssertTrue(source.sets.isEmpty)
            if swapValues { XCTAssertEqual(seed.failureDiagnostic?.attributeMismatchMask, 8) }
        }
    }

    func testPartitionedCanonicalConversationExclusionCannotHideAuthDuplicates() throws {
        let excluded = try cookie("conv_key_" + conversation, partition: "https://a.example")
        let auth = try cookie(partition: "https://a.example")
        let selected = try ChatGPTInferenceCookieSeed.select([excluded, excluded, auth], now: Date())
        XCTAssertEqual(selected.ignoredExcludedConversationDuplicateCount, 1)
        XCTAssertEqual(selected.cookies.count, 1); XCTAssertTrue(selected.cookies[0] === auth)
        XCTAssertThrowsError(try ChatGPTInferenceCookieSeed.select([excluded, excluded, auth, auth], now: Date()))
    }

    func testSelectionFailureDiagnosticsDistinguishFiniteReasonsWithoutCookieIdentity() throws {
        typealias Seed = ChatGPTInferenceCookieSeed
        let now = Date(), original = try cookie("PRIVATE_NAME", value: "PRIVATE_VALUE")
        func changed(_ edit: (DiagnosticCookie) -> Void) throws -> HTTPCookie {
            let value = try XCTUnwrap(DiagnosticCookie(properties: original.properties!))
            edit(value); return value
        }
        let cases: [([HTTPCookie], Date, Seed.Failure, Seed.FailureDiagnostic.Reason)] = [
            (Array(repeating: original, count: 4_097), now, .bounds, .sourceCount),
            ([], Date(timeIntervalSince1970: .nan), .bounds, .clock),
            ([try changed { $0.replacementValue = String(repeating: "x", count: 65_537) }], now, .bounds, .fieldBytes),
            (try (0..<17).map { index in try changed {
                $0.replacementName = "PRIVATE_NAME_\(index)"
                $0.replacementValue = String(repeating: "x", count: 65_536)
            } }, now, .bounds, .totalBytes),
            ([try changed { $0.replacementName = "PRIVATE_NAME\0" }], now, .invalidSource, .invalidFields),
            ([try changed { $0.missingProperties = true }], now, .invalidSource, .invalidFields),
            ([original, original], now, .invalidSource, .duplicateIdentity),
            ([try changed { $0.replacementExpiry = Date(timeIntervalSince1970: .infinity) }], now, .invalidSource, .nonfiniteExpiry),
            ([try changed { $0.replacementDomain = "PRIVATE_DOMAIN.chatgpt.com" }], now, .invalidSource, .invalidScopeFields),
            ([try changed { $0.replacementPath = "PRIVATE_PATH" }], now, .invalidSource, .invalidScopeFields),
            (try (0..<513).map { try cookie("PRIVATE_NAME_\($0)") }, now, .bounds, .selectedCount),
        ]
        for (cookies, date, failure, reason) in cases {
            var records: [Seed.FailureDiagnostic] = []
            XCTAssertThrowsError(try Seed.select(cookies, now: date, onFailure: { records.append($0) })) {
                XCTAssertEqual($0 as? Seed.Failure, failure, "Diagnostics must preserve the public failure")
            }
            XCTAssertEqual(records.count, 1)
            let record = try XCTUnwrap(records.first)
            XCTAssertEqual(record.phase, .sourceSelection); XCTAssertEqual(record.reason, reason)
            XCTAssertEqual(record.code, Seed.FailureDiagnostic.code(for: failure))
            XCTAssertEqual(record.sourceCount, min(cookies.count, 4_097))
            XCTAssertLessThan(record.record.utf8.count, 512)
            for forbidden in ["PRIVATE", "chatgpt.com", "https://", "name=", "domain=", "path=", "value=", "index="] {
                XCTAssertFalse(record.record.contains(forbidden), forbidden)
            }
        }
        var successfulRecords: [Seed.FailureDiagnostic] = []
        _ = try Seed.select([original], now: now, onFailure: { successfulRecords.append($0) })
        XCTAssertTrue(successfulRecords.isEmpty)
        let foreign = NSError(domain: "PRIVATE_ERROR_DOMAIN", code: 42, userInfo: [NSLocalizedDescriptionKey: "PRIVATE_ERROR_TEXT"])
        XCTAssertEqual(Seed.FailureDiagnostic.code(for: foreign), .unknown)
        let capped = Seed.FailureDiagnostic(phase: .admission, code: .unknown, reason: .unknown,
            sourceCount: .max, eligibleCount: .max, selectedCount: .max, destinationCount: .max,
            completedWrites: .max, measuredFieldBytes: .max, attributeMismatchMask: .max)
        XCTAssertEqual(capped.sourceCount, 4_097); XCTAssertEqual(capped.eligibleCount, 4_097)
        XCTAssertEqual(capped.selectedCount, 513); XCTAssertEqual(capped.destinationCount, 4_097)
        XCTAssertEqual(capped.completedWrites, 512); XCTAssertEqual(capped.measuredFieldBytes, 1_048_577)
        XCTAssertEqual(capped.attributeMismatchMask, 4_095)
        XCTAssertLessThan(capped.record.utf8.count, 512)
    }

    func testSeedEmitsOneSelectionDiagnosticBeforeDrainWithoutAnySourceMutation() async throws {
        let original = try cookie("PRIVATE_NAME"), source = CookieSeedStore([original, original]), destination = CookieSeedStore()
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        source.holdReads = true
        var records: [ChatGPTInferenceCookieSeed.FailureDiagnostic] = []
        seed.failureDiagnosticObserverForTesting = { records.append($0) }
        let task = Task { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}) }
        await yieldUntil { source.pendingReads.count == 1 }
        source.releaseRead(twice: true)
        do { try await task.value; XCTFail("Expected duplicate rejection") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .invalidSource) }
        seed.cancel()
        XCTAssertEqual(records.count, 1); XCTAssertEqual(records.first, seed.failureDiagnostic)
        XCTAssertEqual(records.first?.phase, .sourceSelection); XCTAssertEqual(records.first?.reason, .duplicateIdentity)
        XCTAssertEqual(records.first?.sourceCount, 2); XCTAssertEqual(records.first?.selectedCount, 1)
        XCTAssertEqual(destination.reads, 0); XCTAssertTrue(destination.sets.isEmpty); XCTAssertTrue(source.sets.isEmpty)
        XCTAssertNil(seed.verifiedSummary)
    }

    func testVerificationDiagnosticDoesNotInventAttributePairingForAmbiguousReadback() async throws {
        let source = CookieSeedStore([try cookie("first"), try cookie("second")]), destination = CookieSeedStore()
        destination.writeTransform = { value in
            var properties = value.properties!; properties[.name] = "PRIVATE_CHANGED_" + value.name
            return HTTPCookie(properties: properties)!
        }
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .verificationFailed) }
        let diagnostic = try XCTUnwrap(seed.failureDiagnostic)
        XCTAssertEqual(diagnostic.reason, .verificationAttributes); XCTAssertEqual(diagnostic.destinationCount, 2)
        XCTAssertNil(diagnostic.attributeMismatchMask); XCTAssertNil(diagnostic.comparison)
        XCTAssertFalse(diagnostic.record.contains("PRIVATE")); XCTAssertNil(seed.verifiedSummary)
    }

    func testSeedCopiesOriginalObjectsVerifiesDestinationAndNeverWritesSource() async throws {
        let auth = try cookie(), key = try cookie("conv_key_" + conversation), marker = try cookie("history_off_" + conversation)
        let source = CookieSeedStore([auth, key, marker, try cookie(domain: "google.com")])
        let destination = CookieSeedStore()
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        var drained = false
        try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: { drained = true })
        XCTAssertTrue(drained)
        XCTAssertNil(seed.failureDiagnostic)
        XCTAssertEqual(source.cookies.count, 4); XCTAssertTrue(source.sets.isEmpty)
        XCTAssertEqual(destination.sets.count, 1); XCTAssertTrue(destination.sets.first === auth)
        XCTAssertEqual(seed.verifiedSummary, .init(sourceCookieCount: 4, eligibleCookieCount: 3,
            excludedConversationCookieCount: 2, seededCookieCount: 1,
            estimatedCookieHeaderUTF8Bytes: ChatGPTProfileCookieBudget.estimate(cookies: [auth])?.estimatedCookieHeaderUTF8Bytes))
        XCTAssertTrue(Mirror(reflecting: try XCTUnwrap(seed.verifiedSummary)).children.allSatisfy { $0.value is Int || $0.value is Int? })
    }

    func testSeedRejectsNonemptyDestinationWithoutWritingEitherStore() async throws {
        let source = CookieSeedStore([try cookie()]), destination = CookieSeedStore([try cookie("unexpected")])
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .destinationNotEmpty) }
        XCTAssertTrue(source.sets.isEmpty); XCTAssertTrue(destination.sets.isEmpty); XCTAssertNil(seed.verifiedSummary)
        XCTAssertEqual(seed.failureDiagnostic?.phase, .destinationEmpty)
        XCTAssertEqual(seed.failureDiagnostic?.reason, .destinationNotEmpty)
        XCTAssertEqual(seed.failureDiagnostic?.destinationCount, 1); XCTAssertEqual(seed.failureDiagnostic?.completedWrites, 0)
    }

    func testSeedFailureAndWrongViewStoreCannotPublishOrFallBackToTheHumanProfile() async throws {
        for failsSeeding in [false, true] {
            let browser = EmbeddedBrowserSession(persistent: false)
            defer { browser.shutdown() }
            let humanID = try browser.createTab(), human = try XCTUnwrap(browser.webView(for: humanID))
            let source = CookieSeedStore(failsSeeding ? [try cookie()] : []), destination = CookieSeedStore()
            destination.dropWrites = failsSeeding
            browser.setCookieSeedFactoryForTesting { _, _ in ChatGPTInferenceCookieSeed(source: source, destination: destination) }
            var createdViews = 0, loads = 0
            browser.setModelViewFactoryForTesting { _ in
                createdViews += 1
                let configuration = WKWebViewConfiguration()
                configuration.websiteDataStore = human.configuration.websiteDataStore
                let view = CookieSeedNoNavigationView(frame: .zero, configuration: configuration)
                view.onLoad = { loads += 1 }
                return view
            }
            let transport = EmbeddedWebModelTransport(browser: browser)
            do { _ = try await start(transport); XCTFail("Expected failed private-profile Start") }
            catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .verificationFailed) }
            XCTAssertEqual(browser.tabs.map(\.id), [humanID]); XCTAssertEqual(browser.selectedTabID, humanID)
            XCTAssertTrue(browser.webView(for: humanID) === human)
            XCTAssertEqual(createdViews, failsSeeding ? 0 : 1); XCTAssertEqual(loads, 0)
            XCTAssertEqual(browser.pendingInferenceCookieSeedsForTesting, 0); XCTAssertTrue(source.sets.isEmpty)
        }
    }

    func testInvalidCookieSourceRecordsNoCreatedSessionForExactNativeStart() async throws {
        let browser = EmbeddedBrowserSession(persistent: false)
        defer { browser.shutdown() }
        let humanID = try browser.createTab()
        let human = try XCTUnwrap(browser.webView(for: humanID))
        let first = try cookie(value: "SYNTHETIC_FIRST", expiry: Date().addingTimeInterval(3_600))
        let second = try cookie(value: "SYNTHETIC_SECOND", expiry: Date().addingTimeInterval(7_200))
        let source = CookieSeedStore([first, second]), destination = CookieSeedStore()
        browser.setCookieSeedFactoryForTesting { _, _ in ChatGPTInferenceCookieSeed(source: source, destination: destination) }
        var createdViews = 0
        browser.setModelViewFactoryForTesting { configuration in
            createdViews += 1
            return CookieSeedNoNavigationView(frame: .zero, configuration: configuration)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("computa-cookie-start-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let server = WebModelServer()
        addTeardownBlock {
            _ = await server.shutdown()
            try FileManager.default.removeItem(at: root)
        }
        await server.configureEvidenceDirectory(root.appendingPathComponent("evidence"))
        await server.configureCleanupReceipts(directory: root.appendingPathComponent("cleanup"),
            runtimeGeneration: websiteInferenceFixtureGeneration) { _ in }
        await server.configureEmbeddedTransport(EmbeddedWebModelTransport(browser: browser))
        let taskID = UUID().uuidString.lowercased(), turnID = UUID().uuidString.lowercased()
        let choice = WebsiteModelChoice(provider: "chatgpt", key: "chat/latest/pro", label: "Pro")
        let request = try JSONSerialization.data(withJSONObject: ["model": choice.modelID,
            "input": "Synthetic cookie source rejection", "tools": []] as [String: Any])
        do {
            _ = try await server.fixtureInfer(request, taskID: taskID, turnID: turnID)
            XCTFail("An ambiguous live cookie identity cannot create a model page")
        } catch {
            XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .invalidSource)
            let body = try WebModelServer.errorBody(for: error)
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let detail = try XCTUnwrap(envelope["error"] as? [String: Any])
            XCTAssertEqual(detail["code"] as? String, "chatgpt_profile_preparation_failed")
            XCTAssertEqual(detail["reason"] as? String, "invalid_source")
        }
        let receipts = await server.latestCleanupReceipts()
        XCTAssertEqual(receipts.count, 1)
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertTrue(receipt.isPrecreationRejectionLinked && receipt.receiptSaved)
        XCTAssertEqual(receipt.taskID, taskID); XCTAssertEqual(receipt.turnID, turnID)
        XCTAssertEqual(receipt.modelID, choice.modelID)
        XCTAssertEqual(receipt.outcome, .noOwnedSession); XCTAssertEqual(receipt.reason, .notCreated)
        XCTAssertNil(receipt.sessionToken)
        let issues = await server.fixtureFinish(taskID: taskID)
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(source.reads, 1); XCTAssertTrue(source.sets.isEmpty)
        XCTAssertEqual(destination.reads, 0); XCTAssertTrue(destination.sets.isEmpty)
        XCTAssertEqual(createdViews, 0); XCTAssertEqual(browser.pendingInferenceCookieSeedsForTesting, 0)
        XCTAssertEqual(browser.tabs.map(\.id), [humanID]); XCTAssertEqual(browser.selectedTabID, humanID)
        XCTAssertTrue(browser.webView(for: humanID) === human)
    }

    func testReadbackMismatchCannotPublishASeedProof() async throws {
        let source = CookieSeedStore([try cookie()]), destination = CookieSeedStore()
        destination.dropWrites = true
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .verificationFailed) }
        XCTAssertNil(seed.verifiedSummary); XCTAssertTrue(source.sets.isEmpty)
        XCTAssertEqual(seed.failureDiagnostic?.phase, .verify); XCTAssertEqual(seed.failureDiagnostic?.reason, .verificationCount)
        XCTAssertEqual(seed.failureDiagnostic?.destinationCount, 0); XCTAssertEqual(seed.failureDiagnostic?.completedWrites, 1)
    }

    func testReadbackRejectsChangedAuthenticationAndPolicyAttributes() async throws {
        let original = try cookie(expiry: Date().addingTimeInterval(3_600))
        let changes: [(HTTPCookiePropertyKey, Any?)] = [(.name, "changed"), (.value, "changed"), (.domain, "other.chatgpt.com"),
            (.path, "/auth"), (.secure, nil), (.init(rawValue: "HttpOnly"), nil),
            (.expires, Date().addingTimeInterval(7_200)), (.expires, nil), (.sameSitePolicy, "strict")]
        for (key, value) in changes {
            let source = CookieSeedStore([original]), destination = CookieSeedStore()
            var properties = try XCTUnwrap(original.properties)
            properties[key] = value
            let changed = try XCTUnwrap(HTTPCookie(properties: properties))
            destination.writeTransform = { _ in changed }
            let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
            do { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: {}); XCTFail("Accepted changed cookie attribute") }
            catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .verificationFailed) }
            XCTAssertNil(seed.verifiedSummary); XCTAssertTrue(source.sets.isEmpty)
            XCTAssertEqual(seed.failureDiagnostic?.phase, .verify); XCTAssertEqual(seed.failureDiagnostic?.reason, .verificationAttributes)
            XCTAssertEqual(seed.failureDiagnostic?.destinationCount, 1); XCTAssertEqual(seed.failureDiagnostic?.completedWrites, 1)
            let bits: [HTTPCookiePropertyKey: Int] = [.domain: 0, .path: 1, .name: 2, .value: 3,
                .secure: 4, .init(rawValue: "HttpOnly"): 5, .expires: 7, .sameSitePolicy: 10]
            let bit = try XCTUnwrap(bits[key])
            let mask = try XCTUnwrap(seed.failureDiagnostic?.attributeMismatchMask)
            XCTAssertNotEqual(mask & (1 << bit), 0)
            XCTAssertEqual(seed.failureDiagnostic?.comparison, [.domain, .path, .name].contains(key) ? .singleRemaining : .uniqueIdentity)
            XCTAssertFalse(seed.failureDiagnostic?.record.contains("changed") == true)
        }
    }

    func testSavedVerificationGatePreventsCookieSeeding() async throws {
        let browser = EmbeddedBrowserSession(persistent: false)
        defer { browser.shutdown() }
        var factories = 0
        browser.setCookieSeedFactoryForTesting { _, _ in
            factories += 1
            return ChatGPTInferenceCookieSeed(source: CookieSeedStore(), destination: CookieSeedStore())
        }
        browser.recordHumanVerificationRequired(provider: "chatgpt")
        let transport = EmbeddedWebModelTransport(browser: browser)
        do { _ = try await start(transport); XCTFail("Expected saved verification gate") }
        catch { XCTAssertEqual(error as? EmbeddedWebModelTransport.Failure, .humanVerificationRequired(.chatgpt)) }
        XCTAssertEqual(factories, 0); XCTAssertTrue(browser.tabs.isEmpty)
    }

    func testGateArrivingDuringSeedingClosesOnlyTheUnpublishedInferenceView() async throws {
        let browser = EmbeddedBrowserSession(persistent: false)
        defer { browser.shutdown() }
        let human = try browser.createTab()
        var loads = 0
        browser.setModelViewFactoryForTesting {
            let view = CookieSeedNoNavigationView(frame: .zero, configuration: $0)
            view.onLoad = { loads += 1 }
            return view
        }
        let source = CookieSeedStore(), destination = CookieSeedStore(); source.holdReads = true
        browser.setCookieSeedFactoryForTesting { _, _ in ChatGPTInferenceCookieSeed(source: source, destination: destination) }
        let transport = EmbeddedWebModelTransport(browser: browser)
        let task = Task { try await start(transport) }
        await yieldUntil { source.pendingReads.count == 1 }
        browser.recordHumanVerificationRequired(provider: "chatgpt")
        source.releaseRead()
        do { _ = try await task.value; XCTFail("Expected verification gate") }
        catch { XCTAssertEqual(error as? EmbeddedWebModelTransport.Failure, .humanVerificationRequired(.chatgpt)) }
        XCTAssertEqual(browser.tabs.map(\.id), [human]); XCTAssertTrue(source.sets.isEmpty)
        XCTAssertEqual(loads, 0, "A new verification block must prevent even the initial provider navigation")
    }

    func testTransportCapacityRetainsTimedOutCallerReservationsUntilCallbacksDrain() async throws {
        let browser = EmbeddedBrowserSession(persistent: false)
        defer { browser.shutdown() }
        var sources: [CookieSeedStore] = []
        browser.setCookieSeedFactoryForTesting { _, _ in
            let source = CookieSeedStore(); source.holdReads = true; sources.append(source)
            return ChatGPTInferenceCookieSeed(source: source, destination: CookieSeedStore())
        }
        let transport = EmbeddedWebModelTransport(browser: browser)
        let tasks = (0..<4).map { _ in Task { try await start(transport) } }
        await yieldUntil { sources.count == 4 && browser.pendingChatGPTInferenceCookiePreparationCount == 4 }
        for task in tasks { task.cancel() }
        for task in tasks { do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) } }
        do { _ = try await start(transport); XCTFail("Expected retained capacity") }
        catch { XCTAssertEqual(error as? EmbeddedWebModelTransport.Failure, .capacity) }
        XCTAssertEqual(sources.count, 4); XCTAssertTrue(browser.tabs.isEmpty)
        for source in sources { source.releaseRead() }
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
    }

    func testSuccessfulSeedAwaitingAdoptionStillCountsBesideFailedPendingCallbacks() async throws {
        let browser = EmbeddedBrowserSession(persistent: false)
        defer { browser.shutdown() }
        browser.setModelViewFactoryForTesting { CookieSeedNoNavigationView(frame: .zero, configuration: $0) }
        var sources: [CookieSeedStore] = []
        browser.setCookieSeedFactoryForTesting { _, _ in
            let source = CookieSeedStore(); source.holdReads = sources.count < 3; sources.append(source)
            return ChatGPTInferenceCookieSeed(source: source, destination: CookieSeedStore())
        }
        let transport = EmbeddedWebModelTransport(browser: browser)
        let tasks = (0..<3).map { _ in Task { try await start(transport) } }
        await yieldUntil { sources.count == 3 }
        for task in tasks { task.cancel() }
        for task in tasks { do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) } }
        var checkedGap = false
        browser.setAfterCookieSeedForTesting {
            browser.setAfterCookieSeedForTesting(nil)
            checkedGap = true
            do { _ = try await self.start(transport); XCTFail("A fifth resource was admitted before the successful fourth Start adopted its view") }
            catch { XCTAssertEqual(error as? EmbeddedWebModelTransport.Failure, .capacity) }
        }
        _ = try await start(transport)
        XCTAssertTrue(checkedGap); XCTAssertEqual(sources.count, 4)
        for source in sources.prefix(3) { source.releaseRead() }
    }

    private func start(_ transport: EmbeddedWebModelTransport) async throws -> Data {
        let choice = WebsiteModelChoice(provider: "chatgpt", key: "chat/latest/instant", label: "Instant")
        return try await transport.request(operation: "webProviderStart", params: JSONSerialization.data(withJSONObject: [
            "provider": "chatgpt", "modelChoice": try XCTUnwrap(choice.canonicalJSONString),
        ]))
    }

    func testDeadlineRetainsIssuedReadUntilItReturnsAndNeverChainsAfterward() async throws {
        let source = CookieSeedStore([try cookie()]), destination = CookieSeedStore()
        source.holdReads = true
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        var drained = false
        do { try await seed.run(until: .now + .milliseconds(20), isCurrent: { true }, onDrained: { drained = true }); XCTFail("Expected deadline") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .deadline) }
        XCTAssertFalse(drained); XCTAssertEqual(source.pendingReads.count, 1)
        let diagnostic = seed.failureDiagnostic
        XCTAssertEqual(diagnostic?.phase, .sourceRead); XCTAssertEqual(diagnostic?.code, .deadline)
        XCTAssertNil(diagnostic?.sourceCount)
        source.releaseRead(twice: true)
        XCTAssertTrue(drained); XCTAssertEqual(destination.reads, 0); XCTAssertTrue(destination.sets.isEmpty)
        XCTAssertEqual(seed.failureDiagnostic, diagnostic, "Late callbacks cannot replace the original failure")
    }

    func testDeadlineCrossingDuringSourceSelectionCannotIssueDestinationRead() async throws {
        let slow = try XCTUnwrap(DeadlineCookie(properties: cookie().properties!))
        slow.armDelay()
        let source = CookieSeedStore([slow]), destination = CookieSeedStore()
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        do { try await seed.run(until: .now + .milliseconds(20), isCurrent: { true }, onDrained: {}); XCTFail("Expected deadline") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .deadline) }
        XCTAssertEqual(destination.reads, 0, "Selection must recheck before dispatching another store operation")
        XCTAssertNil(seed.verifiedSummary)
    }

    func testDeadlineCrossingDuringReadbackCannotPublishSuccess() async throws {
        let original = try cookie(), slow = try XCTUnwrap(DeadlineCookie(properties: cookie().properties!))
        slow.armDelay()
        let source = CookieSeedStore([original]), destination = CookieSeedStore()
        destination.writeTransform = { _ in slow }
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        do { try await seed.run(until: .now + .milliseconds(20), isCurrent: { true }, onDrained: {}); XCTFail("Expected deadline") }
        catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .deadline) }
        XCTAssertNil(seed.verifiedSummary, "Readback cannot outlive its admission deadline")
    }

    func testCancellationRetainsIssuedWriteAndStopsBeforeTheNextCookie() async throws {
        let source = CookieSeedStore([try cookie("first"), try cookie("second")]), destination = CookieSeedStore()
        destination.holdSets = true
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        var drained = false
        let task = Task { try await seed.run(until: .now + .seconds(2), isCurrent: { true }, onDrained: { drained = true }) }
        await yieldUntil { destination.pendingSets.count == 1 }
        task.cancel()
        do { try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(drained); XCTAssertEqual(destination.sets.count, 1)
        let diagnostic = seed.failureDiagnostic
        XCTAssertEqual(diagnostic?.phase, .write); XCTAssertEqual(diagnostic?.code, .cancelled)
        XCTAssertEqual(diagnostic?.completedWrites, 0)
        destination.releaseSet(twice: true)
        XCTAssertTrue(drained); XCTAssertEqual(destination.sets.count, 1)
        XCTAssertTrue(source.sets.isEmpty); XCTAssertNil(seed.verifiedSummary)
        XCTAssertEqual(seed.failureDiagnostic, diagnostic)
    }

    func testInvalidContextAndDuplicateCallbacksCannotDispatchAnotherOperation() async throws {
        let source = CookieSeedStore([try cookie()]), destination = CookieSeedStore()
        source.holdReads = true
        let seed = ChatGPTInferenceCookieSeed(source: source, destination: destination)
        var current = true, drained = false
        let task = Task { try await seed.run(until: .now + .seconds(2), isCurrent: { current }, onDrained: { drained = true }) }
        await yieldUntil { source.pendingReads.count == 1 }
        current = false; source.releaseRead(twice: true)
        do { try await task.value; XCTFail("Expected context rejection") } catch { XCTAssertEqual(error as? ChatGPTInferenceCookieSeed.Failure, .unavailable) }
        XCTAssertTrue(drained); XCTAssertEqual(destination.reads, 0); XCTAssertTrue(destination.sets.isEmpty)
    }

    func testFactoryReservationSurvivesCancellationAndBlocksTabAndMaintenanceAdmission() async throws {
        let browser = EmbeddedBrowserSession(persistent: false, maximumAgentTabs: 1)
        defer { browser.shutdown() }
        let source = CookieSeedStore(), destination = CookieSeedStore(); source.holdReads = true
        browser.setCookieSeedFactoryForTesting { _, _ in ChatGPTInferenceCookieSeed(source: source, destination: destination) }
        let task = Task { try await browser.createChatGPTInferenceTab(admit: {}) }
        await yieldUntil { source.pendingReads.count == 1 }
        XCTAssertEqual(browser.pendingInferenceCookieSeedsForTesting, 1); XCTAssertTrue(browser.tabs.isEmpty)
        XCTAssertThrowsError(try browser.createUnloadedModelTabForTesting())
        let maintenance = await browser.withExclusiveCookieMaintenance { _, _, _ in true }
        XCTAssertNil(maintenance)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(browser.pendingInferenceCookieSeedsForTesting, 1)
        XCTAssertThrowsError(try browser.createUnloadedModelTabForTesting())
        source.releaseRead()
        XCTAssertEqual(browser.pendingInferenceCookieSeedsForTesting, 0); XCTAssertTrue(browser.tabs.isEmpty)
        XCTAssertNoThrow(try browser.createUnloadedModelTabForTesting())
    }

    func testShutdownCancelsSeedWithoutPublishingOrReleasingAnIssuedCallback() async throws {
        let browser = EmbeddedBrowserSession(persistent: false)
        let source = CookieSeedStore(), destination = CookieSeedStore(); source.holdReads = true
        browser.setCookieSeedFactoryForTesting { _, _ in ChatGPTInferenceCookieSeed(source: source, destination: destination) }
        let task = Task { try await browser.createChatGPTInferenceTab(admit: {}) }
        await yieldUntil { source.pendingReads.count == 1 }
        browser.shutdown()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(browser.pendingInferenceCookieSeedsForTesting, 1)
        source.releaseRead()
        XCTAssertEqual(browser.pendingInferenceCookieSeedsForTesting, 0); XCTAssertTrue(browser.tabs.isEmpty)
        do { _ = try await browser.createChatGPTInferenceTab(admit: {}); XCTFail("Expected closed browser") }
        catch { XCTAssertEqual(error as? EmbeddedBrowserSession.Failure, .sessionClosed) }
    }

    private func yieldUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 { if condition() { return }; await Task.yield() }
        XCTFail("The callback was not issued")
    }

    private func prewarmBrowser(source: CookieSeedStore, destination: CookieSeedStore, maximumAgentTabs: Int = 8,
                                onLoad: (() -> Void)? = nil,
                                configureView: ((CookieSeedNoNavigationView) -> Void)? = nil) -> EmbeddedBrowserSession {
        let browser = EmbeddedBrowserSession(persistent: false, maximumAgentTabs: maximumAgentTabs)
        browser.setCookieSeedFactoryForTesting { _, _ in ChatGPTInferenceCookieSeed(source: source, destination: destination) }
        browser.setCookieValidationSourceForTesting { _ in source }
        browser.setModelViewFactoryForTesting { configuration in
            let view = CookieSeedNoNavigationView(frame: .zero, configuration: configuration)
            // Cookie/capacity tests represent a published root, independently
            // of the transport tests' real local document/model proofs.
            view.publishesRequestedURL = true
            view.onLoad = onLoad
            configureView?(view)
            return view
        }
        return browser
    }

    func testPrewarmLoadsOneHiddenIsolatedRootAndConsumesItsExactViewOnce() async throws {
        let source = CookieSeedStore([try cookie(), try cookie("conv_key_" + conversation)]), destination = CookieSeedStore()
        var loads = 0
        let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        browser.prepareChatGPTInferencePrewarmIfNeeded()
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared)
        let view = try XCTUnwrap(browser.webView(for: id))
        XCTAssertEqual(loads, 1); XCTAssertTrue(browser.humanTabs.isEmpty); XCTAssertNil(browser.selectedTabID)
        XCTAssertFalse(view.isInspectable); XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(destination.sets.count, 1); XCTAssertTrue(source.sets.isEmpty)
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertEqual(taken, id)
        XCTAssertTrue(browser.webView(for: id) === view)
        let again = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertNil(again); XCTAssertEqual(loads, 1)
        XCTAssertThrowsError(try browser.modelChangeRevision(for: id), "Only the actual transport Start installs an owner")
    }

    func testPrewarmDraftPauseRetainsOneExactUnusedViewWithoutLoadingOrAdopting() async throws {
        let source = CookieSeedStore([try cookie()]), destination = CookieSeedStore()
        var loads = 0, pausedAdmissions = 0
        let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared)
        let view = try XCTUnwrap(browser.webView(for: id))
        let readsBeforePause = source.reads
        for _ in 0..<2 {
            browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {})
            browser.prepareChatGPTInferencePrewarmIfNeeded()
            let unavailable = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {
                pausedAdmissions += 1
            })
            XCTAssertNil(unavailable)
            XCTAssertTrue(browser.webView(for: id) === view)
            XCTAssertFalse(browser.chatGPTInferencePrewarmClaimedForTesting)
            XCTAssertEqual(source.reads, readsBeforePause, "Paused adoption cannot issue a cookie read")
        }
        XCTAssertEqual(pausedAdmissions, 0); XCTAssertEqual(loads, 1)
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let resumed = await browser.awaitChatGPTInferencePrewarmResumeForTesting()
        XCTAssertEqual(resumed, id)
        XCTAssertEqual(source.reads, readsBeforePause + 1, "Explicit resume validates before a user submits")
        XCTAssertEqual(loads, 1, "Resuming an existing root must not navigate a replacement")
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertEqual(taken, id); XCTAssertTrue(browser.webView(for: id) === view)
        XCTAssertEqual(source.reads, readsBeforePause + 2, "A successful preflight never replaces the fresh claim read")
        let repeated = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertNil(repeated); XCTAssertEqual(loads, 1)
        XCTAssertTrue(browser.humanTabs.isEmpty); XCTAssertNil(browser.selectedTabID)
        XCTAssertTrue(source.sets.isEmpty); XCTAssertEqual(destination.sets.count, 1)
        XCTAssertThrowsError(try browser.modelChangeRevision(for: id), "Retention cannot create a transport owner")
    }

    func testPausedPrewarmStillExpiresOrHardDisablesWithoutRefilling() async throws {
        for operation in ["expiry", "disable", "shutdown"] {
            var loads = 0
            let browser = prewarmBrowser(source: CookieSeedStore(), destination: CookieSeedStore(), onLoad: { loads += 1 })
            defer { browser.shutdown() }
            if operation == "expiry" { browser.setChatGPTInferencePrewarmLifetimeForTesting(.seconds(1)) }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
            let id = try XCTUnwrap(prepared)
            browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {})
            XCTAssertNotNil(browser.webView(for: id))
            if operation == "expiry" { try await Task.sleep(for: .milliseconds(1_100)) }
            else if operation == "disable" { browser.setChatGPTInferencePrewarmingEnabled(false, admit: {}) }
            else { browser.shutdown() }
            XCTAssertNil(browser.webView(for: id), operation)
            browser.prepareChatGPTInferencePrewarmIfNeeded()
            let unavailable = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
            XCTAssertNil(unavailable); XCTAssertTrue(browser.tabs.isEmpty); XCTAssertEqual(loads, 1)
        }
    }

    func testResumeReplacesStalePausedPrewarmBeforeTheFreshClaim() async throws {
        let source = CookieSeedStore([try cookie()]), destination = CookieSeedStore()
        var loads = 0
        let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared)
        let readsBeforePause = source.reads
        browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {})
        source.cookies = [try cookie(value: "CHANGED_DURING_DRAFT_PAUSE")]
        let replacementDestination = CookieSeedStore()
        browser.setCookieSeedFactoryForTesting { _, _ in
            ChatGPTInferenceCookieSeed(source: source, destination: replacementDestination)
        }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let resumed = await browser.awaitChatGPTInferencePrewarmResumeForTesting()
        let replacement = try XCTUnwrap(resumed)
        XCTAssertNotEqual(replacement, id); XCTAssertNil(browser.webView(for: id))
        XCTAssertEqual(loads, 2); XCTAssertEqual(source.reads, readsBeforePause + 2)
        XCTAssertEqual(replacementDestination.sets.map(\.value), ["CHANGED_DURING_DRAFT_PAUSE"])
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertEqual(taken, replacement); XCTAssertNotNil(browser.webView(for: replacement))
        XCTAssertEqual(source.reads, readsBeforePause + 3, "Replacement adoption still validates current source cookies")
        XCTAssertEqual(loads, 2); XCTAssertTrue(source.sets.isEmpty)
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
    }

    func testResumeIgnoresExcludedConversationCookieChangesWithoutReplacingTheRoot() async throws {
        let auth = try cookie()
        let source = CookieSeedStore([auth, try cookie("conv_key_" + conversation)]), destination = CookieSeedStore()
        var loads = 0
        let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared), reads = source.reads
        browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {})
        source.cookies = [auth, try cookie("history_off_" + conversation, value: "changed")]
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let resumed = await browser.awaitChatGPTInferencePrewarmResumeForTesting()
        XCTAssertEqual(resumed, id); XCTAssertEqual(source.reads, reads + 1)
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertEqual(taken, id); XCTAssertEqual(source.reads, reads + 2)
        XCTAssertEqual(loads, 1); XCTAssertEqual(destination.sets.count, 1)
    }

    func testMatchingResumePreflightCannotAuthorizeLaterCookieDriftAtClaim() async throws {
        let source = CookieSeedStore([try cookie()]), destination = CookieSeedStore()
        var loads = 0
        let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared)
        browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {})
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let resumed = await browser.awaitChatGPTInferencePrewarmResumeForTesting()
        XCTAssertEqual(resumed, id)
        source.cookies = [try cookie(value: "CHANGED_AFTER_RESUME_PREFLIGHT")]
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertNil(taken); XCTAssertNil(browser.webView(for: id))
        XCTAssertEqual(loads, 1, "A failed claim cannot refill the standby")
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
    }

    func testPrewarmClaimRejectsPartitionOnlyDriftWithoutAdoptingOrRefilling() async throws {
        for nextPartition in [nil, "https://b.example"] as [String?] {
            let source = CookieSeedStore([try cookie(partition: "https://a.example")]), destination = CookieSeedStore()
            var loads = 0
            let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
            defer { browser.shutdown() }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
            let id = try XCTUnwrap(prepared)
            source.cookies = [try cookie(partition: nextPartition)]
            let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
            XCTAssertNil(taken); XCTAssertNil(browser.webView(for: id))
            XCTAssertEqual(loads, 1); XCTAssertEqual(destination.sets.count, 1); XCTAssertTrue(source.sets.isEmpty)
            XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
        }
    }

    func testHeldResumePreflightCannotReviveOrRefillAfterLifecycleCancellation() async throws {
        for operation in ["pause", "expiry", "disable", "shutdown"] {
            let source = CookieSeedStore([try cookie()]), destination = CookieSeedStore()
            var loads = 0
            let browser = prewarmBrowser(source: source, destination: destination, maximumAgentTabs: 1, onLoad: { loads += 1 })
            defer { browser.shutdown() }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
            let id = try XCTUnwrap(prepared)
            browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {})
            source.holdReads = true
            source.cookies = [try cookie(value: "OBSOLETE_PREFLIGHT_MISMATCH")]
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            await yieldUntil { source.pendingReads.count == 1 }
            let reads = source.reads
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            browser.prepareChatGPTInferencePrewarmIfNeeded()
            XCTAssertEqual(source.reads, reads, "One explicit resume has at most one preflight")
            if operation == "pause" { browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {}) }
            else if operation == "expiry" { browser.expireChatGPTInferencePrewarmForTesting() }
            else if operation == "disable" { browser.setChatGPTInferencePrewarmingEnabled(false, admit: {}) }
            else { browser.shutdown() }
            XCTAssertEqual(browser.webView(for: id) != nil, operation == "pause", operation)
            XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 1)
            XCTAssertThrowsError(try browser.createUnloadedModelTabForTesting(), "An outstanding cookie callback retains capacity")
            browser.prepareChatGPTInferencePrewarmIfNeeded()
            source.holdReads = false; source.releaseRead(twice: true)
            _ = await browser.awaitChatGPTInferencePrewarmResumeForTesting()
            await yieldUntil { browser.pendingChatGPTInferenceCookiePreparationCount == 0 }
            XCTAssertEqual(source.reads, reads, "A cancelled resume cannot start another seed or preflight")
            XCTAssertEqual(loads, 1, operation)
            XCTAssertEqual(browser.webView(for: id) != nil, operation == "pause", operation)
            if operation != "pause" { XCTAssertTrue(browser.tabs.isEmpty, operation) }
            let unavailable = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
            XCTAssertNil(unavailable, operation)
        }
    }

    func testFreshClaimSupersedesHeldResumePreflightWithoutLateDiscardOfItsAdoptedView() async throws {
        let auth = try cookie()
        let source = CookieSeedStore([auth]), destination = CookieSeedStore()
        var loads = 0
        let browser = prewarmBrowser(source: source, destination: destination, maximumAgentTabs: 1, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared), view = try XCTUnwrap(browser.webView(for: id))
        browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {})
        source.holdReads = true
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        await yieldUntil { source.pendingReads.count == 1 }
        let preflightReads = source.reads
        let obsoleteCallback = source.pendingReads.removeFirst()
        let claim = Task { try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {}) }
        await yieldUntil { source.pendingReads.count == 1 }
        XCTAssertTrue(browser.chatGPTInferencePrewarmClaimedForTesting)
        XCTAssertEqual(source.reads, preflightReads + 1, "Claim validation is independent of the held preflight")
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 2)
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        XCTAssertEqual(source.pendingReads.count, 1, "A claimed slot cannot begin another resume preflight")
        source.holdReads = false; source.releaseRead(twice: true)
        let taken = try await claim.value
        XCTAssertEqual(taken, id); XCTAssertTrue(browser.webView(for: id) === view)
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 1)
        let obsoleteCookies = [try cookie(value: "OBSOLETE_PREFLIGHT_MISMATCH")]
        obsoleteCallback(obsoleteCookies); obsoleteCallback(obsoleteCookies)
        await yieldUntil { browser.pendingChatGPTInferenceCookiePreparationCount == 0 }
        XCTAssertTrue(browser.webView(for: id) === view, "The superseded callback cannot discard an adopted page")
        XCTAssertEqual(loads, 1); XCTAssertEqual(destination.sets.count, 1)
    }

    func testDraftPauseCannotRetainAnInFlightSeedOrClaim() async throws {
        for stage in ["seed", "claim"] {
            let source = CookieSeedStore(), destination = CookieSeedStore()
            var loads = 0
            let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
            defer { browser.shutdown() }
            var id: UUID?, claim: Task<UUID?, Error>?
            if stage == "seed" { source.holdReads = true }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            if stage == "claim" {
                let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
                id = try XCTUnwrap(prepared)
                source.holdReads = true
                claim = Task { try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {}) }
            }
            await yieldUntil { source.pendingReads.count == 1 }
            browser.setChatGPTInferencePrewarmingEnabled(false, preserveUnusedRoot: true, admit: {})
            if let id { XCTAssertNil(browser.webView(for: id)) }
            XCTAssertTrue(browser.tabs.isEmpty)
            XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 1,
                           "An issued cookie callback keeps its reservation until it drains")
            browser.prepareChatGPTInferencePrewarmIfNeeded()
            source.holdReads = false
            source.releaseRead(twice: true)
            if let claim {
                let late = try await claim.value
                XCTAssertNil(late, "A late reply cannot revive the consumed slot")
            }
            await yieldUntil { browser.pendingChatGPTInferenceCookiePreparationCount == 0 }
            XCTAssertTrue(browser.tabs.isEmpty)
            XCTAssertEqual(loads, stage == "seed" ? 0 : 1)
            let unavailable = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
            XCTAssertNil(unavailable)
        }
    }

    func testIdleBlankPrewarmCannotBeClaimedBeforeOrAfterCookieValidation() async throws {
        for duringValidation in [false, true] {
            let source = CookieSeedStore(), destination = CookieSeedStore()
            var loads = 0
            let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
            defer { browser.shutdown() }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
            let id = try XCTUnwrap(prepared)
            let view = try XCTUnwrap(browser.webView(for: id) as? CookieSeedNoNavigationView)
            let reads = source.reads
            let taken: UUID?
            if duringValidation {
                source.holdReads = true
                let task = Task { try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {}) }
                await yieldUntil { source.pendingReads.count == 1 }
                view.publishesRequestedURL = false
                source.releaseRead()
                taken = try await task.value
            } else {
                view.publishesRequestedURL = false
                taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
                XCTAssertEqual(source.reads, reads, "An idle blank page must be rejected before another cookie read")
            }
            XCTAssertNil(taken); XCTAssertNil(browser.webView(for: id))
            XCTAssertEqual(loads, 1); XCTAssertTrue(source.sets.isEmpty)
            XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
            let diagnostic = try XCTUnwrap(browser.lastInferencePrewarmUnavailableForTesting)
            XCTAssertTrue(diagnostic.hasPrefix("reason=blank_idle "))
            XCTAssertTrue(diagnostic.contains("urlPresent=false loading=false navigationPending=false"))
            XCTAssertLessThan(diagnostic.utf8.count, 512)
            let next = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(1), admit: {})
            XCTAssertNil(next); XCTAssertEqual(loads, 1, "Disposal must not retry the provider navigation")
        }
    }

    func testGenuinelyInFlightInitialNavigationRetainsItsExactWarmView() async throws {
        let browser = prewarmBrowser(source: CookieSeedStore(), destination: CookieSeedStore(), configureView: {
            $0.publishesRequestedURL = false
            $0.usesLocalNavigation = true
            $0.reportedLoading = true
        })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared)
        let view = try XCTUnwrap(browser.webView(for: id) as? CookieSeedNoNavigationView)
        XCTAssertNotNil(view.localNavigation, "The pending state requires a real WKNavigation token")
        XCTAssertNil(view.url); XCTAssertTrue(view.isLoading)
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertEqual(taken, id); XCTAssertTrue(browser.webView(for: id) === view)
        XCTAssertEqual(view.loadCount, 1); XCTAssertNil(browser.lastInferencePrewarmUnavailableForTesting)
    }

    func testNativeFailureBeforeWarmGenerationCaptureOrBeforeClaimDiscardsThePage() async throws {
        for beforeCapture in [false, true] {
            let source = CookieSeedStore(), destination = CookieSeedStore()
            var loads = 0
            let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 }, configureView: { view in
                if beforeCapture {
                    let loaded = view.onLoad
                    view.onLoad = { [weak view] in
                        loaded?()
                        guard let view else { return }
                        view.navigationDelegate?.webViewWebContentProcessDidTerminate?(view)
                    }
                }
            })
            defer { browser.shutdown() }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
            if beforeCapture { XCTAssertNil(prepared) }
            else {
                let id = try XCTUnwrap(prepared)
                // Ordinary URL policy denial records a native page error while
                // preserving its previously published root and generation.
                XCTAssertThrowsError(try browser.navigate(tabID: id, to: URL(string: "file:///not-loaded")!))
            }
            let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
            XCTAssertNil(taken); XCTAssertTrue(browser.tabs.isEmpty)
            XCTAssertEqual(loads, 1); XCTAssertTrue(source.sets.isEmpty)
            XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
            let diagnostic = try XCTUnwrap(browser.lastInferencePrewarmUnavailableForTesting)
            XCTAssertTrue(diagnostic.hasPrefix("reason=navigation_error "))
            XCTAssertTrue(diagnostic.contains("tabError=true"))
        }
    }

    func testNavigationCrossingTheCookieGateCannotReuseItsOldAdmission() async throws {
        let browser = prewarmBrowser(source: CookieSeedStore(), destination: CookieSeedStore())
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared), view = try XCTUnwrap(browser.webView(for: id))
        let root = EmbeddedBrowserSession.chatGPTInferenceEntryURL
        var crossed = false
        browser.afterChatGPTNavigationGateForTesting = {
            browser.afterChatGPTNavigationGateForTesting = nil
            crossed = true
            try? browser.navigate(tabID: id, to: root)
        }
        let admitted = await browser.admitChatGPTNavigationForTesting(tabID: id, view: view, url: root)
        XCTAssertTrue(crossed); XCTAssertFalse(admitted)
        let diagnostic = try XCTUnwrap(browser.lastChatGPTNavigationDenialForTesting)
        XCTAssertTrue(diagnostic.contains("gateChecked=true"))
        XCTAssertTrue(diagnostic.contains("entryCurrent=true pendingTargetMatches=true ticketMatches=false generationMatches=false"))
        XCTAssertLessThan(diagnostic.utf8.count, 512)
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertNil(taken); XCTAssertNil(browser.webView(for: id))
    }

    func testPrewarmClaimRejectsEligibleCookieDriftButIgnoresExcludedConversationKeys() async throws {
        for drift in ["value", "path", "conversation_only"] {
            let auth = try cookie()
            let source = CookieSeedStore([auth, try cookie("conv_key_" + conversation)]), destination = CookieSeedStore()
            let browser = prewarmBrowser(source: source, destination: destination)
            defer { browser.shutdown() }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
            let id = try XCTUnwrap(prepared)
            if drift == "value" { source.cookies = [try cookie(value: "CHANGED_PRIVATE_VALUE")] }
            else if drift == "path" { source.cookies = [try cookie(path: "/auth")] }
            else { source.cookies = [auth, try cookie("history_off_" + conversation, value: "changed")] }
            let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
            XCTAssertEqual(taken, drift == "conversation_only" ? id : nil, drift)
            XCTAssertEqual(browser.webView(for: id) != nil, drift == "conversation_only")
            XCTAssertTrue(source.sets.isEmpty)
        }
    }

    func testPrewarmDisableExpiryShutdownAndAdmissionLossCloseOnlyTheUnusedPage() async throws {
        for operation in ["disable", "expiry", "shutdown", "admission"] {
            let browser = prewarmBrowser(source: CookieSeedStore(), destination: CookieSeedStore())
            defer { browser.shutdown() }
            if operation == "expiry" { browser.setChatGPTInferencePrewarmLifetimeForTesting(.seconds(1)) }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
            let id = try XCTUnwrap(prepared)
            if operation == "disable" { browser.setChatGPTInferencePrewarmingEnabled(false, admit: {}) }
            else if operation == "expiry" { try await Task.sleep(for: .milliseconds(1_100)) }
            else if operation == "shutdown" { browser.shutdown() }
            else {
                do {
                    _ = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {
                        throw EmbeddedWebModelTransport.Failure.signInRequired
                    })
                    XCTFail("A current admission failure must propagate")
                } catch { XCTAssertEqual(error as? EmbeddedWebModelTransport.Failure, .signInRequired) }
            }
            XCTAssertNil(browser.webView(for: id), operation)
            XCTAssertTrue(browser.tabs.isEmpty)
            let next = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
            XCTAssertNil(next, "Expiry or disposal must not automatically refill")
        }
    }

    func testClaimWaitsForOneInFlightSeedAndConcurrentClaimCannotDuplicateIt() async throws {
        let source = CookieSeedStore(), destination = CookieSeedStore(); source.holdReads = true
        var loads = 0
        let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        await yieldUntil { source.pendingReads.count == 1 }
        let first = Task { try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {}) }
        await yieldUntil { browser.chatGPTInferencePrewarmClaimedForTesting }
        let second = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(2), admit: {})
        XCTAssertNil(second); XCTAssertEqual(loads, 0)
        source.holdReads = false; source.releaseRead(twice: true)
        let claimed = try await first.value
        let id = try XCTUnwrap(claimed)
        XCTAssertNotNil(browser.webView(for: id)); XCTAssertEqual(loads, 1)
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
    }

    func testClaimDeadlineDuringSeedReturnsWithoutLateNavigationAndRetainsCapacityUntilDrain() async throws {
        let source = CookieSeedStore(), destination = CookieSeedStore(); source.holdReads = true
        var loads = 0
        let browser = prewarmBrowser(source: source, destination: destination, maximumAgentTabs: 1, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        await yieldUntil { source.pendingReads.count == 1 }
        let started = ContinuousClock.now
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .milliseconds(30), admit: {})
        XCTAssertNil(taken); XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 1)
        XCTAssertThrowsError(try browser.createUnloadedModelTabForTesting())
        let maintenance = await browser.withExclusiveCookieMaintenance { _, _, _ in true }
        XCTAssertNil(maintenance); XCTAssertEqual(loads, 0)
        source.releaseRead(twice: true)
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
        XCTAssertEqual(destination.reads, 0); XCTAssertEqual(loads, 0)
        XCTAssertNoThrow(try browser.createUnloadedModelTabForTesting())
    }

    func testValidationDeadlineAndCallerCancellationRetainCallbackCapacityWithoutClaimingThePage() async throws {
        for cancelled in [false, true] {
            let source = CookieSeedStore(), destination = CookieSeedStore()
            let browser = prewarmBrowser(source: source, destination: destination, maximumAgentTabs: 1)
            defer { browser.shutdown() }
            browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
            let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
            let id = try XCTUnwrap(prepared)
            source.holdReads = true
            let started = ContinuousClock.now
            let task = Task { try await browser.takePrewarmedChatGPTInferenceTab(
                until: .now + (cancelled ? .seconds(2) : .milliseconds(30)), admit: {}) }
            await yieldUntil { source.pendingReads.count == 1 }
            if cancelled { task.cancel() }
            do {
                let value = try await task.value
                XCTAssertFalse(cancelled); XCTAssertNil(value)
            } catch { XCTAssertTrue(cancelled && error is CancellationError) }
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
            XCTAssertNil(browser.webView(for: id))
            XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 1)
            XCTAssertThrowsError(try browser.createUnloadedModelTabForTesting())
            let maintenance = await browser.withExclusiveCookieMaintenance { _, _, _ in true }
            XCTAssertNil(maintenance)
            source.releaseRead(twice: true)
            XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
            XCTAssertNoThrow(try browser.createUnloadedModelTabForTesting())
        }
    }

    func testSynchronousFinalAdmissionCannotAdoptPrewarmAfterTheCallerDeadline() async throws {
        let source = CookieSeedStore(), destination = CookieSeedStore()
        var loads = 0
        let browser = prewarmBrowser(source: source, destination: destination, onLoad: { loads += 1 })
        defer { browser.shutdown() }
        browser.setChatGPTInferencePrewarmingEnabled(true, admit: {})
        let prepared = await browser.awaitChatGPTInferencePrewarmForTesting()
        let id = try XCTUnwrap(prepared)
        var admissions = 0
        let taken = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .milliseconds(200), admit: {
            admissions += 1
            if admissions == 2 {
                // This callback is synchronous: the MainActor deadline task
                // cannot run until after the final adoption guard executes.
                Thread.sleep(forTimeInterval: 0.25)
            }
        })
        XCTAssertEqual(admissions, 2)
        XCTAssertNil(taken, "A queued timer cannot authorize adoption after the caller deadline")
        XCTAssertNil(browser.webView(for: id))
        XCTAssertEqual(loads, 1, "The discarded page must not trigger another load")
        XCTAssertEqual(browser.pendingChatGPTInferenceCookiePreparationCount, 0)
        let next = try await browser.takePrewarmedChatGPTInferenceTab(until: .now + .seconds(1), admit: {})
        XCTAssertNil(next)
    }

    func testProductionChatGPTStartUsesFreshStoreWithoutNavigatingAWebsite() async throws {
        let browser = EmbeddedBrowserSession(persistent: false)
        defer { browser.shutdown() }
        let human = try XCTUnwrap(browser.webView(for: browser.createTab()))
        let originalCookies = try [cookie(), cookie("conv_key_" + conversation), cookie("history_off_" + conversation),
                                  cookie(domain: "google.com")]
        for cookie in originalCookies {
            await withCheckedContinuation { continuation in
                human.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { continuation.resume() }
            }
        }
        var configurations: [WKWebViewConfiguration] = []
        browser.setModelViewFactoryForTesting { configuration in
            configurations.append(configuration)
            return CookieSeedNoNavigationView(frame: .zero, configuration: configuration)
        }
        let transport = EmbeddedWebModelTransport(browser: browser)
        let choice = WebsiteModelChoice(provider: "chatgpt", key: "chat/latest/instant", label: "Instant")
        let reply = try await transport.request(operation: "webProviderStart", params: JSONSerialization.data(withJSONObject: [
            "provider": "chatgpt", "modelChoice": try XCTUnwrap(choice.canonicalJSONString),
        ]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        XCTAssertNotNil(object["sessionToken"] as? String)
        XCTAssertEqual(configurations.count, 1)
        let inference = try XCTUnwrap(configurations.first?.websiteDataStore)
        XCTAssertFalse(inference === human.configuration.websiteDataStore,
                       "A fresh physical tab must not inherit the accumulated human cookie store")
        XCTAssertFalse(inference.isPersistent)
        XCTAssertEqual(browser.humanTabs.count, 1)
        let seeded = await cookies(inference)
        XCTAssertEqual(seeded.count, 1)
        XCTAssertEqual(seeded.first?.name, "session_fixture")
        XCTAssertEqual(seeded.first?.value, originalCookies[0].value)
        XCTAssertEqual(seeded.first?.isSecure, true); XCTAssertEqual(seeded.first?.isHTTPOnly, true)
        let retained = await cookies(human.configuration.websiteDataStore)
        XCTAssertEqual(retained.count, 4)
        for cookie in originalCookies {
            XCTAssertTrue(retained.contains { $0.name == cookie.name && $0.domain == cookie.domain && $0.value == cookie.value })
        }
        let secondReply = try await transport.request(operation: "webProviderStart", params: JSONSerialization.data(withJSONObject: [
            "provider": "chatgpt", "modelChoice": try XCTUnwrap(choice.canonicalJSONString),
        ]))
        XCTAssertFalse(secondReply.isEmpty)
        XCTAssertEqual(configurations.count, 2)
        XCTAssertFalse(configurations[0].websiteDataStore === configurations[1].websiteDataStore)
        XCTAssertFalse(configurations[1].websiteDataStore === human.configuration.websiteDataStore)
    }

    private func cookies(_ store: WKWebsiteDataStore) async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) } }
    }
}

@MainActor
private final class CookieSeedNoNavigationView: WKWebView {
    var onLoad: (() -> Void)?
    var publishesRequestedURL = false
    var usesLocalNavigation = false
    var reportedLoading: Bool?
    private var requestedURL: URL?
    private(set) var localNavigation: WKNavigation?
    private(set) var loadCount = 0
    override var url: URL? { publishesRequestedURL ? requestedURL : (usesLocalNavigation ? nil : super.url) }
    override var isLoading: Bool { reportedLoading ?? super.isLoading }
    override func load(_ request: URLRequest) -> WKNavigation? {
        loadCount += 1
        // Represent a settled page unless the test models a pending load.
        requestedURL = request.url == EmbeddedBrowserSession.chatGPTInferenceEntryURL
            ? URL(string: "https://chatgpt.com/") : request.url
        onLoad?()
        if usesLocalNavigation {
            // A real local navigation supplies identity without contacting a
            // provider. Its delegate is intentionally absent in this state test.
            navigationDelegate = nil
            localNavigation = super.loadHTMLString("<p>Local navigation fixture</p>", baseURL: nil)
        }
        return localNavigation
    }
}

private final class DiagnosticCookie: HTTPCookie, @unchecked Sendable {
    var replacementDomain: String?, replacementPath: String?, replacementName: String?, replacementValue: String?
    var replacementExpiry: Date?
    var missingProperties = false
    var replacementPartition: Any?
    override var domain: String { replacementDomain ?? super.domain }
    override var path: String { replacementPath ?? super.path }
    override var name: String { replacementName ?? super.name }
    override var value: String { replacementValue ?? super.value }
    override var expiresDate: Date? { replacementExpiry ?? super.expiresDate }
    override var properties: [HTTPCookiePropertyKey: Any]? {
        guard !missingProperties else { return nil }
        var result = super.properties
        if let replacementPartition { result?[.init(rawValue: "StoragePartition")] = replacementPartition }
        return result
    }
}

private final class DeadlineCookie: HTTPCookie, @unchecked Sendable {
    private let lock = NSLock()
    private var delay = false
    func armDelay() { lock.lock(); delay = true; lock.unlock() }
    override var value: String {
        lock.lock(); let sleep = delay; delay = false; lock.unlock()
        if sleep { Thread.sleep(forTimeInterval: 0.06) }
        return super.value
    }
}

@MainActor
private final class CookieSeedStore: ChatGPTInferenceCookieDestination {
    var cookies: [HTTPCookie]
    var sets: [HTTPCookie] = []
    var reads = 0
    var holdReads = false, holdSets = false, dropWrites = false
    var writeTransform: ((HTTPCookie) -> HTTPCookie)?
    var pendingReads: [@MainActor ([HTTPCookie]) -> Void] = []
    var pendingSets: [(HTTPCookie, @MainActor () -> Void)] = []
    init(_ cookies: [HTTPCookie] = []) { self.cookies = cookies }
    func read(_ completion: @escaping @MainActor ([HTTPCookie]) -> Void) {
        reads += 1
        if holdReads { pendingReads.append(completion) } else { completion(cookies) }
    }
    func set(_ cookie: HTTPCookie, completion: @escaping @MainActor () -> Void) {
        sets.append(cookie)
        if holdSets { pendingSets.append((cookie, completion)) }
        else { if !dropWrites { cookies.append(writeTransform?(cookie) ?? cookie) }; completion() }
    }
    func releaseRead(twice: Bool = false) {
        let callback = pendingReads.removeFirst(), snapshot = cookies
        callback(snapshot); if twice { callback(snapshot) }
    }
    func releaseSet(twice: Bool = false) {
        let (cookie, callback) = pendingSets.removeFirst()
        if !dropWrites { cookies.append(cookie) }
        callback(); if twice { callback() }
    }
}
