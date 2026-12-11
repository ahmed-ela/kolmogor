#if KOLMOGOR_PHONE_PASSKEYS || KOLMOGOR_CHATGPT_BROWSER
import AppKit
import PhoneBrowser
import SwiftUI

#if KOLMOGOR_CHATGPT_BROWSER
/// The tab owns the renderer so switching tabs, layouts or windows keeps drafts alive.
@MainActor @Observable
final class ChatGPTWorkspaceBrowser {
    let view = KPBrowserView(frame: .zero)
    private(set) var origin = "Connecting…"
    private(set) var canGoBack = false

    init(updateHistory: @escaping @MainActor (Bool) -> Void) {
        view.onLocation = { [weak self] label, available in
            self?.origin = label
            self?.canGoBack = available
            updateHistory(available)
        }
    }

    func close() {
        view.closeBrowser()
    }
}

/// Show the actual verification origin while WebKit waits underneath.
struct PhoneVerificationOrigin: View {
    let browser: ChatGPTWorkspaceBrowser

    var body: some View {
        Label(browser.origin, systemImage: "person.badge.key")
            .font(.callout).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .accessibilityIdentifier("chatgpt-verification-origin")
    }
}

struct ChatGPTWorkspaceControls: View {
    let browser: ChatGPTWorkspaceBrowser

    var body: some View {
        HStack(spacing: 12) {
            Button { browser.view.goBack() } label: { Image(systemName: "chevron.left") }
                .help("Go back").accessibilityLabel("Go back").disabled(!browser.canGoBack)
            Button { browser.view.reload() } label: { Image(systemName: "arrow.clockwise") }
                .help("Reload").accessibilityLabel("Reload")
            Label(browser.origin, systemImage: "person.badge.key")
                .font(.callout).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("Your ChatGPT profile is separate from regular browsing and agent accounts.")
            if browser.origin != "chatgpt.com" {
                Button("Start over") { browser.view.restart() }
                    .help("Restart ChatGPT sign-in without clearing this profile")
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8)
        .accessibilityIdentifier("chatgpt-workspace-controls")
    }
}

struct ChatGPTWorkspacePage: View {
    let browser: ChatGPTWorkspaceBrowser
    let blocked: Bool

    var body: some View {
        VStack(spacing: 0) {
            if browser.origin == "auth.openai.com" || browser.origin == "accounts.google.com" {
                Label("To use a passkey, choose a phone or tablet and scan the QR code.", systemImage: "iphone.gen3")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                Divider()
            }
            ChatGPTPageHost(view: browser.view, blocked: blocked)
                .accessibilityIdentifier("chatgpt-workspace-page")
        }
    }
}

/// Only the containing view is disposable. Reparenting a live browser must
/// not let an old SwiftUI host tear down the new host's child.
struct ChatGPTPageHost: NSViewRepresentable {
    let view: KPBrowserView
    let blocked: Bool

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        view.removeFromSuperview()
        view.isHidden = blocked
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard view.superview === container, view.isHidden != blocked else { return }
        if blocked, let focused = view.window?.firstResponder as? NSView, focused.isDescendant(of: view) {
            view.window?.makeFirstResponder(nil)
        }
        view.isHidden = blocked
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        container.subviews.first?.removeFromSuperview()
    }
}
#else
@MainActor enum PhonePasskeyTabsRequest {
    static let show = Notification.Name("Kolmogor.OpenPhonePasskeyTab")
    static func open() { NotificationCenter.default.post(name: show, object: nil) }
}

/// A human-only tab. WebKit's bridge, URL history and model tools never receive a page handle.
struct PhonePasskeyTabs<Workspace: View>: View {
    @ViewBuilder let workspace: () -> Workspace
    @State private var showingChat = true
    @State private var hasTab = true
    @State private var origin = "Connecting…"
    @State private var canGoBack = false
    @State private var browser = KPBrowserView(frame: .zero)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Active tab", selection: $showingChat) {
                    Label("Workspace", systemImage: "sidebar.left").tag(false)
                    Label("ChatGPT", systemImage: "message").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .onChange(of: showingChat) { _, selected in if selected { hasTab = true } }
                if showingChat {
                    Divider().frame(height: 17)
                    Button { browser.goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(!canGoBack).help("Go back").accessibilityLabel("Go back")
                    Button { browser.reload() } label: { Image(systemName: "arrow.clockwise") }
                        .keyboardShortcut("r").help("Reload").accessibilityLabel("Reload")
                    Text(origin).font(.callout).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Start over") { browser.restart() }.help("Return to ChatGPT without transferring a login from another tab")
                    Button { close() } label: { Image(systemName: "xmark") }
                        .help("Close ChatGPT tab").accessibilityLabel("Close ChatGPT tab").keyboardShortcut("w")
                } else {
                    Spacer()
                    Text("Preview workspace · Agents and sync are off").foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.borderless).padding(.horizontal, 16).frame(height: 44)
            Divider()
            if showingChat {
                HStack(spacing: 8) {
                    Image(systemName: "iphone.gen3")
                    Text("At the passkey prompt, choose a phone or tablet and scan the QR code. Sign-in stays in this tab’s profile.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }.foregroundStyle(.secondary).font(.callout).padding(.horizontal, 16).padding(.vertical, 9)
                Divider()
            }
            ZStack {
                if !showingChat { workspace() }
                if hasTab {
                    PhoneBrowserHost(view: browser, origin: $origin, canGoBack: $canGoBack, active: showingChat)
                        .allowsHitTesting(showingChat).accessibilityHidden(!showingChat)
                }
            }
        }
        .frame(minWidth: 740, minHeight: 540)
        .onReceive(NotificationCenter.default.publisher(for: PhonePasskeyTabsRequest.show)) { _ in
            hasTab = true
            showingChat = true
        }
    }

    private func close() {
        browser.closeBrowser()
        browser = KPBrowserView(frame: .zero)
        origin = "Connecting…"
        canGoBack = false
        hasTab = false
        showingChat = false
    }
}

private struct PhoneBrowserHost: NSViewRepresentable {
    let view: KPBrowserView
    @Binding var origin: String
    @Binding var canGoBack: Bool
    let active: Bool

    func makeNSView(context: Context) -> KPBrowserView {
        view.onLocation = { [location = $origin, back = $canGoBack] label, available in
            location.wrappedValue = label
            back.wrappedValue = available
        }
        return view
    }
    func updateNSView(_ view: KPBrowserView, context: Context) {
        if view.isHidden != !active {
            if !active, let focused = view.window?.firstResponder as? NSView, focused.isDescendant(of: view) {
                view.window?.makeFirstResponder(nil)
            }
            view.isHidden = !active
        }
    }
    static func dismantleNSView(_ view: KPBrowserView, coordinator: ()) {
        view.onLocation = nil
        view.closeBrowser()
    }
}
#endif
#endif
