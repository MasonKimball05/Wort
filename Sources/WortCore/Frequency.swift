import Foundation

/// How common German words are, for telling words you very likely know from the
/// ones worth learning. `de-frequency.txt` holds 50,000 lowercased words, most
/// common first (the line number is the rank). It merges two CC BY-SA lists, so
/// both everyday and written German rank sensibly: hermitdave/FrequencyWords
/// (subtitles, 2018) and IlyaSemenov/wikipedia-word-frequency (German Wikipedia,
/// 2022-08-29). A word's rank is the better of its two ranks.
public struct FrequencyList: Sendable {
    let ranks: [String: Int]

    public init(words: [String]) {
        var r = [String: Int](minimumCapacity: words.count)
        for (i, w) in words.enumerated() where r[w] == nil { r[w] = i + 1 }
        ranks = r
    }

    /// The bundled list. Loaded once; about 0.5 MB.
    public static let german: FrequencyList = {
        guard let url = Bundle.module.url(forResource: "de-frequency", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return FrequencyList(words: []) }
        return FrequencyList(words: text.split(separator: "\n").map(String.init))
    }()

    /// 1 for the most common word, nil for one that isn't in the list.
    public func rank(_ word: String) -> Int? { ranks[word.lowercased()] }

    public var count: Int { ranks.count }
}
