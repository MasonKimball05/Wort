import Foundation
import NaturalLanguage

/// One word of a paragraph as the reader shows it (split on spaces, punctuation
/// attached), with what the language tagger made of it.
public struct TaggedToken: Codable, Equatable, Sendable {
    /// As it appears: "Bücher," or "„Hallo".
    public var token: String
    /// Without the punctuation around it or soft hyphens: "Bücher".
    public var word: String
    /// Its dictionary form ("ging" → "gehen"), when the tagger found one.
    public var lemma: String?
    /// A person, place or organisation: never counted as a word to learn.
    public var isName: Bool

    public init(token: String, word: String, lemma: String? = nil, isName: Bool = false) {
        self.token = token
        self.word = word
        self.lemma = lemma
        self.isName = isName
    }
}

/// Finds dictionary forms and names in a paragraph. A protocol so tests can use
/// fixed answers: Apple's tagger may change between OS versions.
public protocol WordTagger: Sendable {
    /// One entry per space-separated token of `paragraph`, in order.
    func tag(_ paragraph: String) -> [TaggedToken]
}

/// Apple's on-device NaturalLanguage tagger. Nothing leaves the device. The
/// paragraph is tagged in one pass, since a word's lemma depends on its context.
public struct AppleTagger: WordTagger {
    public init() {}

    public func tag(_ paragraph: String) -> [TaggedToken] {
        // The reader's tokens, with where each starts and ends in the paragraph.
        var spans: [(range: Range<String.Index>, token: String)] = []
        var i = paragraph.startIndex
        while i < paragraph.endIndex {
            if paragraph[i] == " " { i = paragraph.index(after: i); continue }
            let start = i
            while i < paragraph.endIndex, paragraph[i] != " " { i = paragraph.index(after: i) }
            spans.append((start..<i, String(paragraph[start..<i])))
        }
        guard !spans.isEmpty else { return [] }

        let tagger = NLTagger(tagSchemes: [.lemma, .nameType])
        tagger.string = paragraph
        tagger.setLanguage(.german, range: paragraph.startIndex..<paragraph.endIndex)
        // Each token gets the units of the tagger's that start inside it.
        var units = [[(lemma: String?, name: Bool)]](repeating: [], count: spans.count)
        var t = 0
        tagger.enumerateTags(in: paragraph.startIndex..<paragraph.endIndex, unit: .word, scheme: .lemma,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            while t < spans.count, spans[t].range.upperBound <= range.lowerBound { t += 1 }
            guard t < spans.count, spans[t].range.contains(range.lowerBound) else { return true }
            let (name, _) = tagger.tag(at: range.lowerBound, unit: .word, scheme: .nameType)
            let isName = name == .personalName || name == .placeName || name == .organizationName
            units[t].append((tag?.rawValue, isName))
            return true
        }
        return spans.enumerated().map { k, s in
            let u = units[k]
            // One unit: its lemma. Several ("E-Mail", "z.B."), or none: the word itself.
            let lemma = u.count == 1 ? u[0].lemma : nil
            return TaggedToken(token: s.token, word: ReadingWords.clean(s.token), lemma: lemma,
                               isName: !u.isEmpty && u.allSatisfy(\.name))
        }
    }
}

/// What a word of a text is to you.
public enum WordStatus: Equatable, Sendable {
    /// In your words (by its form or its dictionary form).
    case known
    /// Not in your words, but common enough that you almost certainly know it.
    case common
    /// Rarer, and not in your words: worth a look.
    case new
    /// Not counted: a name, a number, punctuation.
    case skip
}

/// Decides each word's status and scores texts by how much of them you know.
public struct ReadingProfile: Sendable {
    /// Lowercased lemmas and plurals of your words (`ReadingText.knownForms`).
    public var known: Set<String>
    public var frequency: FrequencyList
    /// Words ranked at or above this count as known even if they aren't in your
    /// words. The setting "Words I know without adding".
    public var baseline: Int

    public init(known: Set<String>, frequency: FrequencyList = .german, baseline: Int = ReadingProfile.defaultBaseline) {
        self.known = known
        self.frequency = frequency
        self.baseline = baseline
    }

    /// For a B2/C1 reader.
    public static let defaultBaseline = 30_000
    /// The choices offered in Settings.
    public static let baselines = [10_000, 20_000, 30_000, 50_000]

    public func status(_ t: TaggedToken) -> WordStatus {
        let word = t.word
        guard !t.isName, word.count > 1, word.contains(where: \.isLetter), !word.contains(where: \.isNumber),
              !Self.isAcronym(word), !Self.looksLikeBrandOrAddress(word) else { return .skip }
        let surface = word.lowercased()
        let lemma = t.lemma?.lowercased()
        if known.contains(surface) || lemma.map(known.contains) == true { return .known }
        if isCommon(surface) || lemma.map(isCommon) == true { return .common }
        // "KI-Videos", "Social-Media-Plattformen": known if every part is.
        if surface.contains("-") {
            let parts = word.split(separator: "-").map(String.init).filter { !$0.isEmpty }
            if parts.count > 1, parts.allSatisfy({ Self.isAcronym($0) || recognised($0.lowercased(), depth: 2) }) {
                return .common
            }
            return .new
        }
        if recognised(surface, depth: 2) { return .common }
        return .new
    }

    /// "KI", "US", "EZB", "DAX": abbreviations aren't words to learn.
    static func isAcronym(_ w: String) -> Bool {
        let letters = w.filter(\.isLetter)
        return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
    }

    /// "UniCredit", "TikTok", "tagesschau.de": a capital inside the word (not
    /// after a hyphen) or a dot means a brand or an address, not vocabulary.
    static func looksLikeBrandOrAddress(_ w: String) -> Bool {
        if w.contains(".") || w.contains("@") || w.contains("/") { return true }
        var previous: Character = "-"
        for c in w {
            if c.isUppercase, previous.isLowercase { return true }
            previous = c
        }
        return false
    }

    /// Common as it is, without an adjective or plural ending ("besorgniserregender",
    /// "Trends"), or as a compound of common parts.
    func recognised(_ w: String, depth: Int) -> Bool {
        if isCommon(w) { return true }
        for ending in ["en", "em", "er", "es", "e", "s", "n"] where w.hasSuffix(ending) && w.count - ending.count >= 4 {
            if isCommon(String(w.dropLast(ending.count))) { return true }
        }
        return depth > 0 && transparentCompound(w, depth: depth)
    }

    func isCommon(_ w: String) -> Bool {
        if let r = frequency.rank(w), r <= baseline { return true }
        return known.contains(w)
    }

    /// A long word made of parts you'd know: "Bahnsteigkante", "Arbeitsmarktbericht".
    /// Tries each split with both parts at least 3 letters, allowing the linking
    /// letters German puts between them (Hoffnung-s-schimmer), a verb stem first
    /// (Fahr-plan), an inflected last part, and parts that are compounds themselves.
    func transparentCompound(_ w: String, depth: Int = 2) -> Bool {
        let letters = Array(w)
        guard letters.count >= 6 else { return false }
        for cut in 3...(letters.count - 3) {
            let head = String(letters[cut...])
            guard recognised(head, depth: depth - 1) else { continue }
            let first = String(letters[..<cut])
            if isCommon(first) || isCommon(first + "en") || isCommon(first + "n") { return true }
            for link in ["s", "es", "n", "en", "e", "er"] where first.hasSuffix(link) && first.count - link.count >= 3 {
                if isCommon(String(first.dropLast(link.count))) { return true }
            }
            if depth > 1, transparentCompound(first, depth: depth - 1) { return true }
        }
        return false
    }

    /// How much of a text you know.
    public func coverage(_ paragraphs: [[TaggedToken]]) -> Coverage {
        var c = Coverage()
        var seenNew = Set<String>()
        for p in paragraphs {
            for t in p {
                switch status(t) {
                case .known: c.known += 1
                case .common: c.common += 1
                case .new:
                    c.new += 1
                    if seenNew.insert((t.lemma ?? t.word).lowercased()).inserted { c.distinctNew += 1 }
                case .skip: break
                }
            }
        }
        return c
    }
}

public struct Coverage: Codable, Equatable, Sendable {
    public var known = 0
    public var common = 0
    public var new = 0
    /// Different new words (by dictionary form), what you'd look up.
    public var distinctNew = 0

    public init(known: Int = 0, common: Int = 0, new: Int = 0, distinctNew: Int = 0) {
        self.known = known
        self.common = common
        self.new = new
        self.distinctNew = distinctNew
    }

    public var counted: Int { known + common + new }

    /// Share of counted words you know, 0...1. Nil for a text with no words.
    public var fraction: Double? { counted == 0 ? nil : Double(known + common) / Double(counted) }

    /// Reading where you know 95–98% of the words is comfortable and still
    /// teaches something; below that it's a slog, above it there's little new.
    public static let learningBand = 0.95...0.98

    /// How far the text is from that band: 0 inside it. Sorting by this puts the
    /// best texts for learning first without ever leaving the list empty.
    public var distanceFromBand: Double {
        guard let f = fraction else { return 1 }
        if Self.learningBand.contains(f) { return 0 }
        return f < Self.learningBand.lowerBound ? Self.learningBand.lowerBound - f : f - Self.learningBand.upperBound
    }

    /// "96% known".
    public var label: String {
        guard let f = fraction else { return "No words" }
        return "\(Int((f * 100).rounded(.down)))% known"
    }
}

public enum ReadingWords {
    /// A token without the punctuation around it or soft hyphens.
    public static func clean(_ token: String) -> String {
        ParsedInput(token.replacingOccurrences(of: "\u{AD}", with: "")).word
    }

    /// The whole text, tagged paragraph by paragraph.
    public static func tag(_ text: String, with tagger: any WordTagger = AppleTagger()) -> [[TaggedToken]] {
        ReadingText.paragraphs(text).map(tagger.tag)
    }
}
