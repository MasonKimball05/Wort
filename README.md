# Wort

German vocabulary with spaced repetition, on iPhone and Mac, synced through iCloud.

- **Starter decks by level.** Settings ▸ Starter decks: **A1** (412 everyday words) for starting out, **C1** (245 entries) for advanced polish: verbs with fixed prepositions and case, noun-verb phrases, false friends, nouns whose meaning changes with the article (der/das Verdienst), idioms, rarer strong verbs. Each deck is added only when asked, so two devices never import it twice.
- **Six drills per word, scheduled separately:** meaning (DE→EN), recall (EN→DE), article (der/die/das, graded by your pick), plural, preposition & case (verzichten → auf + Akk.), and verb forms (verzeihen → verzieh, hat verziehen). Missing an article doesn't reset what you know about the meaning.
- **Add words four ways:** type one in (Wort looks up the article, plural, meaning, verb forms and an example on Wiktionary; "Bücher" resolves to das Buch, "die See" picks sea over lake), share a word or sentence from any app, "Save to Wort" in [Hop](https://github.com/MasonKimball05/hop)'s ⌘K menu on a `de …`/`en …` translation, or a `wort://add?de=…&en=…` link from a Shortcut.
- **A reader at your level.** Add ▸ Read German has two lists. **News** pulls articles from the feeds you pick (tagesschau.de, DW and DER SPIEGEL are suggested; any RSS or Atom feed works), fetches each article's text and scores it by how much of it you'd know. The ones where you know 95 to 98% come first: comfortable, with a handful of new words. **Saved** holds texts you paste, save from News, or share from Safari. In the reader every word is tappable, and the words that are probably new to you are underlined.
- **Pronunciation** with the on-device German voice.

Swift 6, SwiftUI, SwiftData + CloudKit. No dependencies, no API keys.

## How it fits together

| Piece | Where | Notes |
|---|---|---|
| Scheduler | `Sources/WortCore/Scheduler.swift` | SM-2 with learning steps. Reviews are an append-only log and a card's state is replayed from it, so two devices reviewing offline merge cleanly. |
| Lookup | `Sources/WortCore/Wiktionary.swift`, `Lookup.swift` | Parses the German section of Wiktionary's REST HTML: the rendered headword line for gender, plural and principal parts; senses for meanings and examples. Only the word is sent (the reader also fetches the feeds and pages you choose, and nothing else). Falls back to a compound's last part, then suffix rules (-ung → die), shown as a guess. |
| Starter decks | `Sources/WortCore/Resources/starter-*.tsv` | Tab-separated, original example sentences. Every noun is cross-checked against Wiktionary (`WORT_VALIDATE=1 WORT_LEVEL=C1 swift test --filter wiktionaryAgrees`). |
| Data | `Sources/WortApp/Models.swift`, `Store.swift` | CloudKit-shaped SwiftData (optional/defaulted fields, no unique constraints). Duplicates from two devices are merged on a stable word key, keeping every review. The iPhone store lives in the App Group. |
| Share extensions | `Sources/WortShare`, `Sources/WortShareMac` | Write a small JSON file to the App Group inbox and exit; the app looks the word up next launch. A shared sentence waits on the Add tab for you to tap the word. A Safari page arrives with its article text (`ExtractArticle.js`, on both platforms). If only an address comes, it's saved as a link and fetched the first time you open it. |
| Scoring | `Sources/WortCore/ReadingAnalysis.swift`, `Frequency.swift` | Apple's on-device tagger gives each word its dictionary form and spots names. A word counts as known if it's one of your words (by form or dictionary form), or common enough: among the 30,000 most frequent German words (Settings ▸ Reading), an inflected form of one, or a compound of common parts (Bahnsteig·kante). Names, numbers, acronyms and brand names don't count. |
| News | `Sources/WortCore/News.swift`, `Sources/WortApp/NewsView.swift` | RSS/Atom parsing and article extraction (the paragraphs inside `<article>`, the same rule as `ExtractArticle.js`). Fetched articles are cached for two weeks in Caches and never synced; your feeds and level sync through iCloud key-value storage. |

## Build

```bash
swift test --scratch-path ~/Library/Caches/Wort/build   # WortCore: parser, lookup, scheduler, decks, inbox
xcodegen generate                                         # after changing project.yml
open Wort.xcodeproj                                       # run Wort-iOS on the iPhone, Wort-macOS on the Mac
```

Signing is automatic on the paid team. The first iPhone build created the App ID, App Group and `iCloud.com.masonkimball.wort` container. The Mac needs to be registered as a device once (Xcode does it when you press Run, or `xcodebuild … -allowProvisioningUpdates -allowProvisioningDeviceRegistration`). Sync only shows between real devices signed in to iCloud.

An unsigned build (`CODE_SIGNING_ALLOWED=NO`) has no iCloud entitlement, but SwiftData doesn't notice, so it still tries CloudKit. Launch it with `-WortLocalOnly YES` to use a plain local store instead, for example `xcrun simctl launch <device> com.masonkimball.wort -WortLocalOnly YES`.

Regenerate the icon with `swift Tools/make-icon.swift`.

Dictionary data from [Wiktionary](https://en.wiktionary.org), CC BY-SA. The word frequency list (`de-frequency.txt`) merges [FrequencyWords](https://github.com/hermitdave/FrequencyWords) (OpenSubtitles, CC BY-SA 4.0) and [wikipedia-word-frequency](https://github.com/IlyaSemenov/wikipedia-word-frequency) (German Wikipedia, CC BY-SA), and is shared under CC BY-SA 4.0.
