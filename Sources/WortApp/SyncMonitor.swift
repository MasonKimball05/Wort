import CloudKit
import CoreData
import Foundation
import SwiftData

/// What iCloud sync is doing on this device, for Settings: whether you're signed
/// in, and the last time changes went up and came down (with any error). SwiftData
/// syncs through Core Data's CloudKit mirroring, which reports each step here.
@MainActor
@Observable
final class SyncMonitor {
    static let shared = SyncMonitor()

    struct Step: Equatable {
        var at: Date
        var ok: Bool
        var error: String?
    }

    private(set) var account = "Checking…"
    private(set) var setup: Step?
    private(set) var sent: Step?
    private(set) var received: Step?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: NSPersistentCloudKitContainer.eventChangedNotification,
                                               object: nil, queue: .main) { note in
            guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event, let end = event.endDate else { return }
            let step = Step(at: end, ok: event.succeeded, error: event.error.map(Self.describe))
            let type = event.type
            MainActor.assumeIsolated {
                switch type {
                case .setup: self.setup = step
                case .export: self.sent = step
                case .import: self.received = step
                @unknown default: break
                }
            }
        }
        Task { await refreshAccount() }
    }

    func refreshAccount() async {
        // Without the iCloud entitlement (unsigned and simulator builds, which use
        // the local store) creating the CKContainer traps, so don't ask.
        guard Store.syncStatus.hasPrefix("On") else {
            account = "Not checked: this build doesn't sync"
            return
        }
        let status = try? await CKContainer(identifier: "iCloud.com.masonkimball.wort").accountStatus()
        account = switch status {
        case .available: "Signed in"
        case .noAccount: "Not signed in to iCloud"
        case .restricted: "Restricted (Screen Time or a profile)"
        case .temporarilyUnavailable: "Temporarily unavailable: check Settings › your name"
        case .couldNotDetermine, .none: "Couldn't check"
        @unknown default: "Unknown"
        }
    }

    /// CloudKit errors in words a person can act on.
    nonisolated static func describe(_ error: Error) -> String {
        if let ck = error as? CKError {
            switch ck.code {
            case .notAuthenticated: return "Not signed in to iCloud on this device."
            case .quotaExceeded: return "iCloud storage is full."
            case .networkUnavailable, .networkFailure: return "No internet connection."
            case .permissionFailure: return "iCloud is turned off for Wort (Settings › your name › iCloud)."
            case .partialFailure: return "Some changes failed: \(ck.partialErrorsByItemID?.values.first?.localizedDescription ?? ck.localizedDescription)"
            default: return ck.localizedDescription
            }
        }
        // Core Data's CloudKit setup errors (NSCloudKitMirroringDelegate).
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case 134400: return "No iCloud account on this device, or iCloud is off for Wort (Settings › your name › iCloud)."
            default: break
            }
        }
        return error.localizedDescription
    }
}
