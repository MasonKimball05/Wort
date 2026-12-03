import Foundation
import Testing
@testable import WortCore

/// Fixed answers instead of Apple's tagger, which may change between OS versions.
struct StubTagger: WordTagger {
    var lemmas: [String: String] = [:]
    var names: Set<String> = []
    func tag(_ paragraph: String) -> [TaggedToken] {
        paragraph.split(separator: " ").map { piece in
            let token = String(piece)
            let word = ReadingWords.clean(token)
            return TaggedToken(token: token, word: word, lemma: lemmas[word], isName: names.contains(word))
        }
    }
}

@Suite struct ReadingAnalysisTests {
    // Rank = position: "der" 1 … "regierung" 6.
    let freq = FrequencyList(words: ["der", "und", "zug", "fahren", "plan", "regierung", "steig", "bahn", "hoffnung"])

    func profile(known: Set<String> = [], baseline: Int = 6) -> ReadingProfile {
        ReadingProfile(known: known, frequency: freq, baseline: baseline)
    }

    @Test func statuses() {
        let p = profile(known: ["gehen", "buch", "bücher"])
        #expect(p.status(TaggedToken(token: "ging,", word: "ging", lemma: "gehen")) == .known)
        #expect(p.status(TaggedToken(token: "Bücher.", word: "Bücher")) == .known)
        #expect(p.status(TaggedToken(token: "Regierung", word: "Regierung")) == .common)
        // Ranked, but below the baseline.
        #expect(p.status(TaggedToken(token: "Hoffnung", word: "Hoffnung")) == .new)
        #expect(p.status(TaggedToken(token: "Lena", word: "Lena", isName: true)) == .skip)
        #expect(p.status(TaggedToken(token: "2026", word: "2026")) == .skip)
        #expect(p.status(TaggedToken(token: "–", word: "–")) == .skip)
        #expect(p.status(TaggedToken(token: "KI", word: "KI")) == .skip)
        #expect(p.status(TaggedToken(token: "UniCredit", word: "UniCredit")) == .skip)
        #expect(p.status(TaggedToken(token: "tagesschau.de", word: "tagesschau.de")) == .skip)
        #expect(p.status(TaggedToken(token: "X", word: "X")) == .skip)
    }

    @Test func hyphensAdjectivesAndNestedCompounds() {
        let p = profile(baseline: 9)
        #expect(p.status(TaggedToken(token: "KI-Bahn", word: "KI-Bahn")) == .common)        // acronym + common
        #expect(p.status(TaggedToken(token: "Zug-Hoffnung", word: "Zug-Hoffnung")) == .common)
        #expect(p.status(TaggedToken(token: "Zug-Weiche", word: "Zug-Weiche")) == .new)
        #expect(p.status(TaggedToken(token: "regierungen", word: "regierungen")) == .common)  // inflected, no lemma
        #expect(p.status(TaggedToken(token: "Bahnsteigplan", word: "Bahnsteigplan")) == .common) // (bahn+steig)+plan
        #expect(p.status(TaggedToken(token: "ARD-Zugplans,", word: "ARD-Zugplans")) == .common) // plural/genitive -s
    }

    @Test func lemmaCountsAsCommon() {
        #expect(profile().status(TaggedToken(token: "fuhr", word: "fuhr", lemma: "fahren")) == .common)
    }

    @Test func transparentCompounds() {
        let p = profile(baseline: 9)
        #expect(p.transparentCompound("bahnsteig"))           // bahn + steig
        #expect(p.transparentCompound("hoffnungszug"))        // hoffnung + s + zug
        #expect(p.transparentCompound("fahrplan"))            // fahr(en) + plan
        #expect(!p.transparentCompound("weichenstörung"))     // neither part known
        #expect(p.transparentCompound("zugplan"))             // a 3-letter part is enough
        #expect(!profile(baseline: 9).transparentCompound("bahn"))
    }

    @Test func coverageCountsAndBand() {
        let tagger = StubTagger(lemmas: ["fuhr": "fahren"], names: ["Lena"])
        let paras = ReadingWords.tag("Der Zug fuhr und Lena.\n\nDer Zug und der Zug Hoffnung 3.", with: tagger)
        let c = profile(baseline: 4).coverage(paras)
        // Lena and "3." skipped. 10 counted: everything common except "Hoffnung".
        #expect(c.counted == 10)
        #expect(c.new == 1 && c.distinctNew == 1)
        #expect(c.label == "90% known")
        #expect(abs(c.distanceFromBand - 0.05) < 1e-9)
    }

    @Test func bandDistance() {
        #expect(Coverage(known: 96, new: 4).distanceFromBand == 0)
        #expect(Coverage(known: 99, new: 1).distanceFromBand > 0)
        #expect(Coverage(known: 90, new: 10).distanceFromBand > Coverage(known: 99, new: 1).distanceFromBand)
        #expect(Coverage().fraction == nil)
    }

    @Test func distinctNewByLemma() {
        let tagger = StubTagger(lemmas: ["Weichen": "Weiche", "Weiche": "Weiche"])
        let c = profile().coverage(ReadingWords.tag("Weichen Weiche Weichen", with: tagger))
        #expect(c.new == 3 && c.distinctNew == 1)
    }

    @Test func cleanDropsSoftHyphenAndPunctuation() {
        #expect(ReadingWords.clean("„Bücher\u{AD}regal“,") == "Bücherregal")
    }

    @Test func bundledListLoads() {
        let f = FrequencyList.german
        #expect(f.count == 50_000)
        #expect((f.rank("der") ?? .max) < 10)
        #expect((f.rank("Regierung") ?? .max) < 2_000)
    }

    /// Smoke test of Apple's tagger on an original sentence: one entry per token,
    /// lined up with the reader's tokens, with dictionary forms for verbs.
    @Test func appleTaggerLinesUp() {
        let p = "Als der Zug einfuhr, ging Lena „schnell“ zum E-Mail-Postfach."
        let tags = AppleTagger().tag(p)
        #expect(tags.map(\.token) == p.split(separator: " ").map(String.init))
        #expect(tags[3].word == "einfuhr")
        #expect(tags[3].lemma == "einfahren")
        #expect(tags[4].lemma == "gehen")
        #expect(tags[6].word == "schnell")
    }
}

/// Calibration, off by default: scores every .txt file in a folder at each
/// baseline. `WORT_CALIBRATE=/path/to/texts swift test --filter calibrate`.
/// Keep real articles out of the repo; this reads them from wherever they are.
@Test func calibrate() throws {
    guard let dir = ProcessInfo.processInfo.environment["WORT_CALIBRATE"] else { return }
    let files = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".txt") }.sorted()
    for file in files {
        let text = try String(contentsOfFile: dir + "/" + file, encoding: .utf8)
        let tagged = ReadingWords.tag(text)
        let row = ReadingProfile.baselines.map { b -> String in
            let c = ReadingProfile(known: [], baseline: b).coverage(tagged)
            return "\(b / 1000)k:\(String(format: "%.1f", (c.fraction ?? 0) * 100))% (\(c.distinctNew) new)"
        }
        if ProcessInfo.processInfo.environment["WORT_CAL_WORDS"] != nil {
            let p = ReadingProfile(known: [], baseline: 30_000)
            let flagged = tagged.joined().filter { p.status($0) == .new }.map { "\($0.word)/\($0.lemma ?? "-")" }
            print("NEW \(file): " + flagged.prefix(80).joined(separator: " "))
        }
        print("CAL \(file) words=\(tagged.joined().count) " + row.joined(separator: "  "))
    }
    let sample = ReadingWords.tag(sampleText)
    let c = ReadingProfile(known: []).coverage(sample)
    let newWords = sample.joined().filter { ReadingProfile(known: []).status($0) == .new }.map(\.word)
    print("CAL sample \(c.label) new: \(newWords)")
}

/// The app's sample text (ReadingListView.sample), original writing.
let sampleText = """
Als der Zug endlich in den Bahnhof einfuhr, hatte Lena die Hoffnung schon fast aufgegeben. Seit über einer Stunde stand sie auf dem zugigen Bahnsteig, den Kaffee längst ausgetrunken, und hörte sich die immer gleichen Durchsagen an.

Eine Weichenstörung, hieß es zunächst, dann ein Polizeieinsatz, schließlich gar keine Begründung mehr. Die Fahrgäste um sie herum reagierten unterschiedlich: Manche schimpften lautstark, andere hatten sich offenbar längst damit abgefunden und vertieften sich in ihre Bücher.

Lena hingegen ärgerte sich weniger über die Verspätung als über sich selbst. Hätte sie doch den früheren Zug genommen, wie ihr Bruder es ihr geraten hatte! Nun würde sie das Vorstellungsgespräch, auf das sie sich wochenlang vorbereitet hatte, nur mit Mühe rechtzeitig erreichen.
"""
