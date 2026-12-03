import Foundation
import WortCore

// Shared by the app and the share extension (which has no database code).
enum AppGroup {
    static let id = "group.com.masonkimball.wort"

    /// The shared container on iOS (the share extension writes its inbox there).
    /// The Mac app uses its own Application Support (see `shareInbox`).
    static var containerURL: URL {
        #if os(iOS)
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) { return url }
        #endif
        let url = URL.applicationSupportDirectory.appendingPathComponent("Wort", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var inbox: Inbox { Inbox(directory: containerURL.appendingPathComponent("Inbox", isDirectory: true)) }

    /// The Mac share extension's group. Team-prefixed, because the extension is
    /// signed with the team's wildcard profile, which has no App Groups, and macOS
    /// lets team-prefixed groups through without one.
    static let macShareID = "F4P3T9JYP2.com.masonkimball.wort"

    /// Where a share extension drops what you share. On iPhone and iPad that's
    /// `inbox`. The Mac app keeps its data in its own sandbox, which the Mac
    /// share extension can't see, so there it's a shared group container. (Only
    /// the inbox lives there: the database stays where it is.)
    static var shareInbox: Inbox {
        #if os(macOS)
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: macShareID) {
            return Inbox(directory: url.appendingPathComponent("Inbox", isDirectory: true))
        }
        #endif
        return inbox
    }

    /// Everything waiting to be imported, from both.
    static func drainAll() -> [InboxItem] {
        let own = inbox, shared = shareInbox
        return own.drain() + (shared.directory == own.directory ? [] : shared.drain())
    }
}
