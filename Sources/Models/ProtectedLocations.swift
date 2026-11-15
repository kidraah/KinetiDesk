// OPUS — Folders macOS guards with its own permission prompt ("KinetiDesk would like to access files in
// your Downloads folder", removable / network volumes, iCloud Drive, other apps' data).
//
// KinetiDesk's promise is ONE permission: Accessibility. So nothing in the app may stat, list or read
// inside these locations unless the user has explicitly opted in. Paths there are still remembered and
// reopened (reopening goes through LaunchServices, which needs no permission of ours); we just don't look
// inside them. Every filesystem probe in adapters and project inference goes through `canProbe`.
import Foundation
import os

public enum ProtectedLocations {
    private static let optIn = OSAllocatedUnfairLock(initialState: false)

    /// True when the user turned on "Look inside Desktop, Documents and Downloads" (macOS will then ask once per folder).
    public static var probingAllowed: Bool {
        get { optIn.withLock { $0 } }
        set { optIn.withLock { $0 = newValue } }
    }

    /// Whether `path` is inside a location macOS protects with a consent prompt.
    public static func isProtected(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let p = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        func inside(_ root: String) -> Bool { p == root || p.hasPrefix(root + "/") }
        for sub in ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage",
                    "Library/Containers", "Library/Group Containers", "Library/Mail", "Library/Messages",
                    "Library/Safari", "Library/Calendars", "Library/Application Support/AddressBook",
                    "Pictures/Photos Library.photoslibrary", ".Trash"] where inside(home + "/" + sub) {
            return true
        }
        // Removable and network volumes (the boot volume is never reached through /Volumes in our paths).
        if p.hasPrefix("/Volumes/") { return true }
        return false
    }

    /// The single gate for every filesystem probe.
    public static func canProbe(_ path: String) -> Bool { probingAllowed || !isProtected(path) }
}
