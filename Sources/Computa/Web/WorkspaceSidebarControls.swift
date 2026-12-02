import AppKit
import SwiftUI

/// Resolve the same semantic AppKit paints as the adjacent SwiftUI rail. Their
/// concrete values differ between macOS releases and between appearances.
struct SidebarRailPaint: Codable, Equatable, Sendable {
    let light, dark, lightDivider, darkDivider: String

    @MainActor static let system: Self = {
        func css(_ color: NSColor, _ name: NSAppearance.Name) -> String {
            var result = "transparent"
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                if let c = color.usingColorSpace(.sRGB) {
                    result = "color(srgb \(c.redComponent) \(c.greenComponent) \(c.blueComponent) / \(c.alphaComponent))"
                }
            }
            return result
        }
        return .init(light: css(.windowBackgroundColor, .aqua), dark: css(.windowBackgroundColor, .darkAqua),
                     lightDivider: css(.separatorColor, .aqua), darkDivider: css(.separatorColor, .darkAqua))
    }()
}

struct SidebarRailGeometry: Codable, Equatable, Sendable {
    let width: CGFloat
    let iconCenter: CGFloat
    let expandedWidth: CGFloat
    let tile: CGFloat
    let spacing: CGFloat
    let iconSize: CGFloat
    let radius: CGFloat

    // Mixed workspace tabs have their own address/navigation layout. The
    // dedicated agent list takes its metrics from the native browser rail.
    static let compact = Self(width: 44, iconCenter: 22, expandedWidth: 230, tile: 27, spacing: 1, iconSize: 20, radius: 6)
    static let agents = Self(width: BrowserChromeMetrics.railWidth, iconCenter: BrowserChromeMetrics.railWidth / 2,
        expandedWidth: BrowserChromeMetrics.expandedRailWidth, tile: BrowserChromeMetrics.verticalTabHeight,
        spacing: BrowserChromeMetrics.tabSpacing, iconSize: BrowserChromeMetrics.railIconSize, radius: BrowserChromeMetrics.railRadius)
}

@MainActor
final class SidebarRail: NSResponder {
    static let expandedWidth = SidebarRailGeometry.compact.expandedWidth
    static let transitionDuration: TimeInterval = 0.14
    static let transitionCurve = UnitCurve.bezier(
        startControlPoint: .init(x: 0.65, y: 0), endControlPoint: .init(x: 0.35, y: 1)
    )
    var onHover: (Bool) -> Void = { _ in }
    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }
}


struct SidebarTitlebarToggle: View {
    let state: AppState
    let tabs: WorkspaceTabs

    var body: some View {
        let label = tabs.effectiveSidebarCollapsed ? "Expand agent sidebar" : "Collapse agent sidebar"
        Button {
            state.workspaceWindows.withWindow(tabs) { state.isTaskSidebarCollapsed.toggle() }
        } label: {
            NewTabDestination.agent.icon
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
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
