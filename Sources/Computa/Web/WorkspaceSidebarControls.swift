import AppKit
import SwiftUI

struct SidebarRailGeometry: Codable, Equatable, Sendable {
    let width: CGFloat
    let iconCenter: CGFloat

    static let compact = Self(width: 44, iconCenter: 22)
}

@MainActor
final class SidebarRail: NSResponder {
    static let expandedWidth: CGFloat = 230
    static let transitionDuration: TimeInterval = 0.14
    static let transitionCurve = UnitCurve.bezier(
        startControlPoint: .init(x: 0.65, y: 0), endControlPoint: .init(x: 0.35, y: 1)
    )
    var onHover: (Bool) -> Void = { _ in }
    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }
}

struct LeadingTitlebarControls: View {
    let state: AppState
    let tabs: WorkspaceTabs
    let showsNewChat: Bool
    let onNewChat: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            SidebarTitlebarToggle(state: state, tabs: tabs)
            if showsNewChat {
                NewChatTitlebarButton(state: state, tabs: tabs, action: onNewChat)
            }
        }
    }
}

struct SidebarTitlebarToggle: View {
    let state: AppState
    let tabs: WorkspaceTabs

    var body: some View {
        let label = tabs.effectiveSidebarCollapsed ? "Expand agent sidebar" : "Collapse agent sidebar"
        Button {
            state.workspaceWindows.withWindow(tabs) { state.isTaskSidebarCollapsed.toggle() }
        } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 16.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 31, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("task-sidebar-toggle")
        .accessibilityLabel(label)
        .help(label)
        .disabled(tabs.presentedSheet != nil || state.approvalGateBlocksInteraction)
    }
}

struct NewChatTitlebarButton: View {
    let state: AppState
    let tabs: WorkspaceTabs
    let action: () -> Void

    var body: some View {
        let hidden = tabs.presentedSheet != nil || tabs.showsPrimaryBrowser
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 16.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 31, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("chat-new")
        .accessibilityLabel("New agent")
        .help("New agent (⇧⌘N)")
        .opacity(hidden ? 0 : 1)
        .allowsHitTesting(!hidden)
        .disabled(hidden || state.approvalGateBlocksInteraction)
    }
}

struct BrowserHistoryButtons: View {
    let session: EmbeddedBrowserSession
    let selectedTab: EmbeddedBrowserTab?
    var scale: CGFloat = 1

    private var buttonSize: CGFloat { (22 * scale).rounded() }
    private var iconSize: CGFloat { NSFont.systemFontSize * scale }

    var body: some View {
        HStack(spacing: 2) {
            Button {
                if let id = selectedTab?.id { session.goBack(tabID: id) }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: iconSize))
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Rectangle())
            }
            .disabled(selectedTab?.canGoBack != true)
            .help("Back")
            .accessibilityLabel("Back")

            Button {
                if let id = selectedTab?.id { session.goForward(tabID: id) }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: iconSize))
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Rectangle())
            }
            .disabled(selectedTab?.canGoForward != true)
            .help("Forward")
            .accessibilityLabel("Forward")

            Button {
                guard let tab = selectedTab else { return }
                if tab.isLoading { session.stop(tabID: tab.id) }
                else { session.reload(tabID: tab.id) }
            } label: {
                Image(systemName: selectedTab?.isLoading == true ? "xmark" : "arrow.clockwise")
                    .font(.system(size: iconSize))
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Rectangle())
            }
            .disabled(selectedTab == nil || (selectedTab?.url == nil && selectedTab?.isLoading != true))
            .help(selectedTab?.isLoading == true ? "Stop loading" : "Reload")
            .accessibilityLabel(selectedTab?.isLoading == true ? "Stop loading" : "Reload")
        }
        .buttonStyle(.borderless)
    }
}
