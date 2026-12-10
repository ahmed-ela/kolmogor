import AppKit
import SwiftUI

enum NewTabDestination: CaseIterable {
    case browser, agent

    var label: String { self == .browser ? "Browser" : "Agent" }
    var shortcutLabel: String { self == .browser ? "⌘T" : "⇧⌘N" }
    @MainActor private static let agentIcon = tabIconAsset("agent", fallback: "person.crop.square").renderingMode(.template)
    @MainActor var icon: Image { self == .browser ? Image(systemName: "globe") : Self.agentIcon }
}

/// Mark actual paste operations without inspecting or keeping the clipboard.
@MainActor final class BrowserAddressEditor: NSTextView {
    private(set) var isPasting = false
    override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        isPasting = true
        defer { isPasting = false }
        return super.readSelection(from: board, type: type)
    }
}

@MainActor final class BrowserAddressCell: NSTextFieldCell {
    private lazy var editor: BrowserAddressEditor = {
        let value = BrowserAddressEditor()
        value.isFieldEditor = true
        value.isRichText = false
        return value
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }

    static func canDisplay(_ candidate: String, in field: NSTextField) -> Bool {
        let font = field.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        return (candidate as NSString).size(withAttributes: [.font: font]).width + 12 <= field.bounds.width
    }

    static func withdrawStaleCompletion(in field: NSTextField, typed: String, candidate: String?, active: inout String?) {
        guard let prior = active, candidate.map({ !canDisplay($0, in: field) }) ?? true,
              let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText(),
              editor.string == prior, prior.hasPrefix(typed),
              editor.selectedRange() == NSRange(location: typed.utf16.count, length: prior.utf16.count - typed.utf16.count) else { return }
        editor.string = typed
        editor.selectedRange = NSRange(location: typed.utf16.count, length: 0)
        active = nil
    }
}

/// Window-level input also works when a website currently owns the keyboard.
struct WorkspaceTabLauncher: View {
    static let requestNotification = Notification.Name("Kolmogor.OpenWorkspaceTabLauncher")

    static func request(in window: NSWindow?) {
        guard let window else { return }
        NotificationCenter.default.post(name: requestNotification, object: window)
    }

    var library: ChromeProfileLibrary? = nil
    var error: String?
    var protectFocus: ((NSTextField, Bool) -> Void)?
    let launch: (NewTabDestination, String) -> Void
    let openPage: (URL, ChromeProfileLibrary.AddressChoice?) -> Void
    let cancel: () -> Void
    @State private var text = ""
    @State private var selection = 0
    @State private var imported = ChromeProfileLibrary.Results()
    @State private var suppressInline = false
    @State private var acceptedMatch: ChromeProfileLibrary.InlineMatch?
    @State private var acceptedChoice: ChromeProfileLibrary.AddressChoice?
    @State private var editRevision = 0

    private var selectedPlace: ChromeProfileLibrary.Suggestion? {
        places.indices.contains(selection - 2) ? places[selection - 2] : nil
    }

    private func choose(_ place: ChromeProfileLibrary.Suggestion) {
        openPage(place.url, .init(text, picking: place))
    }
    private var places: [ChromeProfileLibrary.Suggestion] {
        imported.query == text ? imported.entries : ChromeProfileLibrary.filterCached(imported.entries, for: text)
    }
    private var inlineMatch: ChromeProfileLibrary.InlineMatch? {
        guard selection == 0, !suppressInline else { return nil }
        return ChromeProfileLibrary.inlineCompletionMatch(for: text, from: places)
    }

    var body: some View {
        let displayedMatch = inlineMatch
        WorkspaceCommandPanel(width: 360) {
            WorkspaceCommandField(text: $text, placeholder: "Search Google or start an agent", label: "New tab",
                                  identifier: "workspace-tab-launcher", typedPrefix: text, inlineCompletion: displayedMatch?.completed,
                                  selectedURLCompletion: { selectedPlace?.url.absoluteString },
                                  protectFocus: protectFocus, onUserEdit: { _, deletion in
                                      editRevision &+= 1
                                      selection = 0
                                      acceptedChoice = nil
                                      acceptedMatch = nil
                                      suppressInline = deletion
                                  }, onAcceptInlineCompletion: { value in
                                      acceptedChoice = selectedPlace.flatMap { .init(text, picking: $0) }
                                      selection = 0
                                      acceptedMatch = displayedMatch
                                      suppressInline = true
                                  }, tabCycles: true, move: { delta in
                                      acceptedChoice = nil
                                      selection = min(max(0, selection + delta), 1 + places.count)
                                  },
                                  submit: { value in
                                      if selection == 1 { launch(.agent, value) }
                                      else if selection == 0, let acceptedChoice, value == acceptedChoice.url.absoluteString {
                                          openPage(acceptedChoice.url, acceptedChoice)
                                      }
                                      else if selection == 0, let url = (acceptedMatch ?? inlineMatch)?.destination(for: value) { openPage(url, nil) }
                                      else if let selectedPlace { choose(selectedPlace) }
                                      else { launch(.browser, value) }
                                  }, cancel: cancel)
        } choices: {
            if let error {
                Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10)
            }
            Divider()
            ForEach(NewTabDestination.allCases, id: \.self) { destination in
                WorkspaceCommandRow(title: destination.label, icon: destination.icon, shortcut: destination.shortcutLabel, selected: selection == (destination == .browser ? 0 : 1)) {
                    launch(destination, text)
                }
            }
            if !text.isEmpty, let search = try? EmbeddedBrowserURLPolicy.searchURL(for: text),
               let resolved = try? EmbeddedBrowserURLPolicy.normalize(text), inlineMatch != nil || resolved != search {
                WorkspaceCommandRow(title: "Search Google for “\(text)”", icon: Image(systemName: "magnifyingglass"), selected: false) {
                    openPage(search, nil)
                }
            }
            ForEach(Array(places.enumerated()), id: \.element.id) { index, place in
                WorkspaceCommandRow(title: place.label(for: text), icon: Image(systemName: place.bookmark ? "bookmark" : "clock"), selected: selection == index + 2) {
                    choose(place)
                }
                .contextMenu {
                    if let prefix = place.preferredPrefix {
                        Button("Forget preference") {
                            selection = 0
                            imported = .init()
                            suppressInline = true
                            Task {
                                await library?.forgetFromAddressBar(prefix)
                                editRevision &+= 1
                            }
                        }
                    }
                }
            }
        }
        .task(id: ChromeProfileLibrary.Lookup(text, library, revision: editRevision)) {
            let result = await ChromeProfileLibrary.Results.search(text, in: library)
            guard !Task.isCancelled, text == result.query, selection <= 1 else { return }
            imported = result
        }
        .onChange(of: text) { _, _ in if selection > 1 { selection = 0 } }
    }
}

extension VerticalAlignment {
    private enum CommandFieldCenter: AlignmentID {
        static func defaultValue(in dimensions: ViewDimensions) -> CGFloat { dimensions[VerticalAlignment.center] }
    }
    static let commandFieldCenter = VerticalAlignment(CommandFieldCenter.self)
}

struct WorkspaceCommandPanel<Field: View, Choices: View>: View {
    let width: CGFloat
    @ViewBuilder let field: () -> Field
    @ViewBuilder let choices: () -> Choices

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                field().frame(height: 32)
            }
            .padding(.horizontal, 8)
            .alignmentGuide(.commandFieldCenter) { $0[VerticalAlignment.center] }
            choices()
        }
        .padding(10)
        .frame(width: width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
    }
}

struct WorkspaceCommandRow: View {
    let title: String
    let icon: Image
    var shortcut: String?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                icon.frame(width: 22).accessibilityHidden(true)
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let shortcut { Text(shortcut).foregroundStyle(.secondary) }
                else if selected { Image(systemName: "return").foregroundStyle(.secondary) }
            }
            .padding(8)
            .background(selected ? Color.primary.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// Handle the field editor's actual commands, including Return before SwiftUI
// publishes a text change. Leave marked text and IME candidate selection alone.
struct WorkspaceCommandField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let label: String
    let identifier: String
    var focusRequest: Int = 0
    var typedPrefix: String = ""
    var inlineCompletion: String? = nil
    // A selected URL wins over cycling. Tab alone never opens the page.
    var selectedURLCompletion: (() -> String?)? = nil
    var protectFocus: ((NSTextField, Bool) -> Void)?
    var onUserEdit: ((String, Bool) -> Void)? = nil
    var onAcceptInlineCompletion: ((String) -> Void)? = nil
    var tabCycles = false
    let move: (Int) -> Void
    let submit: (String) -> Void
    let cancel: () -> Void

    final class Field: BrowserPasteTextField {
        var lastFocusRequest = 0
        var protectFocus: ((NSTextField, Bool) -> Void)?

        func focusAndSelect() {
            guard let window else { return }
            if let editor = currentEditor() as? NSTextView {
                if !editor.hasMarkedText() { editor.selectAll(nil) }
            } else {
                window.makeFirstResponder(self)
                selectText(nil)
            }
            protectFocus?(self, true)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow { protectFocus?(self, false) }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focusAndSelect()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: WorkspaceCommandField
        var lastTypedPrefix: String
        var activeInlineCompletion: String?
        var pendingDeletion = false

        init(_ field: WorkspaceCommandField) {
            self.field = field
            self.lastTypedPrefix = field.typedPrefix
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let sender = notification.object as? NSTextField else { return }
            let editor = sender.currentEditor() as? NSTextView
            if editor?.hasMarkedText() == true { return }
            let value = sender.stringValue
            let isDeletion = pendingDeletion ||
                (editor as? BrowserAddressEditor)?.isPasting == true
            pendingDeletion = false
            activeInlineCompletion = nil
            lastTypedPrefix = value
            field.text = value
            field.onUserEdit?(value, isDeletion)
        }

        private func hasActiveInlineSelection(in textView: NSTextView) -> String? {
            guard let completion = field.inlineCompletion ?? activeInlineCompletion,
                  !field.typedPrefix.isEmpty,
                  completion.hasPrefix(field.typedPrefix),
                  textView.string == completion else { return nil }
            let selected = textView.selectedRange()
            let typedLength = field.typedPrefix.utf16.count
            guard selected.location == typedLength,
                  selected.length == completion.utf16.count - typedLength,
                  selected.length > 0 else { return nil }
            return completion
        }

        private func acceptInlineCompletion(_ completion: String, in textView: NSTextView) {
            if textView.string != completion { textView.string = completion }
            textView.selectedRange = NSRange(location: completion.utf16.count, length: 0)
            activeInlineCompletion = nil
            lastTypedPrefix = completion
            // Capture the selected row before replacing the prefix/resetting selection.
            field.onAcceptInlineCompletion?(completion)
            field.text = completion
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.deleteBackward(_:)),
                 #selector(NSResponder.deleteForward(_:)),
                 #selector(NSResponder.deleteWordBackward(_:)),
                 #selector(NSResponder.deleteWordForward(_:)),
                 #selector(NSResponder.deleteToBeginningOfLine(_:)),
                 #selector(NSResponder.deleteToEndOfLine(_:)):
                pendingDeletion = true
                return false
            case #selector(NSResponder.insertTab(_:)):
                if let completion = field.selectedURLCompletion?() ?? hasActiveInlineSelection(in: textView) {
                    acceptInlineCompletion(completion, in: textView)
                    return true
                }
                if field.selectedURLCompletion != nil && !field.tabCycles { return false }
                field.move(1)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                field.move(-1)
                return true
            case #selector(NSResponder.moveRight(_:)):
                if let completion = hasActiveInlineSelection(in: textView) {
                    acceptInlineCompletion(completion, in: textView)
                    return true
                }
                return false
            case #selector(NSResponder.moveDown(_:)):
                field.move(1)
                return true
            case #selector(NSResponder.moveUp(_:)):
                field.move(-1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                activeInlineCompletion = nil
                field.submit(textView.string)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                activeInlineCompletion = nil
                field.cancel()
                return true
            default: return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.cell = BrowserAddressCell(textCell: "")
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.placeholderString = placeholder
        field.setAccessibilityLabel(label)
        field.identifier = .init(identifier)
        field.stringValue = text
        field.lastFocusRequest = focusRequest
        field.protectFocus = protectFocus
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.field = self
        BrowserAddressCell.withdrawStaleCompletion(in: field, typed: typedPrefix, candidate: inlineCompletion,
                                                   active: &context.coordinator.activeInlineCompletion)
        if let completion = inlineCompletion,
           !typedPrefix.isEmpty,
           BrowserAddressCell.canDisplay(completion, in: field),
           completion.hasPrefix(typedPrefix),
           completion.count > typedPrefix.count,
           let editor = field.currentEditor() as? NSTextView,
           field.window?.firstResponder === editor,
           !editor.hasMarkedText() {
            let typedLength = typedPrefix.utf16.count
            let isCaretAtEndOfTyped = editor.string == typedPrefix
                && editor.selectedRange() == NSRange(location: typedLength, length: 0)
            let isReplacingPreviousInline = context.coordinator.activeInlineCompletion.map { prev in
                editor.string == prev
                    && prev != completion
                    && editor.selectedRange() == NSRange(location: typedLength, length: prev.utf16.count - typedLength)
            } ?? false
            if isCaretAtEndOfTyped || isReplacingPreviousInline {
                editor.string = completion
                editor.selectedRange = NSRange(
                    location: typedLength,
                    length: completion.utf16.count - typedLength
                )
                context.coordinator.activeInlineCompletion = completion
                context.coordinator.lastTypedPrefix = typedPrefix
            }
        }
        if field.lastFocusRequest != focusRequest {
            field.lastFocusRequest = focusRequest
            field.focusAndSelect()
        }
    }
}
