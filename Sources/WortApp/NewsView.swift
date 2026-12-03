import CryptoKit
import SwiftData
import SwiftUI
import WortCore

/// Reading settings that follow you between devices (iCloud key-value store):
/// the news feeds you follow and how many common words count as known.
@MainActor
enum ReadingSettings {
    static var feeds: [String] {
        get { CloudSettings.object("readingFeeds") as? [String] ?? [] }
        set { CloudSettings.set(newValue, "readingFeeds") }
    }

    static var baseline: Int {
        get { (CloudSettings.object("readingBaseline") as? Int).flatMap { $0 > 0 ? $0 : nil } ?? ReadingProfile.defaultBaseline }
        set { CloudSettings.set(newValue, "readingBaseline") }
    }

    static func profile(words: [Word]) -> ReadingProfile {
        ReadingProfile(known: ReadingText.knownForms(words.map { (lemma: $0.lemma, plural: $0.plural) }),
                       baseline: baseline)
    }
}

/// An article fetched from its page, with its words already tagged. Kept on
/// this device only (Caches), never synced: articles you save become Readings.
struct CachedArticle: Codable, Sendable {
    var article: ExtractedArticle
    var tagged: [[TaggedToken]]
    var fetchedAt: Date
}

enum ArticleFetcher {
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20
        c.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh; Wort reader)", "Accept-Language": "de"]
        return URLSession(configuration: c)
    }()

    static func data(_ url: URL) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "The site answered \(http.statusCode)."])
        }
        return data
    }

    /// The page's article, tagged. Tagging runs off the main thread.
    static func article(_ link: String) async throws -> CachedArticle {
        guard let url = URL(string: link) else { throw URLError(.badURL) }
        let data = try await data(url)
        let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return await Task.detached(priority: .utility) {
            let article = ArticleExtractor.extract(html: html)
            return CachedArticle(article: article, tagged: ReadingWords.tag(article.text), fetchedAt: .now)
        }.value
    }

    static func feed(_ link: String) async throws -> (title: String, items: [FeedItem]) {
        guard let url = URL(string: link) else { throw URLError(.badURL) }
        let data = try await data(url)
        return await Task.detached(priority: .utility) { FeedParser.parse(data) }.value
    }
}

/// Fetched articles on disk, by link.
enum ArticleCache {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("WortNews", isDirectory: true)
    }()

    static func file(_ link: String) -> URL {
        let hash = SHA256.hash(data: Data(link.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(String(hash.prefix(32)) + ".json")
    }

    static func load(_ link: String) -> CachedArticle? {
        guard let data = try? Data(contentsOf: file(link)) else { return nil }
        return try? JSONDecoder().decode(CachedArticle.self, from: data)
    }

    static func save(_ a: CachedArticle, for link: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(a) { try? data.write(to: file(link), options: .atomic) }
    }

    /// Articles fetched more than two weeks ago.
    static func prune(olderThan days: Double = 14) {
        let cutoff = Date.now.addingTimeInterval(-days * 86_400)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files {
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date < cutoff { try? FileManager.default.removeItem(at: f) }
        }
    }

    /// From disk, or fetched and then kept.
    static func article(_ link: String) async throws -> CachedArticle {
        if let a = load(link) { return a }
        let a = try await ArticleFetcher.article(link)
        save(a, for: link)
        return a
    }
}

/// The News list: the newest articles from your feeds, each fetched, tagged and
/// scored by how much of it you know.
@MainActor @Observable
final class NewsStore {
    static let shared = NewsStore()

    struct Entry: Identifiable {
        var scored: ScoredArticle
        var article: CachedArticle?
        var id: String { scored.item.link }
    }

    private(set) var entries: [Entry] = []
    private(set) var loading = false
    private(set) var done = 0
    private(set) var total = 0
    private(set) var problems: [String] = []
    private(set) var refreshedAt: Date?

    /// Articles fetched per feed (the newest). Fetched pages are cached, so a
    /// refresh only fetches what's new.
    static let perFeed = 15
    static let parallel = 6

    func refresh(profile: ReadingProfile, feeds: [String]) async {
        guard !loading else { return }
        loading = true
        problems = []
        defer { loading = false; refreshedAt = .now }
        ArticleCache.prune()

        var items: [FeedItem] = []
        await withTaskGroup(of: (String, Result<[FeedItem], Error>).self) { group in
            for f in feeds {
                group.addTask {
                    do { return (f, .success(try await ArticleFetcher.feed(f).items)) } catch { return (f, .failure(error)) }
                }
            }
            for await (f, result) in group {
                switch result {
                case .success(let list):
                    let newest = list.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
                    items += newest.prefix(Self.perFeed)
                case .failure(let e):
                    problems.append("\(URL(string: f)?.host() ?? f): \(e.localizedDescription)")
                }
            }
        }
        var seen = Set<String>()
        items = items.filter { seen.insert($0.link).inserted }

        // Show the list right away (unscored), then fill in scores as pages arrive.
        let previous = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        entries = items.map { previous[$0.link] ?? Entry(scored: ScoredArticle(item: $0, coverage: nil, truncated: false)) }
        total = items.count
        done = entries.filter { $0.article != nil }.count

        let todo = items.filter { previous[$0.link]?.article == nil }
        var next = todo.makeIterator()
        await withTaskGroup(of: (String, CachedArticle?).self) { group in
            func start() {
                guard let item = next.next() else { return }
                group.addTask { (item.link, try? await ArticleCache.article(item.link)) }
            }
            for _ in 0..<Self.parallel { start() }
            for await (link, article) in group {
                if let i = entries.firstIndex(where: { $0.id == link }) {
                    entries[i].article = article
                    if let a = article { entries[i].scored = score(entries[i].scored.item, a, profile) }
                }
                done += 1
                start()
            }
        }
        sort()
    }

    /// After a word is added or the baseline changes: new scores, no fetching.
    func rescore(profile: ReadingProfile) {
        for i in entries.indices {
            if let a = entries[i].article { entries[i].scored = score(entries[i].scored.item, a, profile) }
        }
        sort()
    }

    private func score(_ item: FeedItem, _ a: CachedArticle, _ profile: ReadingProfile) -> ScoredArticle {
        ScoredArticle(item: item, coverage: a.article.wordCount == 0 ? nil : profile.coverage(a.tagged),
                      truncated: a.article.looksTruncated)
    }

    private func sort() {
        entries.sort { ScoredArticle.learningOrder($0.scored, $1.scored) }
    }
}

struct NewsListView: View {
    @Query private var words: [Word]
    @State private var store = NewsStore.shared
    @State private var choosing = false
    @State private var feeds = ReadingSettings.feeds

    var body: some View {
        List {
            if store.loading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(store.total == 0 ? "Checking your sources…" : "Reading articles: \(store.done) of \(store.total)")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if !store.problems.isEmpty {
                Section {
                    ForEach(store.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.caption) }
                }
            }
            Section {
                ForEach(store.entries) { entry in
                    NavigationLink { NewsArticleView(entry: entry) } label: { NewsRow(scored: entry.scored) }
                }
            } footer: {
                if !store.entries.isEmpty {
                    Text("Best for learning first: articles where you know 95 to 98 percent of the words. Underlined words in an article are ones you probably don't know yet.")
                }
            }
        }
        .overlay {
            if feeds.isEmpty {
                ContentUnavailableView {
                    Label("No news sources yet", systemImage: "newspaper")
                } description: {
                    Text("Follow German news sites. Wort fetches their newest articles and puts the ones best for your level first.")
                } actions: {
                    Button("Choose sources") { choosing = true }.buttonStyle(.borderedProminent)
                }
            }
        }
        .refreshable { await refresh() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Sources", systemImage: "slider.horizontal.3") { choosing = true }
            }
            #if os(macOS)
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .disabled(store.loading || feeds.isEmpty)
            }
            #endif
        }
        .sheet(isPresented: $choosing, onDismiss: {
            let changed = feeds != ReadingSettings.feeds
            feeds = ReadingSettings.feeds
            if changed { Task { await refresh() } } else { store.rescore(profile: ReadingSettings.profile(words: words)) }
        }) {
            ReadingSourcesView()
        }
        .task {
            // On first open, and when it's been a while.
            if store.refreshedAt.map({ Date.now.timeIntervalSince($0) > 30 * 60 }) ?? true { await refresh() }
        }
        .onChange(of: words.count) { store.rescore(profile: ReadingSettings.profile(words: words)) }
        .onReceive(NotificationCenter.default.publisher(for: CloudSettings.changed)) { _ in feeds = ReadingSettings.feeds }
    }

    func refresh() async {
        feeds = ReadingSettings.feeds
        guard !feeds.isEmpty else { return }
        await store.refresh(profile: ReadingSettings.profile(words: words), feeds: feeds)
    }
}

struct NewsRow: View {
    let scored: ScoredArticle

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(scored.item.title).font(.headline).lineLimit(3)
            HStack(spacing: 6) {
                Text(scored.item.source.isEmpty ? (URL(string: scored.item.link)?.host() ?? "") : shortSource)
                if let d = scored.item.published {
                    Text("·")
                    Text(d, format: .relative(presentation: .named))
                }
            }
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 8) {
                if let c = scored.coverage {
                    Text(c.label)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(tint(c).opacity(0.15), in: Capsule())
                        .foregroundStyle(tint(c))
                    Text("\(c.distinctNew) new word\(c.distinctNew == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Not read yet").font(.caption).foregroundStyle(.tertiary)
                }
                if scored.truncated {
                    Label("Cut off", systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// "tagesschau.de - Die Nachrichten der ARD" → "tagesschau.de".
    var shortSource: String {
        let s = scored.item.source
        for sep in [" - ", " | ", " – ", ": "] {
            if let r = s.range(of: sep) { return String(s[..<r.lowerBound]) }
        }
        return s
    }

    func tint(_ c: Coverage) -> Color {
        guard let f = c.fraction else { return .secondary }
        if Coverage.learningBand.contains(f) { return .green }
        return f < Coverage.learningBand.lowerBound ? .orange : .blue
    }
}

/// One news article in the reader, with Save (to your reading list) and a link
/// to the page.
struct NewsArticleView: View {
    @Environment(\.modelContext) private var context
    let entry: NewsStore.Entry
    @Query private var saved: [Reading]
    @State private var article: CachedArticle?
    @State private var failure: String?

    init(entry: NewsStore.Entry) {
        self.entry = entry
        let link = entry.scored.item.link
        _saved = Query(filter: #Predicate<Reading> { $0.url == link })
        _article = State(initialValue: entry.article)
    }

    var body: some View {
        Group {
            if let a = article, !a.article.text.isEmpty {
                ReaderContent(title: entry.scored.item.title, text: a.article.text, tagged: a.tagged,
                              note: a.article.looksTruncated ? "This looks cut off, maybe a subscriber article. Open the page to read the rest." : nil)
            } else if let failure {
                ContentUnavailableView("Couldn't load the article", systemImage: "wifi.exclamationmark", description: Text(failure))
            } else if article != nil {
                ContentUnavailableView("No article text", systemImage: "doc.text",
                                       description: Text("The page didn't have article text Wort could find. Open it in the browser instead."))
            } else {
                ProgressView("Loading the article…")
            }
        }
        .navigationTitle(entry.scored.item.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let url = URL(string: entry.scored.item.link) {
                    Link(destination: url) { Label("Open page", systemImage: "safari") }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button(saved.isEmpty ? "Save" : "Saved", systemImage: saved.isEmpty ? "bookmark" : "bookmark.fill") { save() }
                    .disabled(!saved.isEmpty || article?.article.text.isEmpty != false)
            }
        }
        .task {
            guard article == nil else { return }
            do { article = try await ArticleCache.article(entry.scored.item.link) } catch { failure = error.localizedDescription }
        }
    }

    func save() {
        guard let a = article, saved.isEmpty else { return }
        context.insert(Reading(title: entry.scored.item.title, text: a.article.text, url: entry.scored.item.link))
        try? context.save()
    }
}

/// Settings ▸ Reading: the feeds you follow and the common-words baseline.
struct ReadingSourcesView: View {
    @Environment(\.dismiss) private var dismiss
    /// In a sheet (from News) it has its own Done button; pushed from Settings it doesn't.
    var inSheet = true
    @State private var feeds = ReadingSettings.feeds
    @State private var baseline = ReadingSettings.baseline
    @State private var newURL = ""
    @State private var checking = false
    @State private var addError: String?

    var custom: [String] { feeds.filter { f in !SuggestedFeed.all.contains { $0.url == f } } }

    var body: some View {
        let form = Form {
            Section {
                ForEach(SuggestedFeed.all, id: \.url) { s in
                    Toggle(isOn: Binding(get: { feeds.contains(s.url) }, set: { on in set(s.url, on) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.name)
                            Text(s.note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("News sources")
            } footer: {
                Text("Wort fetches the newest articles from each and reads them on this device to score them. Nothing about you is sent.")
            }

            Section("Your own feeds") {
                ForEach(custom, id: \.self) { f in
                    Text(f).font(.callout).lineLimit(1).truncationMode(.middle)
                }
                .onDelete { offsets in
                    let gone = offsets.map { custom[$0] }
                    feeds.removeAll { gone.contains($0) }
                    ReadingSettings.feeds = feeds
                }
                HStack {
                    TextField("Feed address (RSS or Atom)", text: $newURL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .onSubmit { Task { await addCustom() } }
                    Button(checking ? "Checking…" : "Add") { Task { await addCustom() } }
                        .disabled(newURL.trimmingCharacters(in: .whitespaces).isEmpty || checking)
                }
                if let addError { Text(addError).font(.caption).foregroundStyle(.red) }
            }

            Section {
                Picker("Count as known", selection: $baseline) {
                    ForEach(ReadingProfile.baselines, id: \.self) { b in
                        Text("The \(b.formatted()) most common words").tag(b)
                    }
                }
                .onChange(of: baseline) { _, b in ReadingSettings.baseline = b }
            } header: {
                Text("Words I know without adding")
            } footer: {
                Text("Common words count as known even if they aren't in your words, so scores reflect your level. \(ReadingProfile.defaultBaseline.formatted()) suits B2 to C1. Pick fewer if too much counts as known, more if common words get underlined.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Reading")

        if inSheet {
            NavigationStack {
                form.toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 520)
            #endif
        } else {
            form
        }
    }

    func set(_ url: String, _ on: Bool) {
        if on, !feeds.contains(url) { feeds.append(url) }
        if !on { feeds.removeAll { $0 == url } }
        ReadingSettings.feeds = feeds
    }

    func addCustom() async {
        var link = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !link.contains("://") { link = "https://" + link }
        guard !feeds.contains(link) else { newURL = ""; return }
        checking = true
        defer { checking = false }
        do {
            let feed = try await ArticleFetcher.feed(link)
            guard !feed.items.isEmpty else { addError = "That address isn't a feed Wort can read."; return }
            addError = nil
            set(link, true)
            newURL = ""
        } catch {
            addError = error.localizedDescription
        }
    }
}
