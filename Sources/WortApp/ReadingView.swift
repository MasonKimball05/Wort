import SwiftData
import SwiftUI
import WortCore

/// Reading: your saved texts, and news from the feeds you follow.
struct ReadingListView: View {
    @AppStorage("readingPane") private var pane = "saved"

    var body: some View {
        Group {
            if pane == "news" { NewsListView() } else { SavedReadingsView() }
        }
        .navigationTitle("Reading")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $pane) {
                    Text("Saved").tag("saved")
                    Text("News").tag("news")
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
        }
    }
}

/// Texts you've pasted in or saved, newest first.
struct SavedReadingsView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Reading.addedAt, order: .reverse) private var readings: [Reading]
    @State private var pasting = false

    var body: some View {
        List {
            ForEach(readings) { r in
                NavigationLink { ReaderView(reading: r) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.title).font(.headline).lineLimit(1)
                        if r.text.isEmpty, let link = r.url {
                            Text(link).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            Text("Shared link, fetched when you open it").font(.caption2).foregroundStyle(.tertiary)
                        } else {
                            Text(r.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            Text("\(r.text.split(whereSeparator: \.isWhitespace).count) words")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .onDelete { offsets in
                for i in offsets { context.delete(readings[i]) }
                try? context.save()
            }
        }
        .overlay {
            if readings.isEmpty {
                ContentUnavailableView {
                    Label("Nothing to read yet", systemImage: "book.pages")
                } description: {
                    Text("Paste a German article, email or chapter. Tap any word to see what it means and add it to your words.")
                } actions: {
                    Button("Paste a text") { pasting = true }.buttonStyle(.borderedProminent)
                    Button("Try a sample") { addSample() }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Paste a text", systemImage: "plus") { pasting = true }
            }
        }
        .sheet(isPresented: $pasting) { PasteTextView() }
    }

    func addSample() {
        context.insert(Reading(title: "Der verspätete Zug", text: Self.sample))
        try? context.save()
    }

    /// A short original text at about B2/C1, to try the reader with.
    static let sample = """
    Als der Zug endlich in den Bahnhof einfuhr, hatte Lena die Hoffnung schon fast aufgegeben. Seit über einer Stunde stand sie auf dem zugigen Bahnsteig, den Kaffee längst ausgetrunken, und hörte sich die immer gleichen Durchsagen an.

    Eine Weichenstörung, hieß es zunächst, dann ein Polizeieinsatz, schließlich gar keine Begründung mehr. Die Fahrgäste um sie herum reagierten unterschiedlich: Manche schimpften lautstark, andere hatten sich offenbar längst damit abgefunden und vertieften sich in ihre Bücher.

    Lena hingegen ärgerte sich weniger über die Verspätung als über sich selbst. Hätte sie doch den früheren Zug genommen, wie ihr Bruder es ihr geraten hatte! Nun würde sie das Vorstellungsgespräch, auf das sie sich wochenlang vorbereitet hatte, nur mit Mühe rechtzeitig erreichen.
    """
}

/// Paste or type a text; the title is optional.
struct PasteTextView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title (optional)", text: $title)
                }
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 240)
                        .autocorrectionDisabled()
                    // PasteButton reads the clipboard without the "allow paste?" prompt.
                    PasteButton(payloadType: String.self) { strings in
                        text = strings.joined(separator: "\n\n")
                    }
                } header: {
                    Text("German text")
                } footer: {
                    Text("Blank lines start a new paragraph.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New text")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 460)
        #endif
    }

    func save() {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.trimmingCharacters(in: .whitespaces)
        context.insert(Reading(title: name.isEmpty ? ReadingText.title(for: body) : name, text: body))
        try? context.save()
        dismiss()
    }
}

/// A saved text. A link shared from Safari on the Mac arrives without its text;
/// it's fetched the first time it's opened.
struct ReaderView: View {
    @Environment(\.modelContext) private var context
    @Bindable var reading: Reading
    @State private var tagged: [[TaggedToken]]?
    @State private var failure: String?
    @State private var fetching = false

    var body: some View {
        Group {
            if !reading.text.isEmpty {
                ReaderContent(title: reading.title, text: reading.text, tagged: tagged)
            } else if let failure {
                ContentUnavailableView {
                    Label("Couldn't load the page", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try again") { Task { await fetch() } }
                }
            } else {
                ProgressView("Loading the article…")
            }
        }
        .navigationTitle(reading.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let link = reading.url, let url = URL(string: link) {
                ToolbarItem(placement: .primaryAction) {
                    Link(destination: url) { Label("Open page", systemImage: "safari") }
                }
            }
        }
        .onAppear { reading.openedAt = .now }
        .task { if reading.text.isEmpty { await fetch() } }
    }

    func fetch() async {
        guard let link = reading.url, !fetching else { return }
        fetching = true
        failure = nil
        defer { fetching = false }
        do {
            let a = try await ArticleCache.article(link)
            guard !a.article.text.isEmpty else {
                failure = "Wort couldn't find article text on that page."
                return
            }
            reading.text = a.article.text
            tagged = a.tagged
            if !a.article.title.isEmpty, reading.title == URL(string: link)?.host() || reading.title == "Shared page" {
                reading.title = a.article.title
            }
            try? context.save()
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// The text, paragraph by paragraph. Tap a word (click, on the Mac) to see what
/// it means, its gender and form, and add it. Words you already have are in
/// color, by their dictionary form too (ging → gehen), and words you probably
/// don't know yet are underlined. The header says how much of the text you know.
struct ReaderContent: View {
    let title: String
    let text: String
    /// Already tagged (a fetched article); otherwise tagged here, off the main thread.
    var tagged: [[TaggedToken]]? = nil
    /// Shown under the title ("This looks cut off…").
    var note: String? = nil
    @Query private var words: [Word]
    @State private var known: Set<String> = []
    @State private var tags: [[TaggedToken]]?
    @State private var statuses: [[WordStatus]]?
    @State private var coverage: Coverage?
    @State private var baseline = ReadingSettings.baseline
    #if os(iOS)
    // One sheet for the whole text: tapping a word in another paragraph while
    // it's open swaps the word shown.
    @State private var picked: PickedWord?
    #endif

    var body: some View {
        let paragraphs = ReadingText.paragraphs(text)
        ScrollView {
            // Lazy, so a long text only lays out the paragraphs on screen. Words
            // aren't looked up ahead of time here (a whole article would mean
            // hundreds of requests); a tap looks up that one word.
            LazyVStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.title2.bold())
                    if let c = coverage, c.counted > 0 {
                        Text("\(c.label) · \(c.distinctNew) new word\(c.distinctNew == 1 ? "" : "s") underlined")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                    Label("Tap a word to look it up. Words you have are in color; underlined ones are probably new to you.",
                          systemImage: "hand.tap")
                        .font(.caption).foregroundStyle(.secondary)
                    if let note {
                        Label(note, systemImage: "lock").font(.caption).foregroundStyle(.orange)
                    }
                }
                .padding(.bottom, 4)
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { k, p in
                    let st = statuses.flatMap { $0.indices.contains(k) ? $0[k] : nil }
                    #if os(iOS)
                    TappableSentence(text: p, font: .title3, prefetch: false, underlineAll: false,
                                     hover: false, known: known, statuses: st, keepsSentence: true,
                                     onPick: { picked = PickedWord(token: $0, source: "reading", sentence: $1) })
                    #else
                    TappableSentence(text: p, font: .title3, prefetch: false, underlineAll: false,
                                     hover: false, known: known, statuses: st, keepsSentence: true)
                    #endif
                }
            }
            .padding(20)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        #if os(iOS)
        .wordSheet($picked)
        #endif
        .task(id: text) {
            if let tagged { tags = tagged; return }
            let t = text
            tags = await Task.detached(priority: .userInitiated) { ReadingWords.tag(t) }.value
        }
        // Recomputed when a word is added, so it turns colored right away.
        .task(id: ScoreKey(words: words.count, baseline: baseline, tagged: tags?.count ?? -1)) {
            let profile = ReadingSettings.profile(words: words)
            known = profile.known
            guard let tags else { return }
            let result = await Task.detached(priority: .userInitiated) {
                (tags.map { $0.map(profile.status) }, profile.coverage(tags))
            }.value
            statuses = result.0
            coverage = result.1
        }
        .onReceive(NotificationCenter.default.publisher(for: CloudSettings.changed)) { _ in
            baseline = ReadingSettings.baseline
        }
    }

    struct ScoreKey: Equatable {
        var words: Int
        var baseline: Int
        var tagged: Int
    }
}
