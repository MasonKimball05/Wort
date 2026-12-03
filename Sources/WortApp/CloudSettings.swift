import Foundation

/// Small settings that follow you between devices through iCloud's key-value
/// store (the database syncs separately through CloudKit). Each value is also
/// kept in UserDefaults, so it still works without iCloud, and a value set
/// before syncing existed is carried up the first time.
@MainActor
enum CloudSettings {
    private static let cloud = NSUbiquitousKeyValueStore.default
    private static let local = UserDefaults.standard
    /// Posted when another device changed a setting.
    static let changed = Notification.Name("WortCloudSettingsChanged")
    private static var started = false

    static func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                               object: cloud, queue: .main) { note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            MainActor.assumeIsolated {
                for key in keys { local.set(cloud.object(forKey: key), forKey: key) }
                NotificationCenter.default.post(name: changed, object: nil)
            }
        }
        cloud.synchronize()
        // Settings made on this device before they synced: send them up once.
        for key in ["newPerDay", "savedSentences", "readingFeeds", "readingBaseline"] where cloud.object(forKey: key) == nil {
            if let value = local.object(forKey: key) { cloud.set(value, forKey: key) }
        }
    }

    static func object(_ key: String) -> Any? { cloud.object(forKey: key) ?? local.object(forKey: key) }

    static func set(_ value: Any?, _ key: String) {
        local.set(value, forKey: key)
        cloud.set(value, forKey: key)
    }
}
