import Foundation

/// One article in a news feed. German feeds carry only a teaser, so the text is
/// fetched from the article's page (`ArticleExtractor`) when it's scored or read.
public struct FeedItem: Codable, Equatable, Hashable, Sendable {
    public var title: String
    public var link: String
    public var published: Date?
    public var summary: String
    /// The feed's own name ("tagesschau.de - Die Nachrichten der ARD").
    public var source: String

    public init(title: String, link: String, published: Date?, summary: String, source: String) {
        self.title = title
        self.link = link
        self.published = published
        self.summary = summary
        self.source = source
    }
}

/// A suggested source, offered in Settings ▸ Reading.
public struct SuggestedFeed: Equatable, Sendable {
    public let name: String
    public let url: String
    public let note: String

    /// Checked 12-03-26: each serves RSS and full article text on its pages.
    /// (Zeit refuses requests that aren't a browser, and Deutschlandfunk's news
    /// pages are a few lines each, so neither is suggested.)
    public static let all: [SuggestedFeed] = [
        SuggestedFeed(name: "tagesschau.de", url: "https://www.tagesschau.de/xml/rss2/", note: "ARD news, clear and factual"),
        SuggestedFeed(name: "DW", url: "https://rss.dw.com/xml/rss-de-all", note: "Deutsche Welle, world news in German"),
        SuggestedFeed(name: "DER SPIEGEL", url: "https://www.spiegel.de/schlagzeilen/index.rss", note: "Some articles are SPIEGEL+ only"),
    ]
}

/// Reads RSS 2.0 and Atom.
public enum FeedParser {
    public static func parse(_ data: Data) -> (title: String, items: [FeedItem]) {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.parse()
        let source = delegate.feedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = delegate.items.compactMap { raw -> FeedItem? in
            let title = HTMLText.plain(raw["title"] ?? "")
            let link = (raw["link"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, link.hasPrefix("http") else { return nil }
            let summary = HTMLText.plain(raw["description"] ?? raw["summary"] ?? raw["content"] ?? "")
            let date = (raw["pubDate"] ?? raw["published"] ?? raw["updated"] ?? raw["dc:date"]).flatMap(parseDate)
            return FeedItem(title: title, link: link, published: date, summary: summary, source: source)
        }
        return (source, items)
    }

    static func parseDate(_ s: String) -> Date? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let rfc822 = DateFormatter()
        rfc822.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz", "dd MMM yyyy HH:mm:ss Z"] {
            rfc822.dateFormat = format
            if let d = rfc822.date(from: t) { return d }
        }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: t) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: t)
    }

    final class Delegate: NSObject, XMLParserDelegate {
        var feedTitle = ""
        var items: [[String: String]] = []
        private var current: [String: String]?
        private var text = ""
        private var depth = 0

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            if name == "item" || name == "entry" { current = [:] }
            // Atom: <link href="…" rel="alternate"/>.
            if name == "link", current != nil, let href = attributes["href"],
               attributes["rel"] == nil || attributes["rel"] == "alternate" {
                current?["link"] = href
            }
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            text += String(decoding: data, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            if name == "item" || name == "entry" {
                if let c = current { items.append(c) }
                current = nil
            } else if current != nil {
                let key = name == "content:encoded" ? "content" : name
                // Keep the first of each (an Atom <link> already set wins over text).
                if current?[key] == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    current?[key] = text
                }
            } else if name == "title", feedTitle.isEmpty {
                feedTitle = text
            }
            text = ""
        }
    }
}

/// An article page's text: the paragraphs (`<p>`) inside `<article>` (or
/// `<main>`, or the page), skipping short ones like captions and buttons. The
/// same rule as the share extension's ExtractArticle.js, so an article reads the
/// same whether it came from a feed, a link or Safari.
public struct ExtractedArticle: Codable, Equatable, Sendable {
    public var title: String
    public var text: String
    /// The page says it's for subscribers (schema.org isAccessibleForFree false).
    public var paywalled: Bool

    public init(title: String, text: String, paywalled: Bool) {
        self.title = title
        self.text = text
        self.paywalled = paywalled
    }

    public var wordCount: Int { text.split(whereSeparator: \.isWhitespace).count }
    /// Too short to be the whole article. The subscriber flag alone isn't enough:
    /// SPIEGEL sets it on free articles too, so it only counts on a short text.
    public var looksTruncated: Bool { wordCount < 120 || (paywalled && wordCount < 250) }
}

public enum ArticleExtractor {
    public static let minimumParagraphWords = 6

    public static func extract(html: String) -> ExtractedArticle {
        var page = html
        // What's never article text.
        for tag in ["script", "style", "noscript", "template", "svg", "figure", "aside", "nav", "footer", "header", "form", "button"] {
            page = page.replacingOccurrences(of: "(?s)<\(tag)\\b[^>]*>.*?</\(tag)>", with: " ",
                                             options: [.regularExpression, .caseInsensitive])
        }
        let root = firstElement("article", in: page) ?? firstElement("main", in: page) ?? page
        var paragraphs: [String] = []
        for p in matches(of: "<p\\b[^>]*>(.*?)</p>", in: root) {
            let t = HTMLText.plain(p)
            // "Dieses Thema im Programm: Das Erste | tagesschau | 03.12.2026": a
            // listing, not a sentence.
            let isListing = t.filter { $0 == "|" }.count >= 2
            if t.split(separator: " ").count >= minimumParagraphWords, !isListing, !paragraphs.contains(t) {
                paragraphs.append(t)
            }
        }
        let title = metaContent("og:title", in: html)
            ?? matches(of: "<title[^>]*>(.*?)</title>", in: html).first.map(HTMLText.plain) ?? ""
        let paywalled = html.range(of: "\"isAccessibleForFree\"\\s*:\\s*\"?false", options: [.regularExpression, .caseInsensitive]) != nil
        return ExtractedArticle(title: title, text: paragraphs.joined(separator: "\n\n"), paywalled: paywalled)
    }

    static func firstElement(_ tag: String, in html: String) -> String? {
        guard let open = html.range(of: "<\(tag)\\b", options: [.regularExpression, .caseInsensitive]) else { return nil }
        // The last closing tag, so nested <article>s (related stories) stay inside.
        guard let close = html.range(of: "</\(tag)>", options: [.caseInsensitive, .backwards]),
              close.lowerBound > open.lowerBound else { return nil }
        return String(html[open.lowerBound..<close.upperBound])
    }

    static func metaContent(_ property: String, in html: String) -> String? {
        for pattern in ["<meta[^>]+property=\"\(property)\"[^>]+content=\"([^\"]*)\"",
                        "<meta[^>]+content=\"([^\"]*)\"[^>]+property=\"\(property)\""] {
            if let m = matches(of: pattern, in: html).first {
                let t = HTMLText.plain(m)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    static func matches(of pattern: String, in s: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            m.numberOfRanges > 1 ? ns.substring(with: m.range(at: 1)) : nil
        }
    }
}

public enum HTMLText {
    /// Tags removed, entities decoded, whitespace collapsed.
    public static func plain(_ html: String) -> String {
        var s = html.replacingOccurrences(of: "<br\\s*/?>", with: " ", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = decodeEntities(s)
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "shy": "\u{AD}",
        "ndash": "–", "mdash": "—", "hellip": "…", "bdquo": "„", "ldquo": "“", "rdquo": "”", "sbquo": "‚",
        "lsquo": "‘", "rsquo": "’", "laquo": "«", "raquo": "»", "auml": "ä", "ouml": "ö", "uuml": "ü",
        "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "szlig": "ß", "euro": "€", "eacute": "é", "egrave": "è",
    ]

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(10).firstIndex(of: ";") {
                let name = String(s[s.index(after: i)..<semi])
                var decoded: String?
                if name.hasPrefix("#x") || name.hasPrefix("#X") {
                    decoded = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else if name.hasPrefix("#") {
                    decoded = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                } else {
                    decoded = named[name]
                }
                if let d = decoded {
                    out += d
                    i = s.index(after: semi)
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }
}

/// A feed article with its score, for the News list.
public struct ScoredArticle: Equatable, Sendable {
    public var item: FeedItem
    public var coverage: Coverage?
    public var truncated: Bool

    public init(item: FeedItem, coverage: Coverage?, truncated: Bool) {
        self.item = item
        self.coverage = coverage
        self.truncated = truncated
    }

    /// Best for learning first: closest to the 95–98% band, then newest.
    /// Unscored and cut-off articles go last.
    public static func learningOrder(_ a: ScoredArticle, _ b: ScoredArticle) -> Bool {
        func bucket(_ x: ScoredArticle) -> Int { x.coverage == nil ? 2 : (x.truncated ? 1 : 0) }
        if bucket(a) != bucket(b) { return bucket(a) < bucket(b) }
        // Inside the band (distance 0) they're all good: newest first. Outside it,
        // the closer the better.
        let da = a.coverage?.distanceFromBand ?? 1, db = b.coverage?.distanceFromBand ?? 1
        if da != db { return da < db }
        return (a.item.published ?? .distantPast) > (b.item.published ?? .distantPast)
    }
}
