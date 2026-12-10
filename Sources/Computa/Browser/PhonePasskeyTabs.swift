#if KOLMOGOR_PHONE_PASSKEYS
import AppKit
import PhoneBrowser
import SwiftUI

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
