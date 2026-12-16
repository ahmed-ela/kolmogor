import AppKit
import Darwin
import Foundation
import Network
import PDFKit
import WebKit
import XCTest
@testable import Computa

// WebKit creates PDF controls only for a visible document. Keep the fixture offscreen.
private final class PDFTestPanel: NSPanel {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { [.visible] }
    override var isVisible: Bool { true }
}

@MainActor
final class BrowserDownloadsTests: XCTestCase {
    func testFilenameSanitizationBlocksTraversalDotfilesBiDiAndLongNames() {
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("../../.zshrc"), "zshrc")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("..\\..\\evil\\payload.command"), "payload.command")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("/etc/passwd"), "passwd")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename(".DS_Store"), "DS_Store")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("...hidden.txt"), "hidden.txt")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("a:b/c\\d.pdf"), "d.pdf")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("folder:report.pdf"), "folder-report.pdf")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("hello\u{0000}\r\n\tworld.txt"), "hello world.txt")

        // Unicode RTLO U+202E extension spoofing ("invoice_<RTLO>fdp.command")
        let spoofed = BrowserDownloadPolicy.sanitizeFilename("invoice_\u{202E}fdp.command")
        XCTAssertEqual(spoofed, "invoice_fdp.command")
        XCTAssertFalse(spoofed.unicodeScalars.contains { $0.value == 0x202E })
        XCTAssertTrue(BrowserDownloadPolicy.isDangerousFilename(spoofed))

        // Empty / dot fallbacks + safe-only MIME inference (never infers executable extensions)
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("", mimeType: "application/pdf"), "download.pdf")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename("..", mimeType: "text/csv; charset=utf-8"), "download.csv")
        XCTAssertEqual(BrowserDownloadPolicy.sanitizeFilename(".", mimeType: "application/x-sh"), "download")

        // Overlong filename stays within APFS safe byte ceiling while preserving real extension
        let longName = String(repeating: "a", count: 320) + ".command"
        let sanitizedLong = BrowserDownloadPolicy.sanitizeFilename(longName)
        XCTAssertLessThanOrEqual(sanitizedLong.utf8.count, BrowserDownloadPolicy.maxFilenameUTF8Bytes)
        XCTAssertTrue(sanitizedLong.hasSuffix(".command"))
        XCTAssertTrue(BrowserDownloadPolicy.isDangerousFilename(sanitizedLong))
    }

    func testDownloadURLPolicyAllowsValidHTTPBlobDataAndBlocksUnsafeSchemesAndMixedContent() throws {
        let httpsPage = try XCTUnwrap(URL(string: "https://docs.example.com/edit"))
        let httpLoopback = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/file.pdf"))
        let httpRemote = try XCTUnwrap(URL(string: "http://cdn.example.com/file.pdf"))

        XCTAssertNoThrow(try EmbeddedBrowserURLPolicy.validateDownload(try XCTUnwrap(URL(string: "https://cdn.example.com/a.pdf")), from: httpsPage))
        XCTAssertNoThrow(try EmbeddedBrowserURLPolicy.validateDownload(httpLoopback, from: httpsPage))
        XCTAssertNoThrow(try EmbeddedBrowserURLPolicy.validateDownload(try XCTUnwrap(URL(string: "blob:https://docs.example.com/1234-5678")), from: httpsPage))
        XCTAssertNoThrow(try EmbeddedBrowserURLPolicy.validateDownload(try XCTUnwrap(URL(string: "data:text/csv;base64,YSxi")), from: httpsPage))

        // Reject blob:/data: without a valid http(s) parent page, and reject unsafe schemes or credentials.
        for bad in [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "ftp://example.com/archive.zip",
            "https://user:secret@example.com/file.pdf",
            "blob:file:///etc/passwd",
            "blob:null/1234",
        ] {
            XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.validateDownload(try XCTUnwrap(URL(string: bad)), from: httpsPage), bad)
        }
        XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.validateDownload(try XCTUnwrap(URL(string: "data:text/plain,hi")), from: nil))
        XCTAssertThrowsError(try EmbeddedBrowserURLPolicy.validateDownload(try XCTUnwrap(URL(string: "blob:https://docs.example.com/1")), from: URL(string: "about:blank")))

        // RFC 6266 Content-Disposition type token check without false-matching filenames.
        XCTAssertTrue(EmbeddedBrowserURLPolicy.isAttachmentDisposition("attachment; filename=\"a.pdf\""))
        XCTAssertTrue(EmbeddedBrowserURLPolicy.isAttachmentDisposition("  ATTACHMENT "))
        XCTAssertFalse(EmbeddedBrowserURLPolicy.isAttachmentDisposition("inline; filename=\"my-attachment.pdf\""))
        XCTAssertFalse(EmbeddedBrowserURLPolicy.isAttachmentDisposition(nil))

        // Mixed-content detection excludes loopback.
        XCTAssertTrue(EmbeddedBrowserURLPolicy.isMixedContentDownload(httpRemote, from: httpsPage))
        XCTAssertFalse(EmbeddedBrowserURLPolicy.isMixedContentDownload(httpLoopback, from: httpsPage))
        XCTAssertFalse(EmbeddedBrowserURLPolicy.isMixedContentDownload(try XCTUnwrap(URL(string: "https://cdn.example.com/a.pdf")), from: httpsPage))
    }

    func testDangerousFileAndMagicByteClassification() throws {
        for dangerous in ["installer.pkg", "app.dmg", "run.command", "script.sh", "link.webloc", "profile.mobileconfig", "tool.exe", "applet.jar", "auto.workflow", "a.pdf.scpt"] {
            XCTAssertTrue(BrowserDownloadPolicy.isDangerousFilename(dangerous), dangerous)
        }
        for safe in ["report.pdf", "photo.png", "doc.docx", "data.csv", "notes.txt", "archive.zip", "movie.mp4"] {
            XCTAssertFalse(BrowserDownloadPolicy.isDangerousFilename(safe), safe)
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorMagicTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let macho = dir.appendingPathComponent("macho.bin")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00]).write(to: macho)
        XCTAssertTrue(BrowserDownloadPolicy.hasExecutableMagicBytes(at: macho, sanitizedFilename: "report.pdf"))

        let shebang = dir.appendingPathComponent("script")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: shebang)
        XCTAssertTrue(BrowserDownloadPolicy.hasExecutableMagicBytes(at: shebang, sanitizedFilename: "readme"))
        XCTAssertFalse(BrowserDownloadPolicy.hasExecutableMagicBytes(at: shebang, sanitizedFilename: "notes.txt"))

        let plainPDF = dir.appendingPathComponent("plain.pdf")
        try Data("%PDF-1.7\n".utf8).write(to: plainPDF)
        XCTAssertFalse(BrowserDownloadPolicy.hasExecutableMagicBytes(at: plainPDF, sanitizedFilename: "plain.pdf"))

        let httpsPage = try XCTUnwrap(URL(string: "https://example.com/page"))
        let httpRemote = try XCTUnwrap(URL(string: "http://downloads.example.com/file.pdf"))
        let httpDanger = try XCTUnwrap(URL(string: "http://downloads.example.com/setup.pkg"))
        let httpsSafe = try XCTUnwrap(URL(string: "https://downloads.example.com/file.pdf"))
        XCTAssertEqual(BrowserDownloadPolicy.classifyWarning(filename: "file.pdf", downloadURL: httpRemote, pageURL: httpsPage), .insecureDownload)
        XCTAssertEqual(BrowserDownloadPolicy.classifyWarning(filename: "setup.pkg", downloadURL: httpDanger, pageURL: httpsPage), .dangerousAndInsecure)
        XCTAssertEqual(BrowserDownloadPolicy.classifyWarning(filename: "setup.pkg", downloadURL: httpsSafe, pageURL: httpsPage), .dangerousFile)
        XCTAssertNil(BrowserDownloadPolicy.classifyWarning(filename: "file.pdf", downloadURL: httpsSafe, pageURL: httpsPage, stagedFileURL: plainPDF))
    }

    func testQuarantineAtomicFinalizationCollisionAvoidanceAndSymlinkDefense() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorFinalizeTest-\(UUID().uuidString)", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let downloadsDir = root.appendingPathComponent("Downloads", isDirectory: true)
        let decoy = root.appendingPathComponent("decoy-outside.txt")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("DO_NOT_OVERWRITE".utf8).write(to: decoy)
        let existing = downloadsDir.appendingPathComponent("report.pdf")
        try Data("EXISTING_FILE".utf8).write(to: existing)
        // Plant a symlink at "report (1).pdf" pointing outside Downloads.
        let symlink = downloadsDir.appendingPathComponent("report (1).pdf")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: decoy)

        let stagedFile = staging.appendingPathComponent("payload.download")
        try Data("%PDF-1.7 new download".utf8).write(to: stagedFile)
        // Deliberately set +x on staging file to verify finalization strips execute bits.
        XCTAssertEqual(stagedFile.path.withCString { chmod($0, 0o755) }, 0)

        let finalURL = try BrowserDownloadFileSecurity.finalizeStagedFile(
            at: stagedFile,
            filename: "report.pdf",
            into: downloadsDir,
            downloadURL: URL(string: "https://files.example.com/report.pdf"),
            pageURL: URL(string: "https://app.example.com/doc"),
            notifyDock: false
        )

        XCTAssertEqual(finalURL.lastPathComponent, "report (2).pdf")
        XCTAssertEqual(try Data(contentsOf: finalURL), Data("%PDF-1.7 new download".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedFile.path), "Staged file must be removed after finalization")
        XCTAssertEqual(try Data(contentsOf: existing), Data("EXISTING_FILE".utf8), "Existing file must never be overwritten")
        XCTAssertEqual(try Data(contentsOf: decoy), Data("DO_NOT_OVERWRITE".utf8), "Symlink target must never be overwritten")

        // Verify fail-closed Gatekeeper quarantine attribute and stripped execute bits.
        XCTAssertTrue(BrowserDownloadFileSecurity.hasQuarantineAttribute(at: finalURL))
        let attrs = try FileManager.default.attributesOfItem(atPath: finalURL.path)
        let posix = try XCTUnwrap((attrs[.posixPermissions] as? NSNumber)?.intValue)
        XCTAssertEqual(posix & 0o111, 0, "Downloaded files must never keep execute permissions")

        // Verify Spotlight kMDItemWhereFroms metadata was written.
        let whereFromSize = finalURL.path.withCString { path in
            getxattr(path, "com.apple.metadata:kMDItemWhereFroms", nil, 0, 0, XATTR_NOFOLLOW)
        }
        XCTAssertGreaterThan(whereFromSize, 0)
    }

    private func makePDF() throws -> Data {
        let pdf = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 540, height: 700)
        let consumer = try XCTUnwrap(CGDataConsumer(data: pdf))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for index in 1...2 {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 55, y: 550)
            let line = NSAttributedString(string: "Kolmogor PDF check, page \(index)", attributes: [.font: NSFont.systemFont(ofSize: 21)])
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.endPDFPage()
        }
        context.closePDF()
        return pdf as Data
    }

    func testInlinePDFToolbarSavesDisplayedDocument() async throws {
        try await checkPDFToolbar(inFrame: false)
    }

    func testInlinePDFToolbarInFrame() async throws {
        try await checkPDFToolbar(inFrame: true)
    }

    private func checkPDFToolbar(inFrame: Bool) async throws {
        let pdf = try makePDF()
        let server = try DownloadFixtureHTTPServer(inlinePDF: pdf)
        let base = try await server.start()
        let source = base.appendingPathComponent("content.pdf")
        let url = inFrame ? base.appendingPathComponent("viewer") : source
        defer { server.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dest = root.appendingPathComponent("Downloads", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = EmbeddedBrowserSession(
            persistent: false, defaults: isolatedTestPreferences(),
            downloadDestinationDirectory: { dest }, downloadStagingDirectory: root.appendingPathComponent("Staging")
        )
        defer { session.shutdown() }
        let tab = try session.createTab()
        let view = try XCTUnwrap(session.webView(for: tab))
        let panel = PDFTestPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                 styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let host = EmbeddedBrowserPageContainer()
        panel.contentView = host
        host.update(session: session, tabID: tab, webView: view, interactionBlocked: false, suppressesAutoFocus: true)
        try session.navigate(tabID: tab, to: url)
        func saveButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.action == NSSelectorFromString("saveAction") { return button }
            for child in view.subviews {
                if let button = saveButton(in: child) { return button }
            }
            return nil
        }
        try await waitUntil("WebKit shows its PDF toolbar") {
            view.url == url && !view.isLoading && saveButton(in: view) != nil
        }
        let button = try XCTUnwrap(saveButton(in: view))
        XCTAssertTrue(button.isEnabled)
        // No second request can succeed. A toolbar save must use the displayed bytes.
        server.stop()
        button.performClick(nil)
        try await waitUntil("Toolbar save completes") { session.downloads.items.first?.isTerminal == true }
        let item = try XCTUnwrap(session.downloads.items.first)
        guard case .completed(let output) = item.state else { return XCTFail("Save failed: \(item.state)") }
        XCTAssertEqual(session.downloads.items.count, 1)
        XCTAssertGreaterThan(session.downloads.presentationNonce, 0)
        XCTAssertEqual(item.downloadURL, source)
        XCTAssertEqual(item.pageURL, url)
        XCTAssertEqual(output.lastPathComponent, "research.pdf")
        XCTAssertEqual(try Data(contentsOf: output), pdf)
        XCTAssertTrue(BrowserDownloadFileSecurity.hasQuarantineAttribute(at: output))
        let document = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(document.pageCount, 2)
        XCTAssertTrue(document.page(at: 1)?.string?.contains("page 2") == true)
        XCTAssertEqual(view.url, url)

        // A tool mutation disqualifies the same document, including the native toolbar.
        let generation = try XCTUnwrap(session.documentGeneration(for: tab))
        _ = try session.prepareToolMutation(tabID: tab, generation: generation)
        let nonce = session.downloads.presentationNonce
        button.performClick(nil)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(session.downloads.presentationNonce, nonce)
        XCTAssertTrue(session.downloads.multiDownloadPrompts.isEmpty)
        XCTAssertEqual(session.downloads.items.count, 1)
    }

    func testDisplayedPDFUsesSharedDownloadPolicyAndCleansUpOnCancel() async throws {
        let pdf = try makePDF()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dest = root.appendingPathComponent("Downloads", isDirectory: true)
        let staging = root.appendingPathComponent("Staging", isDirectory: true)
        let manager = BrowserDownloadManager(destinationDirectory: { dest }, stagingRootDirectory: staging, notifyDock: false)
        defer { manager.shutdown() }
        let source = try XCTUnwrap(URL(string: "https://files.example.com/content"))
        let origin = try XCTUnwrap(BrowserDownloadPolicy.originKey(for: source))
        func save() {
            manager.saveDisplayedPDF(pdf, suggestedFilename: "../.research.pdf", originatingURL: source, pageURL: source)
        }
        save()
        let cancelled = try XCTUnwrap(manager.items.first)
        manager.cancelDownload(cancelled.id)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(manager.activeCount, 0)
        save()
        XCTAssertEqual(manager.multiDownloadPrompts.first?.pendingCount, 1)
        manager.allowOriginDownloads(origin)
        try await waitUntil("Held PDF completes") { manager.items.first?.state == .completed(dest.appendingPathComponent("research.pdf")) }
        save()
        try await waitUntil("Duplicate PDF completes") { manager.items.first?.state == .completed(dest.appendingPathComponent("research (1).pdf")) }
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("research.pdf")), pdf)
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("research (1).pdf")), pdf)

        manager.blockOriginDownloads(origin)
        save()
        guard case .failed = manager.items.first?.state else { return XCTFail("Blocked origin saved a PDF") }
        manager.allowOriginDownloads(origin)
        manager.saveDisplayedPDF(Data("not a document".utf8), suggestedFilename: "broken.pdf", originatingURL: source, pageURL: source)
        guard case .failed = manager.items.first?.state else { return XCTFail("Missing PDF payload was accepted") }
        manager.saveDisplayedPDF(pdf, suggestedFilename: "invalid.pdf", originatingURL: URL(fileURLWithPath: "/tmp"), pageURL: source)
        guard case .failed = manager.items.first?.state else { return XCTFail("Invalid source was accepted") }
        save()
        manager.shutdown()
        XCTAssertEqual(manager.items.first?.state, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dest.path).sorted(), ["research (1).pdf", "research.pdf"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    func testRealWebKitHTTPBlobDangerousPopupAndMultiDownloadSecurityFlow() async throws {
        let server = try DownloadFixtureHTTPServer()
        let baseURL = try await server.start()
        defer { server.stop() }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorWebKitDL-\(UUID().uuidString)", isDirectory: true)
        let destDir = root.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = root.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = EmbeddedBrowserSession(
            persistent: false,
            downloadDestinationDirectory: { destDir },
            downloadStagingDirectory: stagingDir
        )
        defer { session.shutdown() }

        let tabID = try session.createTab(url: baseURL)
        try await session.waitForHumanTabReady(id: tabID, until: .now + .seconds(10))
        let view = try XCTUnwrap(session.webView(for: tabID))

        // 1. Safe HTTP attachment download -> auto-completes with quarantine in destDir.
        _ = try await view.evaluateJavaScript("document.getElementById('safe-link').click(); true")
        try await waitUntil("Safe attachment download completes") {
            session.downloads.items.contains { item in
                if case .completed(let url) = item.state, url.lastPathComponent == "quarterly-report.pdf" { return true }
                return false
            }
        }
        let savedPDF = destDir.appendingPathComponent("quarterly-report.pdf")
        XCTAssertEqual(try Data(contentsOf: savedPDF), Data("%PDF-1.7 SAFE_REPORT".utf8))
        XCTAssertTrue(BrowserDownloadFileSecurity.hasQuarantineAttribute(at: savedPDF))
        XCTAssertNil(session.errorMessage, "Converting a navigation to a download must not show a Frame load interrupted error")

        // 2. Rapid 2nd download from same origin triggers multi-download prompt (held before writing bytes).
        _ = try await view.evaluateJavaScript("document.getElementById('blob-link').click(); true")
        try await waitUntil("Multi-download prompt appears") {
            !session.downloads.multiDownloadPrompts.isEmpty
        }
        let prompt = try XCTUnwrap(session.downloads.multiDownloadPrompts.first)
        XCTAssertEqual(prompt.pendingCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("exported-notes.txt").path))

        // Allow this origin -> held blob download proceeds and saves with quarantine.
        session.downloads.allowOriginDownloads(prompt.id)
        try await waitUntil("Held blob download completes") {
            session.downloads.items.contains { item in
                if case .completed(let url) = item.state, url.lastPathComponent == "exported-notes.txt" { return true }
                return false
            }
        }
        let savedBlob = destDir.appendingPathComponent("exported-notes.txt")
        XCTAssertEqual(try Data(contentsOf: savedBlob), Data("BLOB_EXPORT_CONTENT".utf8))
        XCTAssertTrue(BrowserDownloadFileSecurity.hasQuarantineAttribute(at: savedBlob))

        // 3. Dangerous .command download -> held in staging awaiting explicit Keep/Discard.
        _ = try await view.evaluateJavaScript("document.getElementById('danger-link').click(); true")
        try await waitUntil("Dangerous download awaits confirmation") {
            session.downloads.items.contains { item in
                if case .awaitingConfirmation(.dangerousFile) = item.state, item.filename == "installer.command" { return true }
                return false
            }
        }
        let dangerItem = try XCTUnwrap(session.downloads.items.first { $0.filename == "installer.command" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("installer.command").path),
                       "Dangerous file must stay out of Downloads until explicitly approved")
        let stagedDanger = try XCTUnwrap(dangerItem.stagedFileURL)
        XCTAssertTrue(BrowserDownloadFileSecurity.hasQuarantineAttribute(at: stagedDanger),
                      "Dangerous file must already be quarantined while staged")

        // Discard deletes the staged file and leaves Downloads untouched.
        session.downloads.discardDownload(dangerItem.id)
        XCTAssertEqual(dangerItem.state, .discarded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedDanger.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("installer.command").path))

        // Trigger dangerous download again and explicitly Keep anyway.
        _ = try await view.evaluateJavaScript("document.getElementById('danger-link').click(); true")
        try await waitUntil("Second dangerous download awaits confirmation") {
            session.downloads.items.contains { item in
                if case .awaitingConfirmation(.dangerousFile) = item.state, item.id != dangerItem.id { return true }
                return false
            }
        }
        let keepItem = try XCTUnwrap(session.downloads.items.first { $0.id != dangerItem.id && $0.filename == "installer.command" })
        session.downloads.keepDownload(keepItem.id)
        guard case .completed(let keptURL) = keepItem.state else {
            XCTFail("Expected kept download to complete, got \(keepItem.state)")
            return
        }
        XCTAssertEqual(keptURL.lastPathComponent, "installer.command")
        XCTAssertTrue(BrowserDownloadFileSecurity.hasQuarantineAttribute(at: keptURL))
        let keptAttrs = try FileManager.default.attributesOfItem(atPath: keptURL.path)
        XCTAssertEqual(((keptAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111, 0)

        // 4. Unsupported redirect (302 -> file:///etc/passwd) is blocked cleanly.
        let countBeforeBadRedirect = session.downloads.items.count
        _ = try await view.evaluateJavaScript("document.getElementById('bad-redirect-link').click(); true")
        try await waitUntil("Bad redirect download fails") {
            session.downloads.items.count > countBeforeBadRedirect
                && session.downloads.items.contains { if case .failed = $0.state { return true }; return false }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("passwd").path))

        // 5. Blank target=_blank popup download returns to opener and auto-closes empty popup tab.
        let tabsBeforePopup = session.humanTabs.count
        let countBeforePopup = session.downloads.items.count
        _ = try await view.evaluateJavaScript("document.getElementById('popup-dl-link').click(); true")
        try await waitUntil("Popup download finishes and blank popup auto-closes") {
            session.downloads.items.count > countBeforePopup
                && session.downloads.items.first.map { if case .completed = $0.state { return true }; return false } == true
                && session.humanTabs.count == tabsBeforePopup
                && session.selectedTabID == tabID
        }
    }

    func testModelOwnedToolOwnedAndBorrowedTabsCannotDownload() async throws {
        let server = try DownloadFixtureHTTPServer()
        let baseURL = try await server.start()
        defer { server.stop() }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KolmogorBlockedDL-\(UUID().uuidString)", isDirectory: true)
        let destDir = root.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = root.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = EmbeddedBrowserSession(
            persistent: false,
            downloadDestinationDirectory: { destDir },
            downloadStagingDirectory: stagingDir
        )
        let hostWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 768),
                                  styleMask: [], backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        let hostView = EmbeddedModelRenderContainer(session: session)
        hostView.frame = NSRect(x: 0, y: 0, width: 1024, height: 768)
        hostWindow.contentView = hostView
        session.installModelRenderHost(hostView)
        defer { session.shutdown(); hostWindow.close() }

        let attachmentURL = baseURL.appendingPathComponent("safe.pdf")

        // 1. Tool-owned background tab cannot download.
        let toolTabID = try session.createToolTab(url: baseURL)
        try await session.waitForHumanTabReady(id: toolTabID, until: .now + .seconds(10))
        try session.navigate(tabID: toolTabID, to: attachmentURL)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(session.downloads.items.isEmpty)

        // 2. Human tab borrowed under a tool render lease cannot download.
        let humanTabID = try session.createTab(url: baseURL)
        try await session.waitForHumanTabReady(id: humanTabID, until: .now + .seconds(10))
        let lease = try session.acquireToolRendering(tabID: humanTabID)
        try session.navigate(tabID: humanTabID, to: attachmentURL)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(session.downloads.items.isEmpty)
        session.releaseToolRendering(tabID: humanTabID, lease: lease)

        // 3. Human document touched by a browser tool mutation cannot download until replacement document commits.
        let gen = try XCTUnwrap(session.documentGeneration(for: humanTabID))
        _ = try session.prepareToolMutation(tabID: humanTabID, generation: gen)
        let humanView = try XCTUnwrap(session.webView(for: humanTabID))
        _ = try await humanView.evaluateJavaScript("document.getElementById('safe-link').click(); true")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(session.downloads.items.isEmpty)

        let savedFiles = try FileManager.default.contentsOfDirectory(atPath: destDir.path)
        XCTAssertTrue(savedFiles.isEmpty, "Ineligible tabs must never write files to Downloads: \(savedFiles)")
    }

    private func waitUntil(_ description: @autoclosure () -> String, timeout: Duration = .seconds(8), condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for: \(description())")
    }
}

private final class DownloadFixtureHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "BrowserDownloadsTests.HTTP")

    private let inlinePDF: Data

    init(inlinePDF: Data = Data()) throws {
        self.inlinePDF = inlinePDF
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
    }

    func start() async throws -> URL {
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    guard let port = listener.port else { return }
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: port.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/")!
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        let inlinePDF = self.inlinePDF
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
            guard let data, let text = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = text.components(separatedBy: "\r\n").first ?? ""
            let path = firstLine.components(separatedBy: " ").dropFirst().first ?? "/"
            let response: String
            switch path {
            case "/viewer":
                let body = #"<iframe src="/content.pdf" width="820" height="540"></iframe>"#
                response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            case "/content.pdf":
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\nContent-Disposition: inline; filename=\"research.pdf\"\r\nContent-Length: \(inlinePDF.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + inlinePDF, completion: .contentProcessed { _ in connection.cancel() })
                return
            case "/safe.pdf":
                let body = "%PDF-1.7 SAFE_REPORT"
                response = "HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\nContent-Disposition: attachment; filename=\"quarterly-report.pdf\"\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            case "/danger.command":
                let body = "#!/bin/sh\necho safe-fixture\n"
                response = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"installer.command\"\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            case "/redirect-bad":
                response = "HTTP/1.1 302 Found\r\nLocation: file:///etc/passwd\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            default:
                let body = """
                <!doctype html><html><body>
                <a id="safe-link" href="/safe.pdf">Download PDF</a>
                <a id="danger-link" href="/danger.command">Download Installer</a>
                <a id="bad-redirect-link" href="/redirect-bad" download="passwd">Bad Redirect</a>
                <a id="popup-dl-link" href="/safe.pdf" target="_blank">Popup Download</a>
                <a id="blob-link" download="exported-notes.txt">Export Blob</a>
                <script>
                  document.getElementById('blob-link').href = URL.createObjectURL(new Blob(['BLOB_EXPORT_CONTENT'], {type:'text/plain'}));
                </script>
                </body></html>
                """
                response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            }
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
