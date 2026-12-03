import Foundation
import Testing
@testable import WortCore

/// Feeds and article pages, with short original fixtures (no real articles).
@Suite struct NewsTests {
    @Test func rss() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel>
        <title>Beispiel-Nachrichten</title>
        <item><title>Neuer Fahrplan &amp; mehr Züge</title>
          <link>https://example.org/fahrplan.html</link>
          <pubDate>Wed, 03 Dec 2026 09:30:00 +0100</pubDate>
          <description><![CDATA[<p>Die Bahn stellt <b>heute</b> ihren Fahrplan vor.</p>]]></description></item>
        <item><title>Ohne Link</title><description>fehlt</description></item>
        </channel></rss>
        """
        let (title, items) = FeedParser.parse(Data(xml.utf8))
        #expect(title == "Beispiel-Nachrichten")
        #expect(items.count == 1)
        #expect(items[0].title == "Neuer Fahrplan & mehr Züge")
        #expect(items[0].summary == "Die Bahn stellt heute ihren Fahrplan vor.")
        #expect(items[0].source == "Beispiel-Nachrichten")
        #expect(items[0].published == ISO8601DateFormatter().date(from: "2026-12-03T08:30:00Z"))
    }

    @Test func atom() {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom"><title>Atom-Quelle</title>
        <entry><title>Ein Eintrag</title><link rel="alternate" href="https://example.org/a"/>
        <updated>2026-12-02T18:00:00Z</updated><summary>Kurz gesagt.</summary></entry></feed>
        """
        let (_, items) = FeedParser.parse(Data(xml.utf8))
        #expect(items.map(\.link) == ["https://example.org/a"])
        #expect(items[0].published == ISO8601DateFormatter().date(from: "2026-12-02T18:00:00Z"))
    }

    let page = """
    <html><head><title>Fallback-Titel</title>
    <meta property="og:title" content="Der Fahrplan &bdquo;wackelt&ldquo;">
    <script>var x = "<p>Das ist kein Text aus dem Artikel, sondern Code.</p>";</script></head>
    <body><nav><p>Startseite Politik Wirtschaft Sport Kultur Wetter Mehr</p></nav>
    <article><header><p>Ein kurzer Vorspann, der nicht doppelt kommen soll.</p></header>
    <p>Die Bahn hat am Mittwoch ihren neuen Fahrplan vorgestellt, der ab Sonntag gilt.</p>
    <figure><figcaption><p>Ein Zug fährt in den Bahnhof ein, Foto von gestern.</p></figcaption></figure>
    <p>Teilen</p>
    <p>Fahrgäste müssen sich auf längere Fahrzeiten zwischen den großen Städten einstellen.</p>
    <noscript><p>Please enable JavaScript to view the comments powered by a widget.</p></noscript>
    <p>Die Bahn hat am Mittwoch ihren neuen Fahrplan vorgestellt, der ab Sonntag gilt.</p>
    <p>Dieses Thema im Programm: Das Erste | Nachrichten | 03.12.2026 | 17:00 Uhr</p>
    </article><footer><p>Alle Rechte vorbehalten, Impressum und Datenschutz finden Sie hier.</p></footer></body></html>
    """

    @Test func extractsArticleParagraphs() {
        let a = ArticleExtractor.extract(html: page)
        #expect(a.title == "Der Fahrplan „wackelt“")
        #expect(a.text == """
        Die Bahn hat am Mittwoch ihren neuen Fahrplan vorgestellt, der ab Sonntag gilt.

        Fahrgäste müssen sich auf längere Fahrzeiten zwischen den großen Städten einstellen.
        """)
        #expect(!a.paywalled)
        #expect(a.looksTruncated)   // under 120 words
    }

    @Test func paywallFlag() {
        let html = #"<script type="application/ld+json">{"isAccessibleForFree": false}</script><main><p>Nur der Anfang des Artikels ist frei lesbar, der Rest nicht.</p></main>"#
        let a = ArticleExtractor.extract(html: html)
        #expect(a.paywalled && a.looksTruncated)
        // Flagged but long: a free article on a site that flags everything.
        // Distinct paragraphs (repeats are dropped), 30 × 10 words.
        let long = (1...30).map { "<p>Absatz \($0) ist ein ganz normaler Satz mit zehn Wörtern.</p>" }.joined()
        let free = ArticleExtractor.extract(html: #"{"isAccessibleForFree": false}<article>"# + long + "</article>")
        #expect(free.paywalled && !free.looksTruncated)
        #expect(a.text.hasPrefix("Nur der Anfang"))
    }

    @Test func entities() {
        #expect(HTMLText.plain("Stra&szlig;e &#228; &#xFC; &amp;amp; <i>kursiv</i>") == "Straße ä ü &amp; kursiv")
    }

    @Test func learningOrder() {
        func item(_ t: String, _ minutes: Double) -> FeedItem {
            FeedItem(title: t, link: "https://x/\(t)", published: Date(timeIntervalSince1970: minutes * 60), summary: "", source: "")
        }
        let inBandOld = ScoredArticle(item: item("a", 1), coverage: Coverage(known: 96, new: 4), truncated: false)
        let inBandNew = ScoredArticle(item: item("b", 2), coverage: Coverage(known: 97, new: 3), truncated: false)
        let tooHard = ScoredArticle(item: item("c", 3), coverage: Coverage(known: 85, new: 15), truncated: false)
        let tooEasy = ScoredArticle(item: item("d", 4), coverage: Coverage(known: 99, new: 1), truncated: false)
        let cutOff = ScoredArticle(item: item("e", 5), coverage: Coverage(known: 96, new: 4), truncated: true)
        let unscored = ScoredArticle(item: item("f", 6), coverage: nil, truncated: false)
        // Just under the band and newest: still after everything inside it.
        let justUnder = ScoredArticle(item: item("g", 7), coverage: Coverage(known: 9_499, new: 501), truncated: false)
        let sorted = [unscored, cutOff, tooHard, justUnder, inBandOld, tooEasy, inBandNew].sorted(by: ScoredArticle.learningOrder)
        #expect(sorted.map(\.item.title) == ["b", "a", "g", "d", "c", "e", "f"])
    }
}

/// Off by default: extracts every .html file in a folder and prints what came
/// out. `WORT_EXTRACT=/path swift test --filter extractPages`. Keep real pages
/// out of the repo.
@Test func extractPages() throws {
    guard let dir = ProcessInfo.processInfo.environment["WORT_EXTRACT"] else { return }
    for file in try FileManager.default.contentsOfDirectory(atPath: dir).filter({ $0.hasSuffix(".html") }).sorted() {
        let a = ArticleExtractor.extract(html: try String(contentsOfFile: dir + "/" + file, encoding: .utf8))
        let paras = a.text.components(separatedBy: "\n\n")
        print("EXT \(file) words=\(a.wordCount) paras=\(paras.count) paywalled=\(a.paywalled) title=\(a.title.prefix(60))")
        print("   first: \(paras.first?.prefix(110) ?? "")")
        print("   last:  \(paras.last?.prefix(110) ?? "")")
    }
}
