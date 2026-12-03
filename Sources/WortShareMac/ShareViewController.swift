import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WortCore

/// Safari on the Mac (and anything else with a Share menu). Like on iPhone,
/// Safari runs ExtractArticle.js on the page first, so a page arrives with its
/// article text, and a selection is a word, a sentence, or a passage to read. If
/// only an address comes (another app, or the script found nothing), it becomes
/// a reading to fetch: the app downloads the article when you open it.
final class ShareViewController: NSViewController {
    override var nibName: NSNib.Name? { nil }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 64))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Task { await save() }
    }

    func save() async {
        let item = await sharedItem()
        var message = "Nothing to save"
        if let item {
            do {
                try AppGroup.shareInbox.add(item)
                if item.reading != nil {
                    message = "Saved to your reading list"
                } else {
                    message = item.text.isEmpty ? "Sentence saved to Wort" : "„\(item.text)“ saved to Wort"
                }
            } catch {
                message = "Couldn't save"
            }
        }
        let host = NSHostingView(rootView: MacSavedBadge(message: message))
        host.frame = view.bounds
        host.autoresizingMask = [.width, .height]
        view.addSubview(host)
        try? await Task.sleep(for: .seconds(0.9))
        extensionContext?.completeRequest(returningItems: nil)
    }

    func sharedItem() async -> InboxItem? {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        // Safari puts the page title in the item's text.
        let title = items.lazy.compactMap { $0.attributedContentText?.string ?? $0.attributedTitle?.string }.first
        let providers = items.flatMap { $0.attachments ?? [] }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier) {
            guard let dict = try? await p.loadItem(forTypeIdentifier: UTType.propertyList.identifier) as? [String: Any],
                  let page = dict[NSExtensionJavaScriptPreprocessingResultsKey] as? [String: Any] else { continue }
            let selection = (page["selection"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !selection.isEmpty, let item = InboxItem.fromShared(selection, source: "share") { return item }
            let url = page["url"] as? String
            if let item = InboxItem.article(title: page["title"] as? String, text: page["text"] as? String ?? "",
                                            url: url, source: "share") { return item }
            if let url, let item = InboxItem.link(url, title: page["title"] as? String ?? title, source: "share") { return item }
        }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
                              && !p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let s = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String,
               let item = InboxItem.fromShared(s, source: "share") { return item }
        }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let loaded = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier)
            let url = (loaded as? URL) ?? (loaded as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            if let url, let item = InboxItem.link(url.absoluteString, title: title, source: "share") { return item }
        }
        return nil
    }
}

struct MacSavedBadge: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "checkmark.circle.fill")
            .font(.headline)
            .padding(.horizontal, 20).padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
