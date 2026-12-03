import Foundation
import SwiftData
import WortCore

enum Store {
    static let schema = Schema([Word.self, Card.self, Review.self, GrammarAttempt.self, Reading.self, ListeningAttempt.self])

    /// The database. Syncs through the iCloud container when the build is signed
    /// with the CloudKit entitlement (`.automatic`); a local-only store otherwise,
    /// so an unsigned or simulator build still runs.
    /// Whether this run syncs, shown in Settings so a silent fallback can't pass
    /// for working sync (sync can only really be tested on two signed-in devices).
    nonisolated(unsafe) static var syncStatus = "Unknown"

    static func makeContainer() -> ModelContainer {
        let url = AppGroup.containerURL.appendingPathComponent("Wort.store")
        // `-WortLocalOnly YES` (a launch argument): a local store and no CloudKit,
        // for test runs in an unsigned or simulator build, where asking CloudKit
        // for the account traps.
        if UserDefaults.standard.bool(forKey: "WortLocalOnly") {
            syncStatus = "Local only (test run)"
            let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
            return try! ModelContainer(for: schema, configurations: config)
        }
        do {
            // Throws without the iCloud entitlement (unsigned and simulator builds).
            let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .private("iCloud.com.masonkimball.wort"))
            let container = try ModelContainer(for: schema, configurations: config)
            syncStatus = "On (iCloud)"
            return container
        } catch {
            syncStatus = "Local only: \(error.localizedDescription)"
            let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
            return try! ModelContainer(for: schema, configurations: config)
        }
    }

    // MARK: Adding words

    /// Whether a word with this lemma and part of speech is already saved.
    @MainActor static func has(lemma: String, partOfSpeech: PartOfSpeech, context: ModelContext) -> Bool {
        let pos = partOfSpeech.rawValue
        var d = FetchDescriptor<Word>(predicate: #Predicate { $0.lemma == lemma && $0.partOfSpeechRaw == pos })
        d.fetchLimit = 1
        return ((try? context.fetchCount(d)) ?? 0) > 0
    }

    /// Adds a word unless one with the same key exists; returns the word either way.
    @MainActor @discardableResult
    static func add(lemma: String, partOfSpeech: PartOfSpeech, gender: Gender?, plural: String?,
                    pluralOnly: Bool = false, english: String, example: Example?, source: String,
                    genderSource: String? = nil, government: String? = nil, forms: String? = nil,
                    context: ModelContext) -> Word {
        let key = WordKey.make(lemma: lemma, partOfSpeech: partOfSpeech, gender: gender, government: government)
        if let existing = try? context.fetch(FetchDescriptor<Word>(predicate: #Predicate { $0.key == key })).first {
            return existing
        }
        let word = Word(lemma: lemma, partOfSpeech: partOfSpeech, gender: gender, english: english, source: source)
        word.plural = plural
        word.pluralOnly = pluralOnly
        word.exampleGerman = example?.german
        word.exampleEnglish = example?.english
        word.genderSource = genderSource
        word.government = government
        word.forms = forms
        word.refreshKey()
        context.insert(word)
        word.ensureCards(context: context)
        return word
    }

    /// How many words of a level are already in the collection (for Settings).
    /// By key, not by source: a word in two decks (der Chef is in A1 and C1)
    /// counts for both, however it was first added.
    @MainActor
    static func imported(level: String, context: ModelContext) -> Int {
        let have = Set(((try? context.fetch(FetchDescriptor<Word>())) ?? []).map(\.key))
        return StarterDeck.words(level: level).filter { have.contains($0.key) }.count
    }

    /// Imports a starter deck level. Explicit, never automatic: if both devices
    /// seeded on first launch, CloudKit would merge two copies of every card.
    @MainActor
    static func importStarter(level: String, context: ModelContext) -> Int {
        let existing = Set(((try? context.fetch(FetchDescriptor<Word>())) ?? []).map(\.key))
        var added = 0
        for w in StarterDeck.words(level: level) where !existing.contains(w.key) {
            add(lemma: w.lemma, partOfSpeech: w.partOfSpeech, gender: w.gender, plural: w.plural,
                pluralOnly: w.pluralOnly, english: w.english,
                example: w.example.map { Example(german: $0, english: nil) },
                source: "starter-\(level)", government: w.government, forms: w.forms, context: context)
            added += 1
        }
        try? context.save()
        return added
    }

    /// Saved words from the share extension and `wort://add` links, as words
    /// marked `needsLookup` so the next lookup pass fills them in.
    @MainActor
    static func importInbox(context: ModelContext) -> Int {
        let items = AppGroup.drainAll()
        for item in items {
            // A shared article or long selection goes to the reading list.
            if let r = item.reading {
                let title = r.title ?? (r.text.isEmpty ? r.url.flatMap { URL(string: $0)?.host() } ?? "Shared page"
                                                       : ReadingText.title(for: r.text))
                context.insert(Reading(title: title, text: r.text, url: r.url))
                continue
            }
            // A shared sentence waits on the Add tab for the person to pick the word.
            if item.text.isEmpty {
                if let s = item.sentence { SavedSentences.add(s) }
                continue
            }
            addPending(german: item.text, english: item.english, example: item.sentence,
                       source: item.source, context: context)
        }
        try? context.save()
        return items.count
    }

    @MainActor
    static func addPending(german: String, english: String?, example: String?, source: String, context: ModelContext) {
        let input = ParsedInput(german)
        let pos: PartOfSpeech = input.looksLikeNoun || input.gender != nil ? .noun : .other
        let key = WordKey.make(lemma: input.word, partOfSpeech: pos, gender: input.gender)
        let isNew = ((try? context.fetchCount(FetchDescriptor<Word>(predicate: #Predicate { $0.key == key }))) ?? 0) == 0
        let word = add(lemma: input.word, partOfSpeech: pos, gender: input.gender, plural: nil,
                       english: english ?? "", example: example.map { Example(german: $0, english: nil) },
                       source: source, context: context)
        // "verzichten auf" from Hop: keep the preposition; the lookup finds the verb.
        let phrase = VerbPhraseInput(german)
        if let prep = phrase.preposition, word.government == nil {
            word.government = prep
            word.lemma = (phrase.reflexive ? "sich " : "") + phrase.core
        }
        // A new word is always looked up: even with an English meaning from Hop, the
        // part of speech, article, plural and verb forms come from Wiktionary. The
        // lookup only fills empty fields, so nothing that came with the link is lost.
        if isNew { word.needsLookup = true }
    }

    // MARK: Keeping it consistent

    /// Merges words with the same key (added on two devices, or a deck imported
    /// on both) into the oldest, moving reviews across so no history is lost,
    /// then re-derives every card's due date from its reviews.
    @MainActor
    static func deduplicate(context: ModelContext) {
        guard let words = try? context.fetch(FetchDescriptor<Word>(sortBy: [SortDescriptor(\.createdAt)])) else { return }
        var keep: [String: Word] = [:]
        for word in words {
            guard let survivor = keep[word.key] else { keep[word.key] = word; continue }
            for card in word.cards ?? [] {
                if let target = (survivor.cards ?? []).first(where: { $0.kindRaw == card.kindRaw }) {
                    for review in card.reviews ?? [] { review.card = target }
                    card.reviews = []
                    context.delete(card)
                } else {
                    card.word = survivor
                }
            }
            word.cards = []         // its cards were moved or merged; the cascade must not reach them
            if survivor.english.isEmpty { survivor.english = word.english }
            if survivor.exampleGerman == nil { survivor.exampleGerman = word.exampleGerman }
            context.delete(word)
        }
        // Cards of one kind on one word, the same merge one level down.
        for word in keep.values {
            var byKind: [String: Card] = [:]
            for card in (word.cards ?? []).sorted(by: { $0.createdAt < $1.createdAt }) {
                if let first = byKind[card.kindRaw] {
                    for review in card.reviews ?? [] { review.card = first }
                    card.reviews = []
                    context.delete(card)
                } else {
                    byKind[card.kindRaw] = card
                }
            }
            for card in byKind.values { card.recompute() }
        }
        try? context.save()
    }
}


/// Sentences shared without a single word picked. Shown on the Add tab, where
/// tapping a word in one looks it up with the sentence as its example. Synced
/// through iCloud's key-value store, so a sentence shared on the phone shows up on the Mac.
enum SavedSentences {
    static let key = "savedSentences"

    @MainActor static var all: [String] { CloudSettings.object(key) as? [String] ?? [] }

    @MainActor static func add(_ sentence: String) {
        var list = all
        guard !list.contains(sentence) else { return }
        list.append(sentence)
        CloudSettings.set(Array(list.suffix(50)), key)
    }

    @MainActor static func remove(_ sentence: String) {
        CloudSettings.set(all.filter { $0 != sentence }, key)
    }

    /// The words of a sentence, without punctuation, for tapping.
    static func words(_ sentence: String) -> [String] {
        sentence.split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
            .filter { !$0.isEmpty }
    }
}
