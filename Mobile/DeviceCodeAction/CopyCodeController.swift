import UIKit
import UniformTypeIdentifiers

final class CopyCodeController: UIViewController {
    private let message = UILabel()
    private var copyTask: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        message.numberOfLines = 0
        message.textAlignment = .center
        message.font = .preferredFont(forTextStyle: .headline)
        message.text = "Copying CLI code…"
        let done = UIButton(type: .system)
        done.configuration = .plain()
        done.setTitle("Done", for: .normal)
        done.addAction(UIAction { [weak self] _ in self?.finish() }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [message, done])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor)
        ])
        preferredContentSize = CGSize(width: 340, height: 140)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if copyTask == nil { copyTask = Task { await copy() } }
    }

    private func pageOrigin() async -> URL? {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        for provider in items.flatMap({ $0.attachments ?? [] }) {
            let plist = UTType.propertyList.identifier
            if provider.hasItemConformingToTypeIdentifier(plist),
               let item = try? await provider.loadItem(forTypeIdentifier: plist) as? [String: Any],
               let result = item[NSExtensionJavaScriptPreprocessingResultsKey] as? [String: String],
               let origin = result["origin"], let url = URL(string: origin) { return url }
            let type = UTType.url.identifier
            if provider.hasItemConformingToTypeIdentifier(type),
               let item = try? await provider.loadItem(forTypeIdentifier: type) {
                if let url = item as? URL { return url }
                if let text = item as? String { return URL(string: text) }
            }
        }
        return nil
    }

    private func copy() async {
        guard let url = await pageOrigin(), DeviceCodeToolbar.allowsCopy(on: url) else {
            message.text = "Open the OpenAI verification page to copy your CLI code."
            return
        }
        guard let session = DeviceCodeToolbar.read(.session), UUID(uuidString: session) != nil else {
            message.text = "This pairing session has ended. Start Connect again in Kolmogor."
            return
        }
        if let code = DeviceCodeToolbar.cachedCode(session: session) {
            await copyToClipboard(code)
            return
        }
        let request = session + "/" + UUID().uuidString
        guard DeviceCodeToolbar.write(request, to: .request) else {
            message.text = "Couldn’t request the CLI code. Try again."
            return
        }
        for _ in 0..<90 {
            guard !Task.isCancelled else { return }
            let result = DeviceCodeToolbar.read(.result)
            if let result, result.hasPrefix(request + "/"), DeviceCodeToolbar.read(.session) == session {
                let code = String(result.dropFirst(request.count + 1))
                guard code.range(of: #"\A[A-Z0-9]{4,6}-[A-Z0-9]{4,6}\z"#, options: .regularExpression) != nil else { break }
                DeviceCodeToolbar.write("", to: .result)
                await copyToClipboard(code)
                return
            }
            if DeviceCodeToolbar.read(.session) != session || result == "failed/" + request { break }
            try? await Task.sleep(for: .milliseconds(150))
        }
        message.text = "Couldn’t copy the CLI code. Check your connection and try again."
    }

    private func copyToClipboard(_ code: String) async {
        UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
        message.text = "CLI code copied"
        UIAccessibility.post(notification: .announcement, argument: message.text)
        try? await Task.sleep(for: .milliseconds(500))
        if !Task.isCancelled { finish() }
    }

    private func finish() {
        copyTask?.cancel()
        extensionContext?.completeRequest(returningItems: nil)
    }
}
